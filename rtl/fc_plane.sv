// One plane of the streaming filter chain (docs/filter-chain.md): the deblock stage (lf_feed + lf_stream), the CDEF
// stage (cdef_stream) and the restoration stage (lr_stream with its boundary line store lr_bstore), one superblock
// row (band) at a time. In: the band's pre-filter 4x4 blocks from the row store and the frame's mode info; out: the
// plane's final line segments, shifted up by the stages' context (16 lines for CDEF, three more for restoration).
// All three stages always run. A filter that the frame or the plane has switched off passes its samples through:
//   lf_on = 0   : no edge is applied (7.14.1: both luma levels 0, or the chroma plane's level 0)
//   cdef_on = 0 : every block has "no cdef_idx" (enable_cdef = 0, CodedLossless or allow_intrabc)
//   restoration: off when the plane's FrameRestorationType is NONE (hdr.lr_type)
// Between CDEF and restoration sits a FIFO of lines: restoration takes a self-guided line in 4 to 7 clocks, and
// CDEF's output cannot wait line by line, so CDEF starts a block column only when the FIFO has room for all of it.
// Super-resolution (7.16) is two sr_stream in front of restoration (CDEF's lines, the boundary lines); what leaves
// the plane is then in the upscaled picture's columns.
// Not here: the stores shared between planes (mode info, luma's CDEF record for chroma), the row store itself.
module fc_plane
  import px_pkg::*;
  import syn_pkg::*;
  import lr_pkg::*;
