// Coefficient reader: spec 5.11.39 coeffs( ) for one transform block, minus what the block level owns.
//
// Phase A (start_a): decodes all_zero with the caller-supplied context (all_zero_ctx needs the above/left
//   level contexts and the residual block size, which live at block level).
// Phase B (start_b, after the caller has read/derived PlaneTxType): eob, levels (with the coefficient
//   context engine), signs, Golomb escapes. Produces the block's non-zero coefficients of Quant (pushed into the
//   coefficient store below), their count, eob, culLevel and dcCategory for the caller's context-array update.
//
// Storage: lev, 1024 saturated levels of 4 bits for the context neighbourhood reads (distributed RAM, eight levels a word, behind a
// valid bit a word), the stack of the block's non-zero levels, and the coefficient store (K60-201): a first-in
// first-out memory of CQ_DEPTH entries {position, value}, one per non-zero coefficient, written by the sign pass
// in scan order and popped by reconstruction, the blocks in decode order. The caller starts phase B only while
// cq_room says the store can take the block's largest possible count, so a push never waits.
module coef_rd
  import cdf_map_pkg::*;
  import tx_tables_pkg::*;
#(
    parameter int CQ_DEPTH = 16384           // entries of the coefficient store: a power of two, at least 1024 (one block)
) (
    input  logic              clk,
    input  logic              rst,
    // block configuration (stable from start_a to the end of phase B)
    input  logic [4:0]        cfg_tx,        // txSz
    input  logic              cfg_ptype,     // plane > 0
    // phase A
    input  logic              start_a,
    input  logic [3:0]        az_ctx,        // all_zero context 0..12
    output logic              done_a,
    output logic              all_zero,
    // phase B
    input  logic              start_b,
    input  logic [3:0]        tx_type,       // PlaneTxType
    input  logic [1:0]        dcs_ctx,       // dc_sign context 0..2
    output logic              done_b,        // in the clock the block's last sign (or Golomb bit's store) is in
    output logic [10:0]       eob_o,
    output logic [5:0]        cul_level,     // cul_level, dc_category: from the clock after done_b
    output logic [1:0]        dc_category,
    output logic              nonconformant, // a Golomb length of 20 without its last bit set, which 6.10.34 forbids (held until the next start)
    output logic [10:0]       nnz_o,         // the block's non-zero coefficients = its entries in the store (valid with done_b, until the next start_b)
    // the coefficient store
    input  logic              flush,         // tile start: the store is emptied
    output logic              cq_room,       // the store has room for a block of cfg_tx's size (valid after start_a; see below)
    input  logic              cq_pop,        // reconstruction takes the oldest entry: on cq_data in the next clock
    output logic [30:0]       cq_data,       // {position[9:0] (row << log2 width + column, adjusted size), value[20:0] signed}
    output logic [$clog2(CQ_DEPTH):0] cq_count,   // entries held
    // symbol sequencer master port
    output logic              sq_go,
    output logic [CDF_AW-1:0] sq_addr,
    output logic [3:0]        sq_n,
    output logic [1:0]        sq_kind,
    input  logic              sq_done,
    input  logic [3:0]        sq_sym
);
    localparam logic [1:0] CLS_2D = 2'd0, CLS_H = 2'd1, CLS_V = 2'd2;

    // ---------------------------------------------------------------- derived block parameters
    // Registered at start_a from cfg_tx (timing, K60-163): blk_syntax's p_txsz (fan-out 55 to 240, about 3 ns of wire
    // out of the block level) went through bwl / hlog / tx_sz_ctx and the context engine into the CDF memory's address,
    // 18 to 23 levels, -0.130 ns in u200-k4b590-2fdcb8e. cfg_tx holds from start_a to the end of phase B (the port's
    // contract; blk_syntax sets p_txsz before S_RES_TX), so every state after S_IDLE sees the start's values. Only the
    // all_zero request of the start cycle itself (a_txb_skip) reads cfg_tx directly, through tx_sz_ctx_now.
    logic [4:0] adj_now, txq;
    logic [2:0] tx_sz_ctx_now;
    logic [2:0] bwl, hlog, tx_sz_ctx, eob_ms;
    logic [3:0] cq_l2;                       // log2 of the block's largest coefficient count (the adjusted size's area), for cq_room
    logic [1:0] cls;
    logic [10:0] area;                       // height << bwl (adjusted)
    always_comb begin
        adj_now = tx_adj(cfg_tx);
        tx_sz_ctx_now = 3'((4'(tx_sqr(cfg_tx)) + 4'(tx_sqr_up(cfg_tx)) + 4'd1) >> 1);
        cls = (tx_type == 4'd10 || tx_type == 4'd12 || tx_type == 4'd14) ? CLS_V :
              (tx_type == 4'd11 || tx_type == 4'd13 || tx_type == 4'd15) ? CLS_H : CLS_2D;
        area = 11'd1 << (4'(bwl) + 4'(hlog));
    end

    // ---------------------------------------------------------------- state
    typedef enum logic [4:0] {
        S_IDLE, A_W, B_EOBPT_W, B_EXTRA_W, B_XBIT_W,
        L_SCAN, L_POS, L_POS2, L_CTX, L_BASE_W, L_BR_W, L_STORE,   // L_CTX, L_STORE: simulation only, with +range_slow
        P_SCAN, P_CHK, P_SIGN_W, P_GLEN_W, P_GDATA_W, P_STORE
    } st_t;
    st_t st;
    always_ff @(posedge clk)
        if (st == S_IDLE && start_a) begin
            txq <= cfg_tx;
            bwl <= tx_w_log2(adj_now);
            hlog <= tx_h_log2(adj_now);
            tx_sz_ctx <= tx_sz_ctx_now;
            eob_ms <= 3'(4'(tx_w_log2(cfg_tx) > 3'd5 ? 3'd5 : tx_w_log2(cfg_tx)) +
                         4'(tx_h_log2(cfg_tx) > 3'd5 ? 3'd5 : tx_h_log2(cfg_tx)) - 4'd4);
            cq_l2 <= 4'(tx_w_log2(adj_now)) + 4'(tx_h_log2(adj_now));
        end
`ifndef SYNTHESIS
    // the condition the registered copies rest on (phase B follows phase A of the same block with cfg_tx held)
    always_ff @(posedge clk)
        if (!rst && st != S_IDLE && cfg_tx != txq) $fatal(1, "coef_rd: cfg_tx changed from %0d to %0d in state %0d", txq, cfg_tx, st);
`endif
    // cycle counter per state (simulation profiling; read through the hierarchy by the testbench)
    logic [31:0] perf_st [0:31];
    always_ff @(posedge clk) begin
        if (rst) perf_st <= '{default: 32'd0};
        else perf_st[st] <= perf_st[st] + 32'd1;
    end
    // symbols per state (K60-211): the coefficient sequencer's done seen in that state
    logic [31:0] perf_sym [0:31];
    always_ff @(posedge clk) begin
        if (rst) perf_sym <= '{default: 32'd0};
        else if (sq_done) perf_sym[st] <= perf_sym[st] + 32'd1;
    end

    logic [10:0] eob, c;                     // eob 0..1024; c: coefficient index
    logic [3:0]  eob_pt;
    logic [3:0]  xbit_i;                     // eob_extra_bit loop index
    logic [9:0]  pos;
    logic [3:0]  level;
    logic [4:0]  ctx_br;                     // 0..20
    logic [1:0]  br_i;
    logic        sign;
    // An escape's length ends at 20 at the latest (6.10.34, coefficients semantics: "If length is equal to 20, it is a
    // requirement of bitstream conformance that golomb_length_bit is equal to 1"), so x has at most 20 bits. A longer one is an
    // error: no data bits are read and the level is 15. (32 until 2026-12-26. dav1d reads up to 32 and says nothing.)
    localparam logic [4:0] GLEN_MAX = 5'd20;
    logic [4:0]  glen;
    logic [19:0] gx;
    logic [4:0]  gi;
    logic [5:0]  cul;
    logic [1:0]  dccat;

    // ---------------------------------------------------------------- level scratch and outputs
    // lev: the block's levels that can still be read, 128 of them (K60-292; until then all 1,024). A level is read by the contexts of
    // the positions up to two diagonals (2D) or four rows / columns (V / H) after its own in the scan. Its place (lwa) is made
    // of the diagonal mod 4 and the row, or of the row (column) mod 8 and the column (row): a later level that takes the place comes
    // after the last read of the one before, with every scan table and any number of coefficients (tools/level_window.py goes through them all).
    // One place holds an old level when it is read: that of the coefficient in flight, whose level is not there yet. It reads as 0 (cur).
    // Distributed RAM (one write per clock, several asynchronous reads for the
    // neighbourhood), eight levels a word, behind a valid bit a word that stands in for clearing the map at each block.
    // The word of pos is written back in every clock of the level symbols, with the new level in it once it is there (K60-273). On a
    // chip the map is flip-flops: so a word is one clock gate, and its enable comes from registers, not from the symbol that
    // arrives in that clock. (A level a word, of the whole map, was 4,096 flip-flops without a gate, 11 mW an engine, and 1,024 valid bits.)
    (* ram_style = "distributed" *) logic [31:0] lev [0:15];
    logic [15:0] lev_ok;
    function automatic logic [31:0] levw(input logic [3:0] r); levw = lev[r] & {32{lev_ok[r]}}; endfunction
    function automatic logic [3:0] levv(input logic [6:0] a); logic [31:0] w; w = levw(a[6:3]); levv = w[4 * a[2:0] +: 4]; endfunction
