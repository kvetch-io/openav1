// A stand-in for an image, for fpga/u200/slack_gate.tcl: one register to the next through a divider (BUG-111's kind of path), or through one gate.
// "clkgen/clk_out1" is the decoder clock's pin as in the block design; aux is another clock, for a path that only the check after placement sees.
module clkgen(input logic clk_in, output logic clk_out1); BUFG b(.I(clk_in), .O(clk_out1)); endmodule
module standin #(parameter int DIV = 0, parameter int AUX = 0) (input logic clk_in, input logic aux, input logic d, output logic q, output logic r);
    logic clk; (* keep_hierarchy = "yes" *) clkgen clkgen(.clk_in, .clk_out1(clk));
    function automatic logic [15:0] f(input logic [31:0] x, input logic div); f = div ? 16'(x[15:0] / x[31:16]) : x[15:0] ^ x[31:16]; endfunction
    logic [31:0] a, b; logic [15:0] y, z;
    always_ff @(posedge clk) begin a <= {a[30:0], d}; y <= f(a, DIV != 0); q <= ^y; end
    always_ff @(posedge aux) begin b <= {b[30:0], d}; z <= f(b, AUX != 0); r <= ^z; end
endmodule
