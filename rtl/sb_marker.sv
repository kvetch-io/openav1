// The completion marker (docs/column-chain.md section 4, K60-257): how far reconstruction has finished, in superblocks in raster order.
// A superblock is complete when the next one has started (or the tile row is over), every block of it has its prediction in the
// stores, and the mode-info writers are idle. A block's prediction can outlive the start of the next superblock, so each block slot of recon_top
// remembers whose block it holds: the superblock's number modulo 4. More than four slots' worth of superblocks are never open at once; should
// two share a number the marker only waits longer.
// All conditions have to hold for three clocks before the count moves: the last writes pass a register or two on their way to the stores.
// Between two superblocks there are far more clocks than that.
module sb_marker
  import blk_tables_pkg::*;
  import tx_tables_pkg::*;
  import syn_pkg::*;
#(
    parameter int NBQ = 2
) (
    input  logic            clk,
    input  logic            rst,             // and at every frame start
    input  logic            sb128,           // the frame's superblock size and width (hdr)
    input  logic [MIW-1:0]  mi_cols,
    input  logic            sb_start,        // reconstruction takes a superblock's start
    input  logic [MIW-1:0]  sb_r, sb_c,      // its position, in 4x4 units
    input  logic            rows_end,        // the tile row is over and everything written
    input  logic            blk_take,        // a block enters slot blk_slot
    input  logic [$clog2(NBQ)-1:0] blk_slot,
    input  logic [MIW-1:0]  blk_c,           // its column
    input  logic            ready [0:NBQ-1], // the slot's prediction is in
    input  logic            mi_busy,
    output logic [SBW-1:0]  done_row,        // the first superblock that is not complete: its row
    output logic [MIW-1:0]  done_col         // and its first 4x4 column: everything before is complete
);
    logic [4:0]     sh;
    logic [1:0]     tag [NBQ];               // column of the slot's superblock, modulo 4
    logic [SBW-1:0] s_row;                   // the superblock started last
    logic [MIW-1:0] s_col, nxt_col;
    logic           s_v, over, open_slot, ok, ok1, ok2;
    assign sh = sb128 ? 5'd5 : 5'd4;
    assign nxt_col = done_col + (MIW'(1) << sh);
    always_comb begin
        open_slot = 1'b0;
        for (int s = 0; s < NBQ; s++) if (!ready[s] && tag[s] == 2'(done_col >> sh)) open_slot = 1'b1;
        ok = s_v && (over || done_row != s_row || done_col != s_col) && !open_slot && !mi_busy;
    end
    always_ff @(posedge clk) begin
        ok1 <= ok; ok2 <= ok1 && ok;
        if (sb_start) begin s_row <= SBW'(sb_r >> sh); s_col <= sb_c; s_v <= 1'b1; over <= 1'b0; end
        else if (rows_end) over <= 1'b1;
        if (blk_take) tag[blk_slot] <= 2'(blk_c >> sh);
        if (ok2 && ok) begin
            ok1 <= 1'b0; ok2 <= 1'b0;
            // (the last superblock of a tile row, complete by itself: nothing is open until the next start)
            if (over && !sb_start && done_row == s_row && done_col == s_col) s_v <= 1'b0;
            if (nxt_col >= mi_cols) begin done_col <= '0; done_row <= done_row + SBW'(1); end else done_col <= nxt_col;
        end
        if (rst) begin
            done_row <= '0; done_col <= '0; s_row <= '0; s_col <= '0; s_v <= 1'b0; over <= 1'b0; ok1 <= 1'b0; ok2 <= 1'b0;
            for (int s = 0; s < NBQ; s++) tag[s] <= 2'd0;
        end
    end
endmodule
