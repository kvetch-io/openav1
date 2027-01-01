// Test wrapper: one plane of the streaming filter chain as it will sit in the decoder, without the decoder: mi_store
// (mode info, transform sizes, cdef_idx and restoration units, loaded by the test) + a block memory standing in for
// the row store (loaded by the test, one band at a time) + fc_plane. The luma directions for a chroma plane's CDEF
// are answered by the test. tb/test_fc_plane.py.
module fc_plane_tb_top
  import px_pkg::*;
  import syn_pkg::*;
  import lr_pkg::*;
#(
    parameter int LUMA = 1,
    parameter int NBMAX = 32,
    parameter int CW = 8
) (
    input  logic        clk,
    input  logic        rst,
    input  hdr_t        hdr,
    input  lf_hdr_t     lh,
    input  cdef_hdr_t   ch,
    input  logic [1:0]  plane,
    input  logic        lf_on,
    input  logic        cdef_on,
    input  logic        band_start,
    input  logic [MIW-1:0] row0,
    input  logic [5:0]  n_blk,
    input  logic [CW:0] n_col,
    input  logic        first_band,
    input  logic        last_band,
    output logic        busy,
    output logic        band_done,
    output logic        err_ovf,
    output logic [MIW-1:0] yd_row, yd_col,
    input  logic [6:0]  yd,
    output logic        dw_we,
    output logic [MIW-1:0] dw_row, dw_col,
    output logic [6:0]  dw_info,
    output logic        out_valid,
    output logic [8*PW-1:0] out_line,
    output logic [1:0]  out_n4,
    output logic [CW-1:0] out_col,
    output logic signed [8:0] out_y,
    // the row store's stand-in: block (row, col) of the band
    input  logic        bm_we,
    input  logic [5:0]  bm_row,
    input  logic [CW-1:0] bm_col,
    input  logic [16*PW-1:0] bm_data,
    // mode info writes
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
    logic bk_re, lrr_re;
    logic [MIW-1:0] rd_row, rd_col, txr_row, txr_col;
    mi_lf_t         rd_info;
    logic [4:0]     txr_sz;
    logic [SBW-1:0] lrr_row, lrr_col;
    lr_unit_t       lrr_rec;
    // the three planes' stores, written alike; the plane under test reads its own
    mi_lf_t [2:0] m_info; logic [2:0] m_bb, m_tb; logic [2:0][4:0] m_tx; logic [2:0][3:0] m_cd; lr_unit_t [2:0] m_lr;
    for (genvar p = 0; p < 3; p++) begin : g_mi
        mi_store #(.PL(p)) u_mi (.clk, .rst, .sb128(1'b0), .blk_slot({blk_r[7:4], blk_c[7:4]}), .tx_slot({4'((tx_row << (tx_plane != 2'd0 && hdr.ssy)) >> 4), 4'((tx_col << (tx_plane != 2'd0 && hdr.ssx)) >> 4)}), .dlf_multi(lh.delta_lf_multi), .blk_we, .blk_r, .blk_c, .blk_bw4, .blk_bh4, .blk_data, .blk_busy(m_bb[p]),
                   .tx_we, .tx_plane, .tx_row, .tx_col, .tx_w4, .tx_h4, .tx_sz, .tx_busy(m_tb[p]),
                   .rd_re(bk_re), .rd_row, .rd_col, .rd_info(m_info[p]), .rd_slot({rd_row[7:4], rd_col[7:4]}), .rd_cdef(m_cd[p]),
                   .txr_row, .txr_col, .txr_sz(m_tx[p]),
                   .cd_clr, .cd_we, .cd_slot({cd_row64[3:0], cd_col64[3:0]}), .cd_mask, .cd_idx,
                   .lr_we, .lr_rec, .lrr_re, .lrr_row, .lrr_col, .lrr_rec(m_lr[p]));
    end
    assign blk_busy = m_bb[0]; assign tx_busy = m_tb[0]; assign rd_info = m_info[plane]; assign txr_sz = m_tx[plane];
    assign lrr_rec = m_lr[plane];     // (a chroma plane's CDEF asks for neither)
    localparam int RW = $clog2(NBMAX);
    logic [16*PW-1:0] bmem [1 << (CW + RW)];
    logic [5:0] bk_row; logic [CW-1:0] bk_col; logic [16*PW-1:0] bk_data;
    always_ff @(posedge clk) begin
        if (bm_we) bmem[{bm_col, bm_row[RW-1:0]}] <= bm_data;
        if (bk_re) bk_data <= bmem[{bk_col, bk_row[RW-1:0]}];
    end
    // the slot the chain asks for (lf_feed counts it on): the superblock column beyond the band's first, which is given any number here
    logic [7:0] rd_base, rd_slot; assign rd_base = 8'(row0 * 13'd37);
    always_ff @(posedge clk)
        if (!rst && bk_re && rd_slot != rd_base + 8'(rd_col >> (hdr.sb128 ? 5 : 4))) $fatal(1, "fc_plane: 4x4 column %0d asked for in slot %0d, the band's first is %0d", rd_col, rd_slot, rd_base);
    fc_plane #(.LUMA(LUMA), .NBMAX(NBMAX), .CW(CW), .SLW(8)) u_fc (.rd_base, .rd_slot, .clk, .rst, .hdr_i(hdr), .lh_i(lh), .ch_i(ch), .plane, .lf_on_i(lf_on), .cdef_on_i(cdef_on),
        .band_start_i(band_start), .row0_i(row0), .n_blk_i(n_blk), .n_col_i(n_col), .first_band_i(first_band), .last_band_i(last_band), .lim_all(1'b1), .lim_col('0), .busy, .band_done, .err_ovf,
        .bk_re, .bk_row, .bk_col, .bk_data, .rd_row, .rd_col, .rd_info, .txr_row, .txr_col, .txr_sz,
        .rd_cdef(m_cd[0]), .sb_read(),
        .yd_row, .yd_col, .yd, .dw_we, .dw_row, .dw_col, .dw_info, .cd_col(), .cd_hold(1'b0), .lrr_re, .lrr_row, .lrr_col, .lrr_rec,
        .out_valid, .out_line, .out_n4, .out_col, .out_y);
endmodule
