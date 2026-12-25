// Simulation only (MVW=1 in tb/runner.py): do the small motion stores of docs/motion-stores.md hold everything that is
// read? Bound into blk_syntax (and into mv_stack_tb), so the design is the one built without it.
//
// It keeps the PROPOSED stores beside mv_mem, written by the same block writes:
//   loc    32 rows x 64 columns: the current superblock and the one to its left (row and column modulo)
//   l1     the superblock row's last row, two copies taken in turn by superblock rows; l3, l5: the third and the fifth
//          row from the bottom, odd columns only and without the fields the far scans do not read
//   cur    32 x 32 written bits, cleared at every superblock; dep: the same as one row count a column (a column is decoded downward)
// Every read that is used (tagged by its reader) is classified by the block's superblock. $fatal when it is outside the
// window (more than ROWS above or COLS to the left, an even column of rows -3 / -5, an even row of columns -3 / -5, a
// column left of -1 above), when the written bit differs from mv_mem's, or when the entry differs from mv_mem's.
// Plusargs: +mvw_rows=N +mvw_cols=N (5): a smaller window; +mvw_single=1: one copy of l1; +mvw_quiet: no $fatal, count.
// "MVWIN reach ..." is printed at each new maximum; the last line for a reader is its reach.
module mv_win_check
  import syn_pkg::*;
