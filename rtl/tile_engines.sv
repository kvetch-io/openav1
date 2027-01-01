// openav1 — TE tile syntax engines behind one reconstruction stage (notes: openav1-tile-columns.md, phase 1).
//
// AV1 tiles are independent for entropy decoding, intra prediction and motion-vector prediction (availability
// stops at the tile's MiColStart / MiColEnd); only the loop filters cross tile edges. So the tile columns of a
// tile row can be decoded by TE copies of tile_syntax at once, each with its own byte feed, CDF store, event
// queue and motion-info ring, while one recon_top consumes their events in raster order per superblock row:
// column 0's events until its superblock start for the next row shows at the head of its queue, then column 1's,
// and so on; a column whose tile has ended is skipped. The window accounting in dec_top (row_cnt per tile column,
// the hold on reconstruction) is unchanged, since the pops it counts arrive in row order exactly as with one engine
// and several tile rows. TE = 1 is the old single engine (eng_mask ignored, the header's own column range).
//
// Per-tile-row protocol (dec_host): the frame header carries the tile row's mi_row_start / end; eng_mask selects
// the engines that take part and col_start / col_end give each its MiColStart / MiColEnd; tile_start pulses them
// all; tile_fetch brings every tile's bytes from DRAM, all lanes in turn (an engine starved of
// bytes stalls the row, since reconstruction waits for its row before moving on); tile_done when every engine has
// finished and every queue has drained. The frame's initial CDF rows are the same for every tile, so the default
// loads (def_*) and the band writes (mf_*, sp_*) are broadcast; the CDF read-back selects a lane (rb_sel).
//
// TPE = 2 (K60-179, docs/eight-columns.md): an engine takes two tile columns of the tile row in turn, a superblock row of
// the one, the same row of the other. Everything outside an engine is indexed by LANE: lane TPE * e + t is tile t of
// engine e (with TPE = 1 a lane is an engine). The host chooses which column goes to which lane under one rule, that lane
// 2e has the lower column of its pair (so an engine's records come in the order reconstruction takes them), and gives
// the lanes from left to right in lane_order (0: as they are numbered, today's one tile an engine). The arbiter walks that table: it leaves a lane when the head of its engine's
// queue is a superblock start of a later row, or one of this row past the lane's columns (the engine's other tile), or
// when the engine has finished and drained.
module tile_engines
  import syn_pkg::*;
  import cdf_map_pkg::*;
#(
    parameter int TE = 1,                     // tile engines
    parameter int TPE = 1,                    // tile columns an engine takes in turn (tile_syntax TPE, 1 or 2)
    parameter int ML2C = 9,
    parameter int MFL2R = 8,
    parameter int MFL2C = 8,
    parameter int SPL2R = 9,
    parameter int SPL2W = 5,
    parameter int CQ_DEPTH = 16384,           // entries of each engine's coefficient store (coef_rd)
    parameter int EVQ_DEPTH = 4096,           // events of each engine's deep store (ev_store)
    parameter int BRQ_DEPTH = 1024,           // block records of each engine's deep store
    parameter int XRQ_DEPTH = 1024,           // and their extension words
    parameter int NBQ = 4,                    // block records the reconstruction stage holds (rec_fifo NBQ, K60-208)
    localparam int NL = TE * TPE,             // lanes: tile columns of a tile row at once
    localparam int LW = $clog2(NL > 1 ? NL : 2)
) (
    input  logic              clk,
    input  logic              rst,
    input  logic [TE-1:0]     rst_e,          // the same for each tile_syntax: a register near each engine (dec_host)
    input  hdr_t              hdr,            // the frame header with the tile ROW's mi_row_start / end
    input  hdr_t  [TE-1:0]    hdr_c,          // the same, and the rest of the headers, a set for each engine (dec_top REG_COPIES: from the copy beside it)
    input  ihdr_t [TE-1:0]    ihdr_c,
    // per-lane tile geometry and byte feed
    input  logic [NL-1:0]     eng_mask,       // lanes taking part in this tile row (0: lane 0 with hdr's own columns); lane 2e + 1 only with lane 2e
    input  logic [NL*LW-1:0]  lane_order,     // the lanes from left to right: position p's at [LW * p +: LW], lanes that take no part passed over (0: as numbered)
    // the previous frame's tables as bands (docs/motion-field-band.md, docs/segment-map-band.md): the bands every table
    // of this frame has so far, and the band up to which the next may be filled
    input  logic              band_en,        // this frame has a table that arrives band by band (else nothing waits)
    input  logic [MIW-5:0]    bands_ready,    // bands 0 .. bands_ready - 1 are in, in every such table
    input  logic              bands_all,      // every such table has its last band (the fillers alone know how many the frame has)
    output logic [MIW-4:0]    band_lim,       // a table may fill band k while k < band_lim
    input  logic [NL*MIW-1:0] col_start,      // MiColStart per lane
    input  logic [NL*MIW-1:0] col_end,        // MiColEnd per lane
    input  logic [NL*8-1:0]   in_data,
    input  logic [NL-1:0]     in_valid,
    output logic [NL-1:0]     in_ready,
    input  logic [NL-1:0]     in_eos,
    // CDF defaults (broadcast) and read-back (one lane): 64 bits of a row a clock (cdf_gather, cdf_pick)
    input  logic              def_we,
    input  logic [CDF_AW-1:0] def_addr,
    input  logic [1:0]        def_grp,
    input  logic [63:0]       def_data,
    input  logic              rb_en,
    input  logic [CDF_AW-1:0] rb_addr,
    input  logic [1:0]        rb_grp,
    input  logic [LW-1:0]     rb_sel,
    output logic [63:0]       rb_data,        // two clocks after rb_en
    // the previous frame's bands (broadcast)
    input  logic              mf_we,
    input  logic [MIW-2:0]    mf_wy8, mf_wx8,
    input  mf_ent_t           mf_went,
    input  logic [TE-1:0][55:0] mf_dst_dist,         // refToDst of the frame: stands still while a tile is decoded
    input  logic              sp_we,
    input  logic [MIW-1:0]    sp_wrow,
    input  logic [MIW-5:0]    sp_wwc,
    input  logic [47:0]       sp_wdata,
    // tile row control
    input  logic              ld_start,       // a frame's load starts: the band limit goes back to band 0
    input  logic              tile_start,
    output logic              tile_busy,
    output logic              tile_done,      // one pulse: every engine finished and every queue drained
    output logic              err_pad,             // pulse: a tile whose bytes ran out (tile_syntax)
    output logic              err_golomb, err_ibc, // tile_syntax's, of any engine at work
    // the event stream to reconstruction (one rec_fifo head at a time)
    output logic              ev_valid,
    output logic [1:0]        ev_kind,
    output logic [MIW-1:0]    ev_sb_r, ev_sb_c,
    output blk_rec_t          ev_blk,
    output tx_rec_t           ev_tx,
    input  logic              ev_pop,
    output logic [$clog2(NBQ)-1:0] ev_slot,   // early block take (rec_fifo): the head's block slot, a taken head, the next block record
    output logic              ev_taken,
    output logic              n2_valid,       // rec_fifo: the transform event after the head
    output tx_rec_t           n2_tx,
    output logic [$clog2(NBQ)-1:0] n2_slot,
    output logic              nb_valid,
    output blk_rec_t          nb_blk,
    output logic [$clog2(NBQ)-1:0] nb_slot,
    output logic              nb_at_head,
    input  logic              nb_pop,
    output logic              nb_sb,          // rec_fifo: the record offered is behind a superblock start whose clear is owed
    output logic [MIW-1:0]    nb_sb_r, nb_sb_c,
    input  logic              nb_sb_ack,
    output logic              ev_sb_early,
    input  logic              rc_busy,        // reconstruction busy: engines are switched only between blocks
    output logic [MIW-1:0]    rc_col_start, rc_col_end,   // tile column bounds of the lane feeding reconstruction (its is_inside / superblock clip)
    // reconstruction's reads into the current engine
    input  logic              cq_pop,         // the oldest entry of the current engine's coefficient store: on cq_data in the next clock
    output logic [30:0]       cq_data,
    output logic              cq_wait,        // the current engine holds a transform block for room in its coefficient store
    input  logic              pm_plane,
    input  logic [5:0]        pm_x, pm_y,
    output logic [2:0]        pm_idx,
    // loop-restoration unit records (merged, one per cycle)
    output logic              lr_done,
    output lr_rec_t           lr_rec,
    // the current engine's transform record is offered, and taken (dec_top counts the clocks between)
    output logic              tx_done,
    output logic              tx_ack,
    // counters for measuring (pace_cnt)
    input  logic [4:0]        pace_sel,
    output logic [31:0]       pace_val
);
    localparam int EW = $clog2(TE > 1 ? TE : 2);
    // a lane's engine (TPE is 1 or 2; the low bit of a lane is then its tile there)
    function automatic logic [EW-1:0] eng_of(input logic [LW-1:0] l);
        return (TPE > 1) ? EW'(l >> 1) : EW'(l);
    endfunction
    // ---------------------------------------------------------------- the engines and their queues
    hdr_t        hdr_e [TE];
    logic [TE-1:0] e_busy, e_done, e_pad, e_golomb, e_ibc, e_blk_done, e_tx_done, e_tx_ack, e_pal_hold, e_blk_ack, e_lr_v;
    logic [TE-1:0] e_sb_start, e_blk_info;
    logic [MIW-1:0] e_sb_r [TE], e_sb_c [TE];
    logic [TE-1:0] e_sb_hold;
    logic [BREC_1-1:0] e_rec_w [TE];                          // a block record: event part and main word with e_blk_info, its extension words behind it
    logic [TE-1:0] e_pal;                                     // with e_blk_info: a palette block
