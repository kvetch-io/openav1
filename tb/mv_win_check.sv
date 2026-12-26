// Simulation only (MVW=1 in tb/runner.py): the motion stores of a tile engine against their window (docs/motion-stores.md).
//   mv_win_check  in blk_syntax and mv_stack_tb: every read that is used, tagged by its reader, is classified by the block's
//                 superblock; $fatal when it is outside the window mv_mem keeps: a row above the superblock other than -1, -3
//                 and -5, a column to its left other than -1, -3 and -5, an even column of rows -3 / -5, an even row of columns
//                 -3 / -5, a column left of -1 above it. Also when a motion-field read leaves the block's 64 x 64 or a
//                 segment-map read leaves the block. "MVWIN reach ..." is printed at each new maximum.
//   mv_ref_check  in tile_syntax and mv_stack_tb: beside mv_mem runs the store it replaced, whole superblock rows over the whole
//                 width (tb/mv_mem_full.sv), fed by the same writes. $fatal when a used read gets another "written" answer or
//                 another entry from it, when `busy` is not the fill's length (a clock a unit), or when a used read takes the word that is written
//                 in the same clock (the memories may return anything then).
module mv_win_check
  import syn_pkg::*;
#(parameter int NR = 32) (
    input logic clk, rst,
    input hdr_t hdr,
    input logic rd, input logic [4:0] id,                    // a read by reader id, answered two clocks later
    input logic [MIW-1:0] row, col,
    input logic [MIW-1:0] b_r, b_c, input logic [5:0] b_w, b_h,    // the block it is for
    // temporal reads, segment map reads
    input logic mf_re, input logic [MIW-2:0] mf_y8, mf_x8,
    input logic sp_re, input logic [MIW-1:0] sp_row, input logic [MIW-5:0] sp_wc
);
    logic [MIW-1:0] m;                                        // superblock size - 1
    assign m = hdr.sb128 ? MIW'(31) : MIW'(15);
    int n [NR], up_m [NR], left_m [NR], bu_m [NR], bl_m [NR], br_m [NR], bd_m [NR], nx_m [NR];
    int n_mf, n_sp, mf_d, mf_x;
    initial begin
        for (int i = 0; i < NR; i++) begin n[i] = 0; up_m[i] = 0; left_m[i] = 0; bu_m[i] = 0; bl_m[i] = 0; br_m[i] = 0; bd_m[i] = 0; nx_m[i] = 0; end
        n_mf = 0; n_sp = 0; mf_d = -99; mf_x = -99;
    end
    logic use1, use2, far1, far2; logic [4:0] id1, id2; logic [MIW-1:0] r1, c1, r2, c2;     // the read beside its answer, for mv_ref_check
    task automatic bad(input string why, input int i, input logic [MIW-1:0] r, input logic [MIW-1:0] c);
        $fatal(1, "MVWIN %m: reader %0d at (%0d, %0d) for the block (%0d, %0d) %0dx%0d sb%0d: %s", i, r, c, b_r, b_c, b_w, b_h, hdr.sb128 ? 128 : 64, why);
    endtask
    always @(posedge clk) begin
        use1 <= 1'b0; use2 <= use1; far2 <= far1; id2 <= id1; r1 <= row; c1 <= col; r2 <= r1; c2 <= c1;
        if (rst) begin use1 <= 1'b0; use2 <= 1'b0; end
        else if (rd && row >= hdr.mi_row_start && row < hdr.mi_row_end && col >= hdr.mi_col_start && col < hdr.mi_col_end) begin
            automatic int sr = int'(b_r & ~m), sc = int'(b_c & ~m), r = int'(row), c = int'(col), i = int'(id);
            automatic int up = sr - r, left = sc - c, nx = c - (sc + int'(m));
            automatic logic grew = 1'b0;
            n[i]++;
            if (up > 0 && up > up_m[i]) begin up_m[i] = up; grew = 1'b1; end
            if (up <= 0 && left > left_m[i]) begin left_m[i] = left; grew = 1'b1; end
            if (up > 0 && nx > nx_m[i]) begin nx_m[i] = nx; grew = 1'b1; end
            if (int'(b_r) - r > bu_m[i]) begin bu_m[i] = int'(b_r) - r; grew = 1'b1; end
            if (int'(b_c) - c > bl_m[i]) begin bl_m[i] = int'(b_c) - c; grew = 1'b1; end
            if (c - int'(b_c) - int'(b_w) + 1 > br_m[i]) begin br_m[i] = c - int'(b_c) - int'(b_w) + 1; grew = 1'b1; end
            if (r - int'(b_r) - int'(b_h) + 1 > bd_m[i]) begin bd_m[i] = r - int'(b_r) - int'(b_h) + 1; grew = 1'b1; end
            if (grew) $display("MVWIN reach reader %0d sb%0d: above the superblock %0d, left of it %0d, right of it (above) %0d; from the block: up %0d left %0d right %0d down %0d",
                               i, hdr.sb128 ? 128 : 64, up_m[i], left_m[i], nx_m[i], bu_m[i], bl_m[i], br_m[i], bd_m[i]);
            use1 <= 1'b1; id1 <= id; far1 <= (up > 1) || (up <= 0 && left > 1);
            if (up > 0) begin                                 // above the superblock: the line stores
                if (up != 1 && up != 3 && up != 5) bad("above the rows kept", i, row, col);
                if (left > 1 || (up != 1 && left > 0)) bad("above, left of what a line store still has", i, row, col);
                if (up != 1 && !col[0]) bad("an even column of a far row", i, row, col);
            end else if (left > 0) begin                      // to its left
                if (left != 1 && left != 3 && left != 5) bad("left of the columns kept", i, row, col);
                if (r > sr + int'(m)) bad("below the superblock", i, row, col);
                if (left != 1 && !row[0]) bad("an even row of a far column", i, row, col);
            end
        end
        // the motion field: in the 64 x 64 that holds the block's corner
        if (!rst && mf_re) begin
            n_mf++;
            if (2 * int'(mf_y8) + 1 - int'(b_r) - int'(b_h) + 1 > mf_d || 2 * int'(mf_x8) + 1 - int'(b_c) - int'(b_w) + 1 > mf_x) begin
                if (2 * int'(mf_y8) + 1 - int'(b_r) - int'(b_h) + 1 > mf_d) mf_d = 2 * int'(mf_y8) + 1 - int'(b_r) - int'(b_h) + 1;
                if (2 * int'(mf_x8) + 1 - int'(b_c) - int'(b_w) + 1 > mf_x) mf_x = 2 * int'(mf_x8) + 1 - int'(b_c) - int'(b_w) + 1;
                $display("MVWIN reach motion field: down %0d right %0d of the block", mf_d, mf_x);
            end
            if (mf_y8[MIW-2:3] != b_r[MIW-1:4] || mf_x8[MIW-2:3] != b_c[MIW-1:4]) bad("a motion field read outside the block's 64 x 64", 30, MIW'(mf_y8), MIW'(mf_x8));
        end
        if (!rst && sp_re) begin
            n_sp++;
            if (sp_row < b_r || sp_row >= b_r + MIW'(b_h) || sp_wc < b_c[MIW-1:4] || sp_wc > (MIW-4)'((b_c + MIW'(b_w) - MIW'(1)) >> 4)) bad("a segment map read outside the block", 31, sp_row, MIW'(sp_wc));
        end
    end
    final begin
        for (int i = 0; i < NR; i++) if (n[i] != 0)
            $display("MVWIN final %m reader %0d reads %0d sb_up %0d sb_left %0d sb_right %0d blk_up %0d blk_left %0d blk_right %0d blk_down %0d", i, n[i], up_m[i], left_m[i], nx_m[i], bu_m[i], bl_m[i], br_m[i], bd_m[i]);
        $display("MVWIN final %m motion-field reads %0d segment-map reads %0d", n_mf, n_sp);
    end
endmodule

module mv_ref_check
  import syn_pkg::*;
(
    input logic clk, rst, sb128,
    input logic clr, input logic [MIW-1:0] clr_row,          // a superblock row starts
    input logic we, input logic [MIW-1:0] w_r, w_c, input logic [5:0] w_bw4, w_bh4, input mv_ent_t w_data,
    input logic [MIW-1:0] rd_row, rd_col, sb_r,
    input mv_ent_t ent, input logic written, busy,           // mv_mem's answers
    input logic used, far, last,                             // beside them: it is used; by a scan of a far row or column; blk_syntax takes the last block's entry instead
    input logic [4:0] id, input logic [MIW-1:0] row, col     // whose read, and where
);
    mv_ent_t f_ent; logic f_written, f_we; logic [MIW-1:0] f_r, f_c;
    mv_mem_full u_full (.clk, .rst, .we, .w_r, .w_c, .w_bw4, .w_bh4, .w_data, .clr, .clr_row, .clr_n(sb128 ? 6'd32 : 6'd16),
                                               .rd_row, .rd_col, .rd_ent(f_ent), .rd_written(f_written), .m_we(f_we), .w_rr(f_r), .w_cc(f_c));
    // what the scans of the far rows and columns take of an entry
    function automatic mv_ent_t farf(input mv_ent_t e);
        farf = e; farf.newmv_fam = 1'b0; farf.skip_mode = 1'b0; farf.comp_group_idx = 1'b0; farf.compound_idx = 1'b0; farf.interp0 = 2'd0; farf.interp1 = 2'd0; farf.seg_pred = 1'b0;
    endfunction
    // the unit written in the clock a read is issued, in the store that answers it
    logic hit, hit1, hit2, same_sb;
    assign same_sb = sb128 ? (f_r[MIW-1:5] == rd_row[MIW-1:5]) : (f_r[MIW-1:4] == rd_row[MIW-1:4]);
    assign hit = f_we && f_r[4:0] == rd_row[4:0]
              && ((rd_row < sb_r) ? (same_sb && f_c[9:0] == rd_col[9:0]) : f_c[5:0] == rd_col[5:0]);
    int n, n_unw, n_fill;
    initial begin n = 0; n_unw = 0; n_fill = 0; end
    always @(posedge clk) begin
        hit1 <= hit; hit2 <= hit1;
        if (!rst) begin
            if (busy != f_we) $fatal(1, "MVREF %m: busy %0d, the fill of the block %0d", busy, f_we);
            if (used && !last) begin
                n++; n_unw += int'(!f_written); n_fill += int'(f_we);
                if (hit2) $fatal(1, "MVREF %m: reader %0d at (%0d, %0d) reads the word written in the same clock", id, row, col);
                if (written != f_written) $fatal(1, "MVREF %m: reader %0d at (%0d, %0d): written %0d, in the full store %0d", id, row, col, written, f_written);
                if (written && (far ? farf(ent) != farf(f_ent) : ent != f_ent)) $fatal(1, "MVREF %m: reader %0d at (%0d, %0d): entry %x, in the full store %x", id, row, col, ent, f_ent);
            end
        end
    end
    final $display("MVREF final %m: %0d answers equal, %0d of them not written, %0d while a block was being stored", n, n_unw, n_fill);
endmodule

`ifdef MVW_MFN
// tb/mf_narrow_tb.sv: neither blk_syntax nor tile_syntax is there
`elsif MVW_STACK_TB
bind mv_stack_tb mv_win_check u_mvw (.clk, .rst, .hdr,
    .rd(u_mvs.sg_issue || (6'(u_mvs.st) == 6'd6 && u_mvs.ex_idx < u_mvs.ex_num && u_mvs.n_found < 4'd2)),
    .id(6'(u_mvs.st) == 6'd6 ? (u_mvs.ex_pass ? 5'd20 : 5'd19) : 5'd10 + 5'(u_mvs.sg_ph_now)),
    .row(rd_row), .col(rd_col), .b_r(r), .b_c(c), .b_w(u_mvs.bw4), .b_h(u_mvs.bh4),
    .mf_re, .mf_y8, .mf_x8, .sp_re(1'b0), .sp_row('0), .sp_wc('0));
bind mv_stack_tb mv_ref_check u_mvr (.clk, .rst, .sb128(hdr.sb128), .clr(sbrow_start), .clr_row(sb_r), .we(mvm_we), .w_r(mvm_r), .w_c(mvm_c), .w_bw4(mvm_bw4), .w_bh4(mvm_bh4), .w_data(mvm_data),
    .rd_row, .rd_col, .sb_r, .ent(rd_ent), .written(rd_written), .busy(mvm_busy), .used(u_mvw.use2), .far(u_mvw.far2), .last(1'b0), .id(u_mvw.id2), .row(u_mvw.r2), .col(u_mvw.c2));
`else
// readers: 0 / 1 the context neighbours above / left, 2 / 3 has_overlappable above / left, 4 / 5 / 6 / 7 warp samples above / left /
// top-left / top-right, 8 chroma of sub-8x8 blocks, 9 / 21 OBMC above / left, 10 .. 18 the scans by phase (10 row -1, 11 col -1,
// 12 top-right, 14 top-left, 15 row -3, 16 col -3, 17 row -5, 18 col -5), 19 / 20 the extra search above / left
bind blk_syntax mv_win_check u_mvw (.clk, .rst, .hdr,
    .rd(nb_k[0] || nb_k[1] || (st == S_OV_W) || (st == S_WS_W) || (st == S_CMV_W) || (st == S_OB_A_W) || (st == S_OB_L_W) || u_mvs.sg_issue
        || (6'(u_mvs.st) == 6'd6 && u_mvs.ex_idx < u_mvs.ex_num && u_mvs.n_found < 4'd2)),
    .id(nb_k[0] ? 5'd0 : nb_k[1] ? 5'd1 : (st == S_OV_W) ? (ov_above ? 5'd2 : 5'd3)
        : (st == S_WS_W) ? (ws_ph == 3'd1 ? 5'd4 : ws_ph == 3'd3 ? 5'd5 : ws_ph == 3'd4 ? 5'd6 : 5'd7)
        : (st == S_CMV_W) ? 5'd8 : (st == S_OB_A_W) ? 5'd9 : (st == S_OB_L_W) ? 5'd21
        : (6'(u_mvs.st) == 6'd6) ? (u_mvs.ex_pass ? 5'd20 : 5'd19) : 5'd10 + 5'(u_mvs.sg_ph_now)),
    .row(mvr_row), .col(mvr_col), .b_r(nb_k[1:0] != 2'd0 ? en_r : br), .b_c(nb_k[1:0] != 2'd0 ? en_c : bc), .b_w(nb_k[1:0] != 2'd0 ? 6'd1 : bw4), .b_h(nb_k[1:0] != 2'd0 ? 6'd1 : bh4),
    .mf_re, .mf_y8, .mf_x8, .sp_re(st == S_SP_RD), .sp_row, .sp_wc);
bind tile_syntax mv_ref_check u_mvr (.clk, .rst, .sb128(hdr.sb128), .clr(sb_start && sb_c == hdr.mi_col_start && !tile), .clr_row(sb_r), .we(mvm_we), .w_r(mvm_r), .w_c(mvm_c), .w_bw4(mvm_bw4), .w_bh4(mvm_bh4), .w_data(mvm_data),
    .rd_row(mvr_row), .rd_col(mvr_col), .sb_r, .ent(mvr_ent), .written(mvr_written), .busy(mvm_busy), .used(u_blk.u_mvw.use2), .far(u_blk.u_mvw.far2), .last(u_blk.last_hit2),
    .id(u_blk.u_mvw.id2), .row(u_blk.u_mvw.r2), .col(u_blk.u_mvw.c2));
`endif

// The motion field as the specification has it (7.9.2: seven projected vectors a position) beside mf_band's 31-bit entries, which are
// projected when they are read (K60-253). mf_tap forms the seven vectors in plain integer arithmetic when the projection engine writes
// a position, with the distances of that moment; mf_ref_check compares every answer of every engine's band with them, and with that
// also shows that the distances still are the frame's when a block reads. $fatal at the first difference.
`ifdef MVW_DEC
package mvw_pkg;
    typedef struct packed { logic v; logic [4:0] den; logic [6:0][15:0] row, col; } wide_t;
    logic [55:0] dst;                                        // refToDst (no port of mf_project's: mf_dst_tap)
    wide_t sh [16384];                                       // 32 rows x 512 columns
    localparam int DM [32] = '{0, 16384, 8192, 5461, 4096, 3276, 2730, 2340, 2048, 1820, 1638, 1489, 1365, 1260, 1170, 1092, 1024, 963, 910, 862, 819, 780, 744, 712, 682, 655, 630, 606, 585, 564, 546, 528};
    function automatic int proj(input int mv, input int num, input int den);
        longint p; int k, x;
        k = (num > 31) ? 31 : (num < -31) ? -31 : num;
        p = longint'(mv) * longint'(k) * longint'(DM[den]);
        x = (p >= 0) ? int'((p + 8192) >>> 14) : -int'((-p + 8192) >>> 14);
        proj = (x > 16383) ? 16383 : (x < -16383) ? -16383 : x;
    endfunction
endpackage
module mf_tap
  import syn_pkg::*;
(
    input logic clk, input logic [31:0] w0, input logic signed [7:0] off0,   // the saved word and its distance, a stage before c1
    input logic we, input logic [MIW-2:0] wy8, wx8, input logic wvalid
);
    logic [33:0] q [6];                                      // {distance, word}: beside c1 .. p5 and the write register
    always @(posedge clk) begin
        q[0] <= {off0[4:0], w0[28:0]}; for (int i = 1; i < 6; i++) q[i] <= q[i-1];
        if (we) begin
            automatic mvw_pkg::wide_t e = '0;
            if (wvalid) begin
                e.v = 1'b1; e.den = q[5][33:29];
                if (e.den == 5'd0) $fatal(1, "MFREF %m: a vector with distance 0");
                for (int d = 0; d < 7; d++) begin
                    e.row[d] = 16'(mvw_pkg::proj(int'(signed'(q[5][28:16])), int'(signed'(mvw_pkg::dst[8 * d +: 8])), int'(e.den)));
                    e.col[d] = 16'(mvw_pkg::proj(int'(signed'(q[5][15:3])), int'(signed'(mvw_pkg::dst[8 * d +: 8])), int'(e.den)));
                end
            end
            mvw_pkg::sh[{wy8[4:0], wx8[8:0]}] <= e;
        end
    end
endmodule
module mf_dst_tap (input logic [55:0] d);
    always_comb mvw_pkg::dst = d;
endmodule
module mf_ref_check
  import syn_pkg::*;
#(parameter int LAT = 3) (                                   // mf_band: clocks from the address to the answer
    input logic clk, rst, input logic re, input logic [2:0] rf, input logic [MIW-2:0] y8, x8,
    input logic rvalid, input logic signed [15:0] rrow, rcol
);
    int n, nv, md;
    initial begin n = 0; nv = 0; md = 0; end
    logic re_q [LAT]; logic [2:0] rf_q [LAT]; mvw_pkg::wide_t e_q [LAT];
    always @(posedge clk) begin
        re_q[0] <= re && !rst; rf_q[0] <= rf; e_q[0] <= mvw_pkg::sh[{y8[4:0], x8[8:0]}];
        for (int i = 1; i < LAT; i++) begin re_q[i] <= re_q[i-1]; rf_q[i] <= rf_q[i-1]; e_q[i] <= e_q[i-1]; end
        if (re_q[LAT-1]) begin
            automatic mvw_pkg::wide_t e = e_q[LAT-1]; automatic logic [2:0] f = rf_q[LAT-1];
            automatic logic v = e.v && f != 3'd7;
            n++;
            if (rvalid) begin nv++; if (int'(e.den) > md) md = int'(e.den); end
            if (rvalid != v || (v && (rrow != signed'(e.row[f]) || rcol != signed'(e.col[f]))))
                $fatal(1, "MFREF %m: reference %0d: the band answers %0d (%0d, %0d), the projection gives %0d (%0d, %0d)", f + 1, rvalid, rrow, rcol, v, signed'(e.row[f]), signed'(e.col[f]));
        end
    end
    final $display("MFREF final %m: %0d answers equal, %0d with a vector, largest distance %0d", n, nv, md);
endmodule
bind mf_project mf_tap u_tap (.clk, .w0(c0_w), .off0(c0_off), .we(mf_we), .wy8(mf_wy8), .wx8(mf_wx8), .wvalid(mf_went.den != 5'd0));
`ifndef MVW_MFN
bind tile_engines mf_dst_tap u_mfd (.d(mf_dst_dist));
bind tile_syntax mf_ref_check u_mfr (.clk, .rst, .re(mf_re), .rf(mf_ref), .y8(mf_y8), .x8(mf_x8), .rvalid(mf_valid), .rrow(mf_row), .rcol(mf_col));
`endif
`endif
