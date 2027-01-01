// Tile syntax decoder top (intra frames): decode_tile( ) = superblock raster loop + decode_partition( )
// quadtree (explicit stack) + blk_syntax per block, over a shared msac / cdf_store / symbol sequencers,
// blk_ctx neighbour storage and coef_rd. Software feeds hdr_t and the tile bytes; the block and
// transform-block records stream out (tx_done held until tx_ack), and the non-zero coefficients of the transform
// blocks wait in coef_rd's coefficient store, popped in record order through cq_pop / cq_data.
//
// The colour index maps of the last four palette blocks are kept and read through pm_* (pm_slot/pm_plane/pm_x/pm_y ->
// pm_idx, 1-cycle latency); a palette block ends in pal_hold until blk_ack says that a slot is free for the next one.
// TPE = 2 (docs/eight-columns.md, K60-179): the engine can take a second tile of the tile row, whose columns lie to the
// right of the first one's (`two`, col_start_b / col_end_b at the tile start). It decodes one superblock row of the
// first tile, the same superblock row of the second, the next row of the first ..., so that the records leave in the
// order reconstruction takes them, and `tile_done` comes once, after both. A switch (T_SB_ROW_END) costs no clock. What
// is kept per tile: the working CDFs (cdf_store), the arithmetic decoder (msac), CurrentQIndex and DeltaLF (blk_syntax),
// the loop-restoration references (lr_syntax) and the column bounds here; every memory addressed by the position in the
// frame holds both tiles, and the rest of the state ends with a superblock row (the list: docs/eight-columns.md).
//
// Intra block copy is decoded (mv_mem holds the frame's motion info for the MV stacks). Inter frames: not yet.
module tile_syntax
  import px_pkg::*;
  import cdf_map_pkg::*;
  import blk_tables_pkg::*;
  import syn_pkg::*;
