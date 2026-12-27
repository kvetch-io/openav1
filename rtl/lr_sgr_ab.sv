// Self-guided loop restoration (spec 7.17.3) for the streaming filter chain: a2 and b2 of one box position from its
// box sums, four clocks.
//   box_a = the sum of the squares, box_b = the sum of the 25 (r1 = 0: radius 2) or 9 (r1 = 1) samples;
//   s = the pass's value from lr_pkg::sgr_s. They travel with the position.
// 8 and 10 bits only (K60-32): every width below is what 25 samples of 10 bits need; a 12-bit position is fatal.
module lr_sgr_ab
  import lr_pkg::*;
(
    input  logic        clk,
    input  logic        rst,
    input  logic        v_in,
    input  logic [3:0]  bd,
    input  logic        r1,
    input  logic [11:0] s,
    input  logic [24:0] box_a,
    input  logic [14:0] box_b,
    output logic        v_out,
    output logic [8:0]  a2,
    output logic [17:0] b2
);
    logic        v1, v2, v3;
    logic        q1_r1, q2_r1, q3_r1;
    logic [11:0] q1_s;
    logic [23:0] q1_p;                       // 25 a - d * d of 8-bit samples: at most 156 * 255 * 255, half the box black, half white
    logic [14:0] q1_b, q2_b;
    logic [12:0] q2_z;
    logic [8:0]  q3_a2;
    logic [22:0] q3_m1;
    // The bit depth belongs to the frame: it is stable long before the first position, so its decoding is registered here
    // (K60-221; decoded in the clock of the products it was 0.3 to 0.5 ns of the filters' slowest path in Nangate45).
    logic        bd10;
    always_ff @(posedge clk) bd10 <= bd == 4'd10;
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && v_in) begin
        if (bd != 4'd8 && bd != 4'd10) $fatal(1, "lr_sgr_ab: a position at %0d bits, built for 8 and 10 (K60-247)", bd);
        if (bd10 != (bd == 4'd10)) $fatal(1, "lr_sgr_ab: the bit depth changed in the clock before a position");
    end
`endif
    always_ff @(posedge clk) begin
        v1 <= v_in && !rst; v2 <= v1 && !rst; v3 <= v2 && !rst; v_out <= v3 && !rst;
        // p = max(0, a * n - d * d) of the sums rounded to 8 bits
        begin
            logic [20:0] a_r; logic [12:0] d_r; logic [25:0] an, dd;
            // 10 bit: Round2 by 4 / 2
            a_r = bd10 ? 21'(26'(box_a) + 26'd8 >> 4) : 21'(box_a);
            d_r = bd10 ? 13'(16'(box_b) + 16'd2 >> 2) : 13'(box_b);
            an = 26'(a_r) * (r1 ? 26'd9 : 26'd25);
            dd = 26'(d_r) * 26'(d_r);
            q1_p <= (an > dd) ? 24'(an - dd) : 24'd0;
`ifndef SYNTHESIS
            if (v_in && !rst && ((!bd10 && (box_a >> 21 != 0 || box_b >> 13 != 0)) || (an > dd && (an - dd) >> 24 != 0)))
                $fatal(1, "lr_sgr_ab: box sums %0d, %0d are not those of a box of %0d-bit samples", box_a, box_b, bd);
`endif
        end
        q1_b <= box_b; q1_s <= s; q1_r1 <= r1;
        // z = (p * s + 2^19) >> 20
        begin
            logic [35:0] pz;
            pz = 36'(q1_p) * 36'(q1_s);
            q2_z <= 13'((37'(pz) + (37'd1 << 19)) >> 20);
`ifndef SYNTHESIS
            if (v1 && !rst && (37'(pz) + (37'd1 << 19)) >> 33 != 0) $fatal(1, "lr_sgr_ab: z of p %0d, s %0d needs more than 13 bits", q1_p, q1_s);
`endif
        end
        q2_b <= q1_b; q2_r1 <= q1_r1;
        // a2 from the table, (256 - a2) * b
        begin
            logic [8:0] a;
            if (q2_z >= 13'd255) a = 9'd256;
            else if (q2_z == 13'd0) a = 9'd1;                      // (the table's default gives 1 as well)
            else a = sgr_a2(8'(q2_z));
            q3_a2 <= a;
            q3_m1 <= 23'(9'd256 - a) * 23'(q2_b);
        end
        q3_r1 <= q2_r1;
        // b2 = ((256 - a2) * b * oneOverN + 2^11) >> 12
        begin
            logic [31:0] m;
            m = 32'(q3_m1) * 32'(sgr_one_over_n(q3_r1 ? 2'd1 : 2'd2));
            b2 <= 18'((m + (32'd1 << 11)) >> 12);
`ifndef SYNTHESIS
            if (v3 && !rst && (m + (32'd1 << 11)) >> 30 != 0) $fatal(1, "lr_sgr_ab: b2 needs more than 18 bits");
`endif
        end
        a2 <= q3_a2;
    end
endmodule
