// The one place that decides what a gate on the clock of a whole block is (docs/chip-idle.md, K60-289):
//   the chip (CHIP)              the library's integrated clock gate: a latch that is open while the clock is low, and an AND. A run of the chip's
//                                flow without gates (another library, --no-clock-gates) defines CHIP_NO_GATE as well: a wire
//   simulation (no SYNTHESIS, or  the same two, so every suite runs on a clock that really stops
//     CLK_GATE_SIM beside it: tb/runner.py TS_NOCHECK)
//   any other synthesis (FPGA)   a wire: the block's clock always runs. A clock buffer a block would be a clock root of its own
// en must come from registers of clk: it is taken in the low half of the clock and lets the next rising edge through. No clock is lost.
// Gates of single registers are not made here: the chip's flow makes them from the enables (bin/chip_synth.sh).
module clk_gate (
    input  logic clk,
    input  logic en,
    output logic gclk
);
`ifdef CHIP_NO_GATE
    `define CLK_GATE_WIRE
`elsif CHIP
    CLKGATE_X1 u_icg (.CK(clk), .E(en), .GCK(gclk));
`elsif CLK_GATE_SIM
    `define CLK_GATE_LATCH
`elsif SYNTHESIS
    `define CLK_GATE_WIRE
`else
    `define CLK_GATE_LATCH
`endif
`ifdef CLK_GATE_LATCH
    logic en_l;
    /* verilator lint_off LATCH */
    always_latch if (!clk) en_l = en;
    /* verilator lint_on LATCH */
    assign gclk = clk && en_l;
    initial $display("[clk_gate] %m: a real gate, latch and AND");
`endif
`ifdef CLK_GATE_WIRE
    assign gclk = clk;
    logic unused_en; assign unused_en = &{1'b0, en};
`endif
endmodule