`ifndef SYNTHESIS
    blk_rec_t    e_blk_rec [TE];                              // the engines' whole records, for the benches and the checks
`endif
    tx_rec_t     e_tx_rec [TE];
    logic [7:0]  e_lr_d [TE];
    logic [30:0] e_cq_data [TE];
    logic [$clog2(CQ_DEPTH):0] e_cq_count [TE];
    logic [TE-1:0] e_cq_pop, e_cq_wait;
    logic [2:0]  e_pm_idx [TE];
    logic [1:0]  pm_slot [TE];                                // the colour-map slot reconstruction reads, per engine
    logic [TE-1:0]     def_rq;               // the frame's default CDFs, one copy for the engines
    logic [CDF_AW-1:0] def_row;
    logic [245:0]      def_q;
    logic              def_row_we;           // a whole row is there: its last group comes in this clock
    logic [245:0]      def_row_d;
    cdf_gather u_gather (.clk, .rst, .we(def_we), .addr(def_addr), .grp(def_grp), .d(def_data), .row_we(def_row_we), .row(def_row_d));
    cdf_def u_def (.clk, .rst, .def_we(def_row_we), .def_addr, .def_data(def_row_d), .rq(|def_rq), .row(def_row), .q(def_q));
    logic        e_start [TE];
    // each engine's deep store (ev_store) and what it offers its queue
    logic [TE-1:0] s_valid, s_ready, s_any;
    logic [1:0]  s_kind [TE];
    logic [MIW-1:0] s_sb_r [TE], s_sb_c [TE];
    brec_e_t     s_blk_e [TE];
    brec_m_t     s_blk_m [TE];
    logic [TE-1:0] s_xv, e_x_wait;
    logic [1:0]  s_xk [TE];
    logic [BREC_X-1:0] s_x [TE];
    tx_rec_t     s_tx [TE];
    logic [$clog2(EVQ_DEPTH):0] s_ev_count [TE];
    logic [$clog2(BRQ_DEPTH):0] s_br_count [TE];
    logic [$clog2(XRQ_DEPTH):0] s_x_count [TE];
    logic [TE-1:0] q_any;                                     // the engine has an event not yet consumed (store or queue)
    // queue heads
    logic [TE-1:0] h_valid;
    logic [1:0]  h_kind [TE];
    logic [MIW-1:0] h_sb_r [TE], h_sb_c [TE];
    blk_rec_t    h_blk [TE];
    tx_rec_t     h_tx [TE], h_n2_tx [TE];
    logic [TE-1:0] h_n2_valid;
    logic [$clog2(NBQ)-1:0] h_n2_slot [TE];
    logic [TE-1:0] h_pop;
    logic [$clog2(NBQ)-1:0] h_slot [TE], h_nb_slot [TE];
    logic [TE-1:0] h_taken, h_nb_valid, h_nb_at_head, h_nb_pop, h_nb_sb, h_nb_sb_ack, h_sb_early;
    logic [MIW-1:0] h_nb_sb_r [TE], h_nb_sb_c [TE];
    blk_rec_t    h_nb_blk [TE];
    logic [NL-1:0] mask;                                      // the lanes of this tile row (eng_mask, or lane 0)
    logic [TE-1:0] mask_e;                                    // the engines with one
    assign mask = (NL == 1 || eng_mask == '0) ? NL'(1) : eng_mask;
    always_comb for (int e = 0; e < TE; e++) mask_e[e] = |mask[TPE * e +: TPE];
    logic [MIW-1:0] l_cs [NL], l_ce [NL];                     // each lane's columns
    // Bands of the motion field and the segment map: band k = MI rows 16k .. 16k+15 (64 pixels). An engine starts a
    // superblock row when the band of that row (128-pixel superblocks: the two bands) is in. The stores keep four bands,
    // band k in the slot of band k - 4: the next band may be filled while it is less than four above the lowest band a busy engine of
    // the tile row is in. (An engine waits for a band at most one above its own, so never for one that waits for it.)
    // The hold ends for good when the projection says it has done its last band: the number of bands is the
    // projection's alone (it was computed here a second time from the header of the tile, and a header that differed
    // from the one the load ran with left the last tile row waiting for ever: BUG-11, 2026-11-19).
    logic [MIW-4:0] mf_low, mf_low_c;
    logic           mf_any;
    always_comb begin
        mf_low_c = '1; mf_any = 1'b0;
        for (int e = 0; e < TE; e++) begin
            logic [MIW-4:0] b;
            b = (MIW-3)'(e_sb_r[e] >> 4);
            e_sb_hold[e] = band_en && ((MIW-3)'(bands_ready) < b + (hdr.sb128 ? (MIW-3)'(2) : (MIW-3)'(1))) && !bands_all;
            if (e_busy[e] && mask_e[e]) begin mf_any = 1'b1; if (b < mf_low_c) mf_low_c = b; end
        end
    end
    always_ff @(posedge clk) begin
        if (rst || ld_start) mf_low <= '0;       // (between two frames it stands at the last band: until 2026-12-31 a load without a soft reset before it ran over the bands the first tiles need)
        else if (mf_any) mf_low <= mf_low_c;
    end
    assign band_lim = mf_low + (MIW-3)'(4);
    for (genvar e = 0; e < TE; e++) begin : g_e
        // The engine's column range from the host registers, through a register of its own (timing, K60-163,
        // 2026-12-03): eng_mask_r (dec_host, fan-out 156 over four engines) -> the mux -> u_ctx's availability ->
        // the CDF address was a 23-level path that missed 90 MHz by 0.006 ns in k4b590 and is near-critical in
        // the other 90 MHz images; the 1.4 ns net from dec_host was its largest wire. eng_mask and col_start / col_end
        // are AXI-Lite registers: two writes are at least two clocks apart (do_write needs bvalid low and a fresh
        // aw), so the tile start that follows them comes at least two clocks after the last one, and a one-clock copy
        // has the new value before any engine starts. KEEP: one copy per engine, placed by its engine.
        (* KEEP = "true" *) logic           use_cols_q;
        logic [TPE*MIW-1:0] col_start_q, col_end_q;
        always_ff @(posedge clk) begin
            use_cols_q  <= (NL > 1) && (eng_mask != '0);
            col_start_q <= col_start[e * TPE * MIW +: TPE * MIW];
            col_end_q   <= col_end[e * TPE * MIW +: TPE * MIW];
        end
        always_comb begin
            hdr_e[e] = hdr_c[e];
            if (use_cols_q) begin
                hdr_e[e].mi_col_start = col_start_q[0 +: MIW];
                hdr_e[e].mi_col_end   = col_end_q[0 +: MIW];
            end
        end
        assign l_cs[TPE * e] = hdr_e[e].mi_col_start;
        assign l_ce[TPE * e] = hdr_e[e].mi_col_end;
        // the engine's second tile (TPE = 2): there is one, its columns, and whether the event the deep store offers is a
        // superblock start of it (its columns lie to the right of the first tile's)
        logic           two;
        logic [MIW-1:0] cs_b, ce_b;
        logic           s_tile;
        if (TPE > 1) begin : g_b
            always_ff @(posedge clk) two <= mask[TPE * e + TPE - 1];         // with the columns' registers: settled before any tile start
            assign cs_b = col_start_q[(TPE - 1) * MIW +: MIW];
            assign ce_b = col_end_q[(TPE - 1) * MIW +: MIW];
            assign s_tile = two && (s_sb_c[e] >= cs_b);
            assign l_cs[TPE * e + TPE - 1] = cs_b;
            assign l_ce[TPE * e + TPE - 1] = ce_b;
        end else begin : g_a
            assign two = 1'b0; assign cs_b = '0; assign ce_b = '0; assign s_tile = 1'b0;
        end
        assign e_start[e] = tile_start && mask_e[e];
        tile_syntax #(.ML2C(ML2C), .MFL2R(MFL2R), .MFL2C(MFL2C), .SPL2R(SPL2R), .SPL2W(SPL2W), .CQ_DEPTH(CQ_DEPTH), .TPE(TPE)) u_ts (
            .clk, .rst(rst_e[e]), .hdr(hdr_e[e]), .ihdr(ihdr_c[e]),
            .two, .col_start_b(cs_b), .col_end_b(ce_b), .in_data(in_data[e * TPE * 8 +: TPE * 8]), .in_valid(in_valid[e * TPE +: TPE]), .in_ready(in_ready[e * TPE +: TPE]), .in_eos(in_eos[e * TPE +: TPE]),
            .def_rq(def_rq[e]), .def_row, .def_q, .rb_en(rb_en && (EW'(e) == eng_of(rb_sel))), .rb_addr, .rb_grp, .rb_tile((TPE > 1) && rb_sel[0]),
            .mf_we, .mf_wy8, .mf_wx8, .mf_went, .mf_dst_dist(mf_dst_dist[e]), .sp_we, .sp_wrow, .sp_wwc, .sp_wdata,
            .tile_start(e_start[e]), .tile_busy(e_busy[e]), .tile_done(e_done[e]), .err_pad(e_pad[e]), .err_golomb(e_golomb[e]), .err_ibc(e_ibc[e]),
            .sb_hold(e_sb_hold[e]), .sb_start_o(e_sb_start[e]), .sb_r_o(e_sb_r[e]), .sb_c_o(e_sb_c[e]), .blk_info(e_blk_info[e]), .blk_done(e_blk_done[e]), .rec_w(e_rec_w[e]),
            .tx_done(e_tx_done[e]), .tx_rec(e_tx_rec[e]), .tx_ack(e_tx_ack[e]), .lr_v(e_lr_v[e]), .lr_d(e_lr_d[e]),
            .cq_pop(e_cq_pop[e]), .cq_data(e_cq_data[e]), .cq_count(e_cq_count[e]), .cq_wait(e_cq_wait[e]),
            .pal_hold(e_pal_hold[e]), .blk_ack(e_blk_ack[e]), .pm_slot(pm_slot[e]), .pm_plane, .pm_x, .pm_y, .pm_idx(e_pm_idx[e]));
        ev_store #(.EVQ_DEPTH(EVQ_DEPTH), .BRQ_DEPTH(BRQ_DEPTH), .XRQ_DEPTH(XRQ_DEPTH)) u_es (
                      .clk, .rst, .flush(e_start[e]), .sb_start(e_sb_start[e]), .sb_r(e_sb_r[e]), .sb_c(e_sb_c[e]),
                      .blk_info(e_blk_info[e]), .rec_w(e_rec_w[e]), .tx_done(e_tx_done[e]), .tx_rec(e_tx_rec[e]), .tx_ack(e_tx_ack[e]), .x_wait(e_x_wait[e]),
                      .out_valid(s_valid[e]), .out_kind(s_kind[e]), .out_sb_r(s_sb_r[e]), .out_sb_c(s_sb_c[e]), .out_blk_e(s_blk_e[e]), .out_blk_m(s_blk_m[e]), .out_xv(s_xv[e]), .out_xk(s_xk[e]), .out_x(s_x[e]), .out_tx(s_tx[e]),
                      .out_ready(s_ready[e]), .any(s_any[e]), .ev_count(s_ev_count[e]), .br_count(s_br_count[e]), .x_count(s_x_count[e]));
        brec_m_t mw;                                         // the main word, with e_blk_info
        assign mw = brec_m_t'(e_rec_w[e][$bits(brec_m_t)-1:0]);
        assign e_pal[e] = !mw.is_inter && !mw.intrabc && ((mw.k.i.pal_y != 4'd0) || (mw.k.i.pal_uv != 4'd0));
`ifndef SYNTHESIS
        assign e_blk_rec[e] = u_ts.blk_rec;
        // what reconstruction takes is the engine's record (but for the fields that stay there), record by record. By kind: records, and
        // with 0 .. 4 extension words
        blk_rec_t bk [$]; int kd [6], kx [5];
        initial begin for (int i = 0; i < 6; i++) kd[i] = 0; for (int i = 0; i < 5; i++) kx[i] = 0; end
        always_ff @(posedge clk) begin
            if (rst || e_start[e]) bk.delete();
            else begin
                // a record is taken early (nb_pop) or as the head, with its event
                if (h_pop[e] && h_kind[e] == 2'd1 && !h_taken[e] && !(h_nb_valid[e] && h_nb_at_head[e])) $fatal(1, "tile_engines: engine %0d: a record popped at the head that is not the one offered", e);
                if (h_nb_pop[e] || (h_pop[e] && h_kind[e] == 2'd1 && !h_taken[e])) begin
                    automatic blk_rec_t a, b = h_nb_blk[e];
                    automatic int n;
                    automatic logic ob;
                    if (bk.size() == 0) $fatal(1, "tile_engines: engine %0d: a record taken that the engine has not sent", e);
                    a = bk.pop_front(); n = int'(brec_xn(a)); ob = a.is_inter && !a.intrabc && a.motion_mode == 2'd1;
                    a.lossless = 1'b0; a.txsz = '0; a.skip_mode = 1'b0; a.comp_group_idx = 1'b0; a.compound_idx = 1'b0;
                    for (int i = 0; i < $bits(rec_sh_t); i++) if (i / BREC_X >= n && !(ob && (i % BREC_X == 0 || i % BREC_X == 51))) begin a.sh[i] = 1'b0; b.sh[i] = 1'b0; end
                    if (a != b) $fatal(1, "tile_engines: engine %0d: the record taken, block (%0d,%0d) size %0d, is not the engine's: differing bits %h", e, a.r, a.c, a.bsize, a ^ b);
                end
                if (e_blk_info[e]) begin
                    automatic blk_rec_t a = e_blk_rec[e];
                    bk.push_back(a);
                    kx[int'(brec_xn(a))] <= kx[int'(brec_xn(a))] + 1;
                    if (a.intrabc) kd[1] <= kd[1] + 1;
                    else if (!a.is_inter) begin if (a.pal_y != 0 || a.pal_uv != 0) kd[0] <= kd[0] + 1; end
                    else if (a.motion_mode == 2'd1) kd[2] <= kd[2] + 1;
                    else if (a.motion_mode == 2'd2) kd[3] <= kd[3] + 1;
                    else if (brec_xn(a) != 3'd0) kd[4] <= kd[4] + 1;
                    else kd[5] <= kd[5] + 1;
                end
            end
        end
`endif
        assign q_any[e] = h_valid[e] || s_any[e];
        rec_fifo #(.NBQ(NBQ)) u_q (.clk, .rst, .flush(e_start[e]), .in_valid(s_valid[e]), .in_kind(s_kind[e]), .in_tile(s_tile), .in_sb_r(s_sb_r[e]), .in_sb_c(s_sb_c[e]),
                      .in_blk_e(s_blk_e[e]), .in_blk_m(s_blk_m[e]), .in_xv(s_xv[e]), .in_xk(s_xk[e]), .in_x(s_x[e]), .in_tx(s_tx[e]), .in_ready(s_ready[e]),
                      .ev_valid(h_valid[e]), .ev_kind(h_kind[e]), .ev_sb_r(h_sb_r[e]), .ev_sb_c(h_sb_c[e]), .ev_blk(h_blk[e]), .ev_tx(h_tx[e]),
                      .ev_pop(h_pop[e]), .ev_slot(h_slot[e]), .ev_taken(h_taken[e]),
                      .n2_valid(h_n2_valid[e]), .n2_tx(h_n2_tx[e]), .n2_slot(h_n2_slot[e]),
                      .nb_valid(h_nb_valid[e]), .nb_blk(h_nb_blk[e]), .nb_slot(h_nb_slot[e]), .nb_at_head(h_nb_at_head[e]), .nb_pop(h_nb_pop[e]),
                      .nb_sb(h_nb_sb[e]), .nb_sb_r(h_nb_sb_r[e]), .nb_sb_c(h_nb_sb_c[e]), .nb_sb_ack(h_nb_sb_ack[e]), .ev_sb_early(h_sb_early[e]));
    end
    assign rb_data  = e_rec_w[eng_of(rb_sel)][63:0];       // over the block record's wires
`ifndef SYNTHESIS
    // the host's order (dec_host): no row is written while an engine copies them, none read back from an engine at work
    logic [TE-1:0] rb_ck1, rb_ck2;
    always_ff @(posedge clk) if (rst) begin rb_ck1 <= '0; rb_ck2 <= '0; end else begin
        if (def_we && |def_rq) $fatal(1, "tile_engines: default CDF row %0d written while an engine copies the rows", def_addr);
        if (rb_en && e_busy[eng_of(rb_sel)]) $fatal(1, "tile_engines: CDF row %0d read back from engine %0d, which is decoding", rb_addr, eng_of(rb_sel));
        // the read-back's data comes over the block record's wires: none is offered from the request to the data
        rb_ck1 <= rb_en ? TE'(1) << eng_of(rb_sel) : '0; rb_ck2 <= rb_ck1;
        if (|(((rb_en ? TE'(1) << eng_of(rb_sel) : '0) | rb_ck1 | rb_ck2) & e_blk_info)) $fatal(1, "tile_engines: a block record from an engine whose CDF rows are read back");
        if (|rb_ck2 && rb_ck2 != TE'(1) << eng_of(rb_sel)) $fatal(1, "tile_engines: the engine read back changes before its data is there");
    end
`endif

    // ---------------------------------------------------------------- the arbiter: raster order per superblock row
    logic [LW-1:0]  cur;                                      // the lane that feeds reconstruction
    logic [LW-1:0]  pos;                                      // its place from the left (lane_order)
    logic [EW-1:0]  cur_e;                                    // its engine, whose queue is read
    assign cur_e = eng_of(cur);
    logic [TE-1:0]  done_lvl;                                 // engine finished its tile (its queue may still hold events)
    logic [TE-1:0]  exhausted;                                // finished and drained (its store and its queue)
    logic           row_valid;
    logic [MIW-1:0] cur_row;                                  // superblock row (in MI rows, superblock aligned) being reconstructed
    logic [4:0]     sb_shift;
    logic           new_row, new_col, advance, all_done;
    logic [LW-1:0]  nxt, nxt_pos;
    logic [NL*LW-1:0] order_q;                                // lane_order through a register, as the columns (g_e): static while a tile row runs
    logic [NL*LW-1:0] order_id;
    always_comb for (int p = 0; p < NL; p++) order_id[LW * p +: LW] = LW'(p);
    always_ff @(posedge clk) order_q <= (lane_order == '0) ? order_id : lane_order;
    logic           wrap;
    assign sb_shift = hdr.sb128 ? 5'd5 : 5'd4;
    assign exhausted = done_lvl & ~q_any;
    assign all_done = &(exhausted | ~mask_e);
    // the head of the current queue: a superblock start for a later row ends this engine's share of the row
    assign new_row = h_valid[cur_e] && (h_kind[cur_e] == 2'd2) && row_valid && ((h_sb_r[cur_e] >> sb_shift) != (cur_row >> sb_shift));
    // ... and so does one of the same row past the lane's last column (TPE = 2): the engine's other tile, whose turn comes
    // when every lane between the two has had its row. Without this rule a pair of columns that are not neighbours would be
    // taken in one go; and at the last row it is the only end the lower tile has, the engine being exhausted after both.
    // (rc_col_end is cur's: the register below. An engine's second tile is followed only by the next row's first.)
    assign new_col = (TPE > 1) && h_valid[cur_e] && (h_kind[cur_e] == 2'd2) && row_valid && (h_sb_c[cur_e] >= rc_col_end);
    // the next lane from the left whose engine still has work (wrapping past the last lane = a new row begins; the only
    // lane left finds itself again, with wrap set). Exhausted is the engine's: the tiles of a tile row all have the same rows,
    // so when an engine has drained, both its lanes have had their last row.
    logic found;
    always_comb begin
        nxt = cur; nxt_pos = pos; wrap = 1'b0; found = 1'b0;
        for (int k = 1; k <= NL; k++) begin
            int p; logic [LW-1:0] l;
            p = (int'(pos) + k) % NL;
            l = order_q[LW * p +: LW];
            if (!found && mask[l] && !exhausted[eng_of(l)]) begin found = 1'b1; nxt = l; nxt_pos = LW'(p); wrap = (p <= int'(pos)); end
        end
    end
    logic pop_q;                                              // a pop last cycle: reconstruction's busy may follow it a cycle later
    always_ff @(posedge clk) pop_q <= !rst && ev_valid && ev_pop;
    // (reconstruction idle, and no pop last cycle: no transform block is in progress, so no block's entries are half
    // popped from the current engine's coefficient store when the read port moves to another engine)
    logic adv_early;
`ifdef SYNTHESIS
    assign adv_early = 1'b0;
`else
    int f1_fault; initial if (!$value$plusargs("f1_fault=%d", f1_fault)) f1_fault = 0;
    assign adv_early = (f1_fault == 8);                       // a planted fault (dec_top's check of the row starts): the next row does not wait for the predictions of the one before
`endif
    assign advance = (NL > 1) && (new_row || new_col || (exhausted[cur_e] && !all_done)) && (!rc_busy || adv_early) && !pop_q && found;
    // cur's next value (also the column bounds' register below)
    logic [LW-1:0]  cur_nx, pos_nx;
    always_comb begin
        cur_nx = cur; pos_nx = pos;
        if (rst) begin cur_nx = '0; pos_nx = '0; end
        else if (tile_start) begin
            cur_nx = '0; pos_nx = '0;
            for (int p = NL - 1; p >= 0; p--)                                     // the leftmost lane of the mask
                if (mask[order_q[LW * p +: LW]]) begin cur_nx = order_q[LW * p +: LW]; pos_nx = LW'(p); end
        end else if (advance) begin cur_nx = nxt; pos_nx = nxt_pos; end
    end
    always_ff @(posedge clk) begin
        cur <= cur_nx; pos <= pos_nx;
        if (rst) begin done_lvl <= '0; row_valid <= 1'b0; cur_row <= '0; end
        else begin
            if (tile_start) begin
                done_lvl <= '0; row_valid <= 1'b0;
            end else begin
                done_lvl <= done_lvl | e_done;
                if (advance) begin
                    if (wrap) row_valid <= 1'b0;                                 // the next head's superblock start sets the row
                end else if (ev_valid && ev_pop && (ev_kind == 2'd2) && !row_valid) begin
                    row_valid <= 1'b1; cur_row <= ev_sb_r;
                end
            end
        end
    end
`ifndef SYNTHESIS
    // the arbiter's trace, flushed line by line into te_trace.txt (stdout is lost when a run is killed)
    int te_fd;
    int ph_clk [TE], ev_max [TE], br_max [TE], cq_max [TE], ev_full [TE], br_full [TE], tx_wait [TE], x_max [TE], x_wait [TE], x_wait_all [TE];
    initial for (int e = 0; e < TE; e++) x_wait_all[e] = 0;
    logic te_stats;                                           // +te_stats: the tile-row lines on stdout too
    initial te_stats = $test$plusargs("te_stats") != 0;
    initial te_fd = $fopen("te_trace.txt", "w");
    always_ff @(posedge clk) begin
        if (tile_start) begin $fdisplay(te_fd, "t=%0t tile_start mask %b hdr rows %0d..%0d cols %0d..%0d | lane 0 / 1 cols %0d..%0d / %0d..%0d", $time, mask, hdr.mi_row_start, hdr.mi_row_end, hdr.mi_col_start, hdr.mi_col_end, col_start[0 +: MIW], col_end[0 +: MIW], col_start[(NL > 1 ? MIW : 0) +: MIW], col_end[(NL > 1 ? MIW : 0) +: MIW]); $fflush(te_fd); end
        if (advance) begin $fdisplay(te_fd, "t=%0t advance cur %0d -> %0d wrap %0d (new_row %0d new_col %0d exhausted %b h_valid %b done_lvl %b)", $time, cur, nxt, wrap, new_row, new_col, exhausted, h_valid, done_lvl); $fflush(te_fd); end
        for (int e = 0; e < TE; e++) if (e_done[e]) begin $fdisplay(te_fd, "t=%0t engine %0d done (queue valid %0d)", $time, e, h_valid[e]); $fflush(te_fd); end
        if (tile_done) begin $fdisplay(te_fd, "t=%0t tile_done", $time); $fflush(te_fd); end
        // per engine and tile row: clocks on a palette block (pal_hold), each store's largest fill and depth, clocks
        // the event / block-record memory was full, clocks a transform record waited for the deep store
        for (int e = 0; e < TE; e++) begin
            if (tile_start) begin ph_clk[e] <= 0; ev_max[e] <= 0; br_max[e] <= 0; cq_max[e] <= 0; ev_full[e] <= 0; br_full[e] <= 0; tx_wait[e] <= 0; x_max[e] <= 0; x_wait[e] <= 0; end
            else begin
                if (e_pal_hold[e]) ph_clk[e] <= ph_clk[e] + 1;
                if (int'(s_ev_count[e]) > ev_max[e]) ev_max[e] <= int'(s_ev_count[e]);
                if (int'(s_br_count[e]) > br_max[e]) br_max[e] <= int'(s_br_count[e]);
                if (int'(e_cq_count[e]) > cq_max[e]) cq_max[e] <= int'(e_cq_count[e]);
                if (int'(s_ev_count[e]) == EVQ_DEPTH) ev_full[e] <= ev_full[e] + 1;
                if (int'(s_br_count[e]) == BRQ_DEPTH) br_full[e] <= br_full[e] + 1;
                if (e_tx_done[e] && !e_tx_ack[e]) tx_wait[e] <= tx_wait[e] + 1;
                if (int'(s_x_count[e]) > x_max[e]) x_max[e] <= int'(s_x_count[e]);
                if (e_x_wait[e]) begin x_wait[e] <= x_wait[e] + 1; x_wait_all[e] <= x_wait_all[e] + 1; end
            end
            if (tile_done) begin
                string l;
                l = $sformatf("t=%0t e%0d tile row: pal_hold %0d clocks, most held: events %0d of %0d, block records %0d of %0d, extension words %0d of %0d, coefficients %0d of %0d; clocks full: events %0d, block records %0d; transform record waiting for the store %0d clocks, of them for the extension %0d",
                              $time, e, ph_clk[e], ev_max[e], EVQ_DEPTH, br_max[e], BRQ_DEPTH, x_max[e], XRQ_DEPTH, cq_max[e], CQ_DEPTH, ev_full[e], br_full[e], tx_wait[e], x_wait[e]);
                $fdisplay(te_fd, "%s", l); $fflush(te_fd);
                if (te_stats && mask_e[e]) $display("[te] %s", l);
            end
        end
        if (ev_valid && ev_pop && ev_kind == 2'd2) begin $fdisplay(te_fd, "t=%0t pop SB row %0d col %0d from lane %0d", $time, ev_sb_r, ev_sb_c, cur); $fflush(te_fd); end
    end
    generate for (genvar e = 0; e < TE; e++) begin : g_xl
        final $display("[rec] engine %0d: records palette %0d, block copy %0d, OBMC %0d, warp %0d, chroma units %0d, plain inter %0d; with 0 .. 4 extension words %0d / %0d / %0d / %0d / %0d; %0d clocks a transform record waited for the extension",
                       e, g_e[e].kd[0], g_e[e].kd[1], g_e[e].kd[2], g_e[e].kd[3], g_e[e].kd[4], g_e[e].kd[5], g_e[e].kx[0], g_e[e].kx[1], g_e[e].kx[2], g_e[e].kx[3], g_e[e].kx[4], x_wait_all[e]);
    end endgenerate
    // The hand-off wait (K60-179): the arbiter leaves a lane when it sees what follows the lane's row in the queue. A
    // clock counts when reconstruction is still and the current engine has nothing for it, in the run of such clocks that
    // ends with the hand-off itself (a pop or a busy clock starts the run anew, so gaps inside a row are not in it).
    // ho_ready: those of the clocks in which the lane the arbiter went to had an event waiting, the only ones a mark at the
    // end of the row could win.
    int ho_run, ho_run_rdy [NL];
    int ho_n, ho_wait, ho_max, ho_ready, ho_ready_max;        // this tile row's hand-offs, their waits, those with the next lane ready
    always_ff @(posedge clk) begin
        if (rst || tile_start || advance || rc_busy || pop_q || (ev_valid && ev_pop)) begin ho_run <= 0; for (int l = 0; l < NL; l++) ho_run_rdy[l] <= 0; end
        else if (!h_valid[cur_e] && !exhausted[cur_e]) begin
            ho_run <= ho_run + 1;
            for (int l = 0; l < NL; l++) if (h_valid[eng_of(LW'(l))]) ho_run_rdy[l] <= ho_run_rdy[l] + 1;
        end
        if (rst || tile_start) begin ho_n <= 0; ho_wait <= 0; ho_max <= 0; ho_ready <= 0; ho_ready_max <= 0; end
        else if (advance) begin
            ho_n <= ho_n + 1; ho_wait <= ho_wait + ho_run; ho_ready <= ho_ready + ho_run_rdy[nxt];
            if (ho_run > ho_max) ho_max <= ho_run;
            if (ho_run_rdy[nxt] > ho_ready_max) ho_ready_max <= ho_run_rdy[nxt];
        end
        if (tile_done) begin
            string l;
            l = $sformatf("t=%0t hand-offs %0d: waited %0d clocks (longest %0d), %0d of them with the next lane's event ready (longest %0d)", $time, ho_n, ho_wait, ho_max, ho_ready, ho_ready_max);
            $fdisplay(te_fd, "%s", l); $fflush(te_fd);
            if (te_stats) $display("[te] %s", l);
        end
    end
    // what the arbiter rests on: the host's order goes from left to right and has every lane, a second tile comes with a
    // first one to its left; and every superblock reconstruction gets is the current lane's
    logic ck_v; logic [MIW-1:0] ck_r, ck_c;
    always_ff @(posedge clk) if (!rst) begin
        if (NL > 1 && tile_start && eng_mask != '0) begin
            logic [NL-1:0] seen; int last;
            seen = '0; last = -1;
            for (int p = 0; p < NL; p++) begin
                logic [LW-1:0] l;
                l = order_q[LW * p +: LW];
                if (mask[l]) begin
                    if (seen[l] || int'(l_cs[l]) <= last) $fatal(1, "tile_engines: lane_order %h position %0d: lane %0d, column %0d, twice or not to the right of the one before", order_q, p, l, l_cs[l]);
                    seen[l] = 1'b1; last = int'(l_cs[l]);
                end
            end
            if (seen != mask) $fatal(1, "tile_engines: lane_order %h leaves out a lane of %b", order_q, mask);
            for (int e = 0; e < TE; e++) if (TPE > 1 && mask[TPE * e + TPE - 1] && (!mask[TPE * e] || l_cs[TPE * e] >= l_cs[TPE * e + TPE - 1]))
                $fatal(1, "tile_engines: engine %0d has a second tile without a first one to its left", e);
        end
        if (ev_valid && ev_pop && ev_kind == 2'd2 && (ev_sb_c < rc_col_start || ev_sb_c >= rc_col_end))
            $fatal(1, "tile_engines: superblock column %0d popped from lane %0d, columns %0d..%0d", ev_sb_c, cur, rc_col_start, rc_col_end);
        // and so is every block taken early (rec_fifo's look-ahead stops at a change of tile)
        if (nb_valid && nb_pop && (nb_blk.c < rc_col_start || nb_blk.c >= rc_col_end))
            $fatal(1, "tile_engines: block column %0d taken early from lane %0d, columns %0d..%0d", nb_blk.c, cur, rc_col_start, rc_col_end);
        // raster order in the superblock row. The pictures do not show a wrong one (tiles do not see each other before the
        // filters, which wait for the whole row: a build that walked the lanes as numbered passed, 2026-12-24)
        if (tile_start) ck_v <= 1'b0;
        else if (ev_valid && ev_pop && ev_kind == 2'd2) begin
            ck_v <= 1'b1; ck_r <= ev_sb_r; ck_c <= ev_sb_c;
            if (ck_v && !(ev_sb_r > ck_r || (ev_sb_r == ck_r && ev_sb_c > ck_c))) $fatal(1, "tile_engines: superblock (%0d, %0d) popped after (%0d, %0d)", ev_sb_r, ev_sb_c, ck_r, ck_c);
        end
    end
    initial if (TPE != 1 && TPE != 2) $fatal(1, "tile_engines: TPE %0d: 1 or 2", TPE);
    // heartbeat every 2^18 cycles while a tile row is in progress: the arbiter's view, for a twin that stalls silently
    int te_hb; logic te_active;                               // active: tile_start seen, tile_done not yet (engines may be idle with queued events)
    always_ff @(posedge clk) begin
        te_hb <= (rst || tile_start) ? 0 : te_hb + 1;
        if (rst || tile_done) te_active <= 1'b0; else if (tile_start) te_active <= 1'b1;
        if (te_active && te_hb[17:0] == 18'd0) begin
            $fdisplay(te_fd, "t=%0t hb: cur %0d mask %b h_valid %b head kind %0d sb_r %0d sb_c %0d | cur_row %0d row_valid %0d new_row %0d new_col %0d exhausted %b done_lvl %b | rc_busy %0d cq %0d pop_q %0d found %0d nxt %0d wrap %0d advance %0d | ev_valid %0d ev_pop %0d e_busy %b in_ready %b in_valid %b",
                      $time, cur, mask, h_valid, h_kind[cur_e], h_sb_r[cur_e], h_sb_c[cur_e], cur_row, row_valid, new_row, new_col, exhausted, done_lvl,
                      rc_busy, e_cq_count[cur_e], pop_q, found, nxt, wrap, advance, ev_valid, ev_pop, e_busy, in_ready, in_valid);
            $fflush(te_fd);
        end
    end
    // each engine's own heartbeat on the same beat: its syntax state machines, its event queue fill and its byte
    // interface, for a twin that stalls with both engines busy (2026-10-28: test10299 frame 1, engine 0 hungry with all
    // its bytes pushed, engine 1's FIFO full and its queue unserved)
    for (genvar e = 0; e < TE; e++) begin : g_ehb
        always_ff @(posedge clk)
            if (te_active && te_hb[17:0] == 18'd0) begin
                $fdisplay(te_fd, "t=%0t e%0d: ts_st %0d blk_st %0d q_count %0d store %0d ev %0d blk busy %0d in_ready %b in_valid %b in_eos %b done %0d pal_hold %0d",
                          $time, e, g_e[e].u_ts.st, g_e[e].u_ts.u_blk.st, g_e[e].u_q.count, s_ev_count[e], s_br_count[e], e_busy[e], in_ready[e * TPE +: TPE], in_valid[e * TPE +: TPE], in_eos[e * TPE +: TPE], e_done[e], e_pal_hold[e]);
                $fflush(te_fd);
            end
    end
`endif
    // the head presented to reconstruction: never the next row's superblock start of an engine still waiting its turn
    // +te_slow=<n> (simulation): the head looks empty for n clocks after every pop, so that reconstruction falls behind
    // and the stores behind it fill, which small streams never do (the colour-map slots, K60-213)
    logic slow;
`ifndef SYNTHESIS
    int slow_n, slow_c;
    initial if (!$value$plusargs("te_slow=%d", slow_n)) slow_n = 0;
    always_ff @(posedge clk) slow_c <= rst ? 0 : (ev_valid && ev_pop) ? slow_n : (slow_c > 0) ? slow_c - 1 : 0;
    assign slow = (slow_c > 0);
`else
    assign slow = 1'b0;
`endif
    assign ev_valid = h_valid[cur_e] && !(NL > 1 && (new_row || new_col || exhausted[cur_e])) && !slow;
    assign ev_kind  = h_kind[cur_e];
    assign ev_sb_r  = h_sb_r[cur_e];
    assign ev_sb_c  = h_sb_c[cur_e];
    assign ev_blk   = h_blk[cur_e];
    assign ev_tx    = h_tx[cur_e];
    assign ev_slot  = h_slot[cur_e];
    assign ev_taken = h_taken[cur_e];
    assign nb_valid = h_nb_valid[cur_e] && !(NL > 1 && (new_row || new_col || exhausted[cur_e])) && !slow;
    assign n2_valid = h_n2_valid[cur_e] && !slow;             // the head is a transform event: no engine is left there
    assign n2_tx    = h_n2_tx[cur_e];
    assign n2_slot  = h_n2_slot[cur_e];
    assign nb_blk   = h_nb_blk[cur_e];
    assign nb_slot  = h_nb_slot[cur_e];
    assign nb_at_head = h_nb_at_head[cur_e];
    assign nb_sb = h_nb_sb[cur_e] && nb_valid;
    assign nb_sb_r = h_nb_sb_r[cur_e];
    assign nb_sb_c = h_nb_sb_c[cur_e];
    assign ev_sb_early = h_sb_early[cur_e];
    always_comb begin
        h_pop = '0; h_pop[cur_e] = ev_pop && ev_valid;
        h_nb_pop = '0; h_nb_pop[cur_e] = nb_pop && nb_valid;
        h_nb_sb_ack = '0; h_nb_sb_ack[cur_e] = nb_sb_ack && nb_sb;
        e_cq_pop = '0; e_cq_pop[cur_e] = cq_pop;
    end
    assign cq_data  = e_cq_data[cur_e];
    assign cq_wait  = e_cq_wait[cur_e];
    // The column bounds of the lane feeding reconstruction, registered from cur's next value (timing, K60-163,
    // 2026-12-03): cur (fan-out 194) -> the 4:1 select of hdr_e -> recon_top's is_inside -> fb_x -> u_rs wx_r was
    // 13 to 14 levels with a 4.1 ns wire, -0.055 ns in u200-sfp100-a2b2789 and 0.090 in sfp90. Equal to
    // l_cs / l_ce[cur] in every cycle in which cur changes; after a host write of the header or of the engine columns it
    // follows one clock later, and the tile start comes at least three clocks after such a write (see g_e above).
    always_ff @(posedge clk) begin
        rc_col_start <= l_cs[cur_nx];
        rc_col_end   <= l_ce[cur_nx];
    end
    // Colour-map slots (K60-213): pal_syntax keeps the maps of an engine's last four palette blocks, written in turn. Per
    // engine: pm_made = palette block records pushed, pm_seen = palette block records popped at the head, pm_rel = slots
    // free again (all counted from the tile start, modulo 8). Reconstruction loads a transform record in the clock it
    // pops it and works on one at a time, so at such a pop every earlier block is painted: the slots before the popped
    // record's block are free, and that block's slot is the one to read until the next pop. An engine passes a palette
    // block once a slot is free for the next one. (Until 2026-12-22 there was one map, held until the engine's store had
    // drained and reconstruction was idle; test7218 frame 10 and test8334 frame 3 catch a map overwritten too early.)
    logic [2:0] pm_made [TE], pm_seen [TE], pm_rel [TE];
    logic       pm_hpal [TE];                                 // the block whose records are at the head has a palette
    always_ff @(posedge clk) begin
        for (int e = 0; e < TE; e++) begin
            if (rst || e_start[e]) begin
                pm_made[e] <= '0; pm_seen[e] <= '0; pm_rel[e] <= '0; pm_hpal[e] <= 1'b0; pm_slot[e] <= '0;
            end else begin
                if (e_blk_info[e] && e_pal[e]) pm_made[e] <= pm_made[e] + 3'd1;
                if (h_pop[e] && h_kind[e] == 2'd1) begin
                    pm_hpal[e] <= (h_blk[e].pal_y != 4'd0) || (h_blk[e].pal_uv != 4'd0);
                    if (h_blk[e].pal_y != 4'd0 || h_blk[e].pal_uv != 4'd0) pm_seen[e] <= pm_seen[e] + 3'd1;
                end
                if (h_pop[e] && h_kind[e] == 2'd0) begin
                    pm_rel[e] <= pm_seen[e] - 3'(pm_hpal[e]);
                    pm_slot[e] <= 2'(pm_seen[e] - 3'd1);
                end
            end
        end
    end
    always_comb for (int e = 0; e < TE; e++) e_blk_ack[e] = e_pal_hold[e] && (3'(pm_made[e] - pm_rel[e]) < 3'd4);
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst) for (int e = 0; e < TE; e++)
        if (3'(pm_made[e] - pm_rel[e]) > 3'd4) $fatal(1, "tile_engines: engine %0d has %0d colour maps in use, four slots", e, 3'(pm_made[e] - pm_rel[e]));
`endif
    assign pm_idx   = e_pm_idx[cur_e];
    assign tx_done  = e_tx_done[cur_e];
    assign tx_ack   = e_tx_ack[cur_e];
    assign tile_busy = |(e_busy & mask_e);
    always_ff @(posedge clk) err_pad <= !rst && |e_pad;
    assign err_golomb = |(e_golomb & mask_e); assign err_ibc = |(e_ibc & mask_e);
    // Which side sets the pace, and what late bytes cost (pace_cnt, K60-230 / K60-232). An engine waits for room behind it
    // when a transform record or a palette block is not taken, or its coefficient store is full. It is out of bytes when
    // msac asks for one and the lane has none, before the end of the stream: msac asks from 24 bits in its window down and
    // stops at 14, so the count begins a symbol or two before the engine stands still. A band of the frame-state tables not yet in
    // (sb_hold) counts as waiting for room: the window moves with the slowest engine, and that one may stand before a full
    // store (NocturneDance-aom-ra-4x2 frame 5, four engines: 0.29 M clocks counted as an engine's own work before).
    logic [TE-1:0] pc_full, pc_hungry;
    always_comb for (int e = 0; e < TE; e++) begin
        pc_full[e]   = (e_tx_done[e] && !e_tx_ack[e]) || e_cq_wait[e] || (e_pal_hold[e] && !e_blk_ack[e]) || e_sb_hold[e];
        pc_hungry[e] = |(in_ready[TPE * e +: TPE] & ~in_valid[TPE * e +: TPE] & ~in_eos[TPE * e +: TPE]);
    end
    pace_cnt #(.TE(TE)) u_pace (.clk, .rst, .start(tile_start), .busy(e_busy & mask_e), .full(pc_full), .ext(e_x_wait), .hungry(pc_hungry), .cur(cur_e),
                                .idle(!ev_valid && !rc_busy && !exhausted[cur_e]), .sel(pace_sel), .val(pace_val));
    // tile_done: one pulse when the last engine finishes and every queue has drained (dec_top then waits for
    // reconstruction to drain as before)
    logic done_sent;
    always_ff @(posedge clk) begin
        tile_done <= 1'b0;
        if (rst || tile_start) done_sent <= 1'b0;
        else if (!done_sent && all_done && !tile_busy && (|done_lvl)) begin tile_done <= 1'b1; done_sent <= 1'b1; end
    end

    // ---------------------------------------------------------------- loop-restoration records: a byte a clock from each engine, one record out a clock
    logic [TE-1:0] lr_idle;
    lr_merge #(.TE(TE)) u_lrm (.clk, .rst, .lr_v(e_lr_v), .lr_d(e_lr_d), .lr_done, .lr_rec, .idle(lr_idle));
`ifndef SYNTHESIS
    // Nothing downstream can meet the record of an earlier unit in this one's place: a superblock's records have all left here before
    // its first block record comes, so before anything of it can be reconstructed or filtered; and none is left at a tile's start or end.
    always_ff @(posedge clk) if (!rst)
        for (int e = 0; e < TE; e++)
            if (!lr_idle[e] && (e_blk_info[e] || e_done[e] || e_start[e])) $fatal(1, "tile_engines: engine %0d: a restoration unit's record is still on its way at a block record, a tile's start or its end", e);
`endif
endmodule
