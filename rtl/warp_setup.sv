// Warp parameter setup (spec 7.11.3.6 setup_shear, 7.11.3.7 resolve_divisor, 7.11.3.8 warp_estimation): the
// per-block, per-list computation that turns either the least-squares sums of the warp samples (LOCALWARP; the
// sums come from the syntax stage, blk_rec_t.ls) or the frame's global motion parameters (GLOBALMV with a
// non-translational gm_type) into the affine parameters p[0..5] and the shear terms alpha, beta, gamma, delta
// that block_warp (mc_filt mode 5) uses, plus the validity. Sequential: one shared 64 x 64 signed multiplier
// (operands set in one state, product read in the next) and a 64-bit variable round-shift; ~20 cycles per start,
// only warp blocks pay.
//
// Local (mode 0): det = A00 A11 - A01^2; LocalValid = det != 0; (divShift, divFactor) = resolve_divisor(det),
//   divShift -= 16 (the factor is shifted left when that goes negative); p2 = diag(A11 Bx0 - A01 Bx1),
//   p3 = nondiag(A00 Bx1 - A01 Bx0), p4 = nondiag(A11 By0 - A01 By1), p5 = diag(A00 By1 - A01 By0) with
//   x -> clip(round2signed(x divFactor, divShift)); p0 = clip(mvx 2^13 - (midX (p2 - 2^16) + midY p3), +-2^23),
//   p1 likewise with p4, p5 - 2^16 and mvy. Then the shear of those parameters.
// Global (mode 1): the shear of the given parameters.
// Shear: alpha0 = clip16(p2 - 2^16), beta0 = clip16(p3), (divShift, divFactor) = resolve_divisor(p2),
//   gamma0 = clip16(round2signed((p4 << 16) divFactor, divShift)), delta0 = clip16(p5 - round2signed(p3 p4
//   divFactor, divShift) - 2^16); alpha..delta = round2signed(x, 6) << 6; valid when 4|alpha| + 7|beta| < 2^16
//   and 4|gamma| + 4|delta| < 2^16 (and, local, det != 0).
module warp_setup
  import mc_tables_pkg::*;
