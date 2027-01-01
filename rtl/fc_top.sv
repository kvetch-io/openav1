// The streaming filter chain for a picture's planes (docs/filter-chain.md): one fc_plane each (deblock, CDEF,
// restoration), all working on the same superblock row (band), and what they share:
//   - luma's CDEF directions for the chroma planes: a small memory written as luma's stage finds them, read by
//     chroma's. A chroma plane may not start a block column before luma has finished the columns above the same
//     picture area (chroma has a quarter or half of luma's samples and would otherwise run ahead of it);
//   - the band's start and end.
// Each plane has its own read ports into the row store and into the mode info (arrays over the plane below): the
// planes run at the same time, so the stores behind those ports must answer three readers.
// Monochrome: planes 1 and 2 stay idle (hdr.mono).
module fc_top
  import px_pkg::*;
  import syn_pkg::*;
  import lr_pkg::*;
#(
    parameter int NBMAX = 32,
    parameter int CW = 10,                   // log2 of the most 4x4 columns of a plane
    parameter int SUB = 0,  // 1: chroma is always 4:2:0 (window builds)
    parameter int SLW = 6                    // log2 of the places for superblocks of 64 in the stores the chain reads (lf_feed)
) (
    input  logic            clk,
    input  logic            rst,
    input  hdr_t            hdr,
    input  lf_hdr_t   [2:0] lh,               // a plane each: every plane's own copy, or three times the same (dec_top REG_COPIES)
    input  cdef_hdr_t [2:0] ch,
    input  logic [2:0]      lf_on,           // per plane: the plane is deblocked
    input  logic            cdef_on,
    input  logic            band_start,      // pulse while idle
    input  logic [MIW-1:0]  row0,            // the band's first 4x4 luma row
    input  logic [5:0]      n_blk,           // luma 4x4 block rows in the band
    input  logic            first_band,
    input  logic            last_band,
    input  logic            lim_all,         // how far the band is reconstructed (lf_feed); moves during the band
    input  logic [MIW-1:0]  lim_col,
    output logic [CW:0]     cd_col_y,        // luma's CDEF: first 4x4 column of the block column it filters next
    input  logic            cd_hold_y,       // it must not start that one: no place for its output (chroma's never gets ahead of it, below)
    output logic            busy,
    output logic            band_done,
    output logic            err_ovf,
    // per plane p: row store
    output logic [2:0]            bk_re,
    output logic [2:0][5:0]       bk_row,
    output logic [2:0][CW-1:0]    bk_col,
    input  logic [2:0][16*PW-1:0]     bk_data,
    input  logic [2:0]           bk_hold = '0,   // the plane's request of this clock is not taken
    // per plane: mode info for the deblock stage
    output logic [2:0][MIW-1:0]   rd_row, rd_col,
    input  logic [SLW-1:0]        rd_base = '0,    // the places of superblocks in the stores (lf_feed)
    output logic [2:0][SLW-1:0]   rd_slot,
    input  mi_lf_t [2:0]          rd_info,
    input  logic [3:0]            rd_cdef,         // luma's: {coded, cdef_idx} of the 64x64 unit
    output logic [2:0]            sb_read,         // pulse: the plane has read a superblock's mode info for the last time
    output logic [2:0][MIW-1:0]   txr_row, txr_col,
    input  logic [2:0][4:0]       txr_sz,
    // per plane: restoration unit records
    output logic [2:0]            lrr_re,
    output logic [2:0][SBW-1:0]   lrr_row, lrr_col,
    input  lr_unit_t [2:0]        lrr_rec,
    // per plane: the final line segments
    output logic [2:0]            out_valid,
    output logic [2:0][8*PW-1:0]      out_line,
    output logic [2:0][1:0]       out_n4,
    output logic [2:0][CW-1:0]    out_col,
    output logic signed [2:0][8:0] out_y
);
    logic [2:0]            p_done, p_ovf, p_act, done_l;
    logic [2:0][MIW-1:0]   yd_row, yd_col, dw_row, dw_col;
    logic [2:0][6:0]       yd, dw_info;
    logic [2:0]            dw_we, cd_hold;
    logic [2:0][CW:0]      cd_col;
    logic [CW:0]           n_col_y, n_col_c;
    logic [5:0]            n_blk_c;
    hdr_t                  hq;               // the header through a register of the chain's own (it is still long before a band starts)
    always_ff @(posedge clk) hq <= hdr;
    // The planes take hq, not hdr (K60-163 run 23): the host's header register bits each drove 221 loads across the die
    // and hdr_w -> fc_plane's own header register was within 0.1 ns at 90 MHz in three images (0 logic levels, all wire,
    // worst -0.067 ns); the planes register it again, so they see the header two clocks after a host write instead of
    // one, long before a band starts.
    always_comb begin
        n_col_y = (CW+1)'(hq.mi_cols);
        n_col_c = (CW+1)'((hq.mi_cols + MIW'(hq.ssx)) >> hq.ssx);
        n_blk_c = 6'((n_blk + 6'(hq.ssy)) >> hq.ssy);
        p_act = hq.mono ? 3'b001 : 3'b111;
        // luma's directions exist for the block columns before cd_col[0]; a chroma block column at 4x4 column c lies
        // under luma's 4x4 columns from c << ssx on, and luma's block column there is two 4x4 columns wide
        cd_hold[0] = cd_hold_y;
        for (int p = 1; p < 3; p++)
            cd_hold[p] = (CW+2)'(cd_col[0]) < (((CW+2)'(cd_col[p]) << hq.ssx) + (CW+2)'(2)) && (cd_col[0] < n_col_y);
    end
    assign cd_col_y = cd_col[0];
    generate for (genvar p = 0; p < 3; p++) begin : g_p
        fc_plane #(.SLW(SLW), .LUMA(p == 0 ? 1 : 0), .NBMAX(NBMAX), .CW(CW), .SUB(p == 0 ? 0 : SUB)) u_pl (.clk, .rst, .hdr_i(hq), .lh_i(lh[p]), .ch_i(ch[p]), .plane(2'(p)), .lf_on_i(lf_on[p]), .cdef_on_i(cdef_on),
            .band_start_i(band_start && p_act[p]), .row0_i(row0), .n_blk_i(p == 0 ? n_blk : n_blk_c), .n_col_i(p == 0 ? n_col_y : n_col_c),
            .first_band_i(first_band), .last_band_i(last_band), .lim_all, .lim_col, .busy(), .band_done(p_done[p]), .err_ovf(p_ovf[p]),
            .bk_re(bk_re[p]), .bk_row(bk_row[p]), .bk_col(bk_col[p]), .bk_data(bk_data[p]), .bk_hold(bk_hold[p]),
            .rd_row(rd_row[p]), .rd_col(rd_col[p]), .rd_base, .rd_slot(rd_slot[p]), .rd_info(rd_info[p]), .txr_row(txr_row[p]), .txr_col(txr_col[p]),
            .txr_sz(txr_sz[p]), .rd_cdef, .sb_read(sb_read[p]),
            .yd_row(yd_row[p]), .yd_col(yd_col[p]), .yd(yd[p]), .dw_we(dw_we[p]), .dw_row(dw_row[p]), .dw_col(dw_col[p]), .dw_info(dw_info[p]),
            .cd_col(cd_col[p]), .cd_hold(cd_hold[p]),
            .lrr_re(lrr_re[p]), .lrr_row(lrr_row[p]), .lrr_col(lrr_col[p]), .lrr_rec(lrr_rec[p]),
            .out_valid(out_valid[p]), .out_line(out_line[p]), .out_n4(out_n4[p]), .out_col(out_col[p]), .out_y(out_y[p]));
    end endgenerate

    // luma's directions per 8x8 block: 32 block rows by the picture's block columns; one copy for each chroma plane's reads.
    // Luma writes them and chroma reads them in the same band, and the next band starts when all planes are done with this
    // one. A band is at most 16 block rows (128 lines), and a chroma plane starts three block rows above it (cdef_stream's
    // p_first: they waited for the lines below them), so 19 rows are live: 32 hold them, 16 do not.
    localparam int DRW = 5;
    localparam int DAW = DRW + CW - 1;
    logic [6:0] dmem1 [1 << DAW];
    logic [6:0] dmem2 [1 << DAW];
    logic [DAW-1:0] d_wa, d_ra1, d_ra2;
    logic [6:0]     d_q1, d_q2;
    always_comb begin
        d_wa  = {dw_row[0][DRW:1], dw_col[0][CW-1:1]};
        d_ra1 = {yd_row[1][DRW:1], yd_col[1][CW-1:1]};
        d_ra2 = {yd_row[2][DRW:1], yd_col[2][CW-1:1]};
    end
    always_ff @(posedge clk) begin
        if (dw_we[0]) begin dmem1[d_wa] <= dw_info[0]; dmem2[d_wa] <= dw_info[0]; end
        d_q1 <= dmem1[d_ra1]; d_q2 <= dmem2[d_ra2];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(dw_we[0] && d_wa == d_ra1)) d_q1 <= ~dmem1[d_ra1];
        if (px_pkg::sram_clash(dw_we[0] && d_wa == d_ra2)) d_q2 <= ~dmem2[d_ra2];