#(
    parameter int ML2C = 10,                 // log2 of the frame's width in 4x4 units (mv_mem's line stores)
    parameter int MFL2R = 8,                 // log2 rows / columns of the motion field band (8x8 units; dec_top sizes the board's)
    parameter int MFL2C = 9,
    parameter int SPL2R = 9,                 // log2 rows / 16-column words of the segmentation map band
    parameter int SPL2W = 6,
    parameter int CQ_DEPTH = 16384,          // entries of the coefficient store (coef_rd)
    parameter int TPE = 1                    // tiles the engine can take in turn (1 or 2)
) (
    input  logic              clk,
    input  logic              rst,
    input  hdr_t              hdr,
    input  ihdr_t             ihdr,            // inter frame header (zero in intra frames)
    // the second tile (TPE = 2; else tied off): sampled at tile_start and stable until tile_done, as hdr is
    input  logic              two,             // there is one: the same rows as hdr's tile
    input  logic [MIW-1:0]    col_start_b, col_end_b,   // its MiColStart / MiColEnd, to the right of hdr's
    // tile bytes -> msac, each tile's on its own lane (lane 0: hdr's tile)
    input  logic [TPE*8-1:0]  in_data,
    input  logic [TPE-1:0]    in_valid,
    output logic [TPE-1:0]    in_ready,
    input  logic [TPE-1:0]    in_eos,
    // the frame's default CDFs (cdf_def, outside): cdf_store's request and the rows going round
    output logic              def_rq,
    input  logic [CDF_AW-1:0] def_row,
    input  logic [245:0]      def_q,
    // cdf read-back (host, between tiles): a group of 64 bits of an adapted working row, two clocks after rb_en (cdf_pick),
    // on rec_w[63:0]: an engine that decodes is never read back, one that is read back has no block record (K60-277)
    input  logic              rb_en,
    input  logic [CDF_AW-1:0] rb_addr,
    input  logic [1:0]        rb_grp,
    input  logic              rb_tile,         // whose working store (TPE = 2: 1 is the second tile's; else 0)
    // motion field band (spec 7.9 MotionFieldMvs): written by the projection engine, read by the MV stacks
    input  logic              mf_we,
    input  logic [MIW-2:0]    mf_wy8, mf_wx8,
    input  mf_ent_t           mf_went,
    input  logic [55:0]       mf_dst_dist,         // refToDst of the frame: stands still while a tile is decoded
    // segmentation map band (PrevSegmentIds): 16 ids per 48-bit word, written by the host / reference engine
    input  logic              sp_we,
    input  logic [MIW-1:0]    sp_wrow,
    input  logic [MIW-5:0]    sp_wwc,
    input  logic [47:0]       sp_wdata,
    // control
    input  logic              tile_start,
    output logic              tile_busy,
    output logic              tile_done,
    output logic              err_ibc,             // an intra block copy vector the specification forbids (blk_syntax): one clock
    output logic              err_pad,             // pulse: a tile took more padding than a stream may need: its bytes are too few (msac)
    output logic              err_golomb,          // a Golomb length past the limit (coef_rd): held for a few clocks at least
    // records
    input  logic              sb_hold,         // the superblock at sb_r_o may not start yet (its band of the motion field or segment map is not in)
    output logic              sb_start_o,      // superblock start (for the reconstruction stage's BlockDecoded flags)
    output logic [MIW-1:0]       sb_r_o, sb_c_o,
    output logic              blk_info,        // the block record's event part and main word are on rec_w, its extension words in the clocks after; before the block's transform blocks
    output logic              blk_done,
    output logic [BREC_1-1:0] rec_w,
    output logic              tx_done,
    output tx_rec_t           tx_rec,
    input  logic              tx_ack,
    output logic              lr_v,            // restoration units' records, 8 bits a clock (lr_send, lr_merge)
    output logic [7:0]        lr_d,
    // the coefficient store (coef_rd): a transform block's tx_rec.nnz entries, the blocks in record order
    input  logic              cq_pop,          // take the oldest entry: on cq_data in the next clock
    output logic [30:0]       cq_data,         // {position[9:0], value[20:0]}
    output logic [$clog2(CQ_DEPTH):0] cq_count,   // entries held
    output logic              cq_wait,         // a transform block waits for room in the store
    // palette colour maps: a palette block ends in pal_hold until blk_ack says a slot is free for the next (four slots,
    // used in turn from slot 0 at the tile start; tile_engines keeps the count)
    output logic              pal_hold,
    input  logic              blk_ack,
    input  logic [1:0]        pm_slot,         // the colour-map slot read
    input  logic              pm_plane,
    input  logic [5:0]        pm_x, pm_y,
    output logic [2:0]        pm_idx
);
    localparam logic [4:0] BLOCK_8X8 = 5'd3, BLOCK_128X128 = 5'd15;
    localparam logic [3:0] P_NONE = 4'd0, P_HORZ = 4'd1, P_VERT = 4'd2, P_SPLIT = 4'd3, P_HORZ_A = 4'd4, P_HORZ_B = 4'd5,
                           P_VERT_A = 4'd6, P_VERT_B = 4'd7, P_HORZ_4 = 4'd8, P_VERT_4 = 4'd9;

    // ------------------------------------------------------------------ the tile being decoded (TPE = 2: one of two)
    logic tile, two_q, tile_swap, tile_first;  // tile_swap: the clock after a switch, tile_first with it when the other tile starts
    logic tile_r, two_r, swap_r, first_r;      // their registers. With TPE = 1 the four are constants here, not left to synthesis to find
    assign tile = (TPE > 1) && tile_r; assign two_q = (TPE > 1) && two_r;
    assign tile_swap = (TPE > 1) && swap_r; assign tile_first = (TPE > 1) && first_r;
    hdr_t ht;                                  // the header with this tile's columns
    logic       m_valid, m_ready, m_eos; logic [7:0] m_data;
    if (TPE > 1) begin : g_two
        // registered, a clock behind `tile`: nothing reads the bounds in the clock after a switch (T_SB)
        logic [MIW-1:0] cs_q, ce_q;
        always_ff @(posedge clk) begin
            cs_q <= tile ? col_start_b : hdr.mi_col_start;
            ce_q <= tile ? col_end_b : hdr.mi_col_end;
        end
        always_comb begin
            ht = hdr; ht.mi_col_start = cs_q; ht.mi_col_end = ce_q;
            m_data = in_data[8 * tile +: 8]; m_valid = in_valid[tile]; m_eos = in_eos[tile];
            in_ready = '0; in_ready[tile] = m_ready;
        end
    end else begin : g_one
        // The bounds through a register here as well (K60-221): tile_engines picks them with a multiplexer, and that -> the
        // block's availability -> its CDF's address -> the store's forwarding compare was the engine's slowest path. They
        // belong to the tile and are first read in T_SB, over a thousand clocks (T_INIT's CDF copy) after the start.
        logic [MIW-1:0] cs_q, ce_q;
        always_ff @(posedge clk) begin cs_q <= hdr.mi_col_start; ce_q <= hdr.mi_col_end; end
        always_comb begin ht = hdr; ht.mi_col_start = cs_q; ht.mi_col_end = ce_q; end
        assign m_data = in_data; assign m_valid = in_valid; assign m_eos = in_eos; assign in_ready = m_ready;
        logic unused; assign unused = ^{1'b0, col_end_b};
    end

    // ------------------------------------------------------------------ shared decode resources
    logic req_valid, req_lit, req_ready, resp_valid;
    logic [1:0] req_kind; logic [3:0] req_n; logic [239:0] req_cdf; logic [5:0] req_cnt;
    logic [3:0] resp_sym; logic [239:0] resp_cdf; logic [5:0] resp_cnt;
    logic msac_init;
    msac #(.TPE(TPE)) u_msac (.clk, .rst, .in_data(m_data), .in_valid(m_valid), .in_ready(m_ready), .in_eos(m_eos), .init(msac_init), .swap(tile_swap), .cdf_update_en(!hdr.disable_cdf_update),
                 .req_valid, .req_ready, .req_kind, .req_lit, .req_n, .req_cdf, .req_cnt,
                 .resp_valid, .resp_sym, .resp_wb_valid(), .resp_rng(), .resp_cdf, .resp_cnt, .past_end(err_pad));

    logic cdf_tile;
    logic rb_v; logic [63:0] rb_q;                            // a group read back
    assign cdf_tile = (rb_en && !tile_busy) ? rb_tile : tile;
    logic rd_en, wb_we, wb_pre, cdf_init, cdf_busy; logic [CDF_AW-1:0] rd_addr, wb_addr, wb_pre_addr; logic [245:0] rd_data, rd_raw, rd_alt, wb_data; logic rd_hit;
    cdf_store #(.TPE(TPE)) u_cdf (.clk, .rst, .def_rq, .def_row, .def_q, .init(cdf_init), .two, .busy(cdf_busy), .tile(cdf_tile),
                     .rd_en, .rd_addr, .rd_data, .rd_raw, .rd_alt, .rd_hit, .wb_we, .wb_addr, .wb_data, .wb_pre, .wb_pre_addr);

    // two sequencer masters: 'c' = coef_rd, 'k' = control (partition FSM + blk_syntax)
    logic c_go, c_done, k_go, k_done, k_busy; logic [CDF_AW-1:0] c_addr, k_addr; logic [3:0] c_n, k_n, c_sym, k_sym; logic [1:0] c_kind, k_kind;
    logic [15:0] k_f; logic [245:0] k_row;
    logic c_rd_en, k_rd_en, c_wb_we, k_wb_we, c_wb_pre, k_wb_pre, c_req_valid, k_req_valid, c_req_lit;
    logic [CDF_AW-1:0] c_rd_addr, k_rd_addr, c_wb_addr, k_wb_addr, c_wb_pre_addr, k_wb_pre_addr;
    logic [245:0] c_wb_data, k_wb_data;
    logic [1:0] c_req_kind, k_req_kind; logic [3:0] c_req_n, k_req_n; logic [239:0] c_req_cdf, k_req_cdf; logic [5:0] c_req_cnt, k_req_cnt;
    logic sel_k, c_busy, c_req_raw, k_req_raw, req_raw;
    assign sel_k = k_busy || k_go;            // the CDF read, which goes out with the go. Control never issues while coef_rd has a symbol in flight (checked below)
    // msac's side is chosen by k_busy alone (K60-221): control's sequencer (LIT = 0) asks msac only from S_REQ, where it is busy, and
    // coef_rd's has nothing in flight at a control go. With k_go in it every path into a go went on into msac: the chip's
    // slowest path (376 MHz, d4ed796)

    sym_seq #(.LIT(1'b1)) u_sq_c (.clk, .rst, .go(c_go), .addr(c_addr), .n(c_n), .kind(c_kind), .f_in(16'd0), .row_out(), .busy(c_busy), .done(c_done), .sym(c_sym),
                    .cdf_rd_en(c_rd_en), .cdf_rd_addr(c_rd_addr), .cdf_rd_data(rd_data), .cdf_rd_alt(rd_alt), .cdf_rd_hit(rd_hit),
                    .cdf_wb_we(c_wb_we), .cdf_wb_addr(c_wb_addr), .cdf_wb_data(c_wb_data), .cdf_wb_pre(c_wb_pre), .cdf_wb_pre_addr(c_wb_pre_addr),
                    .req_valid(c_req_valid), .req_lit(c_req_lit), .req_ready(req_ready && !k_busy), .req_kind(c_req_kind), .req_n(c_req_n), .req_cdf(c_req_cdf), .req_cnt(c_req_cnt), .req_raw(c_req_raw),
                    .resp_valid(resp_valid && !k_busy), .resp_sym, .resp_cdf, .resp_cnt);
    sym_seq u_sq_k (.clk, .rst, .go(k_go), .addr(k_addr), .n(k_n), .kind(k_kind), .f_in(k_f), .row_out(k_row), .busy(k_busy), .done(k_done), .sym(k_sym),
                    .cdf_rd_en(k_rd_en), .cdf_rd_addr(k_rd_addr), .cdf_rd_data(rd_data), .cdf_rd_alt(rd_alt), .cdf_rd_hit(rd_hit),
                    .cdf_wb_we(k_wb_we), .cdf_wb_addr(k_wb_addr), .cdf_wb_data(k_wb_data), .cdf_wb_pre(k_wb_pre), .cdf_wb_pre_addr(k_wb_pre_addr),
                    .req_valid(k_req_valid), .req_lit(), .req_ready(req_ready && k_busy), .req_kind(k_req_kind), .req_n(k_req_n), .req_cdf(k_req_cdf), .req_cnt(k_req_cnt), .req_raw(k_req_raw),
                    // k_busy, not sel_k: the sequencer looks at resp_valid only with a symbol in flight (S_RESP), where
                    // the two are the same; with sel_k its done would depend on its own go, and a requester that asks
                    // for the next symbol in the clock of a done (pal_syntax pix_fast, K60-211) closes that into a loop
                    .resp_valid(resp_valid && k_busy), .resp_sym, .resp_cdf, .resp_cnt);
    cdf_pick u_pick (.clk, .en(rb_en && !tile_busy), .addr(rb_addr), .grp(rb_grp), .row(rd_data), .q(rb_q), .qv(rb_v));
    always_comb begin
        rd_en   = sel_k ? k_rd_en   : c_rd_en;
        rd_addr = sel_k ? k_rd_addr : c_rd_addr;
        if (rb_en && !tile_busy) begin rd_en = 1'b1; rd_addr = rb_addr; end     // host read-back of the working store
        // the write-back trails its symbol by a cycle, when the request's owner may already have changed
        wb_we   = k_wb_we | c_wb_we;
        wb_addr = k_wb_we ? k_wb_addr : c_wb_addr;
        wb_data = k_wb_we ? k_wb_data : c_wb_data;
        wb_pre  = k_wb_pre | c_wb_pre;
        wb_pre_addr = k_wb_pre ? k_wb_pre_addr : c_wb_pre_addr;
        req_valid = k_busy ? k_req_valid : c_req_valid;
        req_lit   = !k_busy && c_req_lit;
        req_kind  = k_busy ? k_req_kind  : c_req_kind;
        req_n     = k_busy ? k_req_n     : c_req_n;
        // the memory's word comes last of all, straight into msac's compare: the chip's longest path starts there
        req_raw   = k_busy ? k_req_raw   : c_req_raw;
        {req_cnt, req_cdf} = req_raw ? rd_raw : k_busy ? {k_req_cnt, k_req_cdf} : {c_req_cnt, c_req_cdf};
    end

    // ------------------------------------------------------------------ coef_rd
    logic [4:0] cf_tx; logic cf_ptype, cf_start_a, cf_done_a, cf_all_zero, cf_start_b, cf_done_b;
    logic [3:0] cf_az_ctx, cf_tx_type; logic [1:0] cf_dcs_ctx; logic [10:0] cf_eob; logic [5:0] cf_cul; logic [1:0] cf_dccat;
    logic cf_nonconf, cf_room; logic [10:0] cf_nnz;
    coef_rd #(.CQ_DEPTH(CQ_DEPTH)) u_coef (.clk, .rst, .cfg_tx(cf_tx), .cfg_ptype(cf_ptype), .start_a(cf_start_a), .az_ctx(cf_az_ctx), .done_a(cf_done_a), .all_zero(cf_all_zero),
                    .start_b(cf_start_b), .tx_type(cf_tx_type), .dcs_ctx(cf_dcs_ctx), .done_b(cf_done_b), .eob_o(cf_eob), .cul_level(cf_cul), .dc_category(cf_dccat),
                    .nonconformant(cf_nonconf), .nnz_o(cf_nnz), .flush(tile_start), .cq_room(cf_room), .cq_pop, .cq_data, .cq_count,
                    .sq_go(c_go), .sq_addr(c_addr), .sq_n(c_n), .sq_kind(c_kind), .sq_done(c_done), .sq_sym(c_sym));

    // ------------------------------------------------------------------ blk_ctx
    logic clear_above, clear_left, sbrow_end;
    logic nb_req, nb_valid;
    logic [MIW-1:0] nb_r, nb_c; logic [4:0] nb_bs;
    logic avail_u, avail_l, has_chroma;
    logic [3:0] a_ymode, l_ymode; logic a_skip, l_skip; logic [4:0] a_misize, l_misize, a_txsz, l_txsz;
    logic [3:0] a_pal_y, l_pal_y, a_pal_uv, l_pal_uv, seg_ul, seg_u, seg_l;
    logic [8*PW-1:0] a_col_y, l_col_y, a_col_u, l_col_u;
    logic ctx_we, ctx_wbusy; logic [3:0] w_ymode; logic w_skip; logic [2:0] w_seg; logic [4:0] w_txsz;
    logic [3:0] w_pal_y, w_pal_uv; logic [8*PW-1:0] w_col_y, w_col_u;
    logic tx_req, tx_valid, tx_we, rbc_we; logic [1:0] tx_plane; logic [MIW-1:0] tx_x4, tx_y4; logic [4:0] tx_sz, tx_bsize;
    logic [3:0] az_ctx; logic [1:0] dcs_ctx; logic [5:0] w_cul; logic [1:0] w_dccat;
    // The ctx query (nb_go): a partition node's or a block's position. It goes out as soon as the block before has written
    // its contexts (nq_ok), beside that block's residual (K60-231), and no block starts before its answer is there. The first
    // block of a node finds the node's answer: only its size goes to blk_ctx with the start (nb_node).
    logic blk_active, blk_free;                 // a block is being decoded; none from this clock on
    logic b_start, nb_go, nq_ok, ent_ok;
    logic nb_here, nb_rdy, nb_ans, nb_node;     // the last query was for the position wanted next; answered (nb_ans: or in this clock); it was a node's
    logic [MIW-1:0] p_r, p_c; logic [4:0] p_bs;
    logic [MIW-1:0] b_r, b_c; logic [4:0] b_bs;
    assign nb_req = nb_go | (b_start && nb_node);
    assign nb_r = b_start ? b_r : p_r;
    assign nb_c = b_start ? b_c : p_c;
    assign nb_bs = b_start ? b_bs : p_bs;

    logic a_is_inter, l_is_inter, w_is_inter, w_vartx; logic [16*24*2-1:0] a_recs, l_recs; logic [159:0] w_txsz_col, w_txsz_row;
    blk_ctx u_ctx (.clk, .rst, .mi_cols(hdr.mi_cols), .mi_rows(hdr.mi_rows),
                   .mi_col_start(ht.mi_col_start), .mi_col_end(ht.mi_col_end), .mi_row_start(hdr.mi_row_start), .mi_row_end(hdr.mi_row_end),
                   .ssx(hdr.ssx), .ssy(hdr.ssy), .mono(hdr.mono), .sb128(hdr.sb128),
                   .clear_above, .clear_left, .sbrow_end, .seg_en(hdr.seg_enabled),
                   .blk_req(nb_req), .blk_same(b_start), .blk_r(nb_r), .blk_c(nb_c), .blk_bsize(nb_bs), .nb_valid,
                   .avail_u, .avail_l, .has_chroma, .avail_u_chroma(), .avail_l_chroma(),
                   .a_ymode, .l_ymode, .a_skip, .l_skip, .a_misize, .l_misize, .a_txsz, .l_txsz, .a_is_inter, .l_is_inter, .a_recs, .l_recs,
                   .a_pal_y, .l_pal_y, .a_pal_uv, .l_pal_uv, .seg_ul, .seg_u, .seg_l, .a_col_y, .l_col_y, .a_col_u, .l_col_u,
                   .blk_we(ctx_we), .w_ymode, .w_skip, .w_seg, .w_txsz, .w_is_inter, .w_vartx, .w_txsz_col, .w_txsz_row, .w_pal_y, .w_pal_uv, .w_col_y, .w_col_u, .wbusy(ctx_wbusy),
                   .tx_req, .tx_plane, .tx_x4, .tx_y4, .tx_sz, .tx_bsize, .tx_valid, .az_ctx, .dcs_ctx, .tx_take(cf_start_a),
                   .tx_we, .w_cul, .w_dccat, .rbc_we);

    // ------------------------------------------------------------------ blk_syntax
    logic sb_start;
    logic bq_go; logic [CDF_AW-1:0] bq_addr; logic [3:0] bq_n; logic [1:0] bq_kind;
    // motion info of the frame (intra block copy)
    logic mvm_we, mvm_busy, mvr_written; logic mvr_rd; logic [MIW-1:0] mvm_r, mvm_c, mvr_row, mvr_col; logic [5:0] mvm_bw4, mvm_bh4; mv_ent_t mvm_data, mvr_ent;
    // declared ahead of their first use: Vivado makes an implicit 1-bit net of an identifier used before its declaration
    logic [MIW-1:0] sb_r, sb_c;
    logic [5:0]  sb4;                          // 16 or 32
    mv_mem #(.ML2C(ML2C)) u_mvm (.clk, .rst, .sb128(hdr.sb128), .sb_new(sb_start), .sb_r, .sb_c, .we(mvm_we), .w_r(mvm_r), .w_c(mvm_c), .w_bw4(mvm_bw4), .w_bh4(mvm_bh4),
                                              .w_data(mvm_data), .busy(mvm_busy),
                                              .rd(mvr_rd), .rd_row(mvr_row), .rd_col(mvr_col), .rd_ent(mvr_ent), .rd_written(mvr_written));
    logic mf_re; logic [2:0] mf_ref; logic [MIW-2:0] mf_y8, mf_x8; logic mf_valid; logic signed [15:0] mf_row, mf_col;
    logic [MIW-1:0] sp_row; logic [MIW-5:0] sp_wc; logic [47:0] sp_data;
    // the motion field (temporal MV candidates) and the previous segment ids (inter frames)
    generate if (1) begin : g_bands
        mf_band #(.MFL2R(MFL2R), .MFL2C(MFL2C)) u_mf (.clk, .we(mf_we), .w_y8(mf_wy8), .w_x8(mf_wx8), .w_ent(mf_went), .dst_dist(mf_dst_dist),
                                                      .rd_en(mf_re), .rd_ref(mf_ref), .rd_y8(mf_y8), .rd_x8(mf_x8),
                                                      .rd_valid(mf_valid), .rd_row(mf_row), .rd_col(mf_col));
        seg_band #(.SPL2R(SPL2R), .SPL2W(SPL2W)) u_sp (.clk, .we(sp_we), .w_row(sp_wrow), .w_wc(sp_wwc), .w_data(sp_wdata), .rd_row(sp_row), .rd_wc(sp_wc), .rd_data(sp_data));
    end else begin : g_nobands
        assign mf_valid = 1'b0; assign mf_row = 16'sd0; assign mf_col = 16'sd0; assign sp_data = 48'd0;
    end endgenerate
    // The record is blk_syntax's register, written in S_RBC alone, in the clock before blk_info, and goes out in pieces (syn_pkg brec_*): the event's
    // part and the main word with blk_info, then its extension words, one a clock. The store takes no transform record before the last word
    // is in, and the register stands still while a transform record waits (checked below), so it stands for the words.
    blk_rec_t    blk_rec;
    logic [1:0]  bx_k;                                       // the extension word on the wires
    always_ff @(posedge clk) if (rst || blk_info) bx_k <= 2'd0; else if (bx_k != 2'd3) bx_k <= bx_k + 2'd1;
