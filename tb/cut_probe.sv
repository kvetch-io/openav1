// CUT_PROBE=1 (tb/runner.py): what two wire cuts of the chip's floorplan rest on (K60-236, docs/chip-floorplan.md section 7), printed at
// the end of the simulation as CUT_PROBE lines.
// rec_probe, in every tile_syntax: clocks from a block record's pulse to the next record's, to the first transform record offered and
//   taken, to the next superblock start; the record's register must stand still in between if it is to be sent in two halves.
// cdf_probe, in dec_host: the length of every CDF save and of every loader pass over the CDF rows, and the clocks between two rows
//   on the wires to the engines and from them; the clocks in which a tile was decoded during a save.
module rec_probe import syn_pkg::*; (input logic clk, rst, blk_info, tx_done, tx_ack, sb_start, input blk_rec_t blk_rec);
    int n, t_i, n_i, moved, hb [16], ho [16], ha [16], hs [16], mb, mo, ma, ms; logic w_o, w_a, w_s, on; blk_rec_t was;
    initial begin n = 0; t_i = 0; n_i = 0; moved = 0; mb = 1 << 30; mo = mb; ma = mb; ms = mb; {w_o, w_a, w_s, on} = '0; hb = '{default: 0}; ho = hb; ha = hb; hs = hb; end
    function automatic int q(input int d); return d > 15 ? 15 : d; endfunction
    always @(posedge clk) if (!rst) begin
        int d; d = n - t_i; n <= n + 1; was <= blk_rec;
        if (on && !blk_info && blk_rec != was) moved <= moved + 1;
        if (on && tx_done && w_o) begin ho[q(d)] <= ho[q(d)] + 1; if (d < mo) mo <= d; w_o <= 1'b0; end
        if (on && tx_ack && w_a) begin ha[q(d)] <= ha[q(d)] + 1; if (d < ma) ma <= d; w_a <= 1'b0; end
        if (on && sb_start && w_s) begin hs[q(d)] <= hs[q(d)] + 1; if (d < ms) ms <= d; w_s <= 1'b0; end
        if (blk_info) begin
            if (on) begin hb[q(d)] <= hb[q(d)] + 1; if (d < mb) mb <= d; end
            t_i <= n; n_i <= n_i + 1; on <= 1'b1; {w_o, w_a, w_s} <= '1;
        end
    end
    final begin
        $display("CUT_PROBE rec %m: %0d records, moved %0d; least clocks to the next record %0d, record offered %0d, taken %0d, superblock %0d", n_i, moved, mb, mo, ma, ms);
        $display("CUT_PROBE rec %m next 1..15+: %p", hb); $display("CUT_PROBE rec %m offered: %p", ho); $display("CUT_PROBE rec %m taken: %p", ha); $display("CUT_PROBE rec %m superblock: %p", hs);
    end
endmodule

module cdf_probe (input logic clk, rst, sv_busy, sv_rb_en, busy, def_we, ld_go, w);
    int n, t_s, t_l, t_d, n_d, n_r, gmin, tile, nb; logic sv_q, ld;
    initial begin n = 0; sv_q = 1'b0; ld = 1'b0; n_d = 0; n_r = 0; gmin = 1 << 30; t_d = 0; tile = 0; nb = 0; end
    always @(posedge clk) if (!rst) begin
        n <= n + 1; sv_q <= sv_busy;
        if (sv_busy && !sv_q) begin t_s <= n; n_r <= 0; tile <= 0; nb <= 0; end
        else if (sv_busy) begin n_r <= n_r + 32'(sv_rb_en); tile <= tile + 32'(busy); nb <= nb + 32'(w); end
        if (!sv_busy && sv_q) $display("CUT_PROBE save: %0d clocks, %0d groups read, %0d beats, a tile busy in %0d", n - t_s, n_r, nb, tile);
        if (ld_go) begin ld <= 1'b1; t_l <= n; n_d <= 0; gmin <= 1 << 30; end
        else if (ld && def_we) begin
            n_d <= n_d + 1; t_d <= n; if (n_d != 0 && n - t_d < gmin) gmin <= n - t_d;
            if (n_d == 1500) begin $display("CUT_PROBE load: %0d clocks to the last row, least clocks between two rows %0d", n - t_l, gmin); ld <= 1'b0; end
        end
    end
endmodule

// frame_probe, in dec_host: a frame's clocks from the start of its loads: to the frame's start, to the last tile row's end, the saves, to frame done.
module frame_probe (input logic clk, rst, ld_go, f_go, t_go, t_done, f_done, sv_go, sv_done);
    int n, k, t0, tf, tt, tile, td, sv, svn, svt; logic on, tq, fq, dq;
    initial begin n = 0; k = 0; on = 1'b0; tq = 1'b0; fq = 1'b0; dq = 1'b0; end
    always @(posedge clk) begin
        n <= n + 1; tq <= t_done; fq <= f_done; dq <= sv_done;
        if (ld_go) begin t0 <= n; tile <= 0; sv <= 0; svn <= 0; td <= 0; on <= 1'b1; end
        if (f_go) tf <= n;
        if (t_go) tt <= n;
        if (on && t_done && !tq) begin tile <= tile + n - tt; td <= n; end
        if (sv_go) svt <= n;
        if (on && sv_done && !dq) begin sv <= sv + n - svt; svn <= svn + 1; end
        if (on && f_done && !fq) begin
            $display("CUT_PROBE frame %0d: loads to frame start %0d, tile rows %0d in all, saves %0d in %0d clocks, last tile row done at %0d, frame done at %0d", k, tf - t0, tile, svn, sv, td - t0, n - t0);
            k <= k + 1;
        end
    end
