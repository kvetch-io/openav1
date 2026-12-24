// Simulation only (PRED_PROBE=1 in tb/runner.py): the prediction side of recon_top, one line in pred_probe.txt whenever
// any of the signals below changes: "<clock> <hex>", the fields in the order of the concatenation, most significant
// first. Bound into recon_top, so the design is the one built without it. tools/pred_split.py reads the file and says
// what the transform side waited for while a transform block waited for its prediction (K60-94, 2026-12-23).
// The clock counter does not stop for reset.
module pred_probe (
    input logic clk,
    input logic [4:0] bst, input logic [4:0] rs, input logic tx_quiet, tx_nowr, ev_valid, input logic [1:0] ev_kind, input logic [1:0] ev_slot,
    input logic nb_valid, input logic [1:0] nb_slot, cur_slot, input logic blk_take, tx_take, input logic [1:0] tx_plane, t_plane,
    input logic [3:0] ready,
    input logic mc_v_active, out_drained, lb_v_active, lb_v_hold,
    // lane A
    input logic rf_req_valid, rf_acc, input logic [1:0] rf_slot, input logic [2:0] ast, input logic [4:0] rows_alloc, rows_ready, input logic wr_busy, rf_done,
    input logic [1:0] pq_n, input logic [2:0] hst, input logic pend, input logic [2:0] vst, input logic f_empty, h_av, mc_start, input logic [1:0] mc_start_slot,
    input logic mc_done, input logic [1:0] mc_done_slot,
    // lane B (chroma)
    input logic lb_req_valid, lb_acc, input logic [2:0] sq_n, input logic s_acc, input logic [1:0] s_slot, input logic [2:0] last_ast, input logic [4:0] lrows_alloc, lrows_ready,
    input logic lwr_busy, lrf_done, input logic [1:0] lpq_n, input logic [2:0] lhst, input logic lpend, input logic [2:0] lvst, input logic lf_empty, lh_av, lb_start, input logic [1:0] lb_start_slot,
    input logic lb_done, input logic [1:0] lb_done_slot,
    input logic [6:0] st_w, st_h, lst_w, lst_h
);
    localparam int W = 5+5+1+1+1+2+2 + 1+2+2+1+1+2+2 + 4 + 4
        + 1+1+2+3+5+5+1+1 + 2+3+1+3+1+1+1+2 + 1+2
        + 1+1+3+1+2+3+5+5 + 1+1+2+3+1+3+1+1+1+2 + 1+2
        + 28;
    logic [W-1:0] v, q;
    assign v = {bst, rs, tx_quiet, tx_nowr, ev_valid, ev_kind, ev_slot, nb_valid, nb_slot, cur_slot, blk_take, tx_take, tx_plane, t_plane, ready,
                mc_v_active, out_drained, lb_v_active, lb_v_hold,
                rf_req_valid, rf_acc, rf_slot, ast, rows_alloc, rows_ready, wr_busy, rf_done, pq_n, hst, pend, vst, f_empty, h_av, mc_start, mc_start_slot, mc_done, mc_done_slot,
                lb_req_valid, lb_acc, sq_n, s_acc, s_slot, last_ast, lrows_alloc, lrows_ready, lwr_busy, lrf_done, lpq_n, lhst, lpend, lvst, lf_empty, lh_av, lb_start, lb_start_slot,
                lb_done, lb_done_slot, st_w, st_h, lst_w, lst_h};
    int n, fd;
    initial begin n = 0; fd = $fopen("pred_probe.txt", "w"); end
    always @(posedge clk) begin
        n <= n + 1; q <= v;
        if (n == 0 || v != q) $fdisplay(fd, "%0d %h", n, v);
    end
    final $fclose(fd);
endmodule