`ifdef HELD_JUNK
    logic [2:0] bx_n; logic [BREC_1-1:0] junk;               // nothing is taken from rec_w but in a record's clocks and a read-back group's one
    always_ff @(posedge clk) begin bx_n <= blk_info ? brec_xn(blk_rec) : (bx_n != 3'd0) ? bx_n - 3'd1 : 3'd0; for (int i = 0; i < BREC_1; i++) junk[i] <= 1'($urandom); end
    assign rec_w = blk_info ? {brec_e(blk_rec), brec_m(blk_rec)} : rb_v ? BREC_1'(rb_q) : (bx_n != 3'd0) ? BREC_1'(brec_x(blk_rec, bx_k)) : junk;
`else
    assign rec_w = blk_info ? {brec_e(blk_rec), brec_m(blk_rec)} : rb_v ? BREC_1'(rb_q) : BREC_1'(brec_x(blk_rec, bx_k));
`endif
    blk_syntax #(.TPE(TPE)) u_blk (.clk, .rst, .hdr(ht), .ihdr, .sb_start, .tile_start, .tile_swap, .tile_first, .start(b_start), .r(b_r), .c(b_c), .bsize(b_bs), .nq(nb_go), .nq_r(p_r), .nq_c(p_c), .nq_ok, .ent_ok, .busy(),
                      .blk_info, .blk_done, .blk_rec, .err_ibc, .tx_done, .tx_rec, .tx_ack, .blk_ack, .pal_hold, .pm_slot,
                      .a_pal_y, .l_pal_y, .a_pal_uv, .l_pal_uv, .a_col_y, .l_col_y, .a_col_u, .l_col_u, .w_pal_y, .w_pal_uv, .w_col_y, .w_col_u,
                      .pm_plane, .pm_x, .pm_y, .pm_idx,
                      .sq_go(bq_go), .sq_addr(bq_addr), .sq_n(bq_n), .sq_kind(bq_kind), .sq_done(k_done), .sq_sym(k_sym),
                      .avail_u, .avail_l, .has_chroma, .a_ymode, .l_ymode, .a_skip, .l_skip, .a_txsz, .l_txsz,
                      .a_misize, .l_misize, .a_is_inter, .l_is_inter, .a_recs, .l_recs,
                      .seg_ul, .seg_u, .seg_l, .ctx_we, .w_ymode, .w_skip, .w_seg, .w_txsz, .w_is_inter, .w_vartx, .w_txsz_col, .w_txsz_row,
                      .tx_req, .tx_plane, .tx_x4, .tx_y4, .tx_sz_o(tx_sz), .tx_bsize, .tx_valid, .az_ctx, .dcs_ctx, .tx_we, .w_cul, .w_dccat, .rbc_we,
                      .cf_tx, .cf_ptype, .cf_start_a, .cf_az_ctx, .cf_done_a, .cf_all_zero, .cf_start_b, .cf_tx_type, .cf_dcs_ctx, .cf_done_b, .cf_nnz, .cf_room, .cf_wait(cq_wait), .cf_cul, .cf_dccat,
                      .mvm_we, .mvm_r, .mvm_c, .mvm_bw4, .mvm_bh4, .mvm_data, .mvm_busy, .mvr_rd, .mvr_row, .mvr_col, .mvr_ent, .mvr_written,
                      .mf_re, .mf_ref, .mf_y8, .mf_x8, .mf_valid, .mf_row, .mf_col, .sp_row, .sp_wc, .sp_data);

    // ------------------------------------------------------------------ partition / superblock FSM
    typedef struct packed {
        logic [MIW-1:0] r;
        logic [MIW-1:0] c;
        logic [4:0]  bs;
        logic [3:0]  part;
        logic [2:0]  child;
        logic        has_rows;
        logic        has_cols;
    } node_t;
    node_t qstack [0:7];
    logic [3:0] sp;
    logic [2:0] spi, spp;                      // index of top, of parent
    assign spi = 3'(sp - 4'd1);
    assign spp = 3'(sp - 4'd2);
    node_t top;
    assign top = qstack[spi];

`ifndef SYNTHESIS
    int ts_fault; initial if (!$value$plusargs("ts_fault=%d", ts_fault)) ts_fault = 0;    // planted (tools/check_faults.sh): 1: the tile's end does not wait for blk_ctx; 2: nor does it take the clock for looking, so that a write comes behind the clear; the first check is quiet
