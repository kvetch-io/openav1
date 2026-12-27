// The picture memory's macro in the chip flow (rtl/frame_mem_uram.sv, `ifdef CHIP`; K60-247): 4096 words of four samples of PW bits, two ports that
// read or write, an enable a sample, no-change on a write, an output register a port loaded with oce. chip_mems takes the array out as a macro.
module chip_ram_2rw #(
    parameter int PW = 10
) (
    input  logic            clk,
    input  logic            en_a, wr_a, oce_a, en_b, wr_b, oce_b,
    input  logic [11:0]     addr_a, addr_b,
    input  logic [3:0]      be_a, be_b,
    input  logic [4*PW-1:0] d_a, d_b,
    output logic [4*PW-1:0] q_a, q_b
);
    logic [4*PW-1:0] mem [0:4095];
    logic [4*PW-1:0] ra, rb;
    always_ff @(posedge clk) begin
        if (en_a && wr_a) begin for (int l = 0; l < 4; l++) if (be_a[l]) mem[addr_a][PW*l +: PW] <= d_a[PW*l +: PW]; end
        if (en_b && wr_b) begin for (int l = 0; l < 4; l++) if (be_b[l]) mem[addr_b][PW*l +: PW] <= d_b[PW*l +: PW]; end
    end
    always_ff @(posedge clk) if (en_a && !wr_a) ra <= mem[addr_a];
    always_ff @(posedge clk) if (en_b && !wr_b) rb <= mem[addr_b];
    always_ff @(posedge clk) begin if (oce_a) q_a <= ra; if (oce_b) q_b <= rb; end
endmodule
