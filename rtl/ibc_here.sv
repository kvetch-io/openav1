// Which rows of the picture an intra block copy still finds on the chip (K60-255): what the block copy path knows about
// the row store's depth is here and in dec_top's hold (hold_ibc), nowhere else. The store keeps 64 luma 4x4 rows, the
// superblock row in reconstruction and those above it: 4 rows of 64 lines or 2 of 128. Rows before `first` are in DRAM:
// dec_top starts a superblock row of a block-copy picture only when they are.
// FRAME_WIN = 0 (the builds with a whole picture in the frame memory, without a DRAM port): every row is on the chip.
module ibc_here
  import syn_pkg::*;
#(
    parameter int FRAME_WIN = 0
) (
    input  logic           sb128,
    input  logic [MIW-1:0] mi_row,             // the copying block's 4x4 row
    output logic [15:0]    first               // the first luma line on the chip; 0: nothing has left it
);
    logic [15:0] sbr;
    always_comb begin
        sbr = 16'(mi_row) >> (sb128 ? 5 : 4);
        first = 16'd0;
        if (FRAME_WIN != 0) begin
            if (sb128 && sbr >= 16'd2) first = 16'((sbr - 16'd1) << 7);
            if (!sb128 && sbr >= 16'd4) first = 16'((sbr - 16'd3) << 6);
        end
    end
endmodule
