// The deep store between a tile engine and its event queue (K60-202, docs: engines-side-by-side.md): the engine's
// events in decode order, held in memory so that the syntax side can run a whole tile superblock row ahead of
// reconstruction. Three first-in first-out memories with registered reads (sram_1r1w):
//   events           EVQ_DEPTH entries of {kind, payload}: a transform record (tx_rec_t), a superblock start's row and
//                    column, or for a block record the part of it that fits there (brec_e_t)
//   main words       BRQ_DEPTH entries of brec_m_t, one for each event of kind 1, in the same order
//   extension words  XRQ_DEPTH entries of BREC_X bits: a record's shared space, 0 to BREC_XMAX words (its xn), in order
// (K60-291, docs/block-record.md.) blk_info brings the event's part and the main word on rec_w, the clocks after it the
// extension words. A transform record is not taken before the last of them is in: a record in the store is complete
// before anything behind it is, and the engine's register stands still for the words.
// The oldest event is offered to rec_fifo (out_*), which stays the 32-entry window reconstruction scans: the kind,
// the block parity, the superblock row bit and the taken flags are made there as the event enters the window, so the
// early block take and the superblock clear see what they saw before.
// Flow control: superblock starts and block records are pulses and must fit, a transform record waits for tx_ack.
// Between two transform records an engine pushes at most one superblock start and one block record, so a transform record
// is accepted while the event memory has room for it and those two, the main memory for one more record, and the extension
// for the most words a record can have. So a record that has begun is always completed, and what stands before a waiting
// transform record can be worked off by reconstruction: the wait ends. (Simulation stops on a push that does not fit.)
module ev_store
  import syn_pkg::*;
