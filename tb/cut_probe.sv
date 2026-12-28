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