// the tile engines' block records (four engines), te_probe.txt: "<clock> <what> <engine> <n>": I = pushed into the
// engine's store, P = into its 32-event window, K = taken by reconstruction, B / E = the engine's busy rises / falls
// (n = the clocks it held a transform block for room in its store so far)
module te_probe (
    input logic clk, input logic [3:0] info, push, busy, stall, input logic take, input logic [1:0] cur
);
    int n, fd; logic [3:0] busy_q; int st [4];
    initial begin n = 0; busy_q = '0; st = '{default: 0}; fd = $fopen("te_probe.txt", "w"); end
    always @(posedge clk) begin
        n <= n + 1; busy_q <= busy;
        for (int e = 0; e < 4; e++) begin
            if (stall[e]) st[e] <= st[e] + 1;
            if (info[e]) $fdisplay(fd, "%0d I %0d 0", n, e);
            if (push[e]) $fdisplay(fd, "%0d P %0d 0", n, e);
            if (busy[e] != busy_q[e]) $fdisplay(fd, "%0d %s %0d %0d", n, busy[e] ? "B" : "E", e, st[e]);
        end
        if (take) $fdisplay(fd, "%0d K %0d 0", n, cur);
    end
    final $fclose(fd);
endmodule

bind tile_engines te_probe u_te_probe (.clk, .info(4'(e_blk_info)), .busy(4'(e_busy)), .stall(4'((e_tx_done & ~e_tx_ack) | e_cq_wait)),
    .push({s_valid[3] && s_ready[3] && (s_kind[3] == 2'd1), s_valid[2] && s_ready[2] && (s_kind[2] == 2'd1),
           s_valid[1] && s_ready[1] && (s_kind[1] == 2'd1), s_valid[0] && s_ready[0] && (s_kind[0] == 2'd1)}),
    .take(nb_pop || (ev_pop && (ev_kind == 2'd1) && !ev_taken)), .cur(2'(cur_e)));

bind recon_top pred_probe u_pred_probe (.clk,
    .bst(5'(bst)), .rs(5'(rs)), .tx_quiet, .tx_nowr, .ev_valid, .ev_kind, .ev_slot(2'(ev_slot)), .nb_valid, .nb_slot(2'(nb_slot)), .cur_slot(2'(cur_slot)), .blk_take, .tx_take,
    .tx_plane(ev_tx.plane), .t_plane(t.plane), .ready({blk_ready_q[3], blk_ready_q[2], blk_ready_q[1], blk_ready_q[0]}),
    .mc_v_active, .out_drained, .lb_v_active, .lb_v_hold,
    .rf_req_valid, .rf_acc(rf_req_valid && rf_req_ready && !pq_full), .rf_slot(2'(cur_slot)), .ast(3'(g_inter.u_rf.ast)), .rows_alloc(5'(g_inter.u_rf.rows_alloc)), .rows_ready(5'(g_inter.u_rf.rows_ready)),
    .wr_busy(g_inter.u_rf.wr_busy), .rf_done, .pq_n, .hst(3'(g_inter.u_mc.hst)), .pend(g_inter.u_mc.pend), .vst(3'(g_inter.u_mc.vst)), .f_empty(g_inter.u_mc.f_empty), .h_av(g_inter.u_mc.h_av),
    .mc_start, .mc_start_slot(2'(mc_tag_slot)), .mc_done, .mc_done_slot(2'(rq_slot[mc_done_tag])),
    .lb_req_valid, .lb_acc, .sq_n(3'(g_inter.u_lb.sq_n)), .s_acc(g_inter.u_lb.s_acc), .s_slot(2'(g_inter.u_lb.sh_.slot)), .last_ast(3'(g_inter.u_lb.u_rf.ast)),
    .lrows_alloc(5'(g_inter.u_lb.u_rf.rows_alloc)), .lrows_ready(5'(g_inter.u_lb.u_rf.rows_ready)), .lwr_busy(g_inter.u_lb.u_rf.wr_busy), .lrf_done(g_inter.u_lb.rf_done),
    .lpq_n(g_inter.u_lb.pq_n), .lhst(3'(g_inter.u_lb.u_mc.hst)), .lpend(g_inter.u_lb.u_mc.pend), .lvst(3'(g_inter.u_lb.u_mc.vst)), .lf_empty(g_inter.u_lb.u_mc.f_empty), .lh_av(g_inter.u_lb.u_mc.h_av),
    .lb_start, .lb_start_slot(2'(lb_start_slot)), .lb_done, .lb_done_slot(2'(lb_done_slot)),
    .st_w(st_sw), .st_h(st_sh), .lst_w(g_inter.u_lb.st_sw), .lst_h(g_inter.u_lb.st_sh));