`endif
    typedef enum logic [4:0] {T_IDLE, T_INIT, T_SB, T_LR_W, T_SB_ROW_END, T_PUSH_ROOT, T_NODE, T_NB_W, T_PART_W, T_PEEK_W, T_BOOL_W, T_CHILD, T_BLK_W, T_DONE} t_t;
    t_t st;
    // cycle counter per state (simulation profiling; read through the hierarchy by the testbench). T_BLK_W is no state any more:
    // it counts the clocks in which a block is decoded, whatever the tree's walk does beside it (K60-231)
    logic [31:0] perf_st [0:31];
    always_ff @(posedge clk) begin
        if (rst) perf_st <= '{default: 32'd0};
        else perf_st[blk_active ? T_BLK_W : st] <= perf_st[blk_active ? T_BLK_W : st] + 32'd1;
    end
    // symbols per state (K60-211): the mode sequencer's done seen in that state; T_BLK_W is every symbol of blk_syntax, the palette and the loop-restoration reader
    logic [31:0] perf_sym [0:31];
    always_ff @(posedge clk) begin
        if (rst) perf_sym <= '{default: 32'd0};
        else if (k_done) perf_sym[blk_active ? T_BLK_W : st] <= perf_sym[blk_active ? T_BLK_W : st] + 32'd1;
    end
    assign sb4 = hdr.sb128 ? 6'd32 : 6'd16;
    logic [5:0] half4, quarter4;
    logic [4:0] sub_size, split_size;
    logic [1:0] part_ctx;
    logic [2:0] bsl;
    always_comb begin
        half4 = num4x4w(top.bs) >> 1; quarter4 = half4 >> 1;
        bsl = mi_w_log2(top.bs);
        part_ctx = {avail_l && (mi_h_log2(l_misize) < bsl), avail_u && (mi_w_log2(a_misize) < bsl)};
        sub_size = partition_subsize(top.part, top.bs);
        split_size = partition_subsize(P_SPLIT, top.bs);
    end
    // psum over the peeked partition row (inverted entries: mass(p) = icdf[p-1] - icdf[p])
    function automatic logic [15:0] mass(input logic [245:0] row, input int p);
        logic [15:0] a, b;
        a = row[16*(p-1) +: 16];
        b = (p < 15) ? row[16*p +: 16] : 16'd0;
        mass = a - b;
    endfunction
    logic [15:0] psum_h, psum_v;    // split_or_horz / split_or_vert
    always_comb begin
        psum_h = mass(k_row, 2) + mass(k_row, 3) + mass(k_row, 4) + mass(k_row, 6) + mass(k_row, 7) + ((top.bs != BLOCK_128X128) ? mass(k_row, 9) : 16'd0);
        psum_v = mass(k_row, 1) + mass(k_row, 3) + mass(k_row, 4) + mass(k_row, 5) + mass(k_row, 6) + ((top.bs != BLOCK_128X128) ? mass(k_row, 8) : 16'd0);
    end
    logic [CDF_AW-1:0] part_addr;
    logic [3:0] part_n;
    always_comb begin
        case (bsl)
            3'd1: begin part_addr = CDF_AW'(CDF_PARTITION_W8 + int'(part_ctx));  part_n = 4'd3; end
            3'd2: begin part_addr = CDF_AW'(CDF_PARTITION_W16 + int'(part_ctx)); part_n = 4'd9; end
            3'd3: begin part_addr = CDF_AW'(CDF_PARTITION_W32 + int'(part_ctx)); part_n = 4'd9; end
            3'd4: begin part_addr = CDF_AW'(CDF_PARTITION_W64 + int'(part_ctx)); part_n = 4'd9; end
            default: begin part_addr = CDF_AW'(CDF_PARTITION_W128 + int'(part_ctx)); part_n = 4'd7; end
        endcase
    end
    logic want_horz;                           // which bool we are decoding (1: split_or_horz, 0: split_or_vert)

    // loop-restoration unit syntax at superblock start
    logic lr_start, lr_fin, lr_active;
    logic lr_done, lr_hold; lr_rec_t lr_rec;                 // a unit's record, whole
    logic lq_go; logic [CDF_AW-1:0] lq_addr; logic [3:0] lq_n; logic [1:0] lq_kind;
    lr_syntax #(.TPE(TPE)) u_lr (.clk, .rst, .hdr(ht), .tile_start(tile_start || tile_first), .tile_swap, .start(lr_start), .r(sb_r), .c(sb_c), .sb128(hdr.sb128), .busy(), .done(lr_fin),
                    .lr_done, .lr_rec, .hold(lr_hold), .sq_go(lq_go), .sq_addr(lq_addr), .sq_n(lq_n), .sq_kind(lq_kind), .sq_done(k_done), .sq_sym(k_sym));
    lr_send u_lrs (.clk, .rst, .v(lr_done), .rec(lr_rec), .hold(lr_hold), .lr_v, .lr_d);

    // control sequencer mux: blk_syntax when a block is active, lr_syntax at superblock start, else the partition FSM
    logic pq_go; logic [CDF_AW-1:0] pq_addr; logic [3:0] pq_n; logic [1:0] pq_kind;
    always_comb begin
        k_go = (blk_active && !blk_done) ? bq_go : lr_active ? lq_go : pq_go;
        k_addr = (blk_active && !blk_done) ? bq_addr : lr_active ? lq_addr : pq_addr;
        k_n = (blk_active && !blk_done) ? bq_n : lr_active ? lq_n : pq_n;
        k_kind = (blk_active && !blk_done) ? bq_kind : lr_active ? lq_kind : pq_kind;
        k_f = want_horz ? psum_h : psum_v;
    end
    // The partition symbol (or the look at its row) is asked for in the clock the neighbours are there, the bool a clock after
    // the look.
    logic p_go_sym, p_go_peek, p_go_bool, nb_take;
    assign nb_ans = nb_rdy || nb_valid;
    assign nb_take = (st == T_NB_W) && nb_ans && blk_free;
    assign p_go_sym  = nb_take && top.has_rows && top.has_cols;
    assign p_go_peek = nb_take && (top.has_rows != top.has_cols);
    assign pq_go = p_go_sym | p_go_peek | p_go_bool;
    assign pq_kind = p_go_peek ? 2'd3 : p_go_bool ? 2'd1 : 2'd0;
    assign pq_addr = part_addr;
    assign pq_n = part_n;

    // child descriptor for (part, child index)
    logic child_is_blk, child_valid;
    logic [MIW-1:0] ch_r, ch_c;
    logic [4:0] ch_bs;
    always_comb begin
        child_valid = 1'b0; child_is_blk = 1'b1; ch_r = top.r; ch_c = top.c; ch_bs = sub_size;
        case (top.part)
            P_NONE: child_valid = (top.child == 0);
            P_HORZ: begin
                if (top.child == 0) child_valid = 1'b1;
                else if (top.child == 1 && top.has_rows) begin child_valid = 1'b1; ch_r = top.r + MIW'(half4); end
            end
            P_VERT: begin
                if (top.child == 0) child_valid = 1'b1;
                else if (top.child == 1 && top.has_cols) begin child_valid = 1'b1; ch_c = top.c + MIW'(half4); end
            end
            P_SPLIT: begin
                child_is_blk = 1'b0; child_valid = (top.child < 4);
                ch_r = top.r + (top.child[1] ? MIW'(half4) : MIW'(0));
                ch_c = top.c + (top.child[0] ? MIW'(half4) : MIW'(0));
            end
            P_HORZ_A: begin
                child_valid = (top.child < 3);
                case (top.child)
                    3'd0: begin ch_bs = split_size; end
                    3'd1: begin ch_bs = split_size; ch_c = top.c + MIW'(half4); end
                    default: begin ch_r = top.r + MIW'(half4); end
                endcase
            end
            P_HORZ_B: begin
                child_valid = (top.child < 3);
                case (top.child)
                    3'd0: ;
                    3'd1: begin ch_bs = split_size; ch_r = top.r + MIW'(half4); end
                    default: begin ch_bs = split_size; ch_r = top.r + MIW'(half4); ch_c = top.c + MIW'(half4); end
                endcase
            end
            P_VERT_A: begin
                child_valid = (top.child < 3);
                case (top.child)
                    3'd0: begin ch_bs = split_size; end
                    3'd1: begin ch_bs = split_size; ch_r = top.r + MIW'(half4); end
                    default: begin ch_c = top.c + MIW'(half4); end
                endcase
            end
            P_VERT_B: begin
                child_valid = (top.child < 3);
                case (top.child)
                    3'd0: ;
                    3'd1: begin ch_bs = split_size; ch_c = top.c + MIW'(half4); end
                    default: begin ch_bs = split_size; ch_r = top.r + MIW'(half4); ch_c = top.c + MIW'(half4); end
                endcase
            end
            P_HORZ_4: begin
                ch_r = top.r + MIW'(quarter4) * MIW'(top.child);
                child_valid = (top.child < 3) || (top.child == 3 && (top.r + MIW'(quarter4) * MIW'(3)) < hdr.mi_rows);
            end
            default: begin   // P_VERT_4
                ch_c = top.c + MIW'(quarter4) * MIW'(top.child);
                child_valid = (top.child < 3) || (top.child == 3 && (top.c + MIW'(quarter4) * MIW'(3)) < hdr.mi_cols);
            end
        endcase
    end

    assign tile_busy = (st != T_IDLE);
    assign err_golomb = cf_nonconf;
    assign sb_start_o = sb_start; assign sb_r_o = sb_r; assign sb_c_o = sb_c;
`ifndef SYNTHESIS
    // The transform record carries the block's non-zero count and no eob (K60-202): reconstruction's "no coefficients"
    // is nnz == 0 where it was eob == 0. The two are the same thing (the coefficient at eob - 1 is non-zero by its
    // coding); checked on every block.
    always_ff @(posedge clk)
        if (!rst && cf_done_b && ((cf_eob == 11'd0) != (cf_nnz == 11'd0))) $fatal(1, "tile_syntax %m: eob %0d with %0d non-zero coefficients", cf_eob, cf_nnz);
    // msac's side of the sequencer choice rests on this (k_busy, above)
    always_ff @(posedge clk)
        if (!rst && k_go && !k_busy && c_busy && !c_done) $fatal(1, "tile_syntax %m: a control symbol while coef_rd has one in flight");
    // a switch finds no symbol, write-back or block under way (what cdf_store and msac rest on)
    always_ff @(posedge clk)
        if (!rst && tile_swap && (k_busy || k_go || c_go || req_valid || req_lit || wb_pre || wb_we || blk_active || lr_active))
            $fatal(1, "tile_syntax %m: a tile switch with a symbol or a block under way");
    // Work that goes on in the background and what must not meet it (K60-231: the walk, the queries and a block's end overlap
    // what used to be behind them). Each line is an order that the code rests on without waiting for it, or a wait that a
    // later change could lose; BUG-78 was one that nobody had written down.
    logic [55:0] ck_dst;                       // mf_dst_dist a clock ago
    always_ff @(posedge clk) ck_dst <= mf_dst_dist;
    logic ck_clra;                             // from the above contexts' clear to the first superblock
    always_ff @(posedge clk) ck_clra <= !rst && (clear_above || (ck_clra && st == T_INIT));
    always_ff @(posedge clk) if (!rst) begin
        // the tile's start: what the tile before left running (T_DONE waits for blk_ctx's block write, strip copy and reset, not for mv_mem's fill)
        if (clear_above && u_ctx.wbusy && ts_fault != 2) $fatal(1, "tile_syntax %m: a tile starts with the contexts of the one before still being written (reset engine in state %0d)", u_ctx.rstt);
        if (ck_clra && (u_ctx.al_we || u_ctx.lw_go || u_ctx.tst != 0)) $fatal(1, "tile_syntax %m: an above context written or read by the tile before, behind the clear of the new one (reset engine in state %0d)", u_ctx.rstt);
        if (st == T_INIT && !cdf_busy && !cdf_init && mvm_busy) $fatal(1, "tile_syntax %m: the tile before still writes its motion at the first superblock");
        // the superblock row's
        if (clear_left && (u_ctx.tx_we || u_ctx.t_we_pend || u_ctx.lw_v || u_ctx.tx_req || u_ctx.t_pend || u_ctx.tst != 0))
            $fatal(1, "tile_syntax %m: the left contexts are cleared with a level write or a context look-up under way");
        if (mvm_we && mvm_busy) $fatal(1, "tile_syntax %m: a block's motion is lost");
        // the motion field is projected when it is read (mf_band)
        if (tile_busy && mf_dst_dist != ck_dst) $fatal(1, "tile_syntax %m: the distances to the references change inside a tile");
        if (sb_start && (tx_done || blk_active || u_blk.nb_k != 4'd0)) $fatal(1, "tile_syntax %m: a superblock starts before the one before has ended");
        // the queries' column bounds are a register behind the tile's number
        if (u_ctx.qst == 2 && (ht.mi_col_start != ((TPE > 1) && tile ? col_start_b : hdr.mi_col_start) || ht.mi_col_end != ((TPE > 1) && tile ? col_end_b : hdr.mi_col_end)))
            $fatal(1, "tile_syntax %m: a neighbour query with the other tile's columns");
        // the two sequencers: a request that is not heard, a row read or written over the other's
        if (c_go && sel_k) $fatal(1, "tile_syntax %m: a coefficient symbol asked for while control has the CDF port");
        if ((c_go && c_busy && !c_done) || (k_go && k_busy && !k_done)) $fatal(1, "tile_syntax %m: a symbol asked for with one in flight");
        if (c_wb_we && k_wb_we) $fatal(1, "tile_syntax %m: two rows written back in a clock");
        if (u_blk.ck_late && !u_blk.sent && (u_ctx.qst != 0 || u_ctx.nb_valid)) $fatal(1, "tile_syntax %m: segment ids or the second word of the records read before they are in");
        if (lr_active && blk_active) $fatal(1, "tile_syntax %m: a block beside the loop-restoration units");
        if (rbc_we && (u_ctx.tx_we || u_ctx.t_we_pend || u_ctx.lw_v)) $fatal(1, "tile_syntax %m: a skipped block's reset has to wait: a context request would overtake it");
    end
    // records stand while they wait to be taken, the block's as well (its transform blocks are read with it)
    logic ck_w; tx_rec_t ck_tx; blk_rec_t ck_blk;
    always_ff @(posedge clk) begin
        ck_w <= !rst && tx_done && !tx_ack; ck_tx <= tx_rec; ck_blk <= blk_rec;
        if (ck_w && !rst && (!tx_done || tx_rec != ck_tx || blk_rec != ck_blk)) $fatal(1, "tile_syntax %m: a record changed before it was taken");
        if (!rst && blk_info && tx_done) $fatal(1, "tile_syntax %m: a block record beside the transform record of the block before");
    end
    logic [2:0] ck_n;                                        // the record's extension words still to go out
    // Two block records are at least four clocks apart: read in blk_syntax's states, not proven. The least seen in every run is printed, as
    // evidence only: the store holds the transform records behind a record until its last word is in (ev_store, K60-291).
    int rg_n, rg, rg_min;                                    // records, clocks since the last one, the least there were
    initial begin rg_n = 0; rg = 1 << 20; rg_min = 1 << 20; end
    always @(posedge clk)
        if (rst) rg <= 1 << 20;
        else if (blk_info) begin
            rg_n <= rg_n + 1; rg <= 1; if (rg < rg_min) rg_min <= rg;
            if (rg < 4) $fatal(1, "tile_syntax %m: two block records %0d clocks apart", rg);
        end else if (rg < 1 << 20) rg <= rg + 1;
    final if (rg_n > 1) $display("[recgap] %m: %0d block records, at least %0d clocks from one to the next", rg_n, rg_min);
    always_ff @(posedge clk) begin
        ck_n <= (rst || tile_start) ? 3'd0 : blk_info ? brec_xn(blk_rec) : (ck_n != 3'd0) ? ck_n - 3'd1 : 3'd0;
        if (!rst && !tile_start && ck_n != 3'd0 && (blk_info || blk_rec != ck_blk)) $fatal(1, "tile_syntax %m: a block record changed between its pieces");
        if (!rst && rb_v && (blk_info || ck_n != 3'd0)) $fatal(1, "tile_syntax %m: a CDF group read back in the clock of a block record");
    end
    always_ff @(posedge clk)
        if (!rst && (lr_v || lr_hold) && (blk_info || tile_done || tile_start)) $fatal(1, "tile_syntax %m: a restoration unit's record is still being sent at a block record, a tile's start or its end");
    initial if (TPE != 1 && TPE != 2) $fatal(1, "tile_syntax: TPE %0d: 1 or 2", TPE);
    // The frame's values stand still from tile_start to tile_done: they are read while the tile runs, and in the chip they come from a copy of the host's
    // registers (reg_tap) that takes a write whenever one arrives (K60-305).
    logic still_on; logic [$bits(hdr_t)+$bits(ihdr_t)+56+1+2*MIW-1:0] still, still_now;
    always_comb still_now = {hdr, ihdr, mf_dst_dist, two, col_start_b, col_end_b};
    initial still_on = 1'b0;
    always @(posedge clk) begin
        if (rst) still_on <= 1'b0;
        else if (tile_start) begin still_on <= 1'b1; still <= still_now; end
        else if (tile_done) still_on <= 1'b0;
        if (!rst && still_on && !tile_start && !tile_done && still_now != still)
            $fatal(1, "tile_syntax %m: a frame value moved while a tile is decoded: %s%s%s", hdr != still[$bits(still)-1 -: $bits(hdr_t)] ? "hdr " : "",
                   ihdr != still[$bits(still)-$bits(hdr_t)-1 -: $bits(ihdr_t)] ? "ihdr " : "", still_now[2*MIW+56:0] != still[2*MIW+56:0] ? "distances or the second tile" : "");
    end
`endif

    // ------------------------------------------------------------------ the walk over the partition tree
    // It runs ahead of the block being decoded (K60-231, docs/tile-engine-loop.md): finished nodes are popped, quarters pushed
    // and the next position's neighbours asked for beside its residual, so that the next partition symbol is asked for, or
    // the next block starts, in the clock of blk_done. The first block of a node starts in the clock its partition arrives.
    logic       part_in, part_blk;               // a partition arrives; it starts a block (anything but a split)
    logic [3:0] part_new;
    always_comb begin
        blk_free = !blk_active || blk_done;
        part_in  = ((st == T_PART_W) || (st == T_BOOL_W)) && k_done;
        part_new = (st == T_PART_W) ? k_sym : k_sym[0] ? P_SPLIT : want_horz ? P_HORZ : P_VERT;
        part_blk = part_in && (part_new != P_SPLIT);
        b_start  = part_blk || ((st == T_CHILD) && child_valid && child_is_blk && blk_free && nb_here && nb_ans && ent_ok);
        b_r = ch_r; b_c = ch_c; b_bs = ch_bs;
        if (st != T_CHILD) begin
            b_r = top.r; b_c = top.c;
            b_bs = (part_new == P_HORZ_A || part_new == P_VERT_A) ? split_size : partition_subsize(part_new, top.bs);
        end
        // the query
        p_r = top.r; p_c = top.c; p_bs = top.bs;
        if (st == T_CHILD) begin p_r = ch_r; p_c = ch_c; p_bs = ch_bs; end
        nb_go = !nb_here && (blk_free || nq_ok) &&
                (((st == T_NODE) && (top.r < hdr.mi_rows) && (top.c < hdr.mi_cols) && (top.bs >= BLOCK_8X8)) ||
                 ((st == T_CHILD) && child_valid && child_is_blk));
    end

    always_ff @(posedge clk) begin
        tile_done <= 1'b0; msac_init <= 1'b0; cdf_init <= 1'b0; clear_above <= 1'b0; clear_left <= 1'b0; sbrow_end <= 1'b0;
        swap_r <= 1'b0; first_r <= 1'b0;
        sb_start <= 1'b0; p_go_bool <= 1'b0; lr_start <= 1'b0;
        if (b_start) begin blk_active <= 1'b1; nb_here <= 1'b0; end
        else if (blk_done) blk_active <= 1'b0;
        if (nb_go) begin nb_here <= 1'b1; nb_rdy <= 1'b0; nb_node <= (st == T_NODE); end
        else if (nb_valid) nb_rdy <= 1'b1;
        if (rst) begin
            st <= T_IDLE; sp <= 4'd0; blk_active <= 1'b0; lr_active <= 1'b0; tile_r <= 1'b0; two_r <= 1'b0;
        end else case (st)
            T_IDLE: if (tile_start) begin
                cdf_init <= 1'b1; msac_init <= 1'b1; clear_above <= 1'b1; clear_left <= 1'b1;
                sb_r <= hdr.mi_row_start; sb_c <= hdr.mi_col_start;
                tile_r <= 1'b0; two_r <= (TPE > 1) && two;
                st <= T_INIT;
            end
            T_INIT: if (!cdf_busy && !cdf_init) st <= T_SB;
            T_SB: if (!sb_hold) begin
                // superblock start: ReadDeltas, cdef flags (blk_syntax), read_lr, then decode_partition
                sb_start <= 1'b1;
                sp <= 4'd1;
                qstack[0].r <= sb_r; qstack[0].c <= sb_c; qstack[0].bs <= sb_size_bsize(hdr.sb128); qstack[0].child <= 3'd0;
                lr_start <= 1'b1; lr_active <= 1'b1; nb_here <= 1'b0;
                st <= T_LR_W;
            end
            T_LR_W: if (lr_fin) begin lr_active <= 1'b0; st <= T_NODE; end
            // ---- decode_partition(top)
            T_NODE: begin
                if (top.r >= hdr.mi_rows || top.c >= hdr.mi_cols) begin
                    // nothing here: pop, parent advances to its next child
                    sp <= sp - 4'd1;
                    if (sp != 4'd1) qstack[spp].child <= qstack[spp].child + 3'd1;
                    st <= (sp == 4'd1) ? T_SB_ROW_END : T_CHILD;
                end else begin
                    qstack[spi].has_rows <= (top.r + MIW'(half4)) < hdr.mi_rows;
                    qstack[spi].has_cols <= (top.c + MIW'(half4)) < hdr.mi_cols;
                    qstack[spi].child <= 3'd0;
                    if (top.bs < BLOCK_8X8) begin qstack[spi].part <= P_NONE; st <= T_CHILD; end
                    else if (nb_here || nb_go) st <= T_NB_W;
                end
            end
            T_NB_W: if (nb_take) begin
                want_horz <= top.has_cols;
                if (top.has_rows && top.has_cols) st <= T_PART_W;
                else if (top.has_cols || top.has_rows) st <= T_PEEK_W;
                else begin qstack[spi].part <= P_SPLIT; st <= T_CHILD; end
            end
            T_PEEK_W: if (k_done) begin p_go_bool <= 1'b1; st <= T_BOOL_W; end    // k_row holds the row; k_f = psum
            T_PART_W, T_BOOL_W: if (k_done) begin                                 // part_in
                qstack[spi].part <= part_new;
                if (part_blk) begin qstack[spi].child <= 3'd1; st <= T_CHILD; end // its first block starts in this clock
                else begin                                                        // its first quarter
                    qstack[sp[2:0]].r <= top.r; qstack[sp[2:0]].c <= top.c; qstack[sp[2:0]].bs <= split_size; qstack[sp[2:0]].child <= 3'd0;
                    sp <= sp + 4'd1; st <= T_NODE;
                end
            end
            // ---- next child of top
            T_CHILD: begin
                if (!child_valid) begin
                    // node finished: pop; parent advances
                    if (sp == 4'd1) begin if (blk_free && !tx_done) st <= T_SB_ROW_END; end      // the last transform block's record is taken too
                    else begin
                        sp <= sp - 4'd1;
                        qstack[spp].child <= qstack[spp].child + 3'd1;
                        st <= T_CHILD;
                    end
                end else if (child_is_blk) begin
                    if (b_start) qstack[spi].child <= top.child + 3'd1;
                end else begin
                    // push sub-partition (parent's child index advances when the child pops)
                    qstack[sp[2:0]].r <= ch_r; qstack[sp[2:0]].c <= ch_c; qstack[sp[2:0]].bs <= ch_bs; qstack[sp[2:0]].child <= 3'd0;
                    sp <= sp + 4'd1;
                    st <= T_NODE;
                end
            end
            // ---- next superblock
            T_SB_ROW_END: begin
                if (sb_c + MIW'(sb4) < ht.mi_col_end) begin sb_c <= sb_c + MIW'(sb4); st <= T_SB; end
                else begin
                    sbrow_end <= 1'b1;
                    if ((TPE > 1) && two_q && !tile) begin     // the same superblock row of the second tile
                        tile_r <= 1'b1; swap_r <= 1'b1; sb_c <= col_start_b;
                        if (sb_r == hdr.mi_row_start) begin first_r <= 1'b1; msac_init <= 1'b1; end
                        clear_left <= 1'b1; st <= T_SB;
                    end else if (sb_r + MIW'(sb4) < hdr.mi_row_end) begin
                        sb_r <= sb_r + MIW'(sb4); sb_c <= hdr.mi_col_start; clear_left <= 1'b1; st <= T_SB;
                        if ((TPE > 1) && two_q) begin tile_r <= 1'b0; swap_r <= 1'b1; end
                    end
`ifndef SYNTHESIS
                    else if (ts_fault == 2) begin tile_done <= 1'b1; st <= T_IDLE; end
`endif
                    else st <= T_DONE;
                end
            end
            T_DONE: if (!ctx_wbusy
`ifndef SYNTHESIS
                        || ts_fault != 0
`endif
                       ) begin tile_done <= 1'b1; st <= T_IDLE; end
            default: st <= T_IDLE;
        endcase
    end

`ifndef SYNTHESIS
    // Entropy profile (simulation only, K60-186, docs/entropy-floor.md; read through the hierarchy by
    // tb/test_tile_syntax.py with TS_PROF). Nothing here is read by the design.
    //   prof_clk   every clock of a tile in one class: 0 the block waits for reconstruction (blk_syntax prof_wait), 1 the
    //              CDF copy at the tile's start, 2 a superblock start held (sb_hold), 3 msac takes a request (a symbol
    //              is decoded), 4 msac's second stage with the next symbol's row read in the same clock (back to back),
    //              5 msac's second stage and no new row read, 6 a request waits for msac (stream bits), 7 / 8 a row read
    //              for coef_rd / for the control side with msac idle, 9 the tile's last clocks (T_DONE), 10 / 11 no
    //              sequencer or msac activity, coef_rd working / not
    //   prof_sym   symbols by kind: 0-10 coef_rd's (coef_rd.prof_cls), 11 block syntax adaptive, 12 block syntax
    //              bool / literal, 13 partition, 14 loop-restoration unit
    //   prof_gsum  the engine's own clocks (classes 3-8, 10, 11) from the symbol before to this one, summed by kind;
    //   prof_gap   the same as a histogram, [kind * 16 + min(clocks, 15)];  prof_pair [kind before * 16 + kind];
    //   prof_same  adaptive symbols whose CDF row is the row the symbol before adapted
    logic [31:0] prof_clk [0:15], prof_sym [0:15], prof_gsum [0:15], prof_same [0:15];
    logic [31:0] prof_gap [0:255], prof_pair [0:255];
    logic [3:0]  pcls_c, pcls_k, pcls_prev, pcls_now, pclk;
    logic [CDF_AW-1:0] paddr_c, paddr_k, paddr_prev, paddr_now;
    logic        padp_c, padp_k, padp_prev, padp_now, p_acc, p_own;
    logic [31:0] pgap, pgap_now;
    always_comb begin
        p_acc     = (req_valid || req_lit) && req_ready;
        pcls_now  = k_req_valid ? pcls_k : u_sq_c.lit_now ? u_coef.prof_cls : pcls_c;
        paddr_now = k_req_valid ? paddr_k : paddr_c;
        padp_now  = k_req_valid ? padp_k : padp_c && !u_sq_c.lit_now;
        if (st == T_INIT) pclk = 4'd1;
        else if (st == T_DONE) pclk = 4'd9;
        else if (st == T_SB && sb_hold) pclk = 4'd2;
        else if (u_blk.prof_wait) pclk = 4'd0;
        else if (p_acc) pclk = 4'd3;
        else if (u_msac.s1_v) pclk = (u_sq_c.accept_go || u_sq_k.accept_go) ? 4'd4 : 4'd5;
        else if (req_valid) pclk = 4'd6;
        else if (u_sq_c.accept_go) pclk = 4'd7;
        else if (u_sq_k.accept_go) pclk = 4'd8;
        else if (u_coef.st != 5'd0) pclk = 4'd10;
        else pclk = 4'd11;
        p_own = (st != T_IDLE) && (pclk >= 4'd3) && (pclk != 4'd9);
        pgap_now = pgap + 32'd1;
    end
    always_ff @(posedge clk) begin
        if (rst) begin
            prof_clk <= '{default: 32'd0}; prof_sym <= '{default: 32'd0}; prof_gsum <= '{default: 32'd0};
            prof_same <= '{default: 32'd0}; prof_gap <= '{default: 32'd0}; prof_pair <= '{default: 32'd0};
            pgap <= 32'd0; pcls_prev <= 4'd15; padp_prev <= 1'b0;
        end else begin
            if (st != T_IDLE) prof_clk[pclk] <= prof_clk[pclk] + 32'd1;
            if (u_sq_c.accept_go) begin pcls_c <= u_coef.prof_cls; paddr_c <= c_addr; padp_c <= (c_kind == 2'd0); end
            if (u_sq_k.accept_go) begin
                pcls_k <= blk_active ? (bq_kind == 2'd0 ? 4'd11 : 4'd12) : lr_active ? 4'd14 : 4'd13;
                paddr_k <= k_addr; padp_k <= (k_kind == 2'd0);
            end
            if (p_acc) begin
                prof_sym[pcls_now]  <= prof_sym[pcls_now] + 32'd1;
                prof_gsum[pcls_now] <= prof_gsum[pcls_now] + pgap_now;
                prof_gap[{pcls_now, (pgap_now > 32'd15) ? 4'd15 : pgap_now[3:0]}] <= prof_gap[{pcls_now, (pgap_now > 32'd15) ? 4'd15 : pgap_now[3:0]}] + 32'd1;
                prof_pair[{pcls_prev, pcls_now}] <= prof_pair[{pcls_prev, pcls_now}] + 32'd1;
                if (padp_now && padp_prev && paddr_now == paddr_prev) prof_same[pcls_now] <= prof_same[pcls_now] + 32'd1;
                pcls_prev <= pcls_now; paddr_prev <= paddr_now; padp_prev <= padp_now;
                pgap <= 32'd0;
            end else if (p_own) pgap <= pgap_now;
        end
    end
`endif
`ifndef SYNTHESIS
    if (TPE == 1) begin : g_bounds
        always_ff @(posedge clk)
            if (!rst && st != T_IDLE && st != T_INIT && (ht.mi_col_start != hdr.mi_col_start || ht.mi_col_end != hdr.mi_col_end))
                $fatal(1, "tile_syntax: the tile's columns changed while it is decoded");
    end
`endif
`ifndef SYNTHESIS
    // mv_mem's word for a position inside the block it is being filled with is not to be used: it may be read in the clock of its write (K60-311)
    always_ff @(posedge clk) if (!rst && u_mvm.ck_hit && u_mvm.ck_own && !u_blk.last_hit1)
        $fatal(1, "tile_syntax: position (%0d, %0d) of the block being filled is taken from mv_mem in the clock of its write, not from last_ent", u_mvm.r1, u_mvm.c1);
`endif
endmodule