(
    input  logic          clk,
    input  logic          rst,
    input  logic          start,
    input  logic          mode,                 // 0 local (sums), 1 global (params)
    input  logic signed [31:0] ls_a00, ls_a01, ls_a11, ls_bx0, ls_bx1, ls_by0, ls_by1,
    input  logic signed [15:0] mv_row, mv_col,  // Mv[0] of the block (1/8 luma samples)
    input  logic [15:0]   mid_x, mid_y,         // MiCol * 4 + w4 * 2 - 1, MiRow * 4 + h4 * 2 - 1
    input  logic [143:0]  gm_p,                 // gm_params of the reference (mode 1): gm_params[j] signed 24 bits at [24j +: 24]
    output logic          busy,
    output logic          done,
    output logic          valid,                // warpValid (and LocalValid for mode 0)
    output logic [143:0]  p,                    // the parameters, p[j] at [24j +: 24]
    output logic signed [9:0] alpha, beta, gamma, delta      // in units of 64: 7.11.3.6 rounds them to multiples of 1 << WARP_PARAM_REDUCE_BITS
);
    // ---------------------------------------------------------------- helpers
    function automatic logic [5:0] floor_log2_64(input logic [63:0] v);
        for (int i = 63; i >= 0; i--) if (v[i]) return 6'(i);
        return 6'd0;
    endfunction
    // Round2Signed(v, s), s = 0 .. 63, as one addition and an arithmetic shift (K60-183): for v < 0 the spec's
    // -((-v + h) >> s) with h = 2^(s-1) is floor((v + h - 1) / 2^s), because 2^s - h = h; so the half is added, less one
    // for a negative v, and the shift keeps the sign. One bit wider than v, so that no v overflows. (It was |v|, the
    // addition, the shift and a second negation: two 64-bit negations in series with the adder. A third form, the
    // shift first and a carry from the bits shifted out, measured slower: 2.9 ns to q against 2.0.)
    function automatic logic signed [63:0] r2s(input logic signed [63:0] v, input logic [5:0] s);
        logic signed [64:0] t;
        if (s == 6'd0) return v;
        t = 65'(v) + 65'(signed'({1'b0, 64'd1 << (s - 6'd1)})) - 65'(signed'({1'b0, v[63]}));
        return 64'(t >>> s);
    endfunction
    // The same rounding with the shift's constant ready made (K60-221): h - 1 = 2^(s-1) - 1 comes from a register (dmask,
    // loaded with dsh), and v + h - (v < 0) is then v + (h - 1) + (v >= 0): one addition with a carry in, where
    // r2s has the decoder of s and a three-operand addition in front of the shift. s = 0: the mask is 0 and the
    // carry is held off, so v comes back unchanged.
    // v is the product in its three parts, v = a + b + c, and neg its sign, known from the operands' (the sign of a product
    // that is 0 does not matter: mask and mask + 1 both round to 0). Sums modulo 2^64: v and its rounding fit.
    // This is the addition alone; its sum is registered (rs) and the shift and the clamp follow in the next clock.
    function automatic logic signed [63:0] r2s_sum(input logic [63:0] a, input logic [63:0] b, input logic [63:0] c, input logic neg, input logic nz, input logic [61:0] m);
        return signed'(a + b + c + 64'(m) + 64'(!neg && nz));
    endfunction
    function automatic logic [61:0] round_mask(input logic [5:0] s);      // 2^(s-1) - 1; 0 for s = 0 and 1
        logic [61:0] m;
        for (int i = 0; i < 62; i++) m[i] = 6'(i + 1) < s;
        return m;
    endfunction
    function automatic logic signed [15:0] clip16(input logic signed [63:0] v);
        if (v < -64'sd32768) return -16'sd32768;
        if (v > 64'sd32767) return 16'sd32767;
        return 16'(v);
    endfunction
    function automatic logic signed [25:0] clip26(input logic signed [63:0] v);
        if (v < -64'sd33554432) return -26'sd33554432;
        if (v > 64'sd33554431) return 26'sd33554431;
        return 26'(v);
    endfunction
    function automatic logic signed [23:0] clip24(input logic signed [63:0] v, input logic signed [23:0] lo, input logic signed [23:0] hi);
        if (v < 64'(lo)) return lo;
        if (v > 64'(hi)) return hi;
        return 24'(v);
    endfunction
    // resolve_divisor of a 64-bit signed d != 0: {divShift[5:0], divFactor[15:0] signed}
    // resolve_divisor in two halves (K60-163 run 23): the magnitude and its floor log2 (resolve_abs), then the rest from
    // those (resolve_fin). The local case registers the first half in W_DIVR and finishes in the next clock: det ->
    // dfac in one clock was 30 to 35 logic levels, within 0.1 ns at 90 MHz in three images.
    // The second half: a (not 0) has its top bit at n. The spec's f = Round2(a - 2^n, n - 8) for n > 8, else
    // (a - 2^n) << (8 - n), is the eight bits of a below its top bit plus, as rounding, the bit below those (bits that
    // do not exist are 0). So a is shifted up until its top bit is bit 63, and f is bits 62 .. 55 plus bit 54
    // (K60-183: it was a 64-bit subtraction, a 64-bit addition and two 64-bit shifts in series, 2.9 ns to dfac in
    // Nangate45). a = 0 is no divisor; it keeps the value the long form gave it (f = 256).
    function automatic logic [21:0] resolve_fin(input logic [63:0] a, input logic [5:0] n, input logic neg);
        logic [9:0] x;                                   // bits 63 .. 54 of a shifted up
        logic [8:0] f;
        logic signed [15:0] df;
        x = 10'((a << (6'd63 - n)) >> 54);
        f = x[9] ? 9'({1'b0, x[8:1]}) + 9'(x[0]) : 9'd256;
        df = 16'(DIV_LUT[f]);
        return {6'(n + 6'd14), neg ? -df : df};
    endfunction
    function automatic logic [63:0] resolve_abs(input logic signed [63:0] d);
        return d[63] ? 64'(-d) : 64'(d);
    endfunction

    // ---------------------------------------------------------------- state
    typedef enum logic [4:0] {W_IDLE, W_DET, W_DIV, W_DIVR, W_N2, W_N3, W_N4, W_N5, W_M2, W_M3, W_M4, W_M5,
                              W_Q2, W_Q3, W_Q4, W_Q5, W_T, W_V, W_GS, W_SH0, W_SG, W_SD1, W_SD2, W_SDR, W_FIN} st_t;
    st_t st;
    // The shared multiplier: 64 x 32 (every second operand is a 32-bit sum, divFactor, a parameter or a LUT factor; the
    // low 64 bits of the product are what the 64 x 64 version kept), its product REGISTERED: a state that consumes it
    // spends one wait cycle (pw) first. Until 2026-10-24 the 64 x 64 product, Round2Signed and the clamp sat in one cycle
    // (55 logic levels, -5.1 ns at 100 MHz in the U200 inter build); warp setup runs once per warped block, so the
    // extra cycles are free.
    // The register holds the product in two halves (K60-221), m_a times the low and the high 16 bits of m_b: the sum of all
    // rows was 2.43 ns in the decoder's Nangate45 netlist. The rounding adds the halves and its constant into rs; the
    // shift by dsh and the clamp are the clock after (with all of it in one clock the path dsh -> carry through 62 bits ->
    // shift -> clamp -> q[2] was 2.63 ns in the decoder, 0.16 more than in this module synthesised alone). No clock is
    // added: the state after the one that loads rs is a product wait, or does not need the result.
    logic signed [63:0] m_a, prod;
    // Each half is itself two products, of the low and the high 32 bits of m_a, whose sum is left to the clock after (K60-290): the
    // carry of the 64-bit sum behind the partial products was the block's worst path, m_b -> prod_l, 2.34 ns in the decoder. The two
    // overlap in 16 bits only, bits 47 .. 32 for prod_l and 63 .. 48 for prod_h: together one more addend, prod_c.
    logic [63:0]        prod_l, prod_h;
    logic [31:0]        prod_x;
    logic [63:0]        prod_c;
    assign prod_c = {prod_x, 32'd0};
    logic               prod_n;                           // the product is negative (or 0)
    logic signed [63:0] rs;                               // product + rounding constant, before the shift by dsh
    logic signed [31:0] m_b;
    logic [47:0]        pl_l, pl_h;                       // m_a[31:0] times m_b[15:0], m_b[31:16]
    logic [31:0]        ph_l;                             // m_a[63:32] times m_b[15:0], modulo 2^64 as the whole product
    logic [15:0]        ph_h;                             // m_a[47:32] times m_b[31:16], likewise
    assign pl_l = 48'(m_a[31:0]) * 48'(m_b[15:0]);
    assign pl_h = 48'(signed'({1'b0, m_a[31:0]}) * 48'(signed'(m_b[31:16])));
    assign ph_l = m_a[63:32] * 32'(m_b[15:0]);
    assign ph_h = m_a[47:32] * m_b[31:16];
    logic               pw;
    always_ff @(posedge clk) begin
        prod_l <= {ph_l, pl_l[31:0]};
        prod_h <= {ph_h, pl_h[31:0], 16'd0};
        prod_x <= {pl_h[47:32], pl_l[47:32]};
        prod_n <= m_a[63] ^ m_b[31];
    end
    assign prod = signed'(prod_l + prod_h + prod_c);
    logic signed [63:0] num2, num3, num4, num5;           // local numerators
    logic signed [63:0] det;
    logic [5:0]  dsh;                                     // divShift
    logic [61:0] dmask;                                   // round_mask(dsh), always loaded with it
    logic        dnz;                                     // dsh != 0, likewise
    logic signed [31:0] dfac;                             // divFactor (after the left shift of the local case)
    logic signed [23:0] q [0:5];                          // the parameters being built
    logic signed [15:0] a0, b0, g0, d0;
    // delta0 = clip16(p5 - Round2Signed(p3 p4 divFactor, divShift) - 2^16) over two clocks (K60-183): W_SDR registers
    // the rounded product, clamped to 26 bits (d_r), and d0 is formed from it in W_FIN, in front of the rounding to
    // delta and the validity test, which are short. The clamp does not change d0: p5 - 2^16 lies within +-2^23 + 2^16,
    // so a rounded product beyond +-2^25 puts d0 at the same end of its range as the clamped one. (The rounding, the
    // 64-bit subtraction and the clamp in one clock were 2.8 ns in Nangate45.)
    logic signed [25:0] d_r;
    assign d0 = clip16(64'(q[5]) - 64'(d_r) - 64'sd65536);
    // The block centre's products for p0 / p1. The local case clamps q[2] and q[5] to 65536 +- 8191 and q[3], q[4] to
    // +- 8191, so the low 14 bits, read as signed, ARE q[2] - 65536, q[3], q[4] and q[5] - 65536 (65536 is 0 modulo
    // 2^14): 16 x 14 bits and no subtraction in front (it was 16 x 25 behind one, 2.42 ns in the decoder; K60-221).
    logic signed [30:0] t_xa, t_xb, t_ya, t_yb;
    logic [15:0] mid_xr, mid_yr;                          // the block's centre, which recon_top adds up from the record: still from start to done
    logic p1_go;                                          // local: p1 is formed this clock (W_SH0)
    logic lvalid;
    logic [63:0] dv_a;                                    // |det| and its floor log2, registered in W_DIVR
    // (fsm_encoding none on the two floor log2 registers: a register loaded from a priority encoder's constants looks
    // like a state register to yosys, which recoded dv_n as a 64-state machine and did not finish on sh_n)
    (* fsm_encoding = "none" *) logic [5:0]  dv_n;
    logic        dv_neg, dv_go;                           // dv_go: finish the divisor this clock (W_N2's product wait)
    // The shear's divisor (resolve_divisor of p2) in the same two halves (K60-183): |p2| and its floor log2 are
    // registered a clock before W_SH0, which finishes from them: both from q[2], local in W_V, global in W_GS, the clock
    // after start. (Until K60-290 global took them from gm_p in the clock of start: with recon_top's choice of the reference
    // in front, 2.16 ns to sh_n. W_GS is one clock more for a global block.)
    logic [23:0] sh_a;
    (* fsm_encoding = "none" *) logic [5:0]  sh_n;
    logic        sh_neg;
    function automatic logic [30:0] shear_half(input logic signed [23:0] p2);
        logic [63:0] a;
        a = resolve_abs(64'(p2));
        return {p2[23], floor_log2_64(a), a[23:0]};
    endfunction
    assign busy = st != W_IDLE;

    always_ff @(posedge clk) begin
        done <= 1'b0;
        dv_go <= 1'b0;
        p1_go <= 1'b0;
        mid_xr <= mid_x; mid_yr <= mid_y;
        // p1, a clock after p0: q[5] is final in W_V only, and nothing reads q[1] before W_FIN
        if (p1_go) q[1] <= clip24((64'(mv_row) <<< 13) - (64'(t_ya) + 64'(t_yb)), -24'sd8388608, 24'sd8388607);
        // the second half of the local resolve_divisor, one clock after W_DIVR: that clock is W_N2's product wait (no
        // state writes dsh / dfac there); dsh is first read in W_Q2, dfac in W_M5
        if (dv_go) begin
            logic [21:0] rd;
            logic [5:0] sh;
            rd = resolve_fin(dv_a, dv_n, dv_neg);
            sh = rd[21:16];
            // divShift -= WARPEDMODEL_PREC_BITS; a negative shift becomes a left shift of the factor
            if (sh >= 6'd16) begin dsh <= sh - 6'd16; dmask <= round_mask(sh - 6'd16); dnz <= sh != 6'd16; dfac <= 32'(signed'(rd[15:0])); end
            else begin dsh <= 6'd0; dmask <= '0; dnz <= 1'b0; dfac <= 32'(signed'(rd[15:0])) <<< (6'd16 - sh); end
`ifndef SYNTHESIS
            if (!(st == W_N2 && !pw && !rst)) $fatal(1, "warp_setup: the divisor's second half outside W_N2's product wait");
`endif
        end
        if (rst) begin st <= W_IDLE; pw <= 1'b0; end
        else if (!pw && (st == W_DET || st == W_DIV || st == W_N2 || st == W_N3 || st == W_N4 || st == W_N5 || st == W_M2 || st == W_M3
                         || st == W_M4 || st == W_M5 || st == W_Q2 || st == W_Q3 || st == W_Q4 || st == W_Q5 || st == W_SG || st == W_SD2)) begin
            pw <= 1'b1;                                   // the product of the operands set last cycle lands at the end of this one
            // and the sum rs of the state before is shifted and clamped (dsh is still that product's)
            if (st == W_Q3) q[2] <= clip24(rs >>> dsh, 24'sd57345, 24'sd73727);
            if (st == W_Q4) q[3] <= clip24(rs >>> dsh, -24'sd8191, 24'sd8191);
            if (st == W_Q5) q[4] <= clip24(rs >>> dsh, -24'sd8191, 24'sd8191);
            // p3 p4's operands follow p4 divFactor's into the multiplier a clock later, not two: that clock pays for W_SDR
            if (st == W_SG) begin m_a <= 64'(q[3]); m_b <= 32'(q[4]); end
        end
        else begin
          pw <= 1'b0;
          case (st)
            W_IDLE: if (start) begin
                lvalid <= 1'b1;
                if (mode) begin
                    for (int i = 0; i < 6; i++) q[i] <= 24'(signed'(gm_p[24 * i +: 24]));
                    st <= W_GS;
                end else begin m_a <= 64'(ls_a00); m_b <= ls_a11; st <= W_DET; end
            end
            // determinant = a00 a11 - a01 a01, then the divisor
            W_DET: begin det <= prod; m_a <= 64'(ls_a01); m_b <= ls_a01; st <= W_DIV; end
            W_DIV: begin det <= signed'(det - prod_l - prod_h - prod_c); st <= W_DIVR; end
            W_DIVR: begin
                logic [63:0] a;
                a = resolve_abs(det);
                if (det == 64'sd0) lvalid <= 1'b0;
                dv_a <= a; dv_n <= floor_log2_64(a); dv_neg <= det[63]; dv_go <= 1'b1;
                m_a <= 64'(ls_a11); m_b <= ls_bx0; st <= W_N2;
            end
            // numerators: each the difference of two products
            W_N2: begin num2 <= prod; m_a <= 64'(ls_a01); m_b <= ls_bx1; st <= W_N3; end
            W_N3: begin num2 <= signed'(num2 - prod_l - prod_h - prod_c); m_a <= 64'(ls_a00); m_b <= ls_bx1; st <= W_N4; end
            W_N4: begin num3 <= prod; m_a <= 64'(ls_a01); m_b <= ls_bx0; st <= W_N5; end
            W_N5: begin num3 <= signed'(num3 - prod_l - prod_h - prod_c); m_a <= 64'(ls_a11); m_b <= ls_by0; st <= W_M2; end
            W_M2: begin num4 <= prod; m_a <= 64'(ls_a01); m_b <= ls_by1; st <= W_M3; end
            W_M3: begin num4 <= signed'(num4 - prod_l - prod_h - prod_c); m_a <= 64'(ls_a00); m_b <= ls_by1; st <= W_M4; end
            W_M4: begin num5 <= prod; m_a <= 64'(ls_a01); m_b <= ls_by0; st <= W_M5; end
            W_M5: begin num5 <= signed'(num5 - prod_l - prod_h - prod_c); m_a <= num2; m_b <= dfac; st <= W_Q2; end
            // the four parameters: numerator * divFactor, rounded by divShift, clamped (diag / nondiag)
            // (the sum here, the shift and the clamp in the next state's first clock)
            W_Q2: begin rs <= r2s_sum(prod_l, prod_h, prod_c, prod_n, dnz, dmask); m_a <= num3; m_b <= dfac; st <= W_Q3; end
            W_Q3: begin rs <= r2s_sum(prod_l, prod_h, prod_c, prod_n, dnz, dmask); m_a <= num4; m_b <= dfac; st <= W_Q4; end
            W_Q4: begin rs <= r2s_sum(prod_l, prod_h, prod_c, prod_n, dnz, dmask); m_a <= num5; m_b <= dfac; st <= W_Q5; end
            W_Q5: begin rs <= r2s_sum(prod_l, prod_h, prod_c, prod_n, dnz, dmask); st <= W_T; end
            // p0 / p1 from Mv[0] and the block centre: the products in one clock, the sums and clamps in the next (timing
            // rung 5). q[5] is formed in W_T, so its product and with it p1 run a clock behind p0's (K60-221).
            W_T: begin
                q[5] <= clip24(rs >>> dsh, 24'sd57345, 24'sd73727);
                t_xa <= 31'(signed'({1'b0, mid_xr})) * 31'(signed'(q[2][13:0]));
                t_xb <= 31'(signed'({1'b0, mid_yr})) * 31'(signed'(q[3][13:0]));
                t_ya <= 31'(signed'({1'b0, mid_xr})) * 31'(signed'(q[4][13:0]));
                st <= W_V;
            end
            W_V: begin
                t_yb <= 31'(signed'({1'b0, mid_yr})) * 31'(signed'(q[5][13:0]));
                q[0] <= clip24((64'(mv_col) <<< 13) - (64'(t_xa) + 64'(t_xb)), -24'sd8388608, 24'sd8388607);
                p1_go <= 1'b1;
                {sh_neg, sh_n, sh_a} <= shear_half(q[2]);
                st <= W_SH0;
            end
            W_GS: begin {sh_neg, sh_n, sh_a} <= shear_half(q[2]); st <= W_SH0; end
            // ---- setup_shear of q
            W_SH0: begin
                logic [21:0] rd;
                a0 <= clip16(64'(q[2]) - 64'sd65536);
                b0 <= clip16(64'(q[3]));
                rd = resolve_fin(64'(sh_a), sh_n, sh_neg);
                dsh <= rd[21:16]; dmask <= round_mask(rd[21:16]); dnz <= rd[21:16] != 6'd0; dfac <= 32'(signed'(rd[15:0]));
                m_a <= 64'(q[4]) <<< 16; m_b <= 32'(signed'(rd[15:0])); st <= W_SG;
            end
            W_SG: begin rs <= r2s_sum(prod_l, prod_h, prod_c, prod_n, dnz, dmask); st <= W_SD1; end
            W_SD1: begin g0 <= clip16(rs >>> dsh); m_a <= prod; m_b <= dfac; st <= W_SD2; end   // prod = p3 p4 already
            W_SD2: begin rs <= r2s_sum(prod_l, prod_h, prod_c, prod_n, dnz, dmask); st <= W_SDR; end
            W_SDR: begin d_r <= clip26(rs >>> dsh); st <= W_FIN; end
            W_FIN: begin
                logic signed [17:0] al, be, ga, de;
                logic [19:0] s1, s2;
                al = 18'(r2s(64'(a0), 6'd6)) <<< 6; be = 18'(r2s(64'(b0), 6'd6)) <<< 6;
                ga = 18'(r2s(64'(g0), 6'd6)) <<< 6; de = 18'(r2s(64'(d0), 6'd6)) <<< 6;
                s1 = 20'(18'(al[17] ? -al : al)) * 20'd4 + 20'(18'(be[17] ? -be : be)) * 20'd7;
                s2 = 20'(18'(ga[17] ? -ga : ga)) * 20'd4 + 20'(18'(de[17] ? -de : de)) * 20'd4;
                alpha <= 10'(al >>> 6); beta <= 10'(be >>> 6); gamma <= 10'(ga >>> 6); delta <= 10'(de >>> 6);
                valid <= lvalid && (s1 < 20'd65536) && (s2 < 20'd65536);
                for (int i = 0; i < 6; i++) p[24 * i +: 24] <= q[i];
                done <= 1'b1; st <= W_IDLE;
            end
            default: st <= W_IDLE;
          endcase
        end
    end
`ifndef SYNTHESIS
    // the rounding of the halves, shifted in the clock after, against Round2Signed of the whole product
    logic               rs_new;
    logic signed [63:0] rs_ref;
    always_ff @(posedge clk) begin
        rs_new <= !rst && pw && (st == W_Q2 || st == W_Q3 || st == W_Q4 || st == W_Q5 || st == W_SG || st == W_SD2);
        rs_ref <= r2s(prod, dsh);
        if (!rst && rs_new && (rs >>> dsh) != rs_ref)
            $fatal(1, "warp_setup: rounding by %0d gave %0d, not %0d", dsh, rs >>> dsh, rs_ref);
        // the 14-bit factors of p0's and p1's products
        if (!rst && st == W_T && (24'(signed'(q[2][13:0])) != q[2] - 24'sd65536 || 24'(signed'(q[3][13:0])) != q[3] || 24'(signed'(q[4][13:0])) != q[4]))
            $fatal(1, "warp_setup: q[2] %0d, q[3] %0d or q[4] %0d outside its clamp", q[2], q[3], q[4]);
        if (!rst && st == W_V && 24'(signed'(q[5][13:0])) != q[5] - 24'sd65536)
            $fatal(1, "warp_setup: q[5] %0d outside its clamp", q[5]);
    end
`endif
endmodule
