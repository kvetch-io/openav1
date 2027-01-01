// A one-write one-read memory with a REGISTERED read: the shape a compiled SRAM has (K60-184, docs/chip-memories.md).
// The address is taken at the clock edge when `re` is high and the word is on `rd` from then until the next read;
// with `re` low the output holds. A read and a write of the same address in the same clock give the OLD word (the
// write lands at that edge, the read saw the array before it): what an array read without a register and captured
// by a flip-flop gave, so a conversion from that form changes nothing.
// A compiled two-port SRAM usually leaves that case undefined. COLLIDE says what the user needs:
//   0  the user never reads and writes one address in the same clock: checked in simulation (an error if it happens)
//   1  it does, and needs the old word: the macro must be read-first, or the chip wrapper must hold the write back
// What counts is the address, whichever lanes are written: such a memory promises nothing then, not for the lanes left alone either.
// LANES: the word is so many equal parts, each with its own write enable (a write mask); 1, a plain word (K60-266).
// On the FPGA the array stays distributed RAM with its output register (BLOCK = 0) or becomes block RAM (BLOCK = 1).
// The chip flow (synth/chip/chip_mems.cc) makes it a macro when it has at least 1024 bits.
module sram_1r1w #(
    parameter int DW = 8,
    parameter int AW = 5,
    parameter bit BLOCK = 1'b0,
    parameter bit COLLIDE = 1'b0,
    parameter int LANES = 1
) (
    input  logic          clk,
    input  logic [LANES-1:0] we,
    input  logic [AW-1:0] wa,
    input  logic [DW-1:0] wd,
    input  logic          re,
    input  logic [AW-1:0] ra,
    output logic [DW-1:0] rd
);
    localparam int LW = DW / LANES;
    generate if (BLOCK) begin : g_b
        (* ram_style = "block" *) logic [DW-1:0] mem [1 << AW];
        always_ff @(posedge clk) begin
            for (int l = 0; l < LANES; l++) if (we[l]) mem[wa][l*LW +: LW] <= wd[l*LW +: LW];
            if (re) rd <= mem[ra];
`ifndef SYNTHESIS
            if (px_pkg::sram_clash(re && |we && wa == ra)) rd <= ~mem[ra];
`endif
        end
    end else begin : g_d
        (* ram_style = "distributed" *) logic [DW-1:0] mem [1 << AW];
        always_ff @(posedge clk) begin
            for (int l = 0; l < LANES; l++) if (we[l]) mem[wa][l*LW +: LW] <= wd[l*LW +: LW];
            if (re) rd <= mem[ra];
`ifndef SYNTHESIS
            if (px_pkg::sram_clash(re && |we && wa == ra)) rd <= ~mem[ra];
`endif
        end
    end endgenerate
`ifndef SYNTHESIS
    initial if (LANES * LW != DW) $fatal(1, "sram_1r1w %m: %0d bits in %0d lanes", DW, LANES);
    int chk_off; initial if (!$value$plusargs("chk_off=%d", chk_off)) chk_off = 0;       // bit 2: without this check, to see what else finds a fault (bin/sb_hold.sh)
    always_ff @(posedge clk)
        if (!COLLIDE && !chk_off[2] && |we && re && wa == ra) $error("sram_1r1w %m: read and write of address %0d in one clock (COLLIDE = 0)", ra);
`endif
endmodule
