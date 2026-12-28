// A single-port memory with a registered read: one access a clock, a read or a write, the shape of a compiled one-port SRAM (K60-265).
// `q` changes only with a read: it holds through writes and idle clocks. On the FPGA 4,096 words become UltraRAM, fewer block RAM. The
// chip flow (synth/chip/chip_mems.cc) makes it a macro when it has at least 1,024 bits, and counts one port because read and write share
// the address.
module sram_1rw #(
    parameter int DW = 40,
    parameter int AW = 12
) (
    input  logic          clk,
    input  logic          en,
    input  logic          we,
    input  logic [AW-1:0] a,
    input  logic [DW-1:0] d,
    output logic [DW-1:0] q
);
    generate if (AW >= 12) begin : g_u
        (* ram_style = "ultra" *) logic [DW-1:0] mem [1 << AW];
        always_ff @(posedge clk) if (en) begin if (we) mem[a] <= d; else q <= mem[a]; end
    end else begin : g_b
        (* ram_style = "block" *) logic [DW-1:0] mem [1 << AW];
        always_ff @(posedge clk) if (en) begin if (we) mem[a] <= d; else q <= mem[a]; end
    end endgenerate
endmodule