#(
    parameter int LUMA = 1,                  // 0: a chroma plane's build: chroma-only deblock stage, 4-lane CDEF line filter
    parameter int NBMAX = 32,
    parameter int CW = 10,                   // log2 of the most 4x4 columns
    parameter int SUB = 0,  // 1: a chroma plane that is always 4:2:0: half the columns, line stores to match
    parameter int SLW = 6                    // log2 of the places for superblocks of 64 in the stores the chain reads (lf_feed)
) (
    input  logic            clk,
    input  logic            rst,
    // The headers and the band's parameters are taken through a register stage of the plane's own (the _i ports): they
    // hold still from before band_start to band_done, but they come from the host's registers and the frame sequencer,
    // far away on the chip, and are compared against on every line (2026-11-14: 1,584 of the 1,931 paths that missed
    // 100 MHz in the first card build with the chain ran from the host block into CDEF's line filter).
    input  hdr_t            hdr_i,
    input  lf_hdr_t         lh_i,
    input  cdef_hdr_t       ch_i,
    input  logic [1:0]      plane,           // a constant of the instance
    input  logic            lf_on_i,
    input  logic            cdef_on_i,
    input  logic            band_start_i,    // pulse while idle; the plane starts a clock later
    input  logic [MIW-1:0]  row0_i,          // the band's first 4x4 luma row
    input  logic [5:0]      n_blk_i,         // the plane's 4x4 block rows in the band
    input  logic [CW:0]     n_col_i,         // the plane's 4x4 block columns
    input  logic            first_band_i,
    input  logic            last_band_i,
    input  logic            lim_all,         // how far the band is reconstructed (lf_feed); moves during the band
    input  logic [MIW-1:0]  lim_col,
    output logic            busy,
    output logic            band_done,
    output logic            err_ovf,         // a CDEF line found the FIFO full (never, if col_hold's arithmetic holds); stays set
    // row store: block (row, col) of the band, data the next clock
    output logic            bk_re,
    output logic [5:0]      bk_row,
    output logic [CW-1:0]   bk_col,
    input  logic [16*PW-1:0]    bk_data,
    input  logic            bk_hold = 1'b0,  // the request of this clock is not taken
    // mode info for the deblock stage (mi_store, registered reads)
    output logic [MIW-1:0]  rd_row, rd_col,
    input  logic [SLW-1:0]  rd_base = '0,    // the places of superblocks in the stores (lf_feed)
    output logic [SLW-1:0]  rd_slot,
    input  mi_lf_t          rd_info,
    input  logic [3:0]      rd_cdef,         // luma: {coded, cdef_idx} of the 64x64 unit
    output logic [MIW-1:0]  txr_row, txr_col,
    input  logic [4:0]      txr_sz,
    output logic            sb_read,         // pulse: the plane has read a superblock's mode info for the last time
    // luma's CDEF decisions per 8x8 block {filtered, cdef_idx, direction}: written by the luma plane, read by chroma
    output logic [MIW-1:0]  yd_row, yd_col,
    input  logic [6:0]      yd,
    output logic            dw_we,
    output logic [MIW-1:0]  dw_row, dw_col,
    output logic [6:0]      dw_info,
    // the CDEF stage's progress in the band and a hold from outside (a chroma plane waits for luma's directions)
    output logic [CW:0]     cd_col,          // first 4x4 column of the block column CDEF filters next
    input  logic            cd_hold,
    // restoration unit records
    output logic            lrr_re,
    output logic [SBW-1:0]  lrr_row, lrr_col,
    input  lr_unit_t        lrr_rec,
    output logic            out_valid,
    output logic [8*PW-1:0]     out_line,        // out_n4 groups of four samples from bit 0
    output logic [1:0]      out_n4,
    output logic [CW-1:0]   out_col,         // the segment's first 4x4 column
    output logic signed [8:0] out_y          // the line, counted from the band's first line
);
    hdr_t            hdr;
    lf_hdr_t         lh;
    cdef_hdr_t       ch;
    logic            lf_on, cdef_on, band_start, first_band, last_band;
    logic [MIW-1:0]  row0;
    logic [5:0]      n_blk;
    logic [CW:0]     n_col;
    always_ff @(posedge clk) begin
        hdr <= hdr_i; lh <= lh_i; ch <= ch_i; lf_on <= lf_on_i; cdef_on <= cdef_on_i;
        row0 <= row0_i; n_blk <= n_blk_i; n_col <= n_col_i; first_band <= first_band_i; last_band <= last_band_i;
        band_start <= band_start_i && !rst;
    end
    // ---------------------------------------------------------------- the plane's geometry
    logic            ssx, ssy;
    logic [MIW-1:0]  prow0, pic_rows;
    logic [3:0]      u_log2;
    logic [PXW-1:0]  fh_p, fw_p, ur, uc;
    always_comb begin
        ssx = (plane != 2'd0) && hdr.ssx; ssy = (plane != 2'd0) && hdr.ssy;
        prow0 = row0 >> ssy;
        pic_rows = hdr.mi_rows >> ssy;
        u_log2 = 4'd5 + 4'(hdr.lr_size[2 * plane +: 2]);
        fh_p = (hdr.frame_height + PXW'(ssy)) >> ssy;
        fw_p = (hdr.upscaled_width + PXW'(ssx)) >> ssx;
        ur = (fh_p + (PXW'(1) << (u_log2 - 4'd1))) >> u_log2; if (ur == '0) ur = PXW'(1);
        uc = (fw_p + (PXW'(1) << (u_log2 - 4'd1))) >> u_log2; if (uc == '0) uc = PXW'(1);
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (SUB != 0 && !rst && band_start && (!ssx || n_col > (CW+1)'(1 << (CW - 1))))
        $fatal(1, "fc_plane: plane %0d, ssx %0d, %0d columns: the line stores hold %0d of a 4:2:0 chroma plane", plane, ssx, n_col, 1 << (CW - 1));
`endif

    // ---------------------------------------------------------------- deblock
    logic         f_busy, s_busy, c_busy, r_busy;
    logic         fi_valid, fi_ready;
    logic [16*PW-1:0] fi_blk;
    logic [7:0]   fi_vpar, fi_hpar;
    logic         lo_valid, lo_ready;
    logic         cd_ready, bc_ready;        // a deblocked block goes to CDEF and past the boundary-line converter in the same clock
    assign lo_ready = cd_ready && bc_ready;
    logic [16*PW-1:0] lo_blk;
    logic [CW-1:0] lo_col;
    logic signed [6:0] lo_row;
    logic         mi_v; logic [5:0] mi_row; logic [CW:0] mi_col;
    lf_feed #(.NBMAX(NBMAX), .CW(CW), .SLW(SLW)) u_feed (.clk, .rst, .hdr, .lh, .plane, .band_start, .row0, .n_blk, .n_col, .lim_all, .lim_col, .busy(f_busy),
        .rd_row, .rd_col, .rd_base, .rd_slot, .rd_info, .txr_row, .txr_col, .txr_sz, .mi_v, .mi_row, .mi_col, .sb_read,
        .bk_re, .bk_row, .bk_col, .bk_data, .bk_hold, .in_valid(fi_valid), .in_ready(fi_ready), .in_blk(fi_blk), .in_vpar(fi_vpar), .in_hpar(fi_hpar));
    lf_stream #(.LUMA(LUMA), .NBMAX(NBMAX), .CW(CW), .SUB(SUB)) u_lf (.clk, .rst, .bit_depth(hdr.bit_depth), .chroma(plane != 2'd0), .sharpness(lh.sharpness),
        .band_start, .n_blk, .n_col, .first_band, .last_band, .busy(s_busy), .band_done(),
        .in_valid(fi_valid), .in_ready(fi_ready), .in_blk(fi_blk),
        .in_vpar(lf_on ? fi_vpar : 8'd0), .in_hpar(lf_on ? fi_hpar : 8'd0),
        .out_valid(lo_valid), .out_ready(lo_ready), .out_blk(lo_blk), .out_col(lo_col), .out_row(lo_row));

    // ---------------------------------------------------------------- CDEF
    localparam int FAW = 8;
    logic         co_valid;
    logic [8*PW-1:0]  co_line;
    logic signed [8:0] co_y;
    logic [FAW:0] ff_free;
    logic         ff_in_ready;
    // the skip flags and cdef_idx as lf_feed passed them, for luma's CDEF (a chroma plane's takes luma's decision)
    logic            rd2_en, rd2_skip;
    logic [MIW-1:0]  rd2_row, rd2_col;
    logic [3:0]      cdr_val;
    if (LUMA != 0) begin : g_ci
        cdef_info #(.CW(CW)) u_ci (.clk, .rst, .sb128(hdr.sb128), .row0_lsb(hdr.sb128 ? row0[5] : row0[4]), .band_start, .last_band, .on(cdef_on),
            .in_v(mi_v && plane == 2'd0), .in_row(mi_row[4:0]), .in_col(mi_col[CW-1:0]), .in_last_col(mi_col == n_col - 1'b1), .in_skip(rd_info.skip), .in_cdef(rd_cdef),
            .rd_en(rd2_en), .rd_row(rd2_row), .rd_col(rd2_col), .rd_skip(rd2_skip), .rd_cdef(cdr_val));
    end else begin : g_no_ci
        assign rd2_skip = 1'b0; assign cdr_val = 4'd0;
        logic unused_ci;
        assign unused_ci = &{1'b0, rd2_en, rd2_row, rd2_col, mi_v, mi_row, mi_col, cdef_on, rd_cdef};
    end
    cdef_stream #(.NBMAX(NBMAX), .CW(CW), .SUB(SUB), .NL((LUMA != 0) ? 8 : 4)) u_cdef (.clk, .rst, .bit_depth(hdr.bit_depth), .ch, .luma(plane == 2'd0), .ssx, .ssy,
        .mi_rows(hdr.mi_rows), .mi_cols(hdr.mi_cols), .band_start, .row0(prow0), .pic_rows, .n_blk, .n_col, .first_band, .last_band,
        .busy(c_busy), .band_done(), .in_valid(lo_valid && bc_ready), .in_ready(cd_ready), .in_blk(lo_blk),
        .rd_en(rd2_en), .rd_row(rd2_row), .rd_col(rd2_col), .rd_skip(rd2_skip), .cdr_row64(), .cdr_col64(), .cdr_val,
        .yd_row, .yd_col, .yd, .dw_we, .dw_row, .dw_col, .dw_info,
        .col_hold(cd_hold || ff_free < (FAW+1)'(160)),   // a column's lines: at most 4 (32 + 4), and four still on their way
        .col_next(cd_col),
        .out_valid(co_valid), .out_line(co_line), .out_n4(), .out_col(), .out_y(co_y));

    // ---------------------------------------------------------------- restoration
    logic         ri_valid, ri_ready;
    logic [8*PW-1:0]  ri_line;
    logic signed [8:0] ri_y;
    logic           bl_re;
    logic [SBW:0]   bl_k;
    logic [CW-1:0]  bl_col;
    logic [32*PW-1:0]   bl_rd;
    logic           r_done;
    fc_lfifo #(.W(8*PW + 9), .AW(FAW)) u_ff (.clk, .rst, .in_valid(co_valid), .in_ready(ff_in_ready), .in_data({co_y, co_line}),
        .out_valid(ri_valid), .out_ready(ri_ready), .out_data({ri_y, ri_line}), .free(ff_free));
    // super-resolution (7.16) sits in front of restoration: on CDEF's lines and on the deblocked boundary lines.
    // Behind it everything is in the upscaled picture's columns. Without super-resolution both upscalers are wires.
    // NL of the two upscalers belongs together. Restoration reads a boundary line without asking whether it is written, so u_srb must need fewer
    // clocks a column than u_sra: a picture line takes 8 / 4 (4 / 2 in chroma) clocks, a boundary line 8 / 1 (4 / 1). Least room in any picture:
    // 16 clocks a column (4:2:0 chroma, a last band of 8 luma rows: 16 lines against 4 boundary lines), 32 in luma. Chroma at NL = 4 would have none.
    // Checked by tools/boundary_room.py (nightly: boundary_room), which reads both NL here; and in every simulation at the end of this file.
    // A stall cannot break it: a block goes to CDEF and to u_bc in the same clock, and nothing holds u_srb's output (K60-29, K60-292).
    logic [PXW-1:0] dw_p, max_x_p;
    logic [CW:0]    n_seg, n_seg_up, n_col_lr;
    logic signed [8:0] y_last;               // a column's last line from CDEF, counted from the band's first line
    logic           su_valid, su_ready, sa_busy, sb_busy;
    logic [8*PW-1:0]    su_line;
    logic [8:0]     su_tag;
    logic           bc_v, bc_rdy, bc_last, bu_v, bu_last;
    logic [8*PW-1:0]    bc_line, bu_line;
    logic [8:0]     bc_tag, bu_tag;
    always_comb begin
        dw_p = (lh.frame_width + PXW'(ssx)) >> ssx;
        max_x_p = PXW'({(hdr.mi_cols >> ssx), 2'b00}) - PXW'(1);
        n_seg = ssx ? n_col : (CW+1)'((n_col + (CW+1)'(1)) >> 1);
        n_col_lr = ssx ? n_seg_up : (CW+1)'(n_seg_up << 1);
        y_last = last_band ? 9'({n_blk, 2'b00}) - 9'sd1 : 9'({n_blk, 2'b00}) - (ssy ? 9'sd13 : 9'sd17);
    end
    sr_stream #(.CW(CW), .NL((LUMA != 0) ? 4 : 2)) u_sra (.clk, .rst, .bit_depth(hdr.bit_depth), .use_sr(hdr.use_superres), .ssx, .down_w(dw_p), .up_w(fw_p), .max_x(max_x_p),
        .band_start, .n_seg_in(n_seg), .n_seg_out(n_seg_up), .busy(sa_busy),
        .in_valid(ri_valid), .in_ready(ri_ready), .in_line(ri_line), .in_tag(ri_y), .in_last(ri_y == y_last),
        .out_valid(su_valid), .out_ready(su_ready), .out_line(su_line), .out_tag(su_tag), .out_last());
    lr_bconv #(.CW(CW)) u_bc (.clk, .rst, .ssx, .ssy, .band_start, .row0(prow0), .n_blk, .last_band,
        .in_valid(lo_valid && cd_ready), .in_ready(bc_ready), .in_blk(lo_blk), .in_col(lo_col), .in_row(lo_row),
        .out_valid(bc_v), .out_ready(bc_rdy), .out_line(bc_line), .out_tag(bc_tag), .out_last(bc_last));
    sr_stream #(.CW(CW), .NL(1)) u_srb (.clk, .rst, .bit_depth(hdr.bit_depth), .use_sr(hdr.use_superres), .ssx, .down_w(dw_p), .up_w(fw_p), .max_x(max_x_p),
        .band_start, .n_seg_in(n_seg), .n_seg_out(), .busy(sb_busy),
        .in_valid(bc_v), .in_ready(bc_rdy), .in_line(bc_line), .in_tag(bc_tag), .in_last(bc_last),
        .out_valid(bu_v), .out_ready(1'b1), .out_line(bu_line), .out_tag(bu_tag), .out_last(bu_last));
    lr_bstore #(.CW(CW), .SUB(SUB)) u_bs (.clk, .rst, .ssx, .band_start, .wr_valid(bu_v), .wr_line(bu_line), .wr_tag(bu_tag), .wr_last(bu_last),
        .bl_re, .bl_k, .bl_col, .bl_rd);
    lr_stream #(.LUMA(LUMA), .CW(CW), .SUB(SUB)) u_lr (.clk, .rst, .bit_depth(hdr.bit_depth), .en(hdr.lr_type[2 * plane +: 2] != 2'd0), .plane, .ssx, .ssy,
        .pl_w((MIW+2)'(fw_p)), .pl_h((MIW+2)'(fh_p)), .u_log2, .u_rows(SBW'(ur)), .u_cols(SBW'(uc)),
        .band_start, .row0(prow0), .pic_rows, .n_blk, .n_col(n_col_lr), .first_band, .last_band, .busy(r_busy), .band_done(r_done),
        .in_valid(su_valid), .in_ready(su_ready), .in_line(su_line), .in_y(su_tag),
        .lrr_plane(), .lrr_re, .lrr_row, .lrr_col, .lrr_rec, .bl_re, .bl_k, .bl_col, .bl_rd,
        .out_valid, .out_line, .out_n4, .out_col, .out_y);

    // ---------------------------------------------------------------- the band is done when restoration is and the stages before it are idle
    logic done_l, act;
    assign busy = act;
    always_ff @(posedge clk) begin
        band_done <= 1'b0;
        if (rst) begin done_l <= 1'b0; act <= 1'b0; err_ovf <= 1'b0; end
        else begin
            if (band_start_i && !act) begin act <= 1'b1; done_l <= 1'b0; end   // busy from the pulse itself
            if (r_done) done_l <= 1'b1;
            if (co_valid && !ff_in_ready) err_ovf <= 1'b1;
            if (act && done_l && !f_busy && !s_busy && !c_busy && !r_busy && !sa_busy && !sb_busy && !bc_v) begin act <= 1'b0; done_l <= 1'b0; band_done <= 1'b1; end
        end
    end
`ifndef SYNTHESIS
    // Restoration copies a boundary's lines out of the store without asking whether they are there: every line it copies
    // that lies in the coded picture must have been written in this band or the one before (a slot's last use is at least
    // two bands older), whatever the upscaler of the boundary lines took. And 17 clocks before (a chroma plane in its own instance, LUMA = 0): what is left in the worst picture by the count at u_srb
    // above (16 clocks a column, and the copy starts a clock after the column's last line), so a change that uses the room up stops here before it
    // gives a wrong line (K60-311). Without super-resolution it is 50 (docs/chip-collisions.md)
    int band_n, clk_n;
    int wr_clk [4][4][1 << (CW - 1)];        // the clock that wrote it
    int wr_band [4][4][1 << (CW - 1)];       // [line][boundary modulo 4][segment column]: the band that wrote it
    always_ff @(posedge clk) begin
        if (rst) begin
            band_n <= 4;
            for (int l = 0; l < 4; l++) for (int k = 0; k < 4; k++) for (int c = 0; c < (1 << (CW - 1)); c++) wr_band[l][k][c] <= 0;
        end else if (band_start) band_n <= band_n + 1;
        clk_n <= rst ? 0 : clk_n + 1;
        if (!rst && bu_v) begin wr_band[bu_tag[1:0]][bu_tag[3:2]][u_bs.w_seg[CW-2:0]] <= band_n; wr_clk[bu_tag[1:0]][bu_tag[3:2]][u_bs.w_seg[CW-2:0]] <= clk_n; end
        if (!rst && u_lr.ast == 2'd1)
            for (int l = 0; l < 4; l++)
                if (32'(u_lr.a_s) + l - 2 < 32'(u_lr.hcod)) begin
                    if (wr_band[l][bl_k[1:0]][u_bs.r_seg] < band_n - 1)
                        $fatal(1, "fc_plane: restoration reads line %0d of boundary %0d at segment column %0d before it is written", l, bl_k, u_bs.r_seg);
                    if ((LUMA != 0) == (plane == 2'd0) && clk_n - wr_clk[l][bl_k[1:0]][u_bs.r_seg] < 17)
                        $fatal(1, "fc_plane: restoration reads line %0d of boundary %0d at segment column %0d only %0d clocks after its write", l, bl_k, u_bs.r_seg, clk_n - wr_clk[l][bl_k[1:0]][u_bs.r_seg]);
                end
    end
`endif
endmodule