`ifndef SYNTHESIS
    int lw_fault; initial if (!$value$plusargs("lw_fault=%d", lw_fault)) lw_fault = 0;     // planted (docs/fault-runs.md): each must stop at LEVEL WINDOW
`else
    localparam int lw_fault = 0;
`endif
    function automatic logic [6:0] lwa(input logic [4:0] r, input logic [4:0] col);
        lwa = (cls == CLS_2D) ? {2'(r + col) & ((lw_fault == 2) ? 2'd1 : 2'd3), r} : (cls == CLS_V) ? {r[2:0], col[3:0]} : {col[2:0], r[3:0]};      // V and H are 16 wide and high at most
    endfunction
    logic [6:0]  lpos;                       // the place of pos
    assign lpos = lwa(5'(pos >> bwl), 5'(pos & ((10'd1 << bwl) - 10'd1)));
    logic        lev_we, lev_set;            // the word of pos is written; the coefficient's level is in it
    logic [31:0] lev_wd;
    // the coefficient store's write side (the memory and its pointers are at the end of the module)
    localparam int CQ_AW = $clog2(CQ_DEPTH);
    logic            cq_we;
    logic [30:0]     cq_wd;
    logic [CQ_AW:0]  cq_wp, cq_rp, cq_free;

    // scan ROM (default zig-zag scans); Mrow/Mcol are arithmetic
    logic [SCAN_ROM_AW-1:0] scan_addr;
    logic [9:0] scan_data;
    // The scan ROM serves the level pass only. Its position is read one coefficient ahead: while coefficient c is
    // being worked on the ROM is addressed with c - 1, so that position is at the ROM output when c is finished and
    // the next coefficient starts without the two lookup cycles. Only the first coefficient of the pass goes through
    // L_SCAN (address eob - 1), L_POS and L_POS2, its symbol's two clocks: the row of coeff_base_eob needs no position,
    // so it is asked for in L_POS and arrives when the next coefficient is ready to follow it (K60-231).
    // sidx_q is the index the ROM output belongs to (the arithmetic Mrow / Mcol scans are computed from it).
    //
    // Level pass (K60-186): a coefficient whose base symbol ends it (level 0..2) takes two clocks, the next base
    // symbol being requested in the clock this one arrives (fast). The context of a coefficient is therefore worked
    // out before its request, from the ROM output (the context engine below), and the visit reads two
    // positions ahead: in the first clock after a base request (lfirst) the ROM output is the position of c - 1,
    // which goes to q0, and from that clock on the ROM is addressed with c - 2.
    // A coefficient with range symbols ends in the same way, with the last of them (K60-286; until then two clocks,
    // L_STORE and L_CTX, lay between it and the next base symbol): level_end is then level + sq_sym.
    //
    // Sign pass (K60-195): only the coefficients that are not zero are visited. The level pass meets every one of
    // them, in reverse scan order, and pushes its position and level on a stack (u_stk, 1024 x 14 with a registered
    // read; the entry pushed last is also kept in flip-flops, tos); the sign pass pops them, which is scan order, the
    // order the signs are coded in. (Until then the pass walked the scan from 0 to eob - 1 with one clock for every
    // zero and a sign behind another only when no zero lay between: 2.17 M of 4thTT frame 1's clocks.)
    // A coefficient without a Golomb part (level under 15) is stored in the clock its sign arrives (fin), with the
    // sign straight from the sequencer, and the sign of the next coefficient is requested in that same clock: one
    // clock a coefficient (two until K60-286). The stack is read an entry ahead: the memory's output, which stands until
    // the next read, is the entry after the one being visited. A visit that ends (step) takes position and level from it and
    // reads the entry after that; the sequencer's answer is in the read's enable, not in its address.
    // The coefficient at scan index 0 is the one at position 0, in every scan: its sign is dc_sign.
    logic        in_l, p_last, lfirst;
    logic [3:0]  lv;                         // sign pass: the level of the coefficient at pos (from the stack, never 0)
    logic [10:0] sidx, sidx_q;
    logic        fin, step;
    logic [9:0]  q0;
    // the stack of the block's non-zero coefficients
    logic        sk_we;
    logic [13:0] sk_wd, sk_q, tos;           // {position, level}; sk_q: the entry after the one being visited
    logic [10:0] sp;                         // entries pushed (0..1024)
    logic [9:0]  sk_ptr;                     // the entry the memory is read at next: the one after sk_q
    logic [10:0] rem;                        // sign pass: entries after the one being visited
    logic [3:0] base_lv;                     // level after the base symbol (the eob coefficient's symbol is level - 1)
    always_comb base_lv = (c == eob - 11'd1) ? 4'(sq_sym) + 4'd1 : 4'(sq_sym);
    logic       lend;                        // level pass: the last symbol of the coefficient at pos arrives
    logic [3:0] level_end;                   // and the level it ends with (3 + four range symbols of 3 = 15 at most)
    always_comb begin
        lend = sq_done && ((st == L_BASE_W && base_lv <= 4'd2) || (st == L_BR_W && (sq_sym < 4'd3 || br_i == 2'd3)));
        level_end = (st == L_BR_W) ? level + 4'(sq_sym) : base_lv;
    end
    always_comb begin
        in_l   = (st == L_SCAN || st == L_POS || st == L_POS2 || st == L_CTX || st == L_BASE_W || st == L_BR_W || st == L_STORE);
        p_last = (rem == 11'd0);
        fin    = (st == P_SIGN_W) && sq_done && (lv != 4'd15);
        step   = (st == P_STORE || fin) && !p_last;                                 // this visit ends and another follows
        if (st == L_SCAN) sidx = eob - 11'd1;
        else if (st == L_POS2 || st == L_BASE_W || st == L_BR_W) sidx = (c <= 11'd1) ? 11'd0 : c - 11'd2;
        else sidx = (c == 11'd0) ? 11'd0 : c - 11'd1;
        // a level that is not zero is pushed in the clock it is written to the level map
        sk_we = lend && level_end != 4'd0;
        sk_wd = {pos, level_end};
    end
    sram_1r1w #(.DW(14), .AW(10), .COLLIDE(1'b0)) u_stk (.clk, .we(sk_we), .wa(sp[9:0]), .wd(sk_wd), .re(st == P_SCAN || step), .ra(sk_ptr), .rd(sk_q));
    always_ff @(posedge clk) sidx_q <= sidx;
    assign scan_addr = scan_base(txq) + SCAN_ROM_AW'(sidx);
    scan_rom u_scan (.clk(clk), .addr(scan_addr), .data(scan_data));
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && in_l && ((cls != CLS_V && cls != CLS_H) || tx_type == 4'd9) && 32'(scan_addr) >= SCAN_ROM_ENTRIES)
        $fatal(1, "coef_rd: scan_rom is read at %0d, past its end (tx %0d, index %0d)", scan_addr, txq, sidx);      // K60-303
`endif
    logic [9:0] pos_now;
    always_comb begin
        case (cls)
            CLS_V:   pos_now = sidx_q[9:0];                                             // Mrow: row-major
            CLS_H:   pos_now = ((sidx_q[9:0] & ((10'd1 << hlog) - 10'd1)) << bwl) | (sidx_q[9:0] >> hlog);   // Mcol
            default: pos_now = scan_data;
        endcase
        if (tx_type == 4'd9) pos_now = scan_data;                                       // IDTX: default scan
    end
    always_ff @(posedge clk) begin
        if (st == L_POS2 || (st == L_BASE_W && lfirst)) q0 <= pos_now;
        if (st == S_IDLE && start_b) sp <= 11'd0;
        else if (sk_we) begin sp <= sp + 11'd1; tos <= sk_wd; end
        if (in_l) sk_ptr <= sp[9:0] - (sk_we ? 10'd1 : 10'd2);                // P_SCAN finds it at the entry under tos (sp - 2)
        else if (st == P_SCAN || step) sk_ptr <= sk_ptr - 10'd1;
        if (st == P_SCAN) rem <= sp - 11'd1;                                    // the first visit is tos (entry sp - 1)
        else if (step) rem <= rem - 11'd1;
    end

    // ---------------------------------------------------------------- context engine (combinational on lev)
    // The contexts of the coefficient at the ROM output (pos_now), in two steps. The first clock of the base symbol
    // before it reads the five neighbours' levels and sums them (mag3, mag15, with the position's parts of the two
    // contexts) into registers; the clock of its request adds what the level map did not hold yet and forms the row.
    // One earlier coefficient is not in the level map in the first clock: the one at pos, whose base symbol is
    // in flight. Its position reads as 0 (cur; what lies in its place is older), so where it is the neighbour to the right or the one below (hit)
    // its level is added in the request's clock, in which its last symbol arrives (level_end). In the base context
    // it counts 3 at most, and a coefficient with range symbols has 3 or more: 3 there, whatever the symbol says, so
    // the way into the CDF memory's address does not go through the addition.
    // The coefficient decoded before this one is the next in scan order, and in
    // every scan table that is the position to the right, the one below, or no neighbour at all
    // (tools/scan_next_neighbour.py), so only neighbours 0 and 1 are compared. For a pass's first coefficient
    // (L_POS) pos is the block before's and no coefficient is in flight: no hit.
    // A neighbour's address is pos_now plus the offset as a position ((d_r << bwl) + d_c): equal to row and column
    // put together whenever the neighbour is inside the block (nb_ok), and the value is not used otherwise; the
    // address then does not wait for the split of pos_now into row and column.
    // Sig_Ref_Diff_Offset[cls][0..4] and Mag_Ref_Offset_With_Tx_Class[cls][0..2] (the first 3 sig offsets
    // are the mag offsets for every class).
    logic [2:0] d_r [5];
    logic [2:0] d_c [5];
    always_comb begin
        d_r[0] = 3'd0; d_c[0] = 3'd1;
        d_r[1] = 3'd1; d_c[1] = 3'd0;
        case (cls)
            CLS_H:   begin d_r[2] = 3'd0; d_c[2] = 3'd2; d_r[3] = 3'd0; d_c[3] = 3'd3; d_r[4] = 3'd0; d_c[4] = 3'd4; end
            CLS_V:   begin d_r[2] = 3'd2; d_c[2] = 3'd0; d_r[3] = 3'd3; d_c[3] = 3'd0; d_r[4] = 3'd4; d_c[4] = 3'd0; end
            default: begin d_r[2] = 3'd1; d_c[2] = 3'd1; d_r[3] = 3'd0; d_c[3] = 3'd2; d_r[4] = 3'd2; d_c[4] = 3'd0; end
        endcase
    end
    logic [4:0] nrow, ncol;                  // pos_now >> bwl, pos_now & (width-1)  (adjusted, < 32)
    logic [5:0] nb_r [5];
    logic [5:0] nb_c [5];
    logic       nb_ok [5];
    logic [9:0] nb_a [5];
    logic [3:0] nb_v [5];
    logic       hit;
    logic       cur;                         // this neighbour is the coefficient in flight
    logic [4:0] mag3;                        // sum of min(lev,3) over 5 (<= 15)
    logic [6:0] mag15;                       // sum of min(lev,15) over 3 (<= 45)
    logic [2:0] pos_idx;
    logic [5:0] pos_off;                     // the position's part of the base context
    logic       pos_dc;
    logic [4:0] br_off;
    always_comb begin
        nrow = 5'(pos_now >> bwl);
        ncol = 5'(pos_now & ((10'd1 << bwl) - 10'd1));
        mag3 = '0; mag15 = '0; hit = 1'b0; cur = 1'b0;
        for (int i = 0; i < 5; i++) begin
            nb_r[i]  = 6'(nrow) + 6'(d_r[i]);
            nb_c[i]  = 6'(ncol) + 6'(d_c[i]);
            nb_ok[i] = (nb_r[i] < (6'd1 << hlog)) && (nb_c[i] < (6'd1 << bwl));
            nb_a[i]  = pos_now + ((10'(d_r[i]) << bwl) + 10'(d_c[i]));
            cur      = i < 2 && nb_ok[i] && nb_a[i] == pos;
            nb_v[i]  = (nb_ok[i] && !(cur && lev_we && lw_fault != 1)) ? levv(lwa(nb_r[i][4:0], nb_c[i][4:0])) : 4'd0;
            if (cur) hit = 1'b1;
            mag3 += 5'(nb_v[i] > 4'd3 ? 4'd3 : nb_v[i]);
            if (i < 3) mag15 += 7'(nb_v[i]);
        end
        pos_idx = 3'd0;
        pos_dc  = (cls == CLS_2D) && (nrow == 5'd0) && (ncol == 5'd0);
        if (cls == CLS_2D) pos_off = coeff_base_ctx_offset(txq, nrow > 5'd4 ? 3'd4 : nrow[2:0], ncol > 5'd4 ? 3'd4 : ncol[2:0]);
        else begin
            pos_idx = (cls == CLS_V) ? (nrow > 5'd2 ? 3'd2 : nrow[2:0]) : (ncol > 5'd2 ? 3'd2 : ncol[2:0]);
            pos_off = (pos_idx == 3'd0 ? 6'd26 : pos_idx == 3'd1 ? 6'd31 : 6'd36);
        end
        if (pos_now == 10'd0) br_off = 5'd0;
        else if (cls == CLS_2D) br_off = (nrow < 5'd2 && ncol < 5'd2) ? 5'd7 : 5'd14;
        else if (cls == CLS_H) br_off = (ncol == 5'd0) ? 5'd7 : 5'd14;
        else br_off = (nrow == 5'd0) ? 5'd7 : 5'd14;
    end
    // the first clock's results (captured in the first clock of L_BASE_W; for a block's first two coefficients in
    // L_POS and L_POS2), held until the next base request, and the request clock's sums
    logic [4:0] r_mag3;
    logic [6:0] r_mag15;
    logic [5:0] r_pos_off;
    logic [4:0] r_br_off;
    logic       r_pos_dc, r_hit;
    logic [3:0] fwd;                         // the level of the coefficient at pos that the level map did not hold,
    logic [1:0] fwd3;                        // and what it counts in the base context
    logic [4:0] m3;
    logic [6:0] m15;
    logic [2:0] ctx_m, ctx_b;
    logic [5:0] ctx_base_rq;
    logic [4:0] ctx_br_rq;
    always_comb begin
        fwd     = !r_hit ? 4'd0 : level_end;
        fwd3    = !r_hit ? 2'd0 : (st == L_BR_W) ? 2'd3 : base_lv[1:0];
`ifndef SYNTHESIS
        if (st == L_CTX && r_hit) begin fwd = level; fwd3 = 2'd3; end          // +range_slow: the level is in its register
`endif
        m3      = r_mag3 + 5'(fwd3);
        m15     = r_mag15 + 7'(fwd);
        ctx_m   = 3'((5'(m3 + 5'd1) >> 1) > 5'd4 ? 5'd4 : (5'(m3 + 5'd1) >> 1));
        ctx_base_rq = r_pos_dc ? 6'd0 : 6'(ctx_m) + r_pos_off;
        ctx_b   = 3'((7'(m15 + 7'd1) >> 1) > 7'd6 ? 7'd6 : (7'(m15 + 7'd1) >> 1));
        ctx_br_rq = 5'(ctx_b) + r_br_off;
    end
    // eob-position context for the first (last-in-scan) coefficient: Coeff_Base_Eob ctx 0..3
    logic [1:0] ctx_eob;
    always_comb begin
        if (c == 11'd0) ctx_eob = 2'd0;
        else if (c <= (area >> 3)) ctx_eob = 2'd1;
        else if (c <= (area >> 2)) ctx_eob = 2'd2;
        else ctx_eob = 2'd3;
    end

    // ---------------------------------------------------------------- CDF addresses
    // The size-class strides as a table rather than a product (k is 0..4): written as int'(k) * S, Vivado built the
    // address through a DSP (three DSP stages in the path from the transform-size register to the CDF memory's
    // address, 23 logic levels and -0.49 ns at 100 MHz routed).
    function automatic int mul5(input logic [2:0] k, input int s);
        case (k)
            3'd0:    return 0;
            3'd1:    return s;
            3'd2:    return 2 * s;
            3'd3:    return 3 * s;
            default: return 4 * s;
        endcase
    endfunction
    logic [CDF_AW-1:0] a_txb_skip, a_eob_pt, a_base_eob, a_br, a_dc_sign;
    logic [CDF_AW-1:0] a_base_rq;            // the base symbol's row, in the clock of its request
    logic [3:0] n_eob_pt;
    logic [2:0] br_ctx_sz;
    always_comb begin
        a_txb_skip = CDF_AW'(CDF_TXB_SKIP + mul5(tx_sz_ctx_now, CDF_TXB_SKIP_S0) + int'(az_ctx));
        case (eob_ms)
            3'd0: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_16  + (cfg_ptype ? 2 : 0) + int'(cls != CLS_2D)); n_eob_pt = 4'(CDF_EOB_PT_16_N - 1); end
            3'd1: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_32  + (cfg_ptype ? 2 : 0) + int'(cls != CLS_2D)); n_eob_pt = 4'(CDF_EOB_PT_32_N - 1); end
            3'd2: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_64  + (cfg_ptype ? 2 : 0) + int'(cls != CLS_2D)); n_eob_pt = 4'(CDF_EOB_PT_64_N - 1); end
            3'd3: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_128 + (cfg_ptype ? 2 : 0) + int'(cls != CLS_2D)); n_eob_pt = 4'(CDF_EOB_PT_128_N - 1); end
            3'd4: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_256 + (cfg_ptype ? 2 : 0) + int'(cls != CLS_2D)); n_eob_pt = 4'(CDF_EOB_PT_256_N - 1); end
            3'd5: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_512 + int'(cfg_ptype));                          n_eob_pt = 4'(CDF_EOB_PT_512_N - 1); end
            default: begin a_eob_pt = CDF_AW'(CDF_EOB_PT_1024 + int'(cfg_ptype));                     n_eob_pt = 4'(CDF_EOB_PT_1024_N - 1); end
        endcase
        a_base_eob  = CDF_AW'(CDF_COEFF_BASE_EOB + mul5(tx_sz_ctx, CDF_COEFF_BASE_EOB_S0) + (cfg_ptype ? CDF_COEFF_BASE_EOB_S1 : 0) + int'(ctx_eob));
        a_base_rq   = CDF_AW'(CDF_COEFF_BASE + mul5(tx_sz_ctx, CDF_COEFF_BASE_S0) + (cfg_ptype ? CDF_COEFF_BASE_S1 : 0) + int'(ctx_base_rq));
        br_ctx_sz   = tx_sz_ctx > 3'd3 ? 3'd3 : tx_sz_ctx;
        a_br        = CDF_AW'(CDF_COEFF_BR + mul5(br_ctx_sz, CDF_COEFF_BR_S0) + (cfg_ptype ? CDF_COEFF_BR_S1 : 0) + int'(ctx_br));
        a_dc_sign   = CDF_AW'(CDF_DC_SIGN + (cfg_ptype ? CDF_DC_SIGN_S0 : 0) + int'(dcs_ctx));
    end

    logic range_slow;                        // simulation: two clocks between a range symbol and the next base symbol, as before K60-286
