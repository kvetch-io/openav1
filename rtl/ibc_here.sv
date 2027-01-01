// Where an intra block copy finds its source (K60-255; by superblocks since K60-266 step E, docs/column-chain.md section 11): what the block copy
// path knows about the row store's depth is here and nowhere else. The store keeps the last HOLD superblocks of 128, or 4 HOLD of 64, in raster
// order, the block's own one with them. The lines of the source before `first` are read from DRAM, as soon as they are there (recon_top, rows_out).
//
// The source's superblock is counted by its left column: a source that begins in a superblock the store no longer has is the DRAM's as a whole, though
// its right part may still be on the chip. Of the superblock rows above the block's own only KUP are looked at, 1 of 128 lines or 3 of 64: an older
// row is taken from DRAM even where a narrow picture's store still has it. With the block's own that is four rows, as many as dec_top's wbase keeps.
// FRAME_WIN = 0 (the builds with a whole picture in the frame memory, without a DRAM port): everything is on the chip.
//
// Two steps, so that the answer does not lie in one clock with the strip's row arithmetic (that was 3.57 ns in recon_top, 2026-12-31). From registers, a clock
// behind the block's position: the five lines `first` can be, and for each superblock row the leftmost column that the store still has of it. In the clock in
// which the strip's column is known only those are compared with it: `hit`, one-hot, says which of the five it is.
module ibc_here
  import syn_pkg::*;
#(
    parameter int FRAME_WIN = 0,
    parameter int HOLD = 16
) (
    input  logic           clk,
    input  logic           sb128,
    input  logic [MIW-1:0] mi_cols,            // the picture's width in 4x4 columns
    input  logic [MIW-1:0] mi_row, mi_col,     // the copying block's position: stands from a clock before src_x is used
    input  logic [15:0]    src_x,              // the first luma column read
    output logic [15:0]    cand [5],           // the first luma line on the chip, 0: the picture's first. 0 .. 3: that many superblock rows up, 4: none is there
    output logic [4:0]     hit                 // which of them holds for that column
);
    localparam int NW = MIW;                                        // superblocks: more bits than any difference below needs
    logic [NW-1:0]        n_row, r;                                 // superblocks in a row; the block's superblock row
    logic signed [NW+1:0] lim0, lim [4];                            // the leftmost superblock column on the chip, k rows up
    logic signed [NW+1:0] sx;
    logic [3:0]           ge;
    logic                 deeper;                                   // a planted fault, simulation only
`ifdef SYNTHESIS
    assign deeper = 1'b0;
`else
    // +sh_fault=4: the store is taken for one superblock deeper than it is; recon_top's check of what the loader reads must fire
    int sh_fault; initial if (!$value$plusargs("sh_fault=%d", sh_fault)) sh_fault = 0;
    assign deeper = (sh_fault == 4);
`endif
    assign r = mi_row >> (sb128 ? 5 : 4);
    // the source in column sx, k rows up, is k * n_row + (the block's column) - sx superblocks old, and at most HOLD - 1 (4 HOLD - 1) may it be
    assign lim0 = $signed({2'b0, mi_col >> (sb128 ? 5 : 4)}) - (sb128 ? (NW+2)'(HOLD - 1) : (NW+2)'(4 * HOLD - 1)) - (NW+2)'(deeper);
    always_ff @(posedge clk) begin
        n_row <= (mi_cols + (sb128 ? MIW'(31) : MIW'(15))) >> (sb128 ? 5 : 4);       // the picture's: stands long before
        lim[0] <= lim0;
        lim[1] <= lim0 + $signed({2'b0, n_row});
        lim[2] <= lim0 + $signed({1'b0, n_row, 1'b0});
        lim[3] <= lim0 + $signed({2'b0, n_row}) + $signed({1'b0, n_row, 1'b0});
        for (int k = 0; k < 4; k++) cand[k] <= (FRAME_WIN != 0 && r > NW'(k)) ? 16'(r - NW'(k)) << (sb128 ? 7 : 6) : 16'd0;
        cand[4] <= (FRAME_WIN != 0) ? 16'(r + NW'(1)) << (sb128 ? 7 : 6) : 16'd0;
    end
    always_comb begin
        sx = $signed({2'b0, NW'(src_x >> (sb128 ? 7 : 6))});
        for (int k = 0; k < 4; k++) ge[k] = (sx >= lim[k]) && !(sb128 && k > 1);
        hit = {!ge[0], ge[3], ge[2] && !ge[3], ge[1] && !ge[2], ge[0] && !ge[1]};
    end
endmodule
