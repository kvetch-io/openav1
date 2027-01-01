// Test wrapper: the streaming deblock stage of one plane as it will sit in the decoder, without the decoder:
// mi_store (mode info and transform sizes, loaded by the test) + a block memory standing in for the row store
// (loaded by the test, one band at a time) + lf_feed + lf_stream. tb/test_lf_stage.py.
module lf_stage_tb_top
  import px_pkg::*;
  import syn_pkg::*;
#(
    parameter int NBMAX = 32,
    parameter int CW = 8
) (
    input  logic        clk,
    input  logic        rst,
    input  hdr_t        hdr,
    input  lf_hdr_t     lh,
    input  logic [1:0]  plane,
    input  logic        band_start,
    input  logic [MIW-1:0] row0,
    input  logic [5:0]  n_blk,
    input  logic [CW:0] n_col,
    input  logic        first_band,
    input  logic        last_band,
    output logic        busy,
    output logic        band_done,
    output logic        out_valid,
    input  logic        out_ready,
    output logic [16*PW-1:0] out_blk,
    output logic [CW-1:0] out_col,
    output logic signed [6:0] out_row,
    // the row store's stand-in: block (row, col) of the band
    input  logic        bm_we,
    input  logic [5:0]  bm_row,
    input  logic [CW-1:0] bm_col,
    input  logic [16*PW-1:0] bm_data,
    // mode info writes (as rtl/lf_tb_top.sv)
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
    output logic        tx_busy
);
    logic bk_re;
    logic [MIW-1:0] rd_row, rd_col, txr_row, txr_col; mi_lf_t rd_info; logic [4:0] txr_sz;
    // the three planes' stores, written alike; the plane under test reads its own
    mi_lf_t [2:0] m_info; logic [2:0] m_bb, m_tb; logic [2:0][4:0] m_tx; logic [2:0][3:0] m_cd; lr_unit_t [2:0] m_lr;
    for (genvar p = 0; p < 3; p++) begin : g_mi
        mi_store #(.PL(p)) u_mi (.clk, .rst, .sb128(1'b0), .blk_slot({blk_r[7:4], blk_c[7:4]}), .tx_slot({4'((tx_row << (tx_plane != 2'd0 && hdr.ssy)) >> 4), 4'((tx_col << (tx_plane != 2'd0 && hdr.ssx)) >> 4)}), .dlf_multi(lh.delta_lf_multi), .blk_we, .blk_r, .blk_c, .blk_bw4, .blk_bh4, .blk_data, .blk_busy(m_bb[p]),
                   .tx_we, .tx_plane, .tx_row, .tx_col, .tx_w4, .tx_h4, .tx_sz, .tx_busy(m_tb[p]),
                   .rd_re(bk_re), .rd_row, .rd_col, .rd_info(m_info[p]), .rd_slot({rd_row[7:4], rd_col[7:4]}), .rd_cdef(m_cd[p]),
                   .txr_row, .txr_col, .txr_sz(m_tx[p]),
                   .cd_clr(1'b0), .cd_we(1'b0), .cd_slot(8'd0), .cd_mask(4'd0), .cd_idx(3'd0),
                   .lr_we(1'b0), .lr_rec('0), .lrr_re(1'b0), .lrr_row(SBW'(0)), .lrr_col(SBW'(0)), .lrr_rec(m_lr[p]));
    end
    assign blk_busy = m_bb[0]; assign tx_busy = m_tb[0]; assign rd_info = m_info[plane]; assign txr_sz = m_tx[plane];
    localparam int RW = $clog2(NBMAX);
    logic [16*PW-1:0] bmem [1 << (CW + RW)];
    logic [5:0] bk_row; logic [CW-1:0] bk_col; logic [16*PW-1:0] bk_data;
    always_ff @(posedge clk) begin
        if (bm_we) bmem[{bm_col, bm_row[RW-1:0]}] <= bm_data;
        if (bk_re) bk_data <= bmem[{bk_col, bk_row[RW-1:0]}];
    end
    logic         in_valid, in_ready, f_busy, s_busy; logic [16*PW-1:0] in_blk; logic [7:0] in_vpar, in_hpar;
    // the slot the chain asks for (counted on by lf_feed): the superblock column beyond the band's first, which is given any number here
    logic [7:0] rd_base, rd_slot; assign rd_base = 8'(row0 * 13'd37);
    always_ff @(posedge clk)
        if (!rst && bk_re && rd_slot != rd_base + 8'(rd_col >> (hdr.sb128 ? 5 : 4))) $fatal(1, "lf_feed: 4x4 column %0d asked for in slot %0d, the band's first is %0d", rd_col, rd_slot, rd_base);
    lf_feed #(.NBMAX(NBMAX), .CW(CW), .SLW(8)) u_feed (.rd_base, .rd_slot, .clk, .rst, .hdr, .lh, .plane, .band_start, .row0, .n_blk, .n_col, .lim_all(1'b1), .lim_col('0), .busy(f_busy),
        .rd_row, .rd_col, .rd_info, .txr_row, .txr_col, .txr_sz, .mi_v(), .mi_row(), .mi_col(), .sb_read(),
        .bk_re, .bk_row, .bk_col, .bk_data, .in_valid, .in_ready, .in_blk, .in_vpar, .in_hpar);
    lf_stream #(.NBMAX(NBMAX), .CW(CW)) u_lf (.clk, .rst, .bit_depth(hdr.bit_depth), .chroma(plane != 2'd0), .sharpness(lh.sharpness),
        .band_start, .n_blk, .n_col, .first_band, .last_band, .busy(s_busy), .band_done,
        .in_valid, .in_ready, .in_blk, .in_vpar, .in_hpar, .out_valid, .out_ready, .out_blk, .out_col, .out_row);
    assign busy = f_busy || s_busy;
endmodule
