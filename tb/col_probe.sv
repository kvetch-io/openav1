// Simulation only (COL_PROBE=1 in tb/runner.py): when each superblock is reconstructed, plane by plane, and how the filter chain
// moves over the columns of a band (K60-257, docs/column-chain.md, tools/chain_model.py). col_probe.txt in the run directory:
//   F <t> <mi_rows> <mi_cols> <sb128> <upscaled width> <cdef> <lr_type>   frame start's header, at the first superblock
//   S <t offered> <t taken> <r> <c>                       a superblock start (4x4 units); offered: first clock at the head
//   W <r> <c> <first write> <last Y> <last U> <last V> <last block info> <last transform info>   printed when the superblock's band starts
//   B <t> <band> / E <t> <band>                           the band's start and end (its last segment in fb2)
//   C <band> <plane> <superblock column> <first read> <last read> <last segment out>   printed at the band's end
//   L <band> <plane> <a> <b>      the most 4x4 columns from the column being sent to the one being read, and lines sent
//   R <t> row final / D <t> flush done / X <t> frame done
//   A <t> <count>                 writes to a superblock after the start of the superblock AFTER the next one (none expected)
// Times are clocks since the frame's start. Bound into dec_top.
/* verilator lint_off BLKSEQ */
module col_probe #(parameter int FBX = 12, parameter int FBY = 12) (
    input logic clk, rst, frame_start, sb128, mono, cdef_on, input logic [5:0] lr_type,
    input logic [15:0] mi_rows, mi_cols, up_w,
    input logic sb_v, sb_take, input logic [15:0] sb_r, sb_c,
    input logic [4:0] we, input logic [4:0][1:0] wp, input logic [4:0][15:0] wx, wy,
    input logic bi_we, input logic [15:0] bi_r, bi_c, input logic ti_we, input logic [15:0] ti_r, ti_c, input logic [1:0] ti_p,
    input logic go, done, input logic [15:0] band, band_row0,
    input logic [2:0] bk_re, bk_hold, input logic [2:0][15:0] bk_col, input logic [2:0] ov, input logic [2:0][15:0] ocol, input logic ssx,
    input logic rfinal, fdone, fend
);
    int fd, t, n_late; int sh; logic off, hdr_done; int t_off;
    int tf [64][64], tl [64][64][5];              // superblock row, column -> first write; last write of Y U V, block info, transform info
    int cr0 [3][64], cr1 [3][64], co [3][64], lag [3], rdc [3];
    int seq [64][64], nsb;
    initial begin fd = $fopen("col_probe.txt", "w"); t = 0; off = 0; hdr_done = 0; end
    assign sh = sb128 ? 5 : 4;                    // 4x4 units a superblock
    task automatic wr(input int r, input int c, input int k);
        if (r < 64 && c < 64) begin
            if (tf[r][c] < 0) tf[r][c] = t;
            tl[r][c][k] = t;
            if (nsb - seq[r][c] >= 2 && seq[r][c] >= 0) begin n_late++; if (n_late < 20) $fdisplay(fd, "A %0d %0d %0d %0d %0d", t, r, c, k, nsb - seq[r][c]); end
        end
    endtask
    always @(posedge clk) begin
        t = t + 1;
        if (rst || frame_start) begin
            t = 0; off = 0; hdr_done = 0; nsb = 0; n_late = 0;
            for (int r = 0; r < 64; r++) for (int c = 0; c < 64; c++) begin tf[r][c] = -1; seq[r][c] = -1; for (int k = 0; k < 5; k++) tl[r][c][k] = -1; end
        end else begin
            if (sb_v && !off) begin off = 1; t_off = t; end
            if (sb_take) begin
                if (!hdr_done) begin hdr_done = 1; $fdisplay(fd, "F %0d %0d %0d %0d %0d %0d %0d", t, mi_rows, mi_cols, sb128, up_w, cdef_on, lr_type); end
                $fdisplay(fd, "S %0d %0d %0d %0d", t_off, t, sb_r, sb_c); off = 0;
                nsb++; seq[6'(sb_r >> sh)][6'(sb_c >> sh)] = nsb;
            end
            for (int i = 0; i < 5; i++) if (we[i]) wr(int'(wy[i]) >> (sh + 2 - (wp[i] != 0 ? 1 : 0)), int'(wx[i]) >> (sh + 2 - ((wp[i] != 0 && ssx) ? 1 : 0)), int'(wp[i]));
            if (bi_we) wr(int'(bi_r) >> sh, int'(bi_c) >> sh, 3);
            if (ti_we) wr((int'(ti_r) << (ti_p != 0 ? 1 : 0)) >> sh, (int'(ti_c) << ((ti_p != 0 && ssx) ? 1 : 0)) >> sh, 4);
            if (go) begin
                $fdisplay(fd, "B %0d %0d", t, band);
                for (int c = 0; c < ((int'(mi_cols) + (1 << sh) - 1) >> sh) && c < 64; c++)
                    $fdisplay(fd, "W %0d %0d %0d %0d %0d %0d %0d %0d", band, c, tf[6'(band)][c], tl[6'(band)][c][0], tl[6'(band)][c][1], tl[6'(band)][c][2], tl[6'(band)][c][3], tl[6'(band)][c][4]);
                for (int p = 0; p < 3; p++) begin lag[p] = 0; rdc[p] = 0; for (int c = 0; c < 64; c++) begin cr0[p][c] = -1; cr1[p][c] = -1; co[p][c] = -1; end end
            end
            for (int p = 0; p < 3; p++) begin
                if (bk_re[p] && !bk_hold[p]) begin
                    automatic int c = (int'(bk_col[p]) << ((p != 0 && ssx) ? 1 : 0)) >> sh;
                    if (cr0[p][c] < 0) cr0[p][c] = t;
                    cr1[p][c] = t; rdc[p] = int'(bk_col[p]);
                end
                if (ov[p]) begin
                    automatic int c = (int'(ocol[p]) << ((p != 0 && ssx) ? 1 : 0)) >> sh;
                    if (c < 64) co[p][c] = t;
                    if (rdc[p] - int'(ocol[p]) > lag[p]) lag[p] = rdc[p] - int'(ocol[p]);
                end
            end
            if (done) begin
                $fdisplay(fd, "E %0d %0d", t, band);
                for (int p = 0; p < 3; p++) begin
                    $fdisplay(fd, "L %0d %0d %0d", band, p, lag[p]);
                    for (int c = 0; c < 64; c++) if (cr0[p][c] >= 0 || co[p][c] >= 0) $fdisplay(fd, "C %0d %0d %0d %0d %0d %0d", band, p, c, cr0[p][c], cr1[p][c], co[p][c]);
                end
            end
            if (rfinal) $fdisplay(fd, "R %0d", t);
            if (fdone) $fdisplay(fd, "D %0d", t);
            if (fend) begin $fdisplay(fd, "X %0d", t); $fdisplay(fd, "N late writes %0d", n_late); $fflush(fd); end
        end
    end
    final $fclose(fd);
endmodule

bind dec_top col_probe #(.FBX(FBX), .FBY(FBY)) u_col_probe (.clk, .rst, .frame_start, .sb128(hdr.sb128), .mono(hdr.mono), .cdef_on(fc_cdef_on), .lr_type(6'(hdr.lr_type)),
    .mi_rows(16'(hdr.mi_rows)), .mi_cols(16'(hdr.mi_cols)), .up_w(16'(hdr.upscaled_width)),
    .sb_v(ev_valid && ev_kind == 2'd2), .sb_take(ev_valid_rc && ev_kind == 2'd2 && ev_pop), .sb_r(16'(ev_sb_r)), .sb_c(16'(ev_sb_c)),
    .we({fb16_we, fb4d_we, fb4c_we, fb4b_we, w_rc_we}), .wp({fb16_plane, fb4c_plane, fb4c_plane, fb4b_plane, w_rc_pl}),
    .wx({16'(fb16_x), 16'(fb4d_x), 16'(fb4c_x), 16'(fb4b_x), 16'(w_rc_x)}), .wy({16'(fb16_y), 16'(fb4c_y), 16'(fb4c_y), 16'(fb4b_y), 16'(w_rc_y)}),
    .bi_we(mi_blk_we), .bi_r(16'(mi_blk_r)), .bi_c(16'(mi_blk_c)), .ti_we(mi_tx_we), .ti_r(16'(mi_tx_row)), .ti_c(16'(mi_tx_col)), .ti_p(mi_tx_plane),
    .go(fc_go), .done(fc_done), .band(16'(fc_next)), .band_row0(16'(fc_row_first)),
    .bk_re, .bk_hold, .bk_col({16'(bk_col[2]), 16'(bk_col[1]), 16'(bk_col[0])}), .ov(fc_out_valid), .ocol({16'(fc_out_col[2]), 16'(fc_out_col[1]), 16'(fc_out_col[0])}), .ssx(hdr.ssx),
    .rfinal(row_final), .fdone(flush_done), .fend(frame_done));
