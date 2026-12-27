// Self-guided loop restoration (spec 7.17.3) for the streaming filter chain: one line of N samples from the a2 / b2
// values around it, L samples a clock (the weighted sums, the two filtered values, the blend with the source).
//   ab0_* : pass 0 (radius 2), ab1_* : pass 1 (radius 1); _m, _c, _p = the rows above, of and below the line (pass 0 has no
//   rows but odd ones: ab0_p is an odd line's own row, an even line's row below, and ab0_m the row above that); a row
//   holds N + 2 positions (x - 1 .. x + N), position k at bits k * 27 as {a2[8:0], b2[17:0]}.
//   odd = the line's parity in the plane: pass 0 has values on odd lines only (an odd line is filtered from its own
//   row with weights 5 6 5, an even line from the rows above and below it); pass 1 weighs 3 4 3 / 4 4 4 / 3 4 3.
//   en0 / en1 = the pass is used by the unit's parameter set; w0, w1 = the unit's weights (xqd). An unused pass
//   stands in as the source sample (a bitstream codes w0 = 0 with en0 = 0, so only en1 changes a legal unit's output).
//   nv = the line's samples inside the plane: those from nv on leave as they came.
//   half: the line has four samples, in a build for eight; it takes half the beats.
// The line is taken in N / L beats (K60-29: with all eight samples in one clock this was 112 k NAND2-equivalents a plane).
//   v_in  : a line starts. The beats are the N / L clocks after v_in: every other input must hold through them. The rows
//           ab* and odd are read a clock ahead of their beat (K60-221), so they must stand in v_in's clock already, and may
//           change with the next line's v_in, which comes in the last beat's clock at the earliest: line behind line.
//   last  : the last beat, after which the inputs may change.
//   v_out : N / L + 3 clocks after v_in, with the whole line.
// 8 and 10 bits only (K60-32): the widths are what samples of 10 bits need; a 12-bit line is fatal.
module lr_sgr_f #(
    parameter int N = 8,
    parameter int L = 2                      // samples a clock, a divisor of N below N
) (
    input  logic                    clk,
    input  logic                    rst,
    input  logic                    v_in,
    input  logic [3:0]              bd,
    input  logic                    half,
    input  logic                    odd,
    input  logic                    en0, en1,
    input  logic signed [7:0]       w0, w1,
    input  logic [(N+2)*27-1:0]     ab0_m, ab0_p,
    input  logic [(N+2)*27-1:0]     ab1_m, ab1_c, ab1_p,
    input  logic [N*10-1:0]         pix,
    input  logic [3:0]              nv,
    output logic                    last,
    output logic                    v_out,
    output logic [N*10-1:0]         out
);
    localparam int NB = N / L;
    localparam int BW = $clog2(NB);
    // ---- the beats
    logic               v0, v1, v2;                  // a beat is at the sums, the filtered values, the blend
    logic [BW-1:0]      b0, b1, b2, be;
    assign be = (half && N == 8) ? BW'(NB / 2 - 1) : BW'(NB - 1);
    assign last = v0 && (b0 == be);
    always_ff @(posedge clk) begin
        v0 <= !rst && (v_in || (v0 && !last));
        b0 <= v_in ? '0 : b0 + BW'(1);
        v1 <= v0 && !rst; b1 <= b0;
        v2 <= v1 && !rst; b2 <= b1;
        v_out <= v2 && !rst && (b2 == be);
    end
    logic [BW-1:0]      bn;                          // the beat of the next clock: the rows are read for it
    assign bn = v_in ? '0 : b0 + BW'(1);
    // ---- the L + 2 positions of every row for the next beat, and the beat's L samples
    typedef logic [(L+2)*27-1:0] pos_t;
    function automatic pos_t beat_of(input logic [(N+2)*27-1:0] row, input logic [BW-1:0] b);
        beat_of = row[0 +: (L+2)*27];
        for (int i = 1; i < NB; i++) if (b == BW'(i)) beat_of = row[i * L * 27 +: (L+2)*27];
    endfunction
    function automatic logic [9:0] a_of(input pos_t row, input int k);
        a_of = 10'(row[k * 27 + 18 +: 9]);
    endfunction
    function automatic logic [18:0] b_of(input pos_t row, input int k);
        b_of = 19'(row[k * 27 +: 18]);
    endfunction
    pos_t               m0, p0, m1, c1, p1;
    logic [L*10-1:0]    pix0;
    always_comb begin
        m0 = beat_of(ab0_m, bn); p0 = beat_of(ab0_p, bn);
        m1 = beat_of(ab1_m, bn); c1 = beat_of(ab1_c, bn); p1 = beat_of(ab1_p, bn);
        pix0 = pix[0 +: L*10];
        for (int i = 1; i < NB; i++) if (b0 == BW'(i)) pix0 = pix[i * L * 10 +: L*10];
    end
    logic [13:0]        fa [2][L];
    logic [22:0]        fb [2][L];
    logic [L*10-1:0]    pix1, pix2;
    logic [L-1:0]       thru1, thru2;                // the lane's sample is outside the plane
    logic               odd0, odd1;                  // with the beat at the sums, at the filtered values
    // The weights of the source sample, of pass 0's value and of pass 1's (w1, w0, 128 - w0 - w1). An unused pass stands in
    // as the source sample: its weight goes to the source sample's and its own is 0, ahead of the products (K60-221; a
    // multiplexer in front of the multipliers was the head of this module's slowest path). The source sample needs no
    // filtering, so its product (and the blend's rounding with it) is formed a clock before the other two: pu.
    logic signed [9:0]  wu_1, w2_1, w2_2;
    logic signed [7:0]  w0_1, w0_2;
    logic signed [24:0] pu [L];
    logic [14:0]        f [2][L];
    // Per position of the beat: pass 0's row (p, or m + p), pass 1's m + p and its row c. Registers, loaded for the beat in
    // the clock before it (K60-221): the beat number selecting 648 bits, these sums and the weighted sums were one clock.
    logic [9:0]         r0a [L+2], q1a [L+2];
    logic [18:0]        r0b [L+2], q1b [L+2];
    logic [8:0]         c1a [L+2];
    logic [17:0]        c1b [L+2];
    always_ff @(posedge clk)
        for (int k = 0; k < L + 2; k++) begin
            r0a[k] <= a_of(p0, k) + (odd ? 10'd0 : a_of(m0, k));
            r0b[k] <= b_of(p0, k) + (odd ? 19'd0 : b_of(m0, k));
            q1a[k] <= 10'(a_of(m1, k) + a_of(p1, k));
            q1b[k] <= 19'(b_of(m1, k) + b_of(p1, k));
            c1a[k] <= 9'(a_of(c1, k)); c1b[k] <= 18'(b_of(c1, k));
        end
    // the largest sample, and which bits over it say that a value is above it: the bit depth is the frame's
    logic               bd8;
    logic [9:0]         mx;
    always_ff @(posedge clk) begin bd8 <= bd == 4'd8; mx <= (bd == 4'd8) ? 10'd255 : 10'd1023; end
    always_ff @(posedge clk) begin
        // the weighted sums of a2 and b2, from per-position sums shared by the lanes (K60-146 run 17): pass 0 weighs
        // row c (odd line) or rows m + p (even line) 5 6 5; pass 1 weighs m + p 3 4 3 and row c 4 4 4
        for (int l = 0; l < L; l++) begin
            fa[0][l] <= 14'd5 * (14'(r0a[l]) + 14'(r0a[l + 2])) + 14'd6 * 14'(r0a[l + 1]);
            fb[0][l] <= 23'd5 * (23'(r0b[l]) + 23'(r0b[l + 2])) + 23'd6 * 23'(r0b[l + 1]);
            fa[1][l] <= 14'd3 * (14'(q1a[l]) + 14'(q1a[l + 2])) + 14'd4 * (14'(q1a[l + 1]) + 14'(c1a[l]) + 14'(c1a[l + 1]) + 14'(c1a[l + 2]));
            fb[1][l] <= 23'd3 * (23'(q1b[l]) + 23'(q1b[l + 2])) + 23'd4 * (23'(q1b[l + 1]) + 23'(c1b[l]) + 23'(c1b[l + 1]) + 23'(c1b[l + 2]));
        end
        pix1 <= pix0; pix2 <= pix1; odd0 <= odd; odd1 <= odd0;
        for (int l = 0; l < L; l++) thru1[l] <= 32'(b0) * L + l >= 32'(nv);
        thru2 <= thru1;
        w0_1 <= en0 ? w0 : 8'sd0;
        w2_1 <= en1 ? 10'sd128 - 10'(w0) - 10'(w1) : 10'sd0;
        case ({en0, en1})
            2'b11:   wu_1 <= 10'(w1);
            2'b01:   wu_1 <= 10'(w1) + 10'(w0);
            2'b10:   wu_1 <= 10'sd128 - 10'(w0);
            default: wu_1 <= 10'sd128;
        endcase
        // the filtered values: (a * sample + b) rounded by 9 bits, by 8 for pass 0 on an odd line
        for (int l = 0; l < L; l++) begin
            logic [23:0] va, vb;
            va = 24'(fa[0][l]) * 24'(pix1[l * 10 +: 10]) + 24'(fb[0][l]);
            vb = 24'(fa[1][l]) * 24'(pix1[l * 10 +: 10]) + 24'(fb[1][l]);
            f[0][l] <= odd1 ? 15'((va + 24'd128) >> 8) : 15'((va + 24'd256) >> 9);
            f[1][l] <= 15'((vb + 24'd256) >> 9);
        end
        w0_2 <= w0_1; w2_2 <= w2_1;
        for (int l = 0; l < L; l++) pu[l] <= ((25'(wu_1) * 25'(signed'({1'b0, pix1[l * 10 +: 10]}))) <<< 4) + 25'sd1024;
        // the blend, into the beat's place in the line
        for (int l = 0; l < L; l++) begin
            logic signed [26:0] v, sv; logic [9:0] o;
            v = 27'(pu[l]) + 27'(w0_2) * 27'(signed'({1'b0, f[0][l]}));
            v = v + 27'(w2_2) * 27'(signed'({1'b0, f[1][l]}));
            sv = v >>> 11;
            // above mx: a bit at or over the bit depth is set
            o = thru2[l] ? pix2[l * 10 +: 10] : sv[26] ? 10'd0 : (sv[25:10] != 16'd0 || (bd8 && sv[9:8] != 2'd0)) ? mx : sv[9:0];
            for (int i = 0; i < NB; i++) if (v2 && b2 == BW'(i)) out[(i * L + l) * 10 +: 10] <= o;
        end
    end
`ifndef SYNTHESIS
    initial if (N % L != 0 || NB < 2) $fatal(1, "lr_sgr_f: L must be a divisor of N below N");
    always_ff @(posedge clk) if (!rst && v_in && half && N == 8 && L == 8) $fatal(1, "lr_sgr_f: half a line in less than a beat");
    always_ff @(posedge clk)
        if (!rst && v_in && v0 && !last) $fatal(1, "lr_sgr_f: a line started inside the one before");
    always_ff @(posedge clk)
        if (!rst && v2 && bd8 != (bd == 4'd8)) $fatal(1, "lr_sgr_f: the bit depth changed under a line");
    always_ff @(posedge clk)
        if (!rst && v_in && bd != 4'd8 && bd != 4'd10) $fatal(1, "lr_sgr_f: a line at %0d bits, built for 8 and 10 (K60-247)", bd);
`endif
endmodule