#(
    parameter int EVQ_DEPTH = 4096,           // events: a power of two, at least 8
    parameter int BRQ_DEPTH = 1024,           // block records: a power of two, at least 2
    parameter int XRQ_DEPTH = 1024            // extension words: a power of two, at least 8
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        flush,                // tile start
    // producers (tile_syntax): at most one push a clock
    input  logic        sb_start,
    input  logic [MIW-1:0] sb_r, sb_c,
    input  logic        blk_info,
    input  logic [BREC_1-1:0] rec_w,
    input  logic        tx_done,
    input  tx_rec_t     tx_rec,
    output logic        tx_ack,
    output logic        x_wait,               // the transform record waits for the extension memory and for nothing else (pace_cnt)
    // the oldest event, to rec_fifo
    output logic        out_valid,
    output logic [1:0]  out_kind,             // 0 transform block, 1 block record, 2 superblock start
    output logic [MIW-1:0] out_sb_r, out_sb_c,
    output brec_e_t     out_blk_e,            // a block record: with the event, all but its extension words ...
    output brec_m_t     out_blk_m,
    output logic        out_xv,               // ... which go out before it and with it, taken when out_ready: word out_xk
    output logic [1:0]  out_xk,
    output logic [BREC_X-1:0] out_x,
    output tx_rec_t     out_tx,
    input  logic        out_ready,
    output logic        any,                  // the store holds an event (in memory or on out_*)
    output logic [$clog2(EVQ_DEPTH):0] ev_count,   // events in the event memory
    output logic [$clog2(BRQ_DEPTH):0] br_count,   // records in the main memory
    output logic [$clog2(XRQ_DEPTH):0] x_count     // words in the extension memory
);
    localparam int EAW = $clog2(EVQ_DEPTH), BAW = $clog2(BRQ_DEPTH), XAW = $clog2(XRQ_DEPTH);
    localparam int TXW = $bits(tx_rec_t);
    localparam int PW0 = (TXW > 2 * MIW) ? TXW : 2 * MIW;     // payload: a transform record, {sb_r, sb_c} or brec_e_t
    localparam int PW = (PW0 > $bits(brec_e_t)) ? PW0 : $bits(brec_e_t);
    logic            push;
    logic [1:0]      push_kind;
    logic [PW-1:0]   push_pl;
    logic [EAW-1:0]  ewp, erp;
    logic [BAW-1:0]  bwp, brp;
    logic [XAW-1:0]  xwp, xrp;
    brec_e_t         in_e;
    brec_m_t         in_m;
    logic [2:0]      x_due;                                   // extension words of the last record still to come, one in each clock
    logic            e_ov, b_ov, x_ov;                        // the memory's output register holds the oldest entry
    logic            e_fetch, b_fetch, x_fetch, take, x_take;
    logic [1:0]      xk;                                      // words of the record at the output already handed over
    logic [PW+1:0]   e_q;
    brec_m_t         b_q;
    assign {in_e, in_m} = rec_w;
    assign tx_ack = tx_done && (ev_count < (EAW + 1)'(EVQ_DEPTH - 2)) && (br_count != (BAW + 1)'(BRQ_DEPTH))
                    && (x_due == 3'd0) && (x_count <= (XAW + 1)'(XRQ_DEPTH - BREC_XMAX));
    assign x_wait = tx_done && (ev_count < (EAW + 1)'(EVQ_DEPTH - 2)) && (br_count != (BAW + 1)'(BRQ_DEPTH)) && (x_count > (XAW + 1)'(XRQ_DEPTH - BREC_XMAX));
    assign push = sb_start || blk_info || tx_ack;
    assign push_kind = sb_start ? 2'd2 : blk_info ? 2'd1 : 2'd0;
    always_comb begin
        push_pl = '0;
        if (sb_start) push_pl[2*MIW-1:0] = {sb_r, sb_c};
        else if (blk_info) push_pl[$bits(brec_e_t)-1:0] = in_e;
        else push_pl[TXW-1:0] = TXW'(tx_rec);
    end
    // A read never meets a write of its address: an entry is fetched in a later clock than it was written (the counts
    // are registers), and the two pointers are equal only when a memory is empty (no fetch) or full (no push).
    sram_1r1w #(.DW(PW + 2), .AW(EAW), .BLOCK(1'b1), .COLLIDE(1'b0)) u_ev (
        .clk, .we(push && !flush), .wa(ewp), .wd({push_kind, push_pl}), .re(e_fetch), .ra(erp), .rd(e_q));
    sram_1r1w #(.DW($bits(brec_m_t)), .AW(BAW), .BLOCK(1'b1), .COLLIDE(1'b0)) u_br (
        .clk, .we(blk_info && !flush), .wa(bwp), .wd(in_m), .re(b_fetch), .ra(brp), .rd(b_q));
    sram_1r1w #(.DW(BREC_X), .AW(XAW), .BLOCK(1'b1), .COLLIDE(1'b0)) u_bx (
        .clk, .we(x_due != 3'd0 && !flush), .wa(xwp), .wd(rec_w[BREC_X-1:0]), .re(x_fetch), .ra(xrp), .rd(out_x));
    // the output: each memory's read register is its head, refilled in the clock it is taken (one event a clock while
    // rec_fifo takes them). A block record's event waits for its main word and its extension words: those go to rec_fifo's
    // entry one a clock, the last in the clock the event is handed over
    assign out_kind  = e_q[PW+1:PW];
    assign out_sb_r  = e_q[2*MIW-1:MIW];
    assign out_sb_c  = e_q[MIW-1:0];
    assign out_tx    = tx_rec_t'(e_q[TXW-1:0]);
    assign out_blk_e = brec_e_t'(e_q[$bits(brec_e_t)-1:0]);
    assign out_blk_m = b_q;
    assign out_xv    = e_ov && (out_kind == 2'd1) && b_ov && x_ov && (3'(xk) < b_q.xn);
    assign out_xk    = xk;
    assign out_valid = e_ov && (out_kind != 2'd1 || (b_ov && ((b_q.xn == 3'd0) || (x_ov && 3'(xk) + 3'd1 == b_q.xn))));
    assign take      = out_valid && out_ready;
    assign x_take    = out_xv && out_ready;
    assign e_fetch   = (ev_count != '0) && (!e_ov || take);
    assign b_fetch   = (br_count != '0) && (!b_ov || (take && out_kind == 2'd1));
    assign x_fetch   = (x_count != '0) && (!x_ov || x_take);
    assign any       = e_ov || (ev_count != '0);
    always_ff @(posedge clk) begin
        if (rst || flush) begin
            ewp <= '0; erp <= '0; ev_count <= '0; e_ov <= 1'b0;
            bwp <= '0; brp <= '0; br_count <= '0; b_ov <= 1'b0;
            xwp <= '0; xrp <= '0; x_count <= '0; x_ov <= 1'b0; x_due <= 3'd0; xk <= 2'd0;
        end else begin
            if (push) ewp <= ewp + 1'b1;
            if (e_fetch) erp <= erp + 1'b1;
            ev_count <= ev_count + (push ? (EAW + 1)'(1) : (EAW + 1)'(0)) - (e_fetch ? (EAW + 1)'(1) : (EAW + 1)'(0));
            if (e_fetch) e_ov <= 1'b1; else if (take) e_ov <= 1'b0;
            if (blk_info) bwp <= bwp + 1'b1;
            if (b_fetch) brp <= brp + 1'b1;
            br_count <= br_count + (blk_info ? (BAW + 1)'(1) : (BAW + 1)'(0)) - (b_fetch ? (BAW + 1)'(1) : (BAW + 1)'(0));
            if (b_fetch) b_ov <= 1'b1; else if (take && out_kind == 2'd1) b_ov <= 1'b0;
            x_due <= blk_info ? in_m.xn : (x_due != 3'd0) ? x_due - 3'd1 : 3'd0;
            if (x_due != 3'd0) xwp <= xwp + 1'b1;
            if (x_fetch) xrp <= xrp + 1'b1;
            x_count <= x_count + ((x_due != 3'd0) ? (XAW + 1)'(1) : (XAW + 1)'(0)) - (x_fetch ? (XAW + 1)'(1) : (XAW + 1)'(0));
            if (x_fetch) x_ov <= 1'b1; else if (x_take) x_ov <= 1'b0;
            if (take) xk <= 2'd0; else if (x_take) xk <= xk + 2'd1;
        end
    end
`ifndef SYNTHESIS
    initial if (EVQ_DEPTH < 8 || (1 << EAW) != EVQ_DEPTH || BRQ_DEPTH < 2 || (1 << BAW) != BRQ_DEPTH || XRQ_DEPTH < 2 * BREC_XMAX || (1 << XAW) != XRQ_DEPTH)
        $fatal(1, "ev_store: EVQ_DEPTH %0d / BRQ_DEPTH %0d / XRQ_DEPTH %0d: powers of two, at least 8 / 2 / 8", EVQ_DEPTH, BRQ_DEPTH, XRQ_DEPTH);
    always_ff @(posedge clk) if (!rst && !flush) begin
        if ((sb_start && blk_info) || (sb_start && tx_ack) || (blk_info && tx_ack)) $fatal(1, "ev_store %m: two pushes in one clock");
        if (blk_info && x_due != 3'd0) $fatal(1, "ev_store %m: a block record while %0d extension words of the last one are to come", x_due);
        if (blk_info && in_m.xn > 3'(BREC_XMAX)) $fatal(1, "ev_store %m: a block record with %0d extension words", in_m.xn);
        if (x_due != 3'd0 && x_count == (XAW + 1)'(XRQ_DEPTH)) $fatal(1, "ev_store %m: an extension word into a full memory");
        if (push && ev_count == (EAW + 1)'(EVQ_DEPTH)) $fatal(1, "ev_store %m: push into a full event memory");
        if (blk_info && br_count == (BAW + 1)'(BRQ_DEPTH)) $fatal(1, "ev_store %m: block record into a full main memory");
    end
    // What tx_ack's reservation rests on, checked in every clock whatever the fill (the three checks above see a
    // violation only when a memory is nearly full): between two transform records, and before the first after a
    // flush, an engine pushes at most one superblock start and one block record. blk_syntax gives every block at
    // least one transform record (the luma transform block at the block's origin, which is inside the frame; a
    // skipped block's records carry nnz 0), and tile_syntax starts a block in every superblock it starts.
    logic seen_sb, seen_blk;
    always_ff @(posedge clk) begin
        if (rst || flush || tx_ack) begin seen_sb <= 1'b0; seen_blk <= 1'b0; end
        else begin
            if (sb_start) seen_sb <= 1'b1;
            if (blk_info) seen_blk <= 1'b1;
            if (sb_start && seen_sb) $fatal(1, "ev_store %m: two superblock starts with no transform record between");
            if (blk_info && seen_blk) $fatal(1, "ev_store %m: two block records with no transform record between");
        end
    end
`endif
endmodule
