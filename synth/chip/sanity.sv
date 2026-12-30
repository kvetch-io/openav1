// Sanity modules for the chip measurement (bin/chip_synth.sh chip_sanity_add32 / _mul16 / _gate): circuits of
// known size, synthesised by the same flow as the decoder, so that the flow's gate counts and delays can be held
// against textbook figures (docs/chip-figures.md, "Sanity check"). Not part of the decoder.
module chip_sanity_add32 (input logic clk, input logic [31:0] a, b, output logic [31:0] s);
    logic [31:0] ar, br;
    always_ff @(posedge clk) begin ar <= a; br <= b; s <= ar + br; end
endmodule
// the gate on a whole block's clock (rtl/idle_gate.sv, K60-289) in front of registers that the flow gates again for their enable
module chip_sanity_gate (input logic clk, input logic rst, input logic start, input logic en, input logic [31:0] d, output logic [31:0] q, output logic [7:0] n);
    logic gclk, busy, shut, unused_shut; logic [31:0] r; assign unused_shut = shut;
    idle_gate #(.N(2), .HOLD(64)) u_gate (.clk, .now(rst), .awake({start, busy}), .shut, .gclk);
    always_ff @(posedge gclk) if (rst) begin r <= '0; q <= '0; n <= '0; busy <= 1'b0; end
        else begin if (en) r <= d; q <= r; n <= n + 8'd1; busy <= start || (busy && n != '1); end
endmodule
// the decoder's five reset registers (rtl/rst_ff.sv, K60-304): five flip-flops with one input, which must all be in the netlist
module chip_sanity_rst (input logic clk, input logic rst, input logic [159:0] d, output logic [159:0] q);
    logic [4:0] r;
    for (genvar i = 0; i < 5; i++) begin : g_rst
        rst_ff #(.ID(i)) u_ff (.clk, .d(rst), .q(r[i]));
        always_ff @(posedge clk) q[32*i +: 32] <= r[i] ? '0 : d[32*i +: 32];
    end
endmodule
module chip_sanity_mul16 (input logic clk, input logic [15:0] a, b, output logic [31:0] p);
    logic [15:0] ar, br;
    always_ff @(posedge clk) begin ar <= a; br <= b; p <= ar * br; end
endmodule
