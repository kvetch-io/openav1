// The window of events reconstruction works in: the oldest DEPTH events of a tile engine, fed from the engine's
// deep store (ev_store, K60-202) one a clock while there is room. Events, in decode order: superblock start (7.11
// BlockDecoded clear, cdef_idx clear), block record, transform block record. A transform block's non-zero
// coefficients are in its engine's coefficient store (coef_rd, K60-201), pushed before the record was offered to
// the store and popped by reconstruction when it takes the record.
//
// Early block take (2026-11-09): reconstruction's block FSM may take the next block record before the transform
// events ahead of it are consumed (they wait for that block's prediction to land, which kept the next block behind
// them). Every record carries its block's slot (pslot: one further per block record pushed, modulo NBQ; a transform
// record takes its block's: the record copy reconstruction keeps the block in, K60-208); nb_* is the next untaken
// block record at or after the head, found by a scan that passes one superblock start of the row being decoded and
// stops at the next, and passes records already taken while fewer than NBQ - 1 of them wait (registered pointer,
// validated live); nb_pop marks it taken, and a taken record is popped as a no-op when it reaches the head
// (ev_taken), so the pop order seen by the frame-state tap is unchanged.
module rec_fifo
  import syn_pkg::*;
#(
    parameter int DEPTH = 32,
    parameter int NBQ = 4                 // block records the reconstruction stage holds: at most NBQ - 1 taken records wait in the queue (K60-208)
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        flush,                // tile start
    // producer (ev_store): its oldest event, taken when in_valid && in_ready
    input  logic        in_valid,
    input  logic [1:0]  in_kind,              // 0 transform block, 1 block record, 2 superblock start
    input  logic        in_tile,              // superblock start: of the engine's second tile (tile_engines TPE = 2; else 0)
    input  logic [MIW-1:0] in_sb_r, in_sb_c,
    input  brec_e_t     in_blk_e,             // a block record but for its extension words ...
    input  brec_m_t     in_blk_m,
    input  logic        in_xv,                // ... which come before it and with it, one a clock: word in_xk, taken when in_ready
    input  logic [1:0]  in_xk,
    input  logic [BREC_X-1:0] in_x,
    input  tx_rec_t     in_tx,
    output logic        in_ready,
    // consumer (recon_top): head of the queue
    output logic        ev_valid,
    output logic [1:0]  ev_kind,              // 0 transform block, 1 block record, 2 superblock start
    output logic [MIW-1:0] ev_sb_r, ev_sb_c,
    output blk_rec_t    ev_blk,               // without the shared space (sh reads 0): only frame_state_w reads the head's
    output tx_rec_t     ev_tx,
    input  logic        ev_pop,
    output logic [$clog2(NBQ)-1:0] ev_slot,   // the head record's block slot (a transform record: its block's)
    output logic        ev_taken,             // the head is a block record already taken early (pop it as a no-op)
    // The transform event after the one at the head (K60-274): right behind it, or behind one block record that is taken
    // already (bq holds it); never past a superblock start. From registers, two clocks after the pop before at the earliest;
    // it stands until the next pop.
    output logic        n2_valid,
    output tx_rec_t     n2_tx,
    output logic [$clog2(NBQ)-1:0] n2_slot,
    output logic        nb_valid,             // the next untaken block record at or after the head (no superblock event before it)
    output blk_rec_t    nb_blk,
    output logic [$clog2(NBQ)-1:0] nb_slot,
    output logic        nb_at_head,           // that record is the head itself
    input  logic        nb_pop,               // taken early (not at the head)
    // Across a superblock start (2026-11-21): the next block record may lie behind ONE superblock start of the
    // superblock row being decoded. Reconstruction then does that start's cdef_idx clear before it takes the block
    // (nb_sb with the superblock's position; it answers nb_sb_ack in the cycle of the clear), and the start itself,
    // when it reaches the head, only resets the transform side's state (ev_sb_early).
    output logic        nb_sb,                // the record offered is behind a superblock start whose clear is still owed
    output logic [MIW-1:0] nb_sb_r, nb_sb_c,
    input  logic        nb_sb_ack,
    output logic        ev_sb_early           // the head is a superblock start whose clear was done early
);
    localparam int AW = $clog2(DEPTH);
    // kind_q, taken_q and srow_q are read at every entry by the scan below: flip-flops by intent (ram_style says so;
    // without it Vivado tries a RAM first and reports Synth 8-4767)
    (* ram_style = "registers" *) logic [1:0] kind_q [0:DEPTH-1];
    // record queues as flat vectors in distributed RAM (struct-typed arrays became 14k flops + read muxes)
    localparam int BW = BREC_1, TXW = $bits(tx_rec_t);      // blk_q: a record's event part and main word; the shared space is beside it (g_x)
    (* ram_style = "distributed" *) logic [BW-1:0]  blk_q [0:DEPTH-1];
    logic [BW-1:0] ev_q, nb_q;                             // its two read registers: the head's record, the next untaken one
    (* ram_style = "distributed" *) logic [TXW-1:0] tx_q  [0:DEPTH-1];
    logic [MIW-1:0] sbr_q  [0:DEPTH-1], sbc_q [0:DEPTH-1];
    localparam int SW = $clog2(NBQ);
    logic [SW-1:0] slot_q [0:DEPTH-1];                     // the record's block slot
    (* ram_style = "registers" *) logic taken_q [0:DEPTH-1];   // block record taken early
    // two write ports (push clears, the early take sets): flip-flops by intent, not a RAM that failed to infer
    (* ram_style = "registers" *) logic sbdone_q [0:DEPTH-1];  // superblock start: its cdef_idx clear was done early
    // superblock start: same row and same tile as the start pushed before it (the tile, K60-179: with two tiles in the queue
    // the start behind a tile's last superblock can be the other tile's first of the same row. A record behind it is not
    // reconstruction's yet: another engine's columns may come first, and the column bounds are still the first tile's). The scan below reaches a start only when every start
    // pushed before it has been popped, so "the start before it" is the last one popped and this bit says "a start of
    // the row and tile being decoded" without comparing every queued row against the current one (32 comparators of MIW bits,
    // and sbr_q in 416 flip-flops: Synth 8-4767 on the first version, 2026-11-22).
    (* ram_style = "registers" *) logic srow_q [0:DEPTH-1];
    logic [MIW-1:0] last_sbr; logic last_sbv, last_tile;   // the row of the last superblock start pushed, and its tile
    logic [SW-1:0] pslot, pslot_nx;                        // slot of the block being pushed, and of the next block
    assign pslot_nx = (pslot == SW'(NBQ - 1)) ? '0 : pslot + 1'b1;
    logic [AW-1:0] wr, rd;
    logic [AW:0]   count;
    logic          push;
    logic [1:0]    push_kind;
    assign in_ready = (count != (AW + 1)'(DEPTH));
    assign push = in_valid && in_ready;
    assign push_kind = in_kind;
    assign ev_valid = (count != '0);
    brec_e_t ev_e, nb_e; brec_m_t ev_m, nb_m;
    rec_sh_t nb_x;                                    // the shared space of the record offered
    assign {ev_e, ev_m} = ev_q; assign {nb_e, nb_m} = nb_q;
    assign ev_blk = brec_whole(ev_e, ev_m, '0);
    assign ev_tx = tx_rec_t'(tx_q[rd]);
    // The head itself, from registers (K60-317): hd_* is the entry at rd whenever the queue holds one. Selected by rd from the 32 entries it came
    // 0.7 ns after the clock, in front of the engine select, the column compare, reconstruction's answer and everything that hangs on the pop. So
    // the entry behind the head is selected (from rd alone), and the pop only chooses between it and the head as it stands. Two writes reach an
    // entry that is, or becomes, the head: taken early (nb_pop) and cleared early (nb_sb_ack); and an event that arrives at an empty queue, or
    // while the only one is popped, is the head at once (in_hd).
    logic [1:0]     hd_kind;
    logic           hd_taken, hd_sbdone;
    logic [SW-1:0]  hd_slot;
    logic [MIW-1:0] hd_sbr, hd_sbc;
    logic [AW-1:0]  rd1;                               // the entry behind the head
    logic [AW-1:0]  nb_idx, nb_sbi;                    // the record offered early, and the start that was passed for it (below)
    logic           in_hd;                             // the event being pushed is the head in the next clock
    int             hd_fault;
`ifdef SYNTHESIS
    assign hd_fault = 0;
`else
    initial if (!$value$plusargs("hd_fault=%d", hd_fault)) hd_fault = 0;      // planted faults: each has to be found
`endif
    assign rd1 = rd + AW'(1);
    assign in_hd = push && (ev_pop ? (wr == rd1) : (wr == rd)) && !(hd_fault == 3 && ev_pop);
    always_ff @(posedge clk) begin
        if (in_hd) begin
            hd_kind <= push_kind; hd_taken <= 1'b0; hd_sbdone <= 1'b0; hd_slot <= (push_kind == 2'd1) ? pslot_nx : pslot; hd_sbr <= in_sb_r; hd_sbc <= in_sb_c;
        end else if (ev_pop) begin
            hd_kind   <= kind_q[rd1];
            hd_taken  <= taken_q[rd1] || (nb_pop && nb_idx == rd1 && hd_fault != 1);
            hd_sbdone <= sbdone_q[rd1] || (nb_sb_ack && nb_sbi == rd1 && hd_fault != 4);
            hd_slot   <= slot_q[rd1]; hd_sbr <= sbr_q[rd1]; hd_sbc <= sbc_q[rd1];
        end else begin
            if (nb_pop && nb_idx == rd) hd_taken <= 1'b1;
            if (nb_sb_ack && nb_sbi == rd && hd_fault != 2) hd_sbdone <= 1'b1;
        end
    end
`ifdef SYNTHESIS
    assign ev_kind = hd_kind; assign ev_slot = hd_slot; assign ev_sb_r = hd_sbr; assign ev_sb_c = hd_sbc;
    assign ev_taken = (hd_kind == 2'd1) && hd_taken; assign ev_sb_early = (hd_kind == 2'd2) && hd_sbdone;
`else
    // simulation: what stands here while there is no head, or no superblock start, is wrong in every bit: nobody may use it
    logic hd_sb; assign hd_sb = ev_valid && (hd_kind == 2'd2);
    assign ev_kind = ev_valid ? hd_kind : ~hd_kind; assign ev_slot = ev_valid ? hd_slot : ~hd_slot;
    assign ev_sb_r = hd_sb ? hd_sbr : ~hd_sbr; assign ev_sb_c = hd_sb ? hd_sbc : ~hd_sbc;
    assign ev_taken = ((hd_kind == 2'd1) && hd_taken) ^ !ev_valid; assign ev_sb_early = ((hd_kind == 2'd2) && hd_sbdone) ^ !ev_valid;
    always_ff @(posedge clk) if (!rst && ev_valid) begin
        if (hd_kind != kind_q[rd] || hd_slot != slot_q[rd] || (hd_kind == 2'd1 && hd_taken != taken_q[rd])
            || (hd_kind == 2'd2 && (hd_sbdone != sbdone_q[rd] || hd_sbr != sbr_q[rd] || hd_sbc != sbc_q[rd])))
            $fatal(1, "rec_fifo: the head's registers (kind %0d taken %b cleared %b slot %0d at %0d, %0d) are not entry %0d (kind %0d taken %b cleared %b slot %0d at %0d, %0d)",
                   hd_kind, hd_taken, hd_sbdone, hd_slot, hd_sbr, hd_sbc, rd, kind_q[rd], taken_q[rd], sbdone_q[rd], slot_q[rd], sbr_q[rd], sbc_q[rd]);
    end
    // what tb/formal/rec_fifo_head.py takes for granted when it proves that for any stream
    always_ff @(posedge clk) if (!rst && !flush) begin
        if (ev_pop && count == '0) $fatal(1, "rec_fifo: a pop of an empty queue");
        if (nb_pop && !nb_valid) $fatal(1, "rec_fifo: an early take and no record offered");
        if (nb_sb_ack && !nb_sb) $fatal(1, "rec_fifo: an early clear and no start offered");
        if (in_valid && in_kind == 2'd3) $fatal(1, "rec_fifo: an event of no kind");
    end
`endif
    // the next untaken block record: scanned from the head (the stop rules are in the loop); the pointer is registered
    // (the scan is a long priority chain) and validated against the live flags, so a stale pointer never reads as valid
    logic [AW-1:0] nb_scan, sb_scan;
    logic          nb_found, sb_passed;
    // The scan (timing, K60-163, 2026-12-03): the stop rules below, walked from the head, give the same answer as two
    // one-hot picks over the absolute slots: the first and the second event of the queue in queue order (a block record,
    // taken or not, or a superblock start; transform records are passed over). The first is the record when it is an
    // untaken block record; when it is a start that may be passed, the second is, if it is an untaken block record;
    // anything else stops the scan. The walk this replaces (for k: i = rd + k, a 32-way select per step) was a
    // 35-level path rd -> nb_idx in the four engines' queues of u200-k4b590-2fdcb8e (-0.006 ns at 90 MHz). The rules,
    // as the walk had them: stop at a superblock event, and at a block record already taken early: the transform
    // events before it belong to the block whose slot the next record would reuse (bq[slot]), so that record may be
    // taken only once the head has passed them (one block ahead of event consumption at most). One superblock start
    // may be passed: not the head itself (reconstruction takes that one the usual way), and only a start of the row
    // and tile being decoded, so every hold that acts on a superblock row (the frame window, the row store, the engine
    // arbiter's row order) has already let this row through. A stream of one 64x64 block per superblock had every
    // record behind a start: the block FSM idled 27 % of each block (2026-11-21).
    // Queue order from the head: slots rd .. DEPTH-1, then 0 .. rd-1 (first_from: the lowest set bit at or above rd,
    // else the lowest set bit).
    function automatic logic [DEPTH-1:0] first_from(input logic [DEPTH-1:0] v, input logic [DEPTH-1:0] hi);
        logic [DEPTH-1:0] a;
        a = v & hi;
        return (a != '0) ? (a & (~a + 1'b1)) : (v & (~v + 1'b1));
    endfunction
    function automatic logic [AW-1:0] onehot_idx(input logic [DEPTH-1:0] oh);
        logic [AW-1:0] r;
        r = '0;
        for (int j = 0; j < DEPTH; j++) if (oh[j]) r = r | AW'(j);
        return r;
    endfunction
    logic [DEPTH-1:0] sc_hi, sc_head, sc_s, sc_b, sc_t, sc_r, sc_ev, sc_f1, sc_f2;
    logic             sc_b1, sc_b2;
    logic [AW:0]      sc_nt;                              // taken block records in the queue
    always_comb begin
        for (int j = 0; j < DEPTH; j++) begin
            logic in_q;
            in_q = (AW + 1)'(AW'(AW'(j) - rd)) < count;      // slot j holds an entry (queue position j - rd)
            sc_hi[j]   = AW'(j) >= rd;
            sc_head[j] = AW'(j) == rd;
            sc_s[j] = in_q && (kind_q[j] == 2'd2);
            sc_b[j] = in_q && (kind_q[j] == 2'd1) && !taken_q[j];
            sc_t[j] = in_q && (kind_q[j] == 2'd1) && taken_q[j];
            sc_r[j] = srow_q[j];
        end
        // records already taken are passed over (K60-208); how many may wait is the count below. With NBQ = 2 this is the
        // rule as it was: every taken record lies before every untaken one, so one taken record anywhere stopped the scan
        sc_ev = sc_s | sc_b;
        sc_nt = '0;
        for (int j = 0; j < DEPTH; j++) sc_nt = sc_nt + (AW + 1)'(sc_t[j]);
        sc_f1 = first_from(sc_ev, sc_hi);
        sc_f2 = first_from(sc_ev & ~sc_f1, sc_hi);
        sc_b1 = |(sc_f1 & sc_b);
        sb_passed = |(sc_f1 & sc_s & sc_r & ~sc_head);
        sc_b2 = sb_passed && |(sc_f2 & sc_b);
        nb_found = (sc_b1 || sc_b2) && (sc_nt < (AW + 1)'(NBQ - 1));
        nb_scan = sc_b1 ? onehot_idx(sc_f1) : sc_b2 ? onehot_idx(sc_f2) : rd;
        sb_scan = sb_passed ? onehot_idx(sc_f1) : rd;
    end
    logic nb_q_valid, nb_sb_q;
    always_ff @(posedge clk) begin
        if (rst || flush) begin nb_q_valid <= 1'b0; nb_idx <= '0; nb_sb_q <= 1'b0; nb_sbi <= '0; end
        else begin nb_q_valid <= nb_found; nb_idx <= nb_scan; nb_sb_q <= nb_found && sb_passed; nb_sbi <= sb_scan; end
    end
    // live validation: still an untaken block record inside the queue (a pop never passes an untaken block record,
    // and a superblock event never appears between the head and a record already behind one)
    assign nb_valid = nb_q_valid && (kind_q[nb_idx] == 2'd1) && !taken_q[nb_idx] && ((AW + 1)'(nb_idx - rd) < count);
    // the start that was passed, validated live: still a superblock start between the head and the record (once it has
    // been popped the record is simply the next one), its clear not yet done
    assign nb_sb = nb_valid && nb_sb_q && (kind_q[nb_sbi] == 2'd2) && (AW'(nb_sbi - rd) < AW'(nb_idx - rd)) && !sbdone_q[nb_sbi];
    assign nb_sb_r = sbr_q[nb_sbi];
    assign nb_sb_c = sbc_q[nb_sbi];
    assign nb_blk = brec_whole(nb_e, nb_m, nb_x);
    assign nb_slot = slot_q[nb_idx];
    assign nb_at_head = nb_valid && (nb_idx == rd);
    logic [AW-1:0] n2_p1, n2_p2, n2_idx;
    logic          n2_a, n2_b;
    assign n2_p1 = rd1; assign n2_p2 = rd + AW'(2);
    assign n2_a = (count > (AW + 1)'(1)) && (kind_q[n2_p1] == 2'd0);
    assign n2_b = (count > (AW + 1)'(2)) && (kind_q[n2_p1] == 2'd1) && taken_q[n2_p1] && (kind_q[n2_p2] == 2'd0);
    assign n2_idx = n2_a ? n2_p1 : n2_p2;
    always_ff @(posedge clk) begin
        n2_valid <= !rst && !flush && !ev_pop && ev_valid && (hd_kind == 2'd0) && (n2_a || n2_b);
        if (!n2_valid) begin n2_tx <= tx_rec_t'(tx_q[n2_idx]); n2_slot <= slot_q[n2_idx]; end
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(!n2_valid && push && push_kind == 2'd0 && !(rst || flush) && wr == n2_idx)) n2_tx <= tx_rec_t'(~tx_q[n2_idx]);
`endif
    end
`ifndef SYNTHESIS
    // what is offered is the transform event that becomes the head next, its block's record taken, no start between
    tx_rec_t n2_chk; logic n2_chk_v;
    always_ff @(posedge clk) begin
        if (rst || flush) n2_chk_v <= 1'b0;
        else begin
            if (n2_valid && ev_pop) begin n2_chk <= n2_tx; n2_chk_v <= 1'b1; end
            else if (n2_chk_v && ev_valid) begin
                if (kind_q[rd] == 2'd2 || (kind_q[rd] == 2'd1 && !taken_q[rd]) || (kind_q[rd] == 2'd0 && ev_tx != n2_chk))
                    $fatal(1, "rec_fifo: the event offered behind the head (block at (%0d,%0d)) is not the next one: kind %0d taken %b", n2_chk.x, n2_chk.y, kind_q[rd], taken_q[rd]);
                if (kind_q[rd] == 2'd0) n2_chk_v <= 1'b0;
            end
            if (n2_valid && !(ev_valid && kind_q[rd] == 2'd0)) $fatal(1, "rec_fifo: an event offered behind a head that is no transform event");
        end
    end
    // a tile starts with an empty queue: nothing is lost, and nothing is offered behind the head in that clock (K60-274, rule 4)
    always_ff @(posedge clk) if (!rst && flush && ev_valid) $fatal(1, "rec_fifo: a tile starts with %0d events left in the queue", count);
`endif
    // the queue memories in their own processes (one write port each, no reset: the RAM template)
    // blk_q is read when its answer can change, not in every clock (K60-273: 638 bits, two ports, four engines), and the answer stands:
    // the head's record when the head moves or is written, the record nb_idx points at in the clock after a block record or a superblock
    // start came, went or was taken: nothing else moves the scan's answer (what it finds is in the queue then, never the word being written)
    logic          wr_blk, wr_hd, nb_chg;
    assign wr_blk = push && push_kind == 2'd1 && !(rst || flush);
    assign wr_hd  = wr_blk && (ev_pop ? (wr == rd1) : (wr == rd));     // a pop is the late signal: both comparisons stand before it
    always_ff @(posedge clk) begin
        if (wr_blk) blk_q[wr] <= {in_blk_e, in_blk_m};
        if (ev_pop || wr_hd) ev_q <= wr_hd ? {in_blk_e, in_blk_m} : blk_q[ev_pop ? rd1 : rd];
        // (rd with wr_hd alone: what is read then is not used, but the read is of the address written, and only so is it a memory's read with the written word passed on)
        nb_chg <= rst || flush || (push && push_kind != 2'd0) || (ev_pop && hd_kind != 2'd0) || nb_pop;
        if (nb_chg) nb_q <= blk_q[nb_scan];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(nb_chg && wr_blk && wr == nb_scan)) nb_q <= ~blk_q[nb_scan];
`endif
    end
    // The shared space, beside blk_q and read with it for the record offered: a memory a word, each written straight from the store into the
    // entry being filled (wr stands until the event is pushed)
    generate for (genvar g = 0; g < BREC_XMAX; g++) begin : g_x
        localparam int L = BREC_X * g, N = (g == BREC_XMAX - 1) ? $bits(rec_sh_t) - L : BREC_X;
        (* ram_style = "distributed" *) logic [N-1:0] q [0:DEPTH-1];
        always_ff @(posedge clk) begin
            if (in_xv && in_ready && !(rst || flush) && in_xk == 2'(g)) q[wr] <= in_x[N-1:0];
            if (nb_chg) nb_x[L +: N] <= q[nb_scan];
`ifndef SYNTHESIS
            if (px_pkg::sram_clash(nb_chg && in_xv && in_ready && !(rst || flush) && in_xk == 2'(g) && wr == nb_scan)) nb_x[L +: N] <= ~q[nb_scan];
`endif
        end
`ifndef SYNTHESIS
        always_ff @(posedge clk) if (!rst && !flush && nb_valid && nb_x[L +: N] != q[nb_idx]) $fatal(1, "rec_fifo: the shared space offered (slot %0d) is not the one held", nb_idx);
`endif
    end endgenerate
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && !flush) begin
        if (ev_valid && kind_q[rd] == 2'd1 && ev_q != blk_q[rd]) $fatal(1, "rec_fifo: the head's record (slot %0d) is not the one held", rd);
        if (nb_valid && nb_q != blk_q[nb_idx]) $fatal(1, "rec_fifo: the record offered (slot %0d) is not the one held", nb_idx);
    end
`endif
    always_ff @(posedge clk) if (push && push_kind == 2'd0 && !(rst || flush)) tx_q[wr] <= TXW'(in_tx);
    always_ff @(posedge clk) begin
        if (rst || flush) begin
            wr <= '0; rd <= '0; count <= '0; pslot <= '0; last_sbv <= 1'b0; last_sbr <= '0; last_tile <= 1'b0;
        end else begin
            if (push) begin
                kind_q[wr] <= push_kind;
                if (push_kind == 2'd2) begin
                    sbr_q[wr] <= in_sb_r; sbc_q[wr] <= in_sb_c; sbdone_q[wr] <= 1'b0;
                    srow_q[wr] <= last_sbv && (in_sb_r == last_sbr) && (in_tile == last_tile); last_sbr <= in_sb_r; last_sbv <= 1'b1; last_tile <= in_tile;
                end
                if (push_kind == 2'd1) begin pslot <= pslot_nx; slot_q[wr] <= pslot_nx; taken_q[wr] <= 1'b0; end
                else slot_q[wr] <= pslot;
                wr <= wr + 1'b1;
            end
            if (nb_pop) taken_q[nb_idx] <= 1'b1;
            if (nb_sb_ack) sbdone_q[nb_sbi] <= 1'b1;
            if (ev_pop) rd <= rd + 1'b1;
            count <= count + (push ? (AW + 1)'(1) : (AW + 1)'(0)) - (ev_pop ? (AW + 1)'(1) : (AW + 1)'(0));
        end
    end
endmodule
