// Self-guided loop restoration (spec 7.17.3) for the streaming filter chain: one line of N samples from the a2 / b2
// values around it, L samples a clock (the weighted sums, the two filtered values, the blend with the source).
//   ab0_* : pass 0 (radius 2), ab1_* : pass 1 (radius 1); _m, _c, _p = the rows above, of and below the line; a row
//   holds N + 2 positions (x - 1 .. x + N), position k at bits k * 31 as {a2[8:0], b2[21:0]}.
//   odd = the line's parity in the plane: pass 0 has values on odd lines only (an odd line is filtered from its own
//   row with weights 5 6 5, an even line from the rows above and below it); pass 1 weighs 3 4 3 / 4 4 4 / 3 4 3.
//   en0 / en1 = the pass is used by the unit's parameter set; w0, w1 = the unit's weights (xqd). An unused pass
//   stands in as the source sample (a bitstream codes w0 = 0 with en0 = 0, so only en1 changes a legal unit's output).
// The engine in front (lr_stream) needs over 20 clocks a line, so the line is taken in N / L beats (K60-29: with all
// eight samples in one clock this was 112 k NAND2-equivalents a plane that worked one clock in 26).
//   v_in  : a line starts. The beats are the N / L clocks after v_in: every other input must hold through them, and a
//           new line may start in the last one's clock.
//   last  : the last beat, after which the inputs may change.
//   v_out : N / L + 3 clocks after v_in, with the whole line.
module lr_sgr_f #(
    parameter int N = 8,
    parameter int L = 2                      // samples a clock, a divisor of N below N
) (
    input  logic                    clk,
    input  logic                    rst,
    input  logic                    v_in,
    input  logic [3:0]              bd,
    input  logic                    odd,
    input  logic                    en0, en1,
    input  logic signed [7:0]       w0, w1,
    input  logic [(N+2)*31-1:0]     ab0_m, ab0_c, ab0_p,
    input  logic [(N+2)*31-1:0]     ab1_m, ab1_c, ab1_p,
    input  logic [N*12-1:0]         pix,
    output logic                    last,
    output logic                    v_out,
    output logic [N*12-1:0]         out
);
    localparam int NB = N / L;
    localparam int BW = $clog2(NB);
    // ---- the beats
    logic               v0, v1, v2;                  // a beat is at the sums, the filtered values, the blend
    logic [BW-1:0]      b0, b1, b2;
    assign last = v0 && (b0 == BW'(NB - 1));
    always_ff @(posedge clk) begin
        v0 <= !rst && (v_in || (v0 && !last));
        b0 <= v_in ? '0 : b0 + BW'(1);
        v1 <= v0 && !rst; b1 <= b0;
        v2 <= v1 && !rst; b2 <= b1;
        v_out <= v2 && !rst && (b2 == BW'(NB - 1));
    end
    // ---- the beat's L + 2 positions of every row and its L samples
    typedef logic [(L+2)*31-1:0] pos_t;
    function automatic pos_t beat_of(input logic [(N+2)*31-1:0] row, input logic [BW-1:0] b);
        beat_of = row[0 +: (L+2)*31];
        for (int i = 1; i < NB; i++) if (b == BW'(i)) beat_of = row[i * L * 31 +: (L+2)*31];
    endfunction
    function automatic logic [15:0] a_of(input pos_t row, input int k);
        a_of = 16'(row[k * 31 + 22 +: 9]);
    endfunction
    function automatic logic [28:0] b_of(input pos_t row, input int k);
        b_of = 29'(row[k * 31 +: 22]);
    endfunction
    pos_t               m0, c0, p0, m1, c1, p1;
    logic [L*12-1:0]    pix0;
    always_comb begin
        m0 = beat_of(ab0_m, b0); c0 = beat_of(ab0_c, b0); p0 = beat_of(ab0_p, b0);
        m1 = beat_of(ab1_m, b0); c1 = beat_of(ab1_c, b0); p1 = beat_of(ab1_p, b0);
        pix0 = pix[0 +: L*12];
        for (int i = 1; i < NB; i++) if (b0 == BW'(i)) pix0 = pix[i * L * 12 +: L*12];
    end
    logic [15:0]        fa [2][L];
    logic [28:0]        fb [2][L];
    logic [L*12-1:0]    pix1, pix2;
    logic               odd1, en0_1, en1_1, en0_2, en1_2;
    logic signed [7:0]  w0_1, w1_1, w0_2, w1_2;
    logic signed [9:0]  w2_2;                        // the source sample's weight, 128 - w0 - w1, formed ahead of the products
    logic [23:0]        f [2][L];
    logic [15:0]        r0a [L+2], q1a [L+2];        // per position: pass 0's row (c, or m + p), pass 1's m + p
    logic [28:0]        r0b [L+2], q1b [L+2];
    always_comb
        for (int k = 0; k < L + 2; k++) begin
            r0a[k] = odd ? a_of(c0, k) : a_of(m0, k) + a_of(p0, k);
            r0b[k] = odd ? b_of(c0, k) : b_of(m0, k) + b_of(p0, k);
            q1a[k] = a_of(m1, k) + a_of(p1, k);
            q1b[k] = b_of(m1, k) + b_of(p1, k);
        end
    always_ff @(posedge clk) begin
        // the weighted sums of a2 and b2, from per-position sums shared by the lanes (K60-146 run 17): pass 0 weighs
        // row c (odd line) or rows m + p (even line) 5 6 5; pass 1 weighs m + p 3 4 3 and row c 4 4 4
        for (int l = 0; l < L; l++) begin
            fa[0][l] <= 16'd5 * (r0a[l] + r0a[l + 2]) + 16'd6 * r0a[l + 1];
            fb[0][l] <= 29'd5 * (r0b[l] + r0b[l + 2]) + 29'd6 * r0b[l + 1];
            fa[1][l] <= 16'd3 * (q1a[l] + q1a[l + 2]) + 16'd4 * (q1a[l + 1] + a_of(c1, l) + a_of(c1, l + 1) + a_of(c1, l + 2));
            fb[1][l] <= 29'd3 * (q1b[l] + q1b[l + 2]) + 29'd4 * (q1b[l + 1] + b_of(c1, l) + b_of(c1, l + 1) + b_of(c1, l + 2));
        end
        pix1 <= pix0; odd1 <= odd; en0_1 <= en0; en1_1 <= en1; w0_1 <= w0; w1_1 <= w1;
        // the filtered values: (a * sample + b) rounded by 9 bits, by 8 for pass 0 on an odd line
        for (int l = 0; l < L; l++) begin
            logic [40:0] va, vb;
            va = 41'(fa[0][l]) * 41'(pix1[l * 12 +: 12]) + 41'(fb[0][l]);
            vb = 41'(fa[1][l]) * 41'(pix1[l * 12 +: 12]) + 41'(fb[1][l]);
            f[0][l] <= odd1 ? 24'((va + 41'd128) >> 8) : 24'((va + 41'd256) >> 9);
            f[1][l] <= 24'((vb + 41'd256) >> 9);
        end
        pix2 <= pix1; en0_2 <= en0_1; en1_2 <= en1_1; w0_2 <= w0_1; w1_2 <= w1_1;
        w2_2 <= 10'sd128 - 10'(w0_1) - 10'(w1_1);
        // the blend, into the beat's place in the line
        for (int l = 0; l < L; l++) begin
            logic signed [35:0] v, sv; logic [16:0] u; logic [11:0] o;
            u = 17'(pix2[l * 12 +: 12]) << 4;
            v = 36'(w1_2) * 36'(signed'({19'b0, u}));
            v = v + 36'(w0_2) * (en0_2 ? 36'(signed'({12'b0, f[0][l]})) : 36'(signed'({19'b0, u})));
            v = v + 36'(w2_2) * (en1_2 ? 36'(signed'({12'b0, f[1][l]})) : 36'(signed'({19'b0, u})));
            sv = (v + 36'sd1024) >>> 11;
            o = (sv < 0) ? 12'd0 : (sv > 36'(signed'({24'b0, 12'((13'd1 << bd) - 13'd1)}))) ? 12'((13'd1 << bd) - 13'd1) : 12'(sv);
            for (int i = 0; i < NB; i++) if (v2 && b2 == BW'(i)) out[(i * L + l) * 12 +: 12] <= o;
        end
    end
`ifndef SYNTHESIS
    initial if (N % L != 0 || NB < 2) $fatal(1, "lr_sgr_f: L must be a divisor of N below N");
    always_ff @(posedge clk)
        if (!rst && v_in && v0 && !last) $fatal(1, "lr_sgr_f: a line started inside the one before");
`endif
endmodule