#(parameter int NR = 32) (
    input logic clk, rst,
    input hdr_t hdr,
    input logic clear,                                       // a superblock (or superblock row) starts
    input logic we, input logic [MIW-1:0] w_r, w_c, input logic [5:0] w_bw4, w_bh4, input mv_ent_t w_data,
    input logic rd, input logic [4:0] id,                    // a read by reader id, answered two clocks later
    input logic [MIW-1:0] row, col,
    input logic [MIW-1:0] b_r, b_c, input logic [5:0] b_w, b_h,    // the block it is for
    input mv_ent_t ent, input logic written,
    // temporal reads, segment map reads
    input logic stk_start, stk_busy, stk_idle,               // the stack: its start (the block is inter), at work, no block
    input logic mf_re, input logic [MIW-2:0] mf_y8, mf_x8,
    input logic sp_re, input logic [MIW-1:0] sp_row, input logic [MIW-5:0] sp_wc
);
    typedef struct packed {logic is_inter; logic [3:0] ref0, ref1; logic [14:0] r0, c0, r1, c1; logic globalmv; logic [4:0] bsize;} far_t;   // 75
    typedef struct packed {far_t f; logic newmv, skip_mode, cgi, cidx; logic [1:0] if0, if1; logic seg_pred;} near_t;                          // 84
    function automatic near_t nar(input mv_ent_t e);
        nar.f = '{is_inter: e.is_inter, ref0: e.ref0, ref1: e.ref1, r0: e.mv_row[14:0], c0: e.mv_col[14:0], r1: e.mv1_row[14:0], c1: e.mv1_col[14:0], globalmv: e.globalmv_fam, bsize: e.bsize};
        nar.newmv = e.newmv_fam; nar.skip_mode = e.skip_mode; nar.cgi = e.comp_group_idx; nar.cidx = e.compound_idx;
        nar.if0 = e.interp0; nar.if1 = e.interp1; nar.seg_pred = e.seg_pred;
    endfunction
    function automatic logic fits(input logic signed [15:0] v); fits = (v[15] == v[14]); endfunction
    localparam int NC = 2048;                                 // columns (a chip of 4096 pixels needs 1024)
    near_t loc [2048];
    near_t l1 [2 * NC];
    far_t  l3 [NC / 2], l5 [NC / 2];
    logic [31:0] cur [32];
    logic [5:0] dep [32];                                     // the same by columns: rows decoded from the superblock's top
    logic cur_v; logic [MIW-1:0] cur_r, cur_c;                // the superblock cur belongs to
    int ROWS, COLS, SINGLE; logic quiet;
    initial begin
        ROWS = 5; COLS = 5; SINGLE = 0;
        void'($value$plusargs("mvw_rows=%d", ROWS)); void'($value$plusargs("mvw_cols=%d", COLS)); void'($value$plusargs("mvw_single=%d", SINGLE));
        quiet = $test$plusargs("mvw_quiet") != 0;
        $display("MVWIN %m window rows %0d cols %0d single %0d; far %0d near %0d bits", ROWS, COLS, SINGLE, $bits(far_t), $bits(near_t));
    end
    logic [MIW-1:0] m;                                        // superblock size - 1
    assign m = hdr.sb128 ? MIW'(31) : MIW'(15);
    function automatic logic par(input logic [MIW-1:0] r); par = (SINGLE != 0) ? 1'b0 : hdr.sb128 ? r[5] : r[4]; endfunction

    // ---- the writes, the whole block at once (the RTL answers a read inside the block just written from last_ent)
    always @(posedge clk) begin
        if (rst || clear) cur_v <= 1'b0;
        if (!rst && we) begin
            if (!fits(w_data.mv_row) || !fits(w_data.mv_col) || !fits(w_data.mv1_row) || !fits(w_data.mv1_col))
                $fatal(1, "MVWIN %m: a motion vector of more than 15 bits: %0d %0d %0d %0d", w_data.mv_row, w_data.mv_col, w_data.mv1_row, w_data.mv1_col);
            if (!cur_v || clear || cur_r != (w_r & ~m) || cur_c != (w_c & ~m)) for (int i = 0; i < 32; i++) begin cur[i] = '0; dep[i] = 6'd0; end
            cur_v <= 1'b1; cur_r <= w_r & ~m; cur_c <= w_c & ~m;
            for (int i = 0; i < int'(w_bh4); i++) for (int j = 0; j < int'(w_bw4); j++) begin
                logic [MIW-1:0] r, c, up;
                r = w_r + MIW'(i); c = w_c + MIW'(j); up = m + MIW'(1) - (r & m);      // rows from the superblock's end: 1 .. 32
                loc[{r[4:0], c[5:0]}] = nar(w_data);
                cur[r[4:0] & 5'(m)][c[4:0] & 5'(m)] = 1'b1;
                if (i == 0 && c < hdr.mi_cols && dep[c[4:0] & 5'(m)] != 6'(r & m)) $fatal(1, "MVWIN %m: a block at (%0d, %0d) on a column decoded to %0d", w_r, w_c, dep[c[4:0] & 5'(m)]);
                if (i == int'(w_bh4) - 1) dep[c[4:0] & 5'(m)] = 6'(w_r & m) + w_bh4;
                if (up == MIW'(1)) l1[{par(r), c[10:0]}] = nar(w_data);
                if (up == MIW'(3) && c[0]) l3[c[10:1]] = nar(w_data).f;
                if (up == MIW'(5) && c[0]) l5[c[10:1]] = nar(w_data).f;
            end
        end
    end

    // ---- the reads
    int n [NR], up_m [NR], left_m [NR], bu_m [NR], bl_m [NR], br_m [NR], bd_m [NR], nx_m [NR];
    int n_mf, n_sp, mf_d, mf_x, n_viol, n_unw;
    initial begin
        for (int i = 0; i < NR; i++) begin n[i] = 0; up_m[i] = 0; left_m[i] = 0; bu_m[i] = 0; bl_m[i] = 0; br_m[i] = 0; bd_m[i] = 0; nx_m[i] = 0; end
        n_mf = 0; n_sp = 0; mf_d = -99; mf_x = -99; n_viol = 0; n_unw = 0;
    end
    logic v1, v2, far1, far2, w1, w2; logic [4:0] id1, id2; near_t e1, e2; logic [MIW-1:0] r1, c1, r2, c2;
    logic pend; logic [4:0] p_id; logic [MIW-1:0] p_r, p_c; int n_unused;
    initial begin pend = 1'b0; n_unused = 0; end
    task automatic bad(input string why, input int i, input logic [MIW-1:0] r, input logic [MIW-1:0] c);
        n_viol++;
        if (!quiet) $fatal(1, "MVWIN %m: reader %0d at (%0d, %0d) for the block (%0d, %0d) %0dx%0d sb%0d: %s", i, r, c, b_r, b_c, b_w, b_h, hdr.sb128 ? 128 : 64, why);
    endtask
    always @(posedge clk) begin
        v1 <= 1'b0; v2 <= v1; far2 <= far1; w2 <= w1; id2 <= id1; e2 <= e1; r1 <= row; c1 <= col; r2 <= r1; c2 <= c1;
        if (rst) begin v1 <= 1'b0; v2 <= 1'b0; end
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
            v1 <= 1'b1; id1 <= id; far1 <= 1'b0; w1 <= 1'b1; e1 <= '0;
            if (up > 0) begin                                 // above the superblock: the line stores
                if (up > ROWS || (up != 1 && up != 3 && up != 5)) bad("above the rows kept", i, row, col);
                if (left > 1 || (up != 1 && left > 0)) bad("above, left of what a line store still has", i, row, col);
                if (up != 1 && !col[0]) bad("an even column of a far row", i, row, col);
                far1 <= (up != 1);
                e1 <= (up == 1) ? l1[{par(row), col[10:0]}] : near_t'({(up == 3) ? l3[col[10:1]] : l5[col[10:1]], 9'd0});
            end else if (left > 0) begin                      // to its left
                if (left > COLS || (left != 1 && left != 3 && left != 5)) bad("left of the columns kept", i, row, col);
                if (r > sr + int'(m)) bad("below the superblock", i, row, col);
                if (left != 1 && !row[0]) bad("an even row of a far column", i, row, col);
                far1 <= (left != 1);
                e1 <= loc[{row[4:0], col[5:0]}];
            end else begin                                    // in it, or to its right and not decoded yet
                if (cur_v && !clear && cur_r == MIW'(sr) && cur_c == MIW'(sc) && nx <= 0 && r <= sr + int'(m) && cur[row[4:0] & 5'(m)][col[4:0] & 5'(m)] != (6'(row & m) < dep[col[4:0] & 5'(m)])) bad("the column depth differs from the written bit", i, row, col);
                w1 <= cur_v && !clear && cur_r == MIW'(sr) && cur_c == MIW'(sc) && nx <= 0 && r <= sr + int'(m) && cur[row[4:0] & 5'(m)][col[4:0] & 5'(m)];
                e1 <= loc[{row[4:0], col[5:0]}];
            end
        end
        if (!rst && v2) begin
            if (!w2) n_unw++;
            if (w2 != written) bad("the written bit differs from mv_mem's", int'(id2), r2, c2);
            else if (w2 && (far2 ? (e2.f != nar(ent).f) : (e2 != nar(ent)))) begin
                // the scans are read ahead before the block is known to be inter: a wrong answer counts once the stack starts
                if (id2 < 5'd10 || id2 > 5'd18 || stk_busy || stk_start) bad("the entry differs from mv_mem's", int'(id2), r2, c2);
                else begin pend <= 1'b1; p_id <= id2; p_r <= r2; p_c <= c2; end
            end
        end
        if (rst) pend <= 1'b0;
        else if (pend && stk_start) bad("the entry differs from mv_mem's (read ahead, then used)", int'(p_id), p_r, p_c);
        else if (pend && stk_idle) begin pend <= 1'b0; n_unused++; end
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
        $display("MVWIN final %m motion-field reads %0d segment-map reads %0d unwritten answers %0d, differing answers nobody used %0d, violations %0d", n_mf, n_sp, n_unw, n_unused, n_viol);
    end
endmodule

`ifdef MVW_MFN
// tb/mf_narrow_tb.sv: neither blk_syntax nor tile_syntax is there
`elsif MVW_STACK_TB
bind mv_stack_tb mv_win_check u_mvw (.clk, .rst, .hdr, .clear(mvm_clr), .we(mvm_we), .w_r(mvm_r), .w_c(mvm_c), .w_bw4(mvm_bw4), .w_bh4(mvm_bh4), .w_data(mvm_data),
    .rd(u_mvs.sg_issue || (6'(u_mvs.st) == 6'd6 && u_mvs.ex_idx < u_mvs.ex_num && u_mvs.n_found < 4'd2)),
    .id(6'(u_mvs.st) == 6'd6 ? (u_mvs.ex_pass ? 5'd20 : 5'd19) : 5'd10 + 5'(u_mvs.sg_ph_now)),
    .row(rd_row), .col(rd_col), .b_r(r), .b_c(c), .b_w(u_mvs.bw4), .b_h(u_mvs.bh4), .ent(rd_ent), .written(rd_written), .stk_start(start), .stk_busy(busy), .stk_idle(idle),
    .mf_re, .mf_y8, .mf_x8, .sp_re(1'b0), .sp_row('0), .sp_wc('0));
`else
// readers: 0 / 1 the context neighbours above / left, 2 / 3 has_overlappable above / left, 4 / 5 / 6 / 7 warp samples above / left /
// top-left / top-right, 8 chroma of sub-8x8 blocks, 9 / 21 OBMC above / left, 10 .. 18 the scans by phase (10 row -1, 11 col -1,
// 12 top-right, 14 top-left, 15 row -3, 16 col -3, 17 row -5, 18 col -5), 19 / 20 the extra search above / left
bind blk_syntax mv_win_check u_mvw (.clk, .rst, .hdr, .clear(sb_start || tile_start), .we(mvm_we), .w_r(mvm_r), .w_c(mvm_c), .w_bw4(mvm_bw4), .w_bh4(mvm_bh4), .w_data(mvm_data),
    .rd(nb_k[0] || nb_k[1] || (st == S_OV_W) || (st == S_WS_W) || (st == S_CMV_W) || (st == S_OB_A_W) || (st == S_OB_L_W) || u_mvs.sg_issue
        || (6'(u_mvs.st) == 6'd6 && u_mvs.ex_idx < u_mvs.ex_num && u_mvs.n_found < 4'd2)),
    .id(nb_k[0] ? 5'd0 : nb_k[1] ? 5'd1 : (st == S_OV_W) ? (ov_above ? 5'd2 : 5'd3)
        : (st == S_WS_W) ? (ws_ph == 3'd1 ? 5'd4 : ws_ph == 3'd3 ? 5'd5 : ws_ph == 3'd4 ? 5'd6 : 5'd7)
        : (st == S_CMV_W) ? 5'd8 : (st == S_OB_A_W) ? 5'd9 : (st == S_OB_L_W) ? 5'd21
        : (6'(u_mvs.st) == 6'd6) ? (u_mvs.ex_pass ? 5'd20 : 5'd19) : 5'd10 + 5'(u_mvs.sg_ph_now)),
    .row(mvr_row), .col(mvr_col), .b_r(nb_k[1:0] != 2'd0 ? en_r : br), .b_c(nb_k[1:0] != 2'd0 ? en_c : bc), .b_w(nb_k[1:0] != 2'd0 ? 6'd1 : bw4), .b_h(nb_k[1:0] != 2'd0 ? 6'd1 : bh4),
    .ent(nbr_ent), .written(nbr_written), .stk_start(mvs_start), .stk_busy(mvs_busy), .stk_idle(st == S_IDLE), .mf_re, .mf_y8, .mf_x8,
    .sp_re(st == S_SP_RD), .sp_row, .sp_wc);
`endif

// The narrow motion-field entry: {mv (2 x 13 bits), reference distance (5 bits, 0: no vector)}, projected toward the reference
// when it is read. Beside the projection engine's writes a store of such entries is filled (mf_tap); every read of every
// engine's band is formed again from it and compared with the band's answer (mf_narrow_check).
`ifdef MVW_DEC
package mvw_pkg;
    logic [30:0] sh [16384];                                 // 32 rows x 512 columns
    logic [55:0] dst;
endpackage
module mf_tap
  import syn_pkg::*;
(
    input logic clk, input logic signed [13:0] mvr, mvc, input logic signed [7:0] off, input logic [55:0] dst_dist,
    input logic [6:0] we, input logic [MIW-2:0] wy8, wx8, input logic wvalid
);
    logic [4:0] off1; logic [30:0] q2, q3, q4, q5, q6;       // beside c1 .. p5 and the write register
    always @(posedge clk) begin
        off1 <= off[4:0]; q2 <= {mvr[12:0], mvc[12:0], off1}; q3 <= q2; q4 <= q3; q5 <= q4; q6 <= q5;
        mvw_pkg::dst <= dst_dist;
        if (we != 7'd0) mvw_pkg::sh[{wy8[4:0], wx8[8:0]}] <= wvalid ? q6 : 31'd0;
        if (we != 7'd0 && wvalid && (q6[4:0] == 5'd0)) $fatal(1, "MFNARROW %m: a vector with distance 0");
    end
endmodule
module mf_narrow_check
  import syn_pkg::*;
(
    input logic clk, rst, input logic re, input logic [2:0] rf, input logic [MIW-2:0] y8, x8,
    input logic rvalid, input logic signed [15:0] rrow, rcol
);
    int n, nv, nbad, md;
    initial begin n = 0; nv = 0; nbad = 0; md = 0; end
    int dm [32];
    initial dm = '{0, 16384, 8192, 5461, 4096, 3276, 2730, 2340, 2048, 1820, 1638, 1489, 1365, 1260, 1170, 1092, 1024, 963, 910, 862, 819, 780, 744, 712, 682, 655, 630, 606, 585, 564, 546, 528};
    function automatic int proj(input int mv, input int num, input int den);
        longint p; int k, x;
        k = (num > 31) ? 31 : (num < -31) ? -31 : num;
        p = longint'(mv) * longint'(k) * longint'(dm[den]);
        x = (p >= 0) ? int'((p + 8192) >>> 14) : -int'((-p + 8192) >>> 14);
        proj = (x > 16383) ? 16383 : (x < -16383) ? -16383 : x;
    endfunction
    logic re_q; logic [30:0] e_q; logic [2:0] rf_q;
    always @(posedge clk) begin
        re_q <= re && !rst; e_q <= mvw_pkg::sh[{y8[4:0], x8[8:0]}]; rf_q <= rf;
        if (re_q) begin
            automatic int d = int'(signed'(mvw_pkg::dst[8 * rf_q +: 8])), den = int'(e_q[4:0]);
            automatic int pr = proj(int'(signed'(e_q[30:18])), d, den), pc = proj(int'(signed'(e_q[17:5])), d, den);
            n++;
            if (rvalid) begin nv++; if (den > md) md = den; end
            if (rvalid != (den != 0) || (rvalid && (pr != int'(rrow) || pc != int'(rcol)))) begin
                nbad++;
                $fatal(1, "MFNARROW %m: ref %0d: band %0d (%0d, %0d), from the narrow entry %0d (%0d, %0d)", rf_q, rvalid, rrow, rcol, den, pr, pc);
            end
        end
    end
    final $display("MFNARROW final %m: %0d reads, %0d valid, largest distance %0d, %0d differ", n, nv, md, nbad);
endmodule
bind mf_project mf_tap u_tap (.clk, .mvr(c1_mvr), .mvc(c1_mvc), .off(c0_off), .dst_dist, .we(mf_we), .wy8(mf_wy8), .wx8(mf_wx8), .wvalid(mf_wvalid));
`ifndef MVW_MFN
bind tile_syntax mf_narrow_check u_mfn (.clk, .rst, .re(mf_re), .rf(mf_ref), .y8(mf_y8), .x8(mf_x8), .rvalid(mf_valid), .rrow(mf_row), .rcol(mf_col));
`endif
`endif
