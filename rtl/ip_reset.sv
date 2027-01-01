// The reset of the decoder as a block in a chip (rtl/openav1_ip.sv, docs/chip-top.md, K60-315). In: aresetn_i, at any moment, of any length, also
// before clk runs. Out: what dec_host and the bus need (docs/datasheet.md "Reset").
//   h_rstn  the decoder's synchronous reset, from a register, low for at least 16 edges of clk after every fall of aresetn_i
//   open    1: the block may be seen by the bus. It falls with aresetn_i, without a clock, and rises some clocks after h_rstn. Until then dec_host's
//           outputs may be anything: before the first edge of clk nothing in it is known
// The count is cleared without a clock, so that `open` is 0 from the moment the supply and aresetn_i are there. h_rstn must not fall between two edges,
// dec_host takes it with the set-up time of a clock: it goes through two registers of its own, which make a late or half a level whole.
// test_mode: aresetn_i itself is the reset and opens the gates: scan must not have to clock the counter first. It stands still for the whole test.
module ip_reset (
    input  logic clk,
    input  logic aresetn_i,
    input  logic test_mode,
    output logic h_rstn,
    output logic open
);
    localparam logic [4:0] RISE = 5'd20;                     // h_rstn is asked to rise here, and `open` at 31
    logic [1:0] up;                                          // aresetn_i's rise, in step with clk; its fall at once
    logic [4:0] n;
    logic       open_q, h0, h1;
    always_ff @(posedge clk or negedge aresetn_i) if (!aresetn_i) up <= '0; else up <= {up[0], 1'b1};
    always_ff @(posedge clk or negedge aresetn_i)
        if (!aresetn_i) begin n <= '0; open_q <= 1'b0; end
        else if (up[1]) begin n <= n + 5'(n != '1); open_q <= n == '1; end
    always_ff @(posedge clk) begin h0 <= n >= RISE; h1 <= h0; end
    assign h_rstn = test_mode ? aresetn_i : h1;
    assign open   = test_mode ? aresetn_i : open_q;
endmodule
