// Test wrapper: the streaming filter chain for all planes as it will sit in the decoder, without the decoder: fc_top
// with, per plane, a mi_store (all three written alike by the test: the planes read mode info at the same time) and a
// block memory standing in for the row store (loaded by the test, one band at a time). tb/test_fc_top.py.
module fc_top_tb_top
  import px_pkg::*;
  import syn_pkg::*;
  import lr_pkg::*;
#(
    parameter int NBMAX = 32,
    parameter int CW = 8
) (
    input  logic        clk,
    input  logic        rst,
    input  hdr_t        hdr,
    input  lf_hdr_t     lh,
    input  cdef_hdr_t   ch,
    input  logic [2:0]  lf_on,
    input  logic        cdef_on,
    input  logic        band_start,
    input  logic [MIW-1:0] row0,
    input  logic [5:0]  n_blk,
    input  logic        first_band,
    input  logic        last_band,
    output logic        busy,
    output logic        band_done,
    output logic        err_ovf,
    output logic [2:0]            out_valid,
    output logic [2:0][8*PW-1:0]      out_line,
    output logic [2:0][1:0]       out_n4,
    output logic [2:0][CW-1:0]    out_col,
    output logic signed [2:0][8:0] out_y,
    // the row store's stand-ins: block (row, col) of the band in plane bm_plane
    input  logic        bm_we,
    input  logic [1:0]  bm_plane,
    input  logic [5:0]  bm_row,
    input  logic [CW-1:0] bm_col,
    input  logic [16*PW-1:0] bm_data,
    // mode info writes (to all three stores)
    input  logic        blk_we,
    input  logic [MIW-1:0] blk_r, blk_c,
    input  logic [5:0]  blk_bw4, blk_bh4,
    input  mi_lf_t      blk_data,
    output logic        blk_busy,
    input  logic        tx_we,
    input  logic [1:0]  tx_plane,
    input  logic [MIW-1:0] tx_row, tx_col,
    input  logic [4:0]  tx_w4, tx_h4,
    input  logic [4:0]  tx_sz,
    output logic        tx_busy,
    input  logic        cd_clr,
    input  logic        cd_we,
    input  logic [SBW-1:0] cd_row64, cd_col64,
    input  logic        cd_sb128,
    input  logic [3:0]  cd_mask,
    input  logic [2:0]  cd_idx,
    input  logic        lr_we,
    input  lr_rec_t     lr_rec
);
    logic [2:0][MIW-1:0] rd_row, rd_col, txr_row, txr_col;
    mi_lf_t [2:0]        rd_info;
    logic [2:0][4:0]     txr_sz;
    logic [2:0][SBW-1:0] lrr_row, lrr_col; logic [2:0] lrr_re;
    logic [2:0][3:0]     cd_val; logic [3:0] rd_cdef; assign rd_cdef = cd_val[0]; logic [2:0] sb_read;
    lr_unit_t [2:0]      lrr_rec;
    logic [2:0]          bk_re, b_busy, t_busy;
    logic [2:0][5:0]     bk_row;
    logic [2:0][CW-1:0]  bk_col;
    logic [2:0] bk_hold; int bk_rand; initial if (!$value$plusargs("bk_rand=%d", bk_rand)) bk_rand = 0;
    logic [2:0][16*PW-1:0]   bk_data;
    localparam int RW = $clog2(NBMAX);
    assign blk_busy = b_busy[0]; assign tx_busy = t_busy[0];
    // a superblock's place in mi_store: its column whole for a picture as wide as CW allows, the rest of the 8 bits its row's
    localparam int SC = (CW > 8) ? CW - 4 : 4;
    function automatic logic [7:0] slot(input logic [31:0] r64, input logic [31:0] c64); slot = {r64[7-SC:0], c64[SC-1:0]}; endfunction
    generate for (genvar p = 0; p < 3; p++) begin : g_p
        mi_store #(.PL(p), .LRC(SC)) u_mi (.clk, .rst, .sb128(1'b0), .blk_slot(slot(32'(blk_r >> 4), 32'(blk_c >> 4))), .tx_slot(slot(32'((tx_row << (tx_plane != 2'd0 && hdr.ssy)) >> 4), 32'((tx_col << (tx_plane != 2'd0 && hdr.ssx)) >> 4))), .dlf_multi(lh.delta_lf_multi), .blk_we, .blk_r, .blk_c, .blk_bw4, .blk_bh4, .blk_data, .blk_busy(b_busy[p]),
                       .tx_we, .tx_plane, .tx_row, .tx_col, .tx_w4, .tx_h4, .tx_sz, .tx_busy(t_busy[p]),
                       .rd_re(bk_re[p]), .rd_row(rd_row[p]), .rd_col(rd_col[p]), .rd_info(rd_info[p]), .rd_slot(slot(32'(rd_row[p] >> 4), 32'(rd_col[p] >> 4))), .rd_cdef(cd_val[p]),
                       .txr_row(txr_row[p]), .txr_col(txr_col[p]), .txr_sz(txr_sz[p]),
                       .cd_clr, .cd_we, .cd_slot(slot(32'(cd_row64), 32'(cd_col64))), .cd_mask, .cd_idx,
                       .lr_we, .lr_rec, .lrr_re(lrr_re[p]), .lrr_row(lrr_row[p]), .lrr_col(lrr_col[p]), .lrr_rec(lrr_rec[p]));
        logic [16*PW-1:0] bmem [1 << (CW + RW)];
        always_ff @(posedge clk) begin
            if (bm_we && bm_plane == 2'(p)) bmem[{bm_col, bm_row[RW-1:0]}] <= bm_data;
            if (bk_re[p] && bk_hold[p]) bk_data[p] <= (16*PW)'({6{$urandom}});         // not taken: somebody else's data
            else if (bk_re[p]) bk_data[p] <= bmem[{bk_col[p], bk_row[p][RW-1:0]}];
        end
    end endgenerate
    // +bk_rand: the block copy loader's bank conflicts at random, a third of the clocks a plane: a request in them is not taken and must come again
    always_ff @(posedge clk) for (int p = 0; p < 3; p++) bk_hold[p] <= !rst && (bk_rand != 0) && ($urandom_range(2) == 0);
    logic cd_hold_y;                                        // no place for luma's CDEF output (dec_top: the slots of pic_ring): with +bk_rand a quarter of the clocks
    always_ff @(posedge clk) cd_hold_y <= !rst && (bk_rand != 0) && ($urandom_range(3) == 0);
    // the slot the chain asks for (lf_feed counts it on): the superblock column beyond the band's first, which is given any number here
    logic [7:0] rd_base; logic [2:0][7:0] rd_slot; assign rd_base = 8'(row0 * 13'd37);
    always_ff @(posedge clk) for (int p = 0; p < 3; p++)
        if (!rst && bk_re[p] && rd_slot[p] != rd_base + 8'(rd_col[p] >> (hdr.sb128 ? 5 : 4))) $fatal(1, "fc_top: plane %0d 4x4 column %0d asked for in slot %0d, the band's first is %0d", p, rd_col[p], rd_slot[p], rd_base);
    fc_top #(.NBMAX(NBMAX), .CW(CW), .SLW(8)) u_fc (.*, .cd_col_y(), .lh({3{lh}}), .ch({3{ch}}), .lim_all(1'b1), .lim_col('0));
endmodule