`ifndef SYNTHESIS
    initial range_slow = $test$plusargs("range_slow") != 0;
`else
    assign range_slow = 1'b0;
`endif
    logic fast;                              // a symbol ends its coefficient and another follows: its base symbol is requested in this clock
    always_comb fast = lend && (c != 11'd0) && !(range_slow && st == L_BR_W);
`ifndef SYNTHESIS
    // The whole map, as it was built until K60-292: every level the contexts take from the window must be the one it has, in every run
    logic [3:0]    full [0:1023];
    logic [1023:0] full_ok;
    logic [3:0]    f_v [5];
    int            lw_n;                     // contexts compared
    always_comb for (int i = 0; i < 5; i++) f_v[i] = (nb_ok[i] && full_ok[nb_a[i]]) ? full[nb_a[i]] : 4'd0;
    always_ff @(posedge clk) begin
        if (rst) lw_n <= 0;
        if (lend) full[pos] <= level_end;
        if (st == S_IDLE) begin if (start_b && !start_a) full_ok <= '0; end
        else if (lend) full_ok[pos] <= 1'b1;
        if (!rst && (st == L_POS || st == L_POS2 || (st == L_BASE_W && lfirst)) && c != 11'd0) begin
            lw_n <= lw_n + 1;
            for (int i = 0; i < 5; i++)
                if (nb_v[i] != f_v[i]) $fatal(1, "coef_rd %m: LEVEL WINDOW: neighbour %0d of position %0d (tx %0d, class %0d) reads %0d, the whole map has %0d", i, pos_now, cfg_tx, cls, nb_v[i], f_v[i]);
        end
        if (!rst && lend && cls != CLS_2D && (bwl > 3'd4 || hlog > 3'd4)) $fatal(1, "coef_rd %m: LEVEL WINDOW: class %0d with a side over 16", cls);
    end
    final $display("[coef_rd] %m: level window equal to the whole map in %0d contexts", lw_n);
    // What a request of the next base symbol rests on (K60-286): the position in q0 is that of coefficient c - 1, and the sums
    // held since the first clock of this one, with its level added, are those of the level map as it will be.
    logic        slow_last;                  // +range_slow: L_STORE was the block's last coefficient
    logic [10:0] q0_i;                       // the scan index q0 was read at
    logic [4:0]  k_m3; logic [6:0] k_m15; logic [3:0] k_v; logic [5:0] k_r, k_c; logic [9:0] k_a;
    always_ff @(posedge clk) if (st == L_POS2 || (st == L_BASE_W && lfirst)) q0_i <= sidx_q;
    always_comb begin
        k_m3 = '0; k_m15 = '0;
        for (int i = 0; i < 5; i++) begin
            k_r = 6'(q0 >> bwl) + 6'(d_r[i]); k_c = 6'(q0 & ((10'd1 << bwl) - 10'd1)) + 6'(d_c[i]); k_a = 10'((16'(k_r) << bwl) + 16'(k_c));
            k_v = (k_r >= (6'd1 << hlog) || k_c >= (6'd1 << bwl)) ? 4'd0 : (k_a == pos) ? level_end : full_ok[k_a] ? full[k_a] : 4'd0;
            k_m3 += 5'(k_v > 4'd3 ? 4'd3 : k_v); if (i < 3) k_m15 += 7'(k_v);
        end
    end
    always_ff @(posedge clk) if (!rst && fast) begin
        if (q0_i != c - 11'd1) $fatal(1, "coef_rd %m: the position held for coefficient %0d is that of %0d", c - 11'd1, q0_i);
        if (m3 != k_m3 || m15 != k_m15) $fatal(1, "coef_rd %m: neighbour sums %0d and %0d for coefficient %0d at %0d, the level map has %0d and %0d", m3, m15, c - 11'd1, q0, k_m3, k_m15);
    end
    always_ff @(posedge clk) if (!rst && sq_done && st == L_BR_W && 5'(level) + 5'(sq_sym) > 5'd15) $fatal(1, "coef_rd %m: a level of %0d", 5'(level) + 5'(sq_sym));
`endif
    always_ff @(posedge clk) begin
        lfirst <= (st == L_CTX) || fast;
        if (st == L_POS || st == L_POS2 || (st == L_BASE_W && lfirst)) begin
            r_mag3 <= mag3; r_mag15 <= mag15; r_pos_off <= pos_off; r_br_off <= br_off; r_pos_dc <= pos_dc;
            r_hit <= hit && (st != L_POS);
        end
    end
`ifndef SYNTHESIS
    // the kind of symbol requested in this clock (simulation profiling, K60-186: tile_syntax's entropy profile reads it
    // through the hierarchy): 0 all_zero, 1 eob_pt, 2 eob_extra, 3 eob bit, 4 base (eob coefficient), 5 base, 6 range,
    // 7 dc_sign, 8 sign, 9 Golomb length bit, 10 Golomb data bit
    logic [3:0] prof_cls;
    always_comb begin
        case (st)
            S_IDLE:    prof_cls = start_b ? 4'd1 : 4'd0;
            B_EOBPT_W: prof_cls = 4'd2;
            B_EXTRA_W, B_XBIT_W: prof_cls = 4'd3;
            L_POS:     prof_cls = 4'd4;
            L_CTX:     prof_cls = 4'd5;
            L_BASE_W:  prof_cls = fast ? 4'd5 : 4'd6;
            L_BR_W:    prof_cls = fast ? 4'd5 : 4'd6;
            P_SCAN:    prof_cls = (tos[13:4] == 10'd0) ? 4'd7 : 4'd8;
            P_CHK:     prof_cls = (pos == 10'd0) ? 4'd7 : 4'd8;
            P_SIGN_W:  prof_cls = (lv == 4'd15) ? 4'd9 : 4'd8;
            P_GLEN_W:  prof_cls = sq_sym[0] ? 4'd10 : 4'd9;
            P_GDATA_W: prof_cls = 4'd10;
            default:   prof_cls = 4'd0;
        endcase
    end
`endif

    // ---------------------------------------------------------------- sequencer requests (combinational)
    always_comb begin
        sq_go = 1'b0; sq_addr = '0; sq_n = 4'd1; sq_kind = 2'd0;
        case (st)
            S_IDLE:  begin sq_go = start_a || start_b; sq_addr = start_a ? a_txb_skip : a_eob_pt; sq_n = start_a ? 4'd1 : n_eob_pt; end
            L_POS:   begin sq_go = 1'b1; sq_addr = a_base_eob; sq_n = 4'd2; end
`ifndef SYNTHESIS
            L_CTX:   begin sq_go = 1'b1; sq_addr = a_base_rq; sq_n = 4'd3; end
`endif
            P_SCAN:  begin sq_go = 1'b1; if (tos[13:4] == 10'd0) begin sq_addr = a_dc_sign; sq_n = 4'd1; end else sq_kind = 2'd2; end
            P_CHK:   begin sq_go = 1'b1; if (pos == 10'd0) begin sq_addr = a_dc_sign; sq_n = 4'd1; end else sq_kind = 2'd2; end
            default: ;
        endcase
        // Equiprobable bits are requested in the clock the symbol before them arrives (K60-186; each had a request
        // state of its own, one clock more a bit): the eob bits behind eob_extra and behind each other, the first
        // Golomb length bit behind the sign, the length and data bits behind each other, and the sign of the
        // coefficient after one finished here (never the first of the pass, so never dc_sign). The sequencer hands such a
        // bit to msac in the same clock (sym_seq LIT, K60-286), so bits behind bits take one clock each.
        if (fast) begin sq_go = 1'b1; sq_addr = a_base_rq; sq_n = 4'd3; end   // never the eob coefficient
        // a range symbol in the clock the symbol before it arrives (the base symbol, or a range symbol of 3)
        if (sq_done && ((st == L_BASE_W && base_lv > 4'd2) || (st == L_BR_W && sq_sym == 4'd3 && br_i != 2'd3))) begin
            sq_go = 1'b1; sq_addr = a_br; sq_n = 4'd3;
        end
        if (sq_done) case (st)
            B_EXTRA_W: if (eob_pt - 4'd2 > 4'd1) begin sq_go = 1'b1; sq_kind = 2'd2; end
            B_XBIT_W:  if (xbit_i + 4'd1 < eob_pt - 4'd2) begin sq_go = 1'b1; sq_kind = 2'd2; end
            P_SIGN_W:  if (lv == 4'd15 || !p_last) begin sq_go = 1'b1; sq_kind = 2'd2; end
            P_GLEN_W:  if (sq_sym[0] ? (glen >= 5'd2) : (glen < GLEN_MAX)) begin sq_go = 1'b1; sq_kind = 2'd2; end
            P_GDATA_W: if (gi != 5'd0) begin sq_go = 1'b1; sq_kind = 2'd2; end
            default: ;
        endcase
        // eob_extra: issued from B_EOBPT_W on the response (see FSM); modelled as its own request cycle below
        if (st == B_EOBPT_W && sq_done && (4'(sq_sym) + 4'd1) >= 4'd3) begin
            sq_go = 1'b1; sq_kind = 2'd0; sq_n = 4'd1;
            sq_addr = CDF_AW'(CDF_EOB_EXTRA + mul5(tx_sz_ctx, CDF_EOB_EXTRA_S0) + (cfg_ptype ? CDF_EOB_EXTRA_S1 : 0) + int'(sq_sym) + 1 - 3);
        end
    end

    // ---------------------------------------------------------------- main FSM
    logic [10:0] eob_from_pt;
    always_comb begin
        // eobPt = sym + 1; eob = eobPt < 2 ? eobPt : (1 << (eobPt - 2)) + 1
        eob_from_pt = (4'(sq_sym) + 4'd1) < 4'd2 ? 11'(4'(sq_sym) + 4'd1) : (11'd1 << (4'(sq_sym) + 4'd1 - 4'd2)) + 11'd1;
    end
    logic [19:0] val20;
    always_comb val20 = (lv == 4'd15) ? gx + 20'd14 : 20'(lv);
    logic [6:0] cul_sum;
    always_comb cul_sum = 7'(cul) + 7'(val20 > 20'd63 ? 20'd63 : val20);
    assign done_b = !rst && (st == P_STORE || fin) && p_last;
    assign done_a = (st == A_W) && sq_done;  // in the clock the symbol arrives (K60-41)
    assign all_zero = sq_sym[0];             // valid with done_a
    logic sign_w;                            // the sign of the coefficient being stored
    always_comb sign_w = fin ? sq_sym[0] : sign;

    assign lev_we  = (st == L_BASE_W) || (st == L_BR_W);
    assign lev_set = lend;
    always_comb begin
        lev_wd = levw(lpos[6:3]);
        for (int k = 0; k < 8; k++) if (lev_set && lpos[2:0] == 3'(k)) lev_wd[4*k +: 4] = level_end;
    end
    always_ff @(posedge clk) if (lev_we && !rst) lev[lpos[6:3]] <= lev_wd;
    always_ff @(posedge clk)
        if (st == S_IDLE) begin if (start_b && !start_a && lw_fault != 3) lev_ok <= '0; end
        else if (lev_we) lev_ok[lpos[6:3]] <= 1'b1;

    always_ff @(posedge clk) begin
        if (rst) begin
            st <= S_IDLE; nonconformant <= 1'b0;
        end else begin
            case (st)
                S_IDLE: begin
                    if (start_a) begin
                        st <= A_W;
                        nonconformant <= 1'b0;
                    end else if (start_b) begin
                        st <= B_EOBPT_W;                   // eob_pt requested this cycle
                        cul <= 6'd0; dccat <= 2'd0; eob <= 11'd0;
                    end
                end
                A_W: if (sq_done) begin
                    st <= S_IDLE;                         // done_a, all_zero
                end
                // ---- eob
                B_EOBPT_W: if (sq_done) begin
                    eob_pt <= 4'(sq_sym) + 4'd1;
                    eob <= eob_from_pt;
                    if ((4'(sq_sym) + 4'd1) >= 4'd3) st <= B_EXTRA_W;       // eob_extra requested this cycle
                    else st <= L_SCAN;
                end
                B_EXTRA_W: if (sq_done) begin
                    if (sq_sym[0]) eob <= eob + (11'd1 << (eob_pt - 4'd3));
                    xbit_i <= 4'd1;
                    st <= (eob_pt - 4'd2 > 4'd1) ? B_XBIT_W : L_SCAN;       // bits for i in 1 .. eobPt-3 (the first requested this cycle)
                end
                B_XBIT_W: if (sq_done) begin
                    // eobShift = (eobPt - 2) - 1 - i
                    if (sq_sym[0]) eob <= eob + (11'd1 << (eob_pt - 4'd3 - xbit_i));
                    xbit_i <= xbit_i + 4'd1;
                    st <= (xbit_i + 4'd1 < eob_pt - 4'd2) ? B_XBIT_W : L_SCAN;   // the next bit requested this cycle
                end
                // ---- level pass, c = eob-1 .. 0  (eob >= 1 here since all_zero == 0)
                L_SCAN: begin c <= eob - 11'd1; st <= L_POS; end   // scan ROM addressed with eob - 1
                L_POS:  st <= L_POS2;                              // coeff_base_eob requested; pos and the sums of c's contexts captured
                L_POS2: begin ctx_br <= ctx_br_rq; st <= L_BASE_W; end   // the same for c - 1, whose neighbour c may be
                L_BASE_W, L_BR_W: if (sq_done) begin
                    if (st == L_BASE_W) br_i <= 2'd0; else br_i <= br_i + 2'd1;
                    level <= level_end;
                    if (!lend) st <= L_BR_W;                       // a range symbol requested this cycle
                    else begin                                     // the coefficient's last symbol: its level is stored here
                        if (c == 11'd0) st <= P_SCAN;
                        else begin c <= c - 11'd1; ctx_br <= ctx_br_rq; st <= L_BASE_W; end   // fast: the next base symbol requested this cycle
`ifndef SYNTHESIS
                        if (range_slow && st == L_BR_W) st <= L_STORE;
                        slow_last <= (c == 11'd0);
`endif
                    end
                end
`ifndef SYNTHESIS
                L_STORE: st <= slow_last ? P_SCAN : L_CTX;
                L_CTX: begin ctx_br <= ctx_br_rq; st <= L_BASE_W; end
`endif
                // ---- sign / escape pass over the stack: the non-zero coefficients in scan order
                P_SCAN, P_CHK: begin                               // the request of a visit's sign that is not behind another; P_SCAN: the first, of tos
                    sign <= 1'b0; gx <= 20'd1; glen <= 5'd0;
                    st <= P_SIGN_W;
                end
                P_SIGN_W: if (sq_done) begin
                    sign <= sq_sym[0];
                    if (lv == 4'd15) begin glen <= 5'd1; st <= P_GLEN_W; end     // the first length bit requested this cycle (glen is 0 here)
                    else if (p_last) st <= S_IDLE;                               // fin: stored below, done_b
                    // else the next sign is requested this cycle and the state stays
                end
                P_GLEN_W: if (sq_done) begin                       // glen: the length bits read, this one included
                    if (sq_sym[0]) begin
                        // length-1 data bits follow (i = length-2 .. 0), the first requested this cycle
                        if (glen >= 5'd2) begin gi <= glen - 5'd2; st <= P_GDATA_W; end
                        else st <= P_STORE;
                    end else if (glen >= GLEN_MAX) begin
                        nonconformant <= 1'b1; st <= P_STORE;
                    end else glen <= glen + 5'd1;                  // the next length bit requested this cycle
                end
                P_GDATA_W: if (sq_done) begin
                    gx <= {gx[18:0], sq_sym[0]};
                    if (gi == 5'd0) st <= P_STORE;
                    else gi <= gi - 5'd1;                          // the next data bit requested this cycle
                end
                P_STORE: begin                                     // a coefficient with a Golomb part: stored below
                    if (p_last) st <= S_IDLE;                      // done_b
                    else st <= P_CHK;
                end
                default: st <= S_IDLE;
            endcase
            // the coefficient's store (the push itself: cq_we below): in P_STORE, or in the clock the sign arrives (fin)
            if ((st == P_STORE || fin) && lv != 4'd0) begin
                cul <= cul_sum > 7'd63 ? 6'd63 : cul_sum[5:0];
                if (pos == 10'd0) dccat <= sign_w ? 2'd1 : 2'd2;      // from the level before the 20-bit mask (spec 5.11.39): a golomb value of 2^20 wraps to 0 but keeps its category
            end
        end
    end

    // pos: in the level pass the scan result, captured when leaving L_POS (the pass's first coefficient) and whenever
    // the pass moves to its next coefficient. In the sign pass pos and lv are a stack entry: the one pushed last for
    // the first visit (P_SCAN), then the memory's output at the end of each visit.
    always_ff @(posedge clk)
        if (st == P_SCAN) {pos, lv} <= tos;
        else if (step) {pos, lv} <= sk_q;
        else if (lend) pos <= q0;                                           // level pass, two positions read ahead
        else if (st == L_POS) pos <= pos_now;

    assign eob_o = eob;
    assign cul_level = cul;
    assign dc_category = dccat;

    // ---------------------------------------------------------------- the coefficient store
    // One push per stored coefficient (the condition of the store above; a stack entry's level is never 0, so the
    // block's pushes are sp, the entries its level pass put on the stack: nnz_o). A value may still be 0: a Golomb
    // value of 2^20 wraps to 0 in the 20-bit mask and keeps its entry, as it kept its non-zero flag.
    // Pointers of CQ_AW + 1 bits; the memory has a registered read (sram_1r1w), addressed by the read pointer in the
    // clock of cq_pop. A read and a write never meet at one address: that would be a pop of an empty store or a push
    // into a full one (COLLIDE = 0; both are fatal in simulation).
    // Room: cq_free is the free entries a clock late (a register, so the block level's start does not hang off the
    // pointers' subtraction); late only makes it smaller than it is, unless a push fell in the clock before, and the
    // last push of a block lies several clocks before the next block's start_a. cq_room compares it with the block's
    // largest count, which is the adjusted size's area (1024, 512 for 16x64 / 64x16, w * h below), a power of two:
    // its log2 is registered at start_a (cq_l2, a register of its own: the comparison is no load on bwl / hlog, the
    // start of the context engine's paths), so cq_room is the answer for this block from the clock after start_a on.
    always_comb begin
        cq_we = !rst && (st == P_STORE || fin) && (lv != 4'd0);
        cq_wd = {pos, sign_w ? -21'(val20) : 21'(val20)};
    end
    sram_1r1w #(.DW(31), .AW(CQ_AW), .BLOCK(1'b1), .COLLIDE(1'b0)) u_cq (.clk, .we(cq_we), .wa(cq_wp[CQ_AW-1:0]), .wd(cq_wd),
                                                                       .re(cq_pop), .ra(cq_rp[CQ_AW-1:0]), .rd(cq_data));
    assign cq_count = cq_wp - cq_rp;
    always_ff @(posedge clk) begin
        if (rst || flush) begin cq_wp <= '0; cq_rp <= '0; end
        else begin
            if (cq_we) cq_wp <= cq_wp + 1'b1;
            if (cq_pop) cq_rp <= cq_rp + 1'b1;
        end
        cq_free <= (CQ_AW + 1)'(CQ_DEPTH) - cq_count;
    end
    assign cq_room = (cq_free >> cq_l2) != '0;
    assign nnz_o = sp;
`ifndef SYNTHESIS
    initial if (CQ_DEPTH < 1024 || (1 << CQ_AW) != CQ_DEPTH) $fatal(1, "coef_rd: CQ_DEPTH %0d is not a power of two of at least 1024", CQ_DEPTH);
    logic [13:0] k_stk [0:1023];             // the stack as pushed: every visit is the entry it should be, whatever the read's pace
    always_ff @(posedge clk) begin
        if (sk_we) k_stk[sp[9:0]] <= sk_wd;
        if (!rst && (st == P_STORE || fin) && ({pos, lv} != k_stk[10'(rem)] || lv == 4'd0)) $fatal(1, "coef_rd %m: visit of {%0d, %0d}, entry %0d of the stack is {%0d, %0d}", pos, lv, rem, k_stk[10'(rem)][13:4], k_stk[10'(rem)][3:0]);
    end
    logic [10:0] cq_blk;                     // pushes of the block being decoded
    always_ff @(posedge clk) if (!rst) begin
        if (cq_we && cq_count == (CQ_AW + 1)'(CQ_DEPTH)) $fatal(1, "coef_rd %m: push into a full coefficient store");
        if (cq_pop && cq_count == '0) $fatal(1, "coef_rd %m: pop from an empty coefficient store");
        if ((start_a || start_b) && st != S_IDLE) $fatal(1, "coef_rd %m: a start in state %0d (done_a comes in phase A's last clock)", st);
        if (st == S_IDLE && start_b && !cq_room) $fatal(1, "coef_rd %m: phase B started without room in the coefficient store (%0d held)", cq_count);
        if (st == S_IDLE && start_b) cq_blk <= 11'd0; else if (cq_we) cq_blk <= cq_blk + 11'd1;
        if (done_b && cq_blk + 11'(cq_we) != sp) $fatal(1, "coef_rd %m: %0d pushes for a block of %0d non-zero coefficients", cq_blk + 11'(cq_we), sp);
        if (sq_done && st == L_POS2) $fatal(1, "coef_rd %m: coeff_base_eob a clock early");
    end
`endif
endmodule