endmodule

bind tile_syntax rec_probe u_rec_probe (.clk, .rst, .blk_info, .tx_done, .tx_ack, .sb_start(sb_start_o), .blk_rec);
`ifdef CUT_PROBE_HOST
bind dec_host cdf_probe u_cdf_probe (.clk, .rst(u_dec.rst), .sv_busy, .sv_rb_en, .busy(|u_dec.u_ts.e_busy), .def_we(u_dec.def_we_i && u_dec.def_grp_i == 2'd3), .ld_go(u_dec.ld_start && u_dec.ld_cfg[1]),
    .w(m_axi_wvalid && m_axi_wready));
bind dec_host frame_probe u_frame_probe (.clk, .rst(u_dec.rst), .ld_go(start[6]), .f_go(start[1]), .t_go(start[0]), .t_done(tile_done_lvl), .f_done(frame_done_lvl),
    .sv_go(start[7]), .sv_done(sv_done_s));
`endif

// wire_probe, in tile_engines (K60-277): how often a group of wires between an engine and the merge changes, while the engine decodes and while it does not,
// and the least clocks between two changes. For engine 0 and the last one, and for what goes to all engines.
module wire_probe #(parameter int W = 1, parameter string NAME = "") (input logic clk, rst, busy, input logic [W-1:0] d);
    logic [W-1:0] q; longint n, n_b, c_b, c_i, bits, last, h [5]; int least;
    initial begin q = '0; n = 0; n_b = 0; c_b = 0; c_i = 0; bits = 0; last = -1; h = '{default: 0}; least = 1 << 30; end
    always @(posedge clk) if (!rst) begin
        n <= n + 1; q <= d; n_b <= n_b + 64'(busy);
        if (d != q) begin
            if (busy) c_b <= c_b + 1; else c_i <= c_i + 1;
            bits <= bits + 64'($countones(d ^ q)); last <= n;
            if (last >= 0) begin
                if (int'(n - last) < least) least <= int'(n - last);
                h[n - last == 1 ? 0 : n - last < 4 ? 1 : n - last < 16 ? 2 : n - last < 64 ? 3 : 4] <= h[n - last == 1 ? 0 : n - last < 4 ? 1 : n - last < 16 ? 2 : n - last < 64 ? 3 : 4] + 1;
            end
        end
    end
    final $display("CUT_PROBE wires %s %m: %0d wide, %0d clocks, busy %0d, changes busy %0d idle %0d, bits %0d, least gap %0d, gaps 1/2-3/4-15/16-63/more %0d %0d %0d %0d %0d",
                   NAME, W, n, n_b, c_b, c_i, bits, least, h[0], h[1], h[2], h[3], h[4]);
endmodule
`ifdef CUT_PROBE_HOST
`define WP(I, N, E, S) bind tile_engines wire_probe #(.W($bits(S)), .NAME(N)) I (.clk, .rst, .busy(e_busy[E]), .d(S));
`define WPE(I, E) \
    `WP(I``_blk, "blk_half", E, e_blk_half[E]) `WP(I``_tx, "tx_rec", E, e_tx_rec[E]) `WP(I``_lr, "lr_rec", E, e_lr_rec[E]) `WP(I``_rb, "rb_data", E, e_rb_data[E]) \
    `WP(I``_cq, "cq_data", E, e_cq_data[E]) `WP(I``_sbr, "sb_r", E, e_sb_r[E]) `WP(I``_sbc, "sb_c", E, e_sb_c[E]) `WP(I``_pm, "pm_idx", E, e_pm_idx[E]) \
    `WP(I``_info, "blk_info", E, e_blk_info[E]) `WP(I``_txd, "tx_done", E, e_tx_done[E]) `WP(I``_txa, "tx_ack", E, e_tx_ack[E]) \
    `WP(I``_hdr, "hdr_e", E, hdr_e[E]) `WP(I``_slot, "pm_slot", E, pm_slot[E])
`WPE(wp0, 0)
`WPE(wpl, TE - 1)
`WP(wpa_def, "def_q", 0, def_q) `WP(wpa_row, "def_row", 0, def_row)
`WP(wpa_mf, "mf write", 0, {mf_we, mf_wy8, mf_wx8, mf_went}) `WP(wpa_sp, "sp write", 0, {sp_we, sp_wrow, sp_wwc, sp_wdata})
`endif