`endif
    end
    assign yd[0] = 7'd0; assign yd[1] = d_q1; assign yd[2] = d_q2;

    // the band is done when every active plane is (a plane's done pulse comes as its busy falls)
    logic act;
    assign busy = act;
    always_ff @(posedge clk) begin
        band_done <= 1'b0;
        if (rst) begin done_l <= '0; err_ovf <= 1'b0; act <= 1'b0; end
        else begin
            if (band_start && !act) begin act <= 1'b1; done_l <= ~p_act; end
            else if (act) begin
                done_l <= done_l | p_done;
                if (&(done_l | p_done)) begin band_done <= 1'b1; act <= 1'b0; done_l <= '0; end
            end
            if (|p_ovf) err_ovf <= 1'b1;
        end
    end
`ifndef SYNTHESIS
    // no chroma read finds the direction of a later block row in its place
    int d_tag [1 << DAW];
    always_ff @(posedge clk) begin
        if (rst || (band_start && first_band)) for (int k = 0; k < (1 << DAW); k++) d_tag[k] <= -1;
        else begin
            if (dw_we[0]) d_tag[d_wa] <= int'(dw_row[0]) >> 1;
            if (act && !hq.mono && !done_l[1] && d_tag[d_ra1] > (int'(yd_row[1]) >> 1)) $fatal(1, "fc_top: direction of block row %0d read, its place holds row %0d", yd_row[1] >> 1, d_tag[d_ra1]);
            if (act && !hq.mono && !done_l[2] && d_tag[d_ra2] > (int'(yd_row[2]) >> 1)) $fatal(1, "fc_top: direction of block row %0d read, its place holds row %0d", yd_row[2] >> 1, d_tag[d_ra2]);
        end
    end
`endif
endmodule
