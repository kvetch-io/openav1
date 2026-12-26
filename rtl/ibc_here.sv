// Which rows of the picture an intra block copy still finds on the chip (K60-255): what the block copy path knows about
// the row store's depth is here and nowhere else. The store keeps 64 luma 4x4 rows, the
// superblock row in reconstruction and those above it: 4 rows of 64 lines or 2 of 128. Rows before `first` are read from DRAM,
// as soon as they are there (recon_top, rows_out).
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
    logic deeper;                                                   // a planted fault, simulation only
`ifdef SYNTHESIS
    assign deeper = 1'b0;
`else
    // +sh_fault=4: the store is taken for one superblock row deeper than it is; dec_top's comparison must fire
    int sh_fault; initial if (!$value$plusargs("sh_fault=%d", sh_fault)) sh_fault = 0;
    assign deeper = (sh_fault == 4);
`endif
    always_comb begin
        sbr = 16'(mi_row) >> (sb128 ? 5 : 4);
        first = 16'd0;
        if (FRAME_WIN != 0) begin
            if (sb128 && sbr >= 16'd2) first = 16'((sbr - 16'd1 - 16'(deeper)) << 7);
            if (!sb128 && sbr >= 16'd4) first = 16'((sbr - 16'd3 - 16'(deeper)) << 6);
        end
    end
endmodule
