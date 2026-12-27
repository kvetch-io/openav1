// The picture memory's macro in the chip flow (rtl/frame_mem_uram.sv, `ifdef CHIP`; K60-247): 4096 words of four samples of PW bits, two ports
// that read or write, an enable a sample, an output register a port loaded with oce. chip_mems takes the array out as a macro; a simulation
// with CHIP defined (runner.py FM_CHIP=1) runs it as it stands here.
// Timing and rules, the UltraRAM's (UG573) as frame_mem_uram uses it: a read's word is in the port's array register after the clock and in q
// after the next clock with oce; a write leaves both as they are (no change). Two ports at one word in one clock: an UltraRAM does port A's
// access before port B's. A compiled SRAM promises nothing there, so it must not happen: a read beside a write of the word, and two writes of
// one sample, end the simulation. (Two writes of different samples of a word do too.)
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
`ifdef SYNTHESIS
    always_ff @(posedge clk) begin if (oce_a) q_a <= ra; if (oce_b) q_b <= rb; end
`else
    // +fm_poison: as in frame_mem_uram's own model, a port that did not read in the clock before shows random data
    bit   fm_poison;
    logic rd_a, rd_b;
    initial fm_poison = $test$plusargs("fm_poison");
    always_ff @(posedge clk) begin
        rd_a <= en_a && !wr_a; rd_b <= en_b && !wr_b;
        if (oce_a) q_a <= (fm_poison && !rd_a) ? (4*PW)'({$urandom, $urandom}) : ra;
        if (oce_b) q_b <= (fm_poison && !rd_b) ? (4*PW)'({$urandom, $urandom}) : rb;
        if (en_a && en_b && addr_a == addr_b && (wr_a || wr_b))
            $fatal(1, "chip_ram_2rw %m: both ports at word %0d in one clock (a: write %b lanes %b, b: write %b lanes %b)", addr_a, wr_a, be_a, wr_b, be_b);
        if ((en_a && wr_a && be_a == '0) || (en_b && wr_b && be_b == '0)) $fatal(1, "chip_ram_2rw %m: a write without a sample");
    end
`endif
endmodule
