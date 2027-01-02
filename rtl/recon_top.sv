// Reconstruction stage, intra and inter: consumes the syntax decoder's block records (blk_info / blk_rec), transform-block
// records (tx_rec, with the block's non-zero coefficients popped from the engine's coefficient store: cq_pop /
// cq_data) and palette colour maps
// (pm_*), and produces the pre-loop-filter picture in the frame buffer (fb_*), following spec 7.11 / 7.12:
//   per transform block, in order:  prediction  ->  dequant -> inverse transform -> add  ->  BlockDecoded update
//     prediction = palette (7.11.4) | edge preparation (7.11.2.1, reads the frame buffer) + ipred (7.11.2)
//                  [+ CfL (7.11.5): load the reconstructed luma region and the DC prediction, run cfl]
// An inter block is predicted (7.11.3) before its transform blocks are added. The stages overlap: a block's
// transform runs while the one before is predicted or added (K60-212, K60-218: see xt below).
// Events arrive through rec_fifo in decode order (superblock start, block record, transform blocks); a
// transform block's record is popped when it is taken, and its coefficients are popped as they are dequantised.
//
// State kept here: BlockDecoded flags per plane for the current superblock (cleared on sb_start, 5.11.3),
// MaxLumaW/H, and a per-4x4 map of {uvmode, ymode} for the tile (get_filter_type needs the neighbours'
// modes with the chroma position adjustments of 7.11.2.8; a frame-wide map is the simple, obviously right
// choice — the loop filter will need per-4x4 frame state anyway).
module recon_top
  import px_pkg::*;
  import blk_tables_pkg::*;
  import tx_tables_pkg::*;
  import q_tables_pkg::*;
  import syn_pkg::*;
  import mc_tables_pkg::*;
#(
    parameter int FBX = 9,                   // frame buffer x address bits
    parameter int ITX_LANES = 4,             // 1-D transform engines (rows, then columns, at once): 4 for throughput, 2 fits the K26
    parameter int ITX_UNROLL = 0,            // 1: the inverse transform's unrolled engine, one vector a clock (itx2d ITX_UNROLL, K60-165)
    parameter int IP_LANES = 4,              // the intra predictor's pixel lanes, 4 or 8 (ipred NL; docs/intra-throughput.md, K60-172)
    parameter int FBY = 9,
    parameter int ML2R = 8,                  // mode map capacity: log2(MI rows), log2(MI cols). Read: the superblock's own rows and
                                             // up to two above it (a block's above and left neighbours), so twice the superblock's rows do
    parameter int ML2C = 8,
    parameter int SB_HOLD = 16,              // superblocks of 128 the row store keeps (ibc_here)
    parameter int FRAME_WIN = 0,              // not 0: a window build (dec_top FRAME_WIN); an intra
                                             //    block copy source row still in the row store is read there, an older one from DRAM
    parameter int REF_RING = 16,             // ref_fetch line buffers: reference rows in flight ahead of the writer (16 for
                                             //    speed on one engine; 8 closes two engines at 100 MHz on the U200, 2026-11-08)
    parameter int HW8 = 0,                   // reference patches (ref_fetch / mc_filt / mc_lane HW8): 0: four words a cycle; 2: eight, the filter
                                             //    makes four groups a cycle either way (K60-153, K60-94)
    parameter int PK10 = 0,                  // 1: both reference fetches read packed 10-bit pictures too (ref_pk10 / cur_pk10,
                                             //    ref_fetch PK10, docs/packed-ref.md, K60-164); 0: the two inputs are ignored
    parameter int RCH2 = 0,                  // 1: a read channel per fetcher (K60-162): this module's reference fetch on m_axi_*,
                                             //    the chroma lane's on m_axi2_*, no rf_axi_mux; 0: both through the mux on
                                             //    m_axi_* (m_axi2_* idle)
    parameter int NBQ = 4                    // block records held (bq), 2 or more: the blocks whose prediction may be under way
                                             //    while the transform events of the first of them wait (rec_fifo NBQ,
                                             //    docs/prediction-lookahead.md, K60-208)
) (
    input  logic        clk,
    input  logic        rst,
    input  hdr_t        hdr,
    input  rec_hdr_t    rh,
    // from the event queue (rec_fifo): head event, popped when consumed
    input  logic        ev_valid,
    input  logic [1:0]  ev_kind,              // 0 transform block, 1 block record, 2 superblock start
    input  logic [MIW-1:0] ev_sb_r, ev_sb_c,
    input  tx_rec_t     ev_tx,
    output logic        ev_pop,
    input  logic        n2_valid,             // the transform event after the one at the head, its block's record taken (rec_fifo, K60-274)
    input  tx_rec_t     n2_tx,
    input  logic [$clog2(NBQ)-1:0] n2_slot,
    // early block take (rec_fifo, 2026-11-09): the head's block slot, a taken head, the next untaken block record
    input  logic [$clog2(NBQ)-1:0] ev_slot,
    input  logic        ev_taken,
    input  logic        nb_valid,
    input  blk_rec_t    nb_blk,
    input  logic [$clog2(NBQ)-1:0] nb_slot,
    input  logic        nb_at_head,
    output logic        nb_pop,
    input  logic        nb_sb,                // the record offered is behind a superblock start (same row) whose cdef_idx clear is owed
    input  logic [MIW-1:0] nb_sb_r, nb_sb_c,
    output logic        o_blk_take,           // a block enters slot nb_slot; o_blk_ready: the slots whose prediction is in (rtl/sb_marker.sv)
    output logic        o_blk_ready [0:NBQ-1],
    output logic        nb_sb_ack,            // the clear is done in this cycle; the take follows
    input  logic        ev_sb_early,          // the head superblock start had its clear done early
    // the current engine's coefficient store (coef_rd): a transform block's ev_tx.nnz entries, popped in R_DQ
    output logic        cq_pop,               // take the oldest entry: on cq_data in the next clock
    input  logic [30:0] cq_data,              // {position[9:0] = (row << log2 coefficient width) + column, value[20:0]}
    output logic        pm_plane,
    output logic [5:0]  pm_x, pm_y,
    input  logic [2:0]  pm_idx,
    output logic        busy,
    // per-4x4 state for the in-loop filters (mi_store write ports)
    output logic        mi_blk_we,
    output logic [MIW-1:0] mi_blk_r, mi_blk_c,
    output logic [5:0]  mi_blk_bw4, mi_blk_bh4,
    output mi_lf_t      mi_blk_data,
    input  logic        mi_blk_busy,
    output logic        mi_tx_we,
    output logic [1:0]  mi_tx_plane,
    output logic [MIW-1:0] mi_tx_row, mi_tx_col,
    output logic [4:0]  mi_tx_w4, mi_tx_h4,
    output logic [4:0]  mi_tx_sz,
    input  logic        mi_tx_busy,
    output logic        mi_cd_clr,             // superblock start: clear the superblock's cdef_idx unit(s)
    output logic        mi_cd_we,              // block with a coded cdef_idx: set the covered unit(s)
    output logic [SBW-1:0]  mi_cd_row64, mi_cd_col64,
    output logic [3:0]  mi_cd_mask,
    output logic [2:0]  mi_cd_idx,
    // frame buffer (single port, registered read)
    output logic        fb_re,
    output logic [1:0]  fb_plane,
    output logic [FBX-1:0] fb_x,
    output logic [FBY-1:0] fb_y,
    input  logic [PW-1:0] fb_rdata,
    input  logic [4*PW-1:0] fb_rdata4,            // aligned group of 4 samples containing fb_x (with fb_re)
    output logic        fb_r16,               // the read also asks for the aligned run of 16 samples containing fb_x (K60-139)
    input  logic [SBW-1:0] rows_out,            // the picture's superblock rows that are in DRAM (from the top): an intra block copy waits for its source's
    input  logic [SBW-1:0] cols_out,            // and of the next row, the 64-sample luma columns that are (all planes)
    input  logic [16*PW-1:0] fb_rdata16,
    // intra edge reads: fb_edge marks one; a read of a superblock row's last line is answered from the unfiltered
    // copy (edge_line: el_sel with the data, two cycles after the request like fb_rdata), 2026-11-13
    output logic        fb_edge,
    output logic [3:0]  fb_ph,                // of that run, the groups of four the reader uses; the others need not be read
    output logic        fb_col,               // the read asks for a column: the samples at fb_x of fb_y's line and the three below it (fb_x[1:0] = 3, fb_y a multiple of 4)
    input  logic [4*PW-1:0] fb_rcol,
    input  logic        el_sel,
    input  logic [PW-1:0] el_rdata,
    input  logic [4*PW-1:0] el_rdata4,
    // frame buffer write port (all of this stage's single-sample writes; fb_* above only reads)
    output logic        fb2_we,
    output logic [1:0]  fb2_plane,
    output logic [FBX-1:0] fb2_x,
    output logic [FBY-1:0] fb2_y,
    output logic [PW-1:0] fb2_wdata,
    // frame buffer 4-wide write port (prediction and residual-add output, aligned groups of 4)
    output logic        fb4_we,
    output logic [1:0]  fb4_plane,
    output logic [FBX-1:0] fb4_x,
    output logic [FBY-1:0] fb4_y,
    output logic [4*PW-1:0] fb4_wdata,
    output logic [3:0]  fb4_be,               // lane enables of the 4-wide write (inter prediction units 2 samples wide)
    // the residual add's write: the aligned run of 16 samples at fb16_x, one enable a sample (K60-139); never in a
    // cycle with a 4-wide write above
    output logic        fb16_we,
    output logic [1:0]  fb16_plane,
    output logic [FBX-1:0] fb16_x,
    output logic [FBY-1:0] fb16_y,
    output logic [16*PW-1:0] fb16_wdata,
    output logic [15:0] fb16_be,
    // the chroma lane's two write streams (K60-105: direct chroma runs on a lane of their own, rtl/mc_lane.sv): 4-wide,
    // the second the next group of the row (same plane and line). Never in a cycle in which fb4 writes a chroma plane.
    output logic        fb4c_we,
    output logic [1:0]  fb4c_plane,
    output logic [FBX-1:0] fb4c_x,
    output logic [FBY-1:0] fb4c_y,
    output logic [4*PW-1:0] fb4c_wdata,
    output logic [3:0]  fb4c_be,
    output logic        fb4d_we,
    output logic [FBX-1:0] fb4d_x,
    output logic [4*PW-1:0] fb4d_wdata,
    // ---- inter prediction (stage 2a, docs/code-tour.md section 4 / the design note §8): the inter header, the reference
    //      slot table (software: REF_SLOT, the slots' plane bases / strides / sizes) and the AXI read master of ref_fetch
    input  ihdr_t       ihdr,
    input  logic [20:0] ref_slot,             // slot of LAST_FRAME + i at [3i +: 3]
    input  logic [1727:0] ref_planes,         // slot s, plane p: {stride[31:0], base[39:0]} at [72 (3s + p) +: 72]
    input  logic [255:0] ref_dims,            // slot s: {frame height[15:0], upscaled width[15:0]} at [32s +: 32]
    input  logic [255:0] ref_scales,          // slot s: {yScale[15:0], xScale[15:0]} of 7.11.3.3 (REF_SCALE_SHIFT 14; 16384 = unscaled) at [32s +: 32]
    input  logic        ref_fmt16,            // reference samples are 16-bit LE (else one byte each)
    input  logic        ref_pk10,             // with ref_fmt16: the references are stored packed, 51 10-bit samples a beat (PK10 builds)
    input  logic [215:0] cur_planes,          // the current picture's flush layout, plane p: {stride[31:0], base[39:0]} at [72p +: 72]
    input  logic        cur_fmt16,            //    (intra block copy sources the window has already flushed)
    input  logic        cur_pk10,             //    and whether its flush is packed (PK10 builds)
    input  logic        frame_start,          // one clock: the errors of the frame before go (mc_unsup, mem_err)
    output logic        mc_unsup,             // held until the next frame_start: a block with two references came with compound type INTRA (3), which no legal stream has. Masks, OBMC, warp and scaled references are built
    output logic          mem_err,              // held until the next frame_start: a reference read answered with an AXI error (ref_fetch err); the picture is not trustworthy
    input  logic [6:0]    perf_sel,             // the cycle counter to read: [6] = 1 a motion-compensation counter [4:0]; else [5] = 1 a block-FSM state, 0 a transform-FSM state; [4:0] the state
    output logic [31:0]   perf_val,             // its count since the last reset (registered; valid two clocks after perf_sel settles)
    output logic [39:0] m_axi_araddr,
    output logic [7:0]  m_axi_arlen,
    output logic [2:0]  m_axi_arsize,
    output logic [1:0]  m_axi_arburst,
    output logic [3:0]  m_axi_arcache,
    output logic        m_axi_arvalid,
    input  logic        m_axi_arready,
    input  logic [511:0] m_axi_rdata,          // reference fetch's channel: 64 bytes a beat
    input  logic [1:0]  m_axi_rresp,
    input  logic        m_axi_rlast,
    input  logic        m_axi_rvalid,
    output logic        m_axi_rready,
    // the chroma lane's fetch on a read channel of its own (RCH2 = 1; with 0 the outputs are zero and the inputs unused)
    output logic [39:0] m_axi2_araddr,
    output logic [7:0]  m_axi2_arlen,
    output logic [2:0]  m_axi2_arsize,
    output logic [1:0]  m_axi2_arburst,
    output logic [3:0]  m_axi2_arcache,
    output logic        m_axi2_arvalid,
    input  logic        m_axi2_arready,
    input  logic [511:0] m_axi2_rdata,
    input  logic [1:0]  m_axi2_rresp,
    input  logic        m_axi2_rlast,
    input  logic        m_axi2_rvalid,
    output logic        m_axi2_rready
);
    localparam logic [3:0] DC_PRED = 4'd0, UV_CFL_PRED = 4'd13, SMOOTH_PRED = 4'd9, SMOOTH_H_PRED = 4'd11;
    localparam logic [3:0] IDTX = 4'd9;
    localparam int TW = 20;

    // Round2Signed(v, 8) of 7.11.3.3 (symmetric rounding of a signed value)
    function automatic logic signed [31:0] round2s8(input logic signed [38:0] v);
        if (v >= 39'sd0) return 32'((v + 39'sd128) >>> 8);
        else return -32'((-v + 39'sd128) >>> 8);
    endfunction
    function automatic logic is_inside(input logic [MIW-1:0] r, input logic [MIW-1:0] c);
        is_inside = ($signed({1'b0, c}) >= $signed({1'b0, hdr.mi_col_start})) && (c < hdr.mi_col_end) &&
                    ($signed({1'b0, r}) >= $signed({1'b0, hdr.mi_row_start})) && (r < hdr.mi_row_end);
    endfunction
    function automatic logic is_smooth(input logic [3:0] m);
        is_smooth = (m >= SMOOTH_PRED) && (m <= SMOOTH_H_PRED);
    endfunction
    function automatic logic is_dir(input logic [3:0] m);
        is_dir = (m >= 4'd1) && (m <= 4'd8);
    endfunction
    function automatic logic [7:0] clip255(input logic signed [10:0] v);
        clip255 = (v < 0) ? 8'd0 : (v > 11'sd255) ? 8'd255 : 8'(v);
    endfunction

    // declared ahead of their first use: Vivado makes an implicit 1-bit net of an identifier used before its declaration
    typedef enum logic [4:0] {
        R_IDLE, R_SETUP,
        R_PAL, R_PAL_LAST,
        R_EDGE, R_IP_START, R_IP_W,
        R_CFL_L, R_CFL_D, R_CFL_D2, R_CFL_START, R_CFL_W,
        R_RESID, R_DQ, R_DQ_LAST, R_DQ_LAST2, R_ITX_START, R_ITX_W, R_ADD, R_ADD_LAST, R_ADD_LAST2, R_ADD_LAST3, R_ADD_LAST4,
        R_FIN, R_MIW
    } rst_t;
    rst_t rs;
    // the residual FSM (K60-206): the block's dequantisation and inverse transform, beside the prediction states of rs
    typedef enum logic [2:0] {X_IDLE, X_DQ, X_DQ_LAST, X_DQ_LAST2, X_W} xst_t;
    xst_t xs;
    // Its block is xt (K60-212), latched from the event at the queue's head as soon as the path is free: while the block before
    // is predicted or added, or while the event waits for its prediction. itx2d keeps two residuals (K60-218), the one t's add
    // reads or is waiting to read, and the next. x_u: how many of the events not taken yet the path has started or passed (a block
    // without coefficients is passed): 0, 1 (the head) or 2 (the one behind it too, K60-274 step t); tx_take makes the head t, the
    // block FSM's block. x_owed: t has coefficients and was taken without: a palette block, whose colour map read comes first (R_PAL).
    tx_rec_t     xt;
    logic [1:0]  x_u;
    logic        x_owed, x_go_ev, x_go_t, x_free, x_rdy;
    logic        x_buf, a_buf;                               // the half of itx2d's residual store of xt, of the next block to be added
    logic [1:0]  x_done_n, x_done_nx;                        // finished residuals the add has not read; after this clock's
    logic        x_both, x_both_q, x_pos0;                   // xt's residual takes the whole store; the one before did; xt's last coefficient popped is (0, 0)
    logic        x_first;                                    // the first clock of X_DQ: the transform's coefficients are cleared beside the first pop
    logic sb_start, blk_take;
    logic ii_run;                                            // the transform FSM runs an inter-intra intra prediction
    // ================================================================ block state (latched on blk_info)
    blk_rec_t    b;                                          // the block FSM's block (latched at blk_take)
    // Block-ahead MC step 1 (2026-11-08): transform events are popped when taken, so the block FSM can take the next
    // block while the transform FSM still works on the previous one. NBQ copies of the record, by block slot (the
    // slot comes with the record from rec_fifo: one further per block, modulo NBQ; two copies by block parity until
    // K60-208): the block FSM reads b (= bq[cur_slot]); the transform FSM reads bt = bq[t_slot], t_slot latched when it
    // takes an event (the event carries its block's slot).
    localparam int SW = $clog2(NBQ);
    blk_rec_t    bq [0:NBQ-1];
    logic [SW-1:0] cur_slot, t_slot;
    blk_rec_t    bt;
    logic [SW-1:0] tx_slot;                                  // the block the transform side works for: its event's block, or the
    assign tx_slot = ii_run ? cur_slot : t_slot;             //   block FSM's block during an inter-intra intra prediction (ii_run)
    // Transform events of an earlier block still in the queue (early block take, 2026-11-09): the block FSM's paths
    // that read the reconstructed picture (inter-intra prediction, block copy) wait for them to be processed. Such an
    // event is at the head (the events of a block come before the next block's record), or, with NBQ > 2, behind the
    // record of another block taken early, which then waits in the queue with this block's: tk_n counts the records
    // taken early and not yet popped, and the block FSM's block is the last of them (with NBQ = 2 never more than one).
    logic        tx_pending_other;
    logic [SW:0] tk_n;
    always_ff @(posedge clk) begin
        if (rst) tk_n <= '0;
        else tk_n <= tk_n + (SW + 1)'(nb_pop) - (SW + 1)'(ev_valid && ev_taken);
    end
    assign tx_pending_other = (ev_valid && (ev_kind == 2'd0) && (ev_slot != cur_slot)) || (tk_n > (SW + 1)'(1));
    assign bt = bq[tx_slot];
    // A transform block of a motion-compensated (or block-copied) block without coefficients writes no sample: the
    // transform FSM only marks its area (R_FIN) and its transform sizes (R_MIW, which waits for the previous block's
    // area write: 99 clocks a transform block on the 64x64 crop frame). Such a block needs no turn on the frame
    // memory's write port: it is taken while the filter's vertical side runs, and the vertical side is not held for
    // it (K60-107; before, three such blocks waited up to 530 clocks for a gap and held the filter ~300 more).
    logic        tx_nowr;                                    // the transform event at the head is one of those
    logic        tx_quiet;                                   // the transform FSM is on one
    assign tx_nowr = (bq[ev_slot].is_inter || bq[ev_slot].intrabc) && (ev_tx.skip || (ev_tx.nnz == 11'd0));
    // Block-ahead MC step 2 (2026-11-08): the block FSM leaves a block once its last run has STARTED; the block is ready
    // for its transform events when every run of its slot has finished (mc_filt done, counted per slot through the
    // run record) and the blend pipelines have drained. An intra block (or a block copy / inter-intra, which read the
    // current frame) waits for every block taken before it to have landed (prev_done). At most NBQ - 1 blocks ahead: a
    // block is taken only when the block NBQ back (same slot) is ready.
    logic [7:0]  runs_started [0:NBQ-1], runs_done [0:NBQ-1];
    logic        blk_last_started [0:NBQ-1];                 // the block of this slot has issued its last run
    logic        blk_ready_q [0:NBQ-1];                      // its prediction is complete: transform events may be taken
    logic        pred_done [0:NBQ-1];
    // every other slot's runs have landed. The block FSM's block is the last one taken, so the other slots hold the
    // blocks taken before it (with NBQ = 2: the previous block, pred_done[!cur_slot])
    logic        prev_done, all_ready;
    always_comb begin
        prev_done = 1'b1; all_ready = 1'b1;
        for (int p = 0; p < NBQ; p++) begin
            if (SW'(p) != cur_slot && !pred_done[p]) prev_done = 1'b0;
            if (!blk_ready_q[p]) all_ready = 1'b0;
        end
    end
    logic        out_drained;
    // The transform FSM and the filters share the frame memory's ports word by word (K60-94, 2026-12-23): both filters
    // compute on and leave their words in their output FIFOs while the FSM is on a block, or waits for one that is ready
    // (tx_want): *_hold stops the words, not the runs. A block is taken when the last word let out has been written. Until
    // then each side waited for the other whole: a block for every run a vertical side had or was about to take, and
    // every later run for the end of the block. The chroma lane writes chroma only and has write ports of its own, so
    // it has nothing to do with a luma block.
    logic        tx_ch;                                      // the transform FSM's block is a chroma block
    logic        tx_want, tx_want_ch;                        // a block that writes samples waits at the head of the events, its prediction ready (registered)
    logic        mc_o_hold;                                  // lane A's output words are held
    logic        lb_out;                                     // the chroma lane writes in this clock
    logic        blk_ready;                                  // = blk_ready_q[cur_slot] (the block FSM's current block)
    assign blk_ready = blk_ready_q[cur_slot];
    logic [5:0]  bw4, bh4;
    logic        av_u, av_l, av_uc, av_lc;
    logic        ftq_y [0:NBQ-1], ftq_uv [0:NBQ-1];         // intra filter type per plane class, per block slot (step 1)
    // The neighbour availability of every slot's record; the edge loader selects its block's by ld_slot last (timing, K60-163
    // run 23: the select at the front of is_inside headed a 22-level path to the frame memory's request address).
    logic        tavp_u [0:NBQ-1], tavp_l [0:NBQ-1], tavp_uc [0:NBQ-1], tavp_lc [0:NBQ-1];
    always_comb begin
        for (int p = 0; p < NBQ; p++) begin
            logic [5:0] w4, h4;
            w4 = num4x4w(bq[p].bsize); h4 = num4x4h(bq[p].bsize);
            tavp_u[p] = is_inside(bq[p].r - MIW'(1), bq[p].c);
            tavp_l[p] = is_inside(bq[p].r, bq[p].c - MIW'(1));
            tavp_uc[p] = 1'b0; tavp_lc[p] = 1'b0;
            if (bq[p].has_chroma) begin
                tavp_uc[p] = tavp_u[p]; tavp_lc[p] = tavp_l[p];
                if (hdr.ssy && h4 == 6'd1) tavp_uc[p] = is_inside(bq[p].r - MIW'(2), bq[p].c);
                if (hdr.ssx && w4 == 6'd1) tavp_lc[p] = is_inside(bq[p].r, bq[p].c - MIW'(2));
            end
        end
    end
    always_comb begin
        bw4 = num4x4w(b.bsize); bh4 = num4x4h(b.bsize);
        av_u = is_inside(b.r - MIW'(1), b.c);
        av_l = is_inside(b.r, b.c - MIW'(1));
        av_uc = 1'b0; av_lc = 1'b0;
        if (b.has_chroma) begin
            av_uc = av_u; av_lc = av_l;
            if (hdr.ssy && bh4 == 6'd1) av_uc = is_inside(b.r - MIW'(2), b.c);
            if (hdr.ssx && bw4 == 6'd1) av_lc = is_inside(b.r, b.c - MIW'(2));
        end
    end

    // ---------------------------------------------------------------- mode map (per 4x4: {uvmode, ymode})
    localparam int MWORDS = (1 << ML2R) * (1 << (ML2C - 4));
    logic [127:0] mi_map [0:MWORDS-1];
    logic [ML2R+ML2C-5:0] mm_addr, mm_waddr;             // read address (combinational per state), write address
    logic [127:0] mm_rdata;                                // = mi_map[mm_addr of the previous cycle]
    logic         mm_we;
    logic [127:0] mm_wdata;
    always_ff @(posedge clk) begin
        if (mm_we) mi_map[mm_waddr] <= mm_wdata;
        mm_rdata <= mi_map[mm_addr];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(mm_we && mm_waddr == mm_addr)) mm_rdata <= ~mi_map[mm_addr];
`endif
    end
    function automatic logic [ML2R+ML2C-5:0] mm_index(input logic [MIW-1:0] row, input logic [MIW-1:0] col);
        mm_index = {ML2R'(row), (ML2C - 4)'(col >> 4)};
    endfunction
    function automatic logic [127:0] mm_merge(input logic [127:0] w, input logic [3:0] start, input logic [5:0] n, input logic [7:0] e);
        mm_merge = w;
        for (int k = 0; k < 16; k++)
            if (6'(k) >= 6'(start) && 6'(k) < 6'(start) + n) mm_merge[8 * k +: 8] = e;
    endfunction

    typedef enum logic [4:0] {B_IDLE, B_FT0, B_FT1, B_FT2, B_FT3, B_FT4, B_WR, B_WR_W,
                              B_MC_INIT, B_MC_WSET, B_MC_WSET_W, B_MC_PL, B_MC_UNIT, B_MC_STRIP, B_MC_STRIPM, B_MC_STRIP2, B_MC_FETCH, B_MC_NEXT, B_MC_DRAIN, B_MC_PLEND, B_MC_OB, B_MC_MASK, B_MC_II} bst_t;
    bst_t bst;
    // event queue consumption: a superblock start is applied when both FSMs are idle, a block record is taken by
    // the block FSM when idle, a transform block is taken by the transform FSM (and popped when acknowledged)
    // ---- inter prediction (7.11.3, stage 2a: translational, unscaled; single / AVERAGE / DISTANCE): the block is
    // predicted whole, plane by plane, unit by unit (one unit per plane, or the per-luma-4x4 chroma units of a sub-8x8
    // block from b.cmv), in strips of at most 64 x 64, list by list: ref_fetch brings the clamped reference region into
    // mc_filt's patch, mc_filt filters (and blends list 1 with the parked list 0) and its output goes to the frame
    // memory through the fb4 port; the transform flow then adds residuals (R_SETUP -> R_RESID, like intrabc).
    logic [1:0]  mc_pl;
    logic        mc_sx, mc_sy;
    logic [7:0]  mc_pw, mc_ph;                               // plane block size
    logic [PXW-1:0] mc_bx, mc_by;                            // plane block origin
    logic [7:0]  mc_uw, mc_uh;                               // unit size
    logic [1:0]  mc_ur, mc_uc, mc_ui, mc_uj;                 // unit grid and index
    logic        mc_cmv;                                     // units take their motion from b.cmv
    logic [PXW-1:0] mc_ux, mc_uy;                            // unit origin
    logic [4:0]  mc_nsr, mc_nsc, mc_sr, mc_sc;               // 64 x 64 strips of the unit (1 << mc_ss)
    logic [2:0]  mc_ss;                                      // the unit's strip size, log2: 6; 5 in frames with a scaled reference or when a warped 64 x 64 may not fit the patch
    // warped motion (stage 2c.2): per list, whether the block warps and its parameters / shear (warp_setup per block)
    logic        w_use [2];
    logic signed [23:0] w_p [2][6];
    logic signed [9:0] w_al [2], w_be [2], w_ga [2], w_de [2];
    logic [1:0]  w_cand;                                     // lists that may warp (setup decides the validity)
    logic        wl;                                         // the list being set up
    logic        ws_start, ws_mode, ws_done, ws_valid;
    logic [143:0] ws_p, ws_gm;
    logic signed [9:0] ws_alpha, ws_beta, ws_gamma, ws_delta;   // the shear, in units of 64 (warp_setup)
    logic [15:0] ws_midx, ws_midy;
    logic [3:0]  ws_ref;
    logic        unit_warp;                                  // some list of the unit warps: the strip size is the warp's
    bst_t        after_wset;                                 // where B_MC_INIT continues after the warp setup
    logic        mc_warp;                                    // the strip being run is a warp (this list)
    // the patch of a warped strip and the strip sizes it allows (rtl/warp_strip.sv, K60-275)
    logic [1:0]  w_fit;                                      // per list: a 64 x 64 strip of this plane fits
    logic signed [16:0] wp_x0, wp_y0;  logic [6:0] wp_w, wp_h;
    logic [21:0] wp_wx, wp_wy, mc_wx, mc_wy;                 // the strip's first 8x8 in its patch (mc_filt w_x, w_y)
    logic signed [14:0] wp_dxc, wp_dyr;  logic signed [15:0] wp_dxr;  logic signed [16:0] wp_dyc;
    logic        frame_scl;                                  // the frame references a scaled picture: 32 x 32 strips, 7.11.3.3 positions
    assign frame_scl = |ihdr.ref_scaled;
    // A block copy whose vector is not allowed (blk_syntax hands over 0, 0, which never is) has no source: it runs as a copy of
    // its own place, rows that are always on the chip, and every sample on the way into the patch becomes mid-grey.
    // Without this it showed what the frame before had left there (AV1-21)
    logic        mc_ibad;
    logic        mc_ibc;                                     // the block in the MC path is an intra block copy (the current picture
                                             // is its reference: unscaled, BILINEAR, single list, no OBMC / masks / warps)
    logic        mc_scl;                                     // scaled-reference handling applies (never to an intra block copy)
    assign mc_scl = frame_scl && !mc_ibc;
    // The block copy loader (ibc_fetch: rows still on the chip) and the split of a copy's rows between it and ref_fetch.
    // They share mc_filt's patch write port: a request of one waits until the other has written everything it was asked for.
    logic        ff_req_valid, ff_req_ready, ff_done, rf_take, ff_take, rf_idle, ff_idle;
    logic [2:0]  ff_acc_cnt, ff_done_cnt;                    // as acc_cnt / done_cnt
    logic        ibc_mixed;                                  // the strip's rows come from both: ref_fetch first, the loader's run takes the patch
    logic [SBW-1:0] ibc_row, ibc_col; logic ibc_wait;        // the last superblock row the strip reads from DRAM, the last 64-sample column; they are not there yet
    logic [15:0] ibc_x0;                                     // the first luma column it reads
    logic        ib_nocol;                                   // +ib_fault=1 (simulation): the wait does not look at the columns
`ifdef SYNTHESIS
    assign ib_nocol = 1'b0;
`else
    int ib_fault; initial if (!$value$plusargs("ib_fault=%d", ib_fault)) ib_fault = 0;
    assign ib_nocol = ib_fault == 1;
`endif
    logic [15:0] ibc_cand [5]; logic [4:0] ibc_hit;          // the first luma line still on the chip: one of five, chosen by the strip's column (ibc_here)
    ibc_here #(.FRAME_WIN(FRAME_WIN), .HOLD(SB_HOLD)) u_here (.clk, .sb128(hdr.sb128), .mi_cols(hdr.mi_cols), .mi_row(b.r), .mi_col(b.c), .src_x(ibc_x0), .cand(ibc_cand), .hit(ibc_hit));
    logic [6:0]  rf_r_lo, rf_r_hi, ff_r_lo, ff_r_hi;
    logic [3:0]  ff_fb_ph;
    logic        ff_fb_re; logic [1:0] ff_fb_plane; logic [FBX-1:0] ff_fb_x; logic [FBY-1:0] ff_fb_y;
    logic [6:0]  rf_w, rf_h;                                 // ref_fetch request: unit size in reference samples (strip size unscaled)
    logic signed [38:0] sc_bx, sc_by;                        // 7.11.3.3: origX * xScale, origY * yScale (strip 1 of 2)
    // The products of a warp or scaled strip take a clock of their own (B_MC_STRIPM): from the header registers through
    // the motion vector, the multiply and the add into sc_bx / sc_by was 19 levels and failed the routed 100 MHz image
    // (2026-11-17: ih_w -> sc_by, -0.128 ns). B_MC_STRIP registers the operands: x = ma0 n0 + ma1 n1 + cx, y = mb0 n0 + mb1 n1 + cy.
    logic signed [23:0] sc_ma0, sc_ma1, sc_mb0, sc_mb1;
    logic signed [21:0] sc_n0, sc_n1;
    logic signed [38:0] sc_cx, sc_cy;
    logic [11:0] sc_xs, sc_ys;                               // xStep / yStep
    logic [6:0]  sc_sw, sc_sh;
    logic [PXW-1:0] mc_px, mc_py;                            // strip origin
    logic [6:0]  mc_sw, mc_sh;                               // strip size
    logic        mc_l, mc_comp;
    warp_strip u_wstrip (.clk, .sx(mc_sx), .sy(mc_sy), .m(w_p), .fit(w_fit), .l(mc_l), .sw(mc_sw[6:3]), .sh(mc_sh[6:3]), .bx(sc_bx), .by(sc_by),
        .x0(wp_x0), .y0(wp_y0), .w(wp_w), .h(wp_h), .wx(wp_wx), .wy(wp_wy), .dxc(wp_dxc), .dyr(wp_dyr), .dxr(wp_dxr), .dyc(wp_dyc));
    logic [1:0]  mc_bmode;                                   // list-1 blend mode: 2 average, 3 distance
    logic [4:0]  mc_wt0, mc_wt1;
    logic [4:0]  dw_d0, dw_d1;                               // the two references' distances, the cycle before the weights
    always_ff @(posedge clk) {mc_wt1, mc_wt0} <= dist_weights(dw_d0, dw_d1);
    logic [3:0]  u_ref0, u_ref1;                             // the unit's motion
    logic signed [15:0] u_mv0r, u_mv0c, u_mv1r, u_mv1c;
    logic [1:0]  u_i0, u_i1;
    // ref_fetch request / mc_filt run
    logic        rf_req_valid, rf_req_ready, rf_done, rf_err, rf_lst;
    logic        lb_err;                                     // the chroma lane's (below): a failed reference read
    always_ff @(posedge clk) if (rst || frame_start) mem_err <= 1'b0; else if (rf_err || lb_err) mem_err <= 1'b1;   // 2026-10-30 audit: a failed reference read was collected as pixels and never reported
    logic        blk_inter;
    assign blk_inter = b.is_inter;
    logic [39:0] rf_base; logic [31:0] rf_stride; logic [15:0] rf_lastx, rf_lasty; logic signed [16:0] rf_x0, rf_y0;
    logic        mc_start, mc_busy, mc_done, mc_v_active, mc_out_valid;
    logic        mc_direct;                                  // the run being started writes its words straight to the frame memory (no OBMC, inter-intra or mask)
    logic        mc_out_valid_b;                             // a second word of a cycle: never here (the check below; the chroma lane has them)
    // A direct run whose FIFO entries each lie in one aligned run of 16 samples is wide (K60-175, docs/mc-floor.md):
    // its entries (up to four words) leave whole, one a clock, through the 16-sample write fb16. Every direct run of more than
    // one word a row is: a block lies at a multiple of its width in either plane (5.11.4, 5.11.5: a partition's blocks; a chroma
    // block at the first of the blocks it stands for), and a strip (8, 32 or 64 wide) at a multiple of the strip's from there,
    // so a strip up to 16 wide does not cross a run of 16, and a wider one begins on one. The entry of groups g .. g + n (g a multiple of 4) starts at the strip's x + 4 g.
    logic        mc_wide, mc_out_wide; logic [1:0] mc_out_n; logic [16*PW-1:0] mc_out_pix16;
    logic [1:0]  mc_done_tag;
    logic        mc_h_ready;                                 // mc_filt can take the next run (its horizontal side is free)
    logic [3:0]  mc_pf; logic [5:0] rf_pf;                   // mc_filt's and ref_fetch's flags for the counters (perf_mc)
    logic [1:0]  mc_out_tag;                                 // the run record the outputs belong to
    logic [1:0]  srun;                                       // run record written by the next start (the next of four per run)
    logic [1:0]  mc_tag;                                     // the record of the run being started (registered with mc_start, as run_buf is)
    // Block-ahead fetch (docs/reference-prefetch.md step B, 2026-11-03): a strip's reference patch is fetched into one of
    // mc_filt's two patch buffers while the filter still runs the previous strip from the other, so a fetch's round trip
    // hides behind a run. The sequencer moves on as soon as a run starts: the registers the output path reads during a
    // run are copied into the run record (r_*) at the start, and a block ends only after its last run has drained.
    logic        pbuf;                                       // patch buffer of the strip being fetched (then run)
    logic        run_buf;                                    // patch buffer of the run being started (sampled by mc_filt with start)
    logic        run_v;                                      // a run was started and mc_busy has not risen yet (it does the cycle after start)
    // Fetch handover, step C2 (2026-11-09, docs/reference-prefetch.md section 8): the block FSM issues the next strip's fetch
    // as soon as the engine accepted the previous one (ref_fetch takes a request once its address side is idle, step C1)
    // and queues the run, two deep: everything mc_filt samples at start plus the output path's record. The run thread (in
    // the FSM's always block, every state) starts the oldest queued run once its patch is in (ref_fetch done, counted by
    // request sequence: acc_cnt at the accept, done_cnt at the done pulse, at most three apart) and the filter's horizontal
    // side is free. Patch buffers alternate per accepted request (pbuf). A queued run counts as not landed for the block's
    // readiness (pq_pend in pred_done) and for the inter-intra request (pq_empty). An intra block
    // copy's strips are queued the same way (K60-255), with the loader's own counters when its rows are on the chip.
    logic [2:0]  acc_cnt, done_cnt;
    logic [1:0]  pq_h, pq_t;                                 // queue head / tail (mod 4; the entry is bit 0)
    logic [1:0]  pq_n;
    logic [2:0]  pq_seq [0:1]; logic pq_has_rf [0:1], pq_last [0:1], pq_buf [0:1]; logic [SW-1:0] pq_slot [0:1];
    logic        pq_chase [0:1];                             // the run may start with its request: its horizontal pass follows the patch writer (K60-94; unscaled and warp runs of ref_fetch requests)
    // Trimmed strips (K60-175, docs/mc-floor.md): an unscaled strip whose motion vector is a whole sample in x (in y)
    // is fetched and filtered without the filter's margin in that direction: [0] x, [1] y (mc_filt trim, ref_fetch
    // req_trim_x and the row range [3, h + 3)). Not warp.
    logic [1:0]  mc_trim, st_trim; logic [1:0] pq_trim [0:1];
    // the strip's source, from its request's registers (B_MC_STRIP2): rf_x0 .. rf_y0 .. are samples of the plane. With a half sample in x both loaders
    // begin three columns to the left and ref_fetch ends four or five past the unit; a half sample in y takes one line more
    logic [15:0]  ibc_xl;
    logic [16:0]  ibc_xr;
    logic [6:0]   ibc_nrow, ibc_kk;                          // lines of the source; the first of them that are gone from the chip
    logic signed [17:0] ibc_k18 [5];                         // the same for each of ibc_here's five lines, side by side; the strip's column picks one
    logic [6:0]   ibc_k7 [5];
    logic         ibc_all [5];
    logic [15:0]  ibc_ye;                                    // the strip's last line, in luma
    logic [SBW-1:0] ibc_lrow;                                // the superblock row of the last line read from DRAM
    always_comb begin
        ibc_xl = mc_trim[0] ? 16'(rf_x0) : (rf_x0 < 17'sd3) ? 16'd0 : 16'(rf_x0 - 17'sd3);
        ibc_xr = rf_x0 + 17'(rf_w) + (mc_trim[0] ? 17'd2 : 17'd7);
        ibc_x0 = ibc_xl << mc_sx;
        ibc_nrow = mc_sh + 7'(!mc_trim[1]);
        ibc_ye = (rf_y0[15:0] + 16'(ibc_nrow) - 16'd1) << mc_sy;
        ibc_kk = '0; ibc_lrow = '0;
        for (int i = 0; i < 5; i++) begin
            ibc_k18[i] = 18'(signed'({2'b0, ibc_cand[i] >> mc_sy})) - 18'(rf_y0);
            ibc_all[i] = ibc_k18[i] >= 18'(signed'({11'd0, ibc_nrow}));
            ibc_k7[i] = (ibc_k18[i] < 18'sd0 || ibc_cand[i] == 16'd0) ? 7'd0 : ibc_all[i] ? ibc_nrow : 7'(ibc_k18[i]);
            // part of the strip is gone: what comes from DRAM ends with the superblock row above the line
            ibc_kk |= ibc_k7[i] & {7{ibc_hit[i]}};
            ibc_lrow |= (ibc_all[i] ? SBW'(ibc_ye >> (hdr.sb128 ? 7 : 6)) : SBW'(ibc_cand[i] >> (hdr.sb128 ? 7 : 6)) - SBW'(1)) & {SBW{ibc_hit[i]}};
        end
    end
    logic        st_chase; logic [2:0] st_seq; logic mc_h_chase; logic [2:0] mc_h_seq, rf_pw_seq;
    logic        pq_l [0:1], pq_warp [0:1], pq_sx [0:1], pq_sy [0:1];
    logic [6:0]  pq_sw [0:1], pq_sh [0:1];
    logic [1:0]  pq_i0 [0:1], pq_i1 [0:1], pq_pl [0:1];
    logic [9:0]  pq_xf0 [0:1], pq_yf0 [0:1];
    logic [11:0] pq_xs [0:1], pq_ys [0:1];
    logic signed [9:0] pq_wa [0:1], pq_wb [0:1], pq_wg [0:1], pq_wd [0:1];
    logic [21:0] pq_wx [0:1], pq_wy [0:1]; logic signed [14:0] pq_dxc [0:1], pq_dyr [0:1]; logic signed [15:0] pq_dxr [0:1]; logic signed [16:0] pq_dyc [0:1];
    logic [2:0]  pq_mode [0:1]; logic [4:0] pq_wt0 [0:1], pq_wt1 [0:1];
    logic [PXW-1:0] pq_px [0:1], pq_py [0:1], pq_bx [0:1], pq_by [0:1];
    logic        pq_ob_active [0:1], pq_ob_pass [0:1]; logic [5:0] pq_ob_mlen [0:1];
    logic        pq_ii_active [0:1], pq_ii_wedge [0:1]; logic [3:0] pq_ii_mode [0:1]; logic [2:0] pq_ii_lsh [0:1];
    logic        pq_mb_active [0:1], pq_mb_diff [0:1]; logic pq_mask_type [0:1];
    // the run being started: mc_filt samples these with mc_start, the cycle after run_go
    logic        st_l, st_warp;
    logic [6:0]  st_sw, st_sh; logic [1:0] st_i0, st_i1; logic [9:0] st_xf0, st_yf0; logic [11:0] st_xs, st_ys;
    logic signed [9:0] st_wa, st_wb, st_wg, st_wd; logic [21:0] st_wx, st_wy; logic signed [14:0] st_dxc, st_dyr; logic signed [15:0] st_dxr; logic signed [16:0] st_dyc; logic [2:0] st_mode; logic [4:0] st_wt0, st_wt1;
    logic        pq_empty, pq_full, qh_ready, run_go;
    logic [2:0]  qh_d;
    logic        pq_pend [0:NBQ-1];                          // a queued (not started) run of that block slot
    logic        blk_last_run_q; logic [SW-1:0] blk_last_slot_q;   // the run thread started a block's last run (with its slot)
    // The chroma lane (K60-105, rtl/mc_lane.sv): the strips of a chroma plane go to a second fetch + filter with its own
    // run queue and write streams when the block has no overlapped-block pass, no inter-intra and no mask (those
    // read-modify-write what the plane's own prediction wrote, or blend outside the filter: such a block stays whole on
    // this lane) and is not an intra block copy. lb_ok is the block's rule, lb_req_valid the strip's request.
    logic        lb_slow_h, tx_stop, o_chl;                         // simulation's +mc_ahead (below)
    logic        lb_ok, lb_req_valid, lb_acc, lb_start, lb_done, lb_v_active, lb_v_hold;
    logic [SW-1:0] lb_start_slot, lb_done_slot;
    logic [NBQ-1:0] lb_pend;
    logic [3:0]  lb_mc_pf;
    // The chroma write streams have one user at a time. This lane writes a chroma plane with a chroma run of its own
    // (ach_n: such runs started and not finished; their blend pipelines: out_drained) and with the transform FSM on a
    // chroma block: no word leaves the chroma lane then (lb_v_hold). A chroma run waiting at the head of this lane's queue
    // holds them too, and starts once the lane's last word is out (lb_out). Both filters go on computing into their output
    // FIFOs meanwhile (mc_o_hold, above), so neither lane's runs wait for the other's to finish.
    logic [2:0]  ach_n;
    logic        o_tail;                                     // samples of the block before t may still be on their way to the picture (step n, below)
    logic        ach_head;                                   // the head of this lane's queue is a chroma run
    assign pq_n = pq_t - pq_h;
    assign pq_empty = (pq_n == 2'd0); assign pq_full = (pq_n == 2'd2);
    assign qh_d = (pq_has_rf[pq_h[0]] ? done_cnt : ff_done_cnt) - pq_seq[pq_h[0]];
    assign rf_idle = (acc_cnt == done_cnt); assign ff_idle = (ff_acc_cnt == ff_done_cnt);
    assign rf_take = rf_req_valid && rf_req_ready && !pq_full && ff_idle && !ibc_wait;
    assign ff_take = ff_req_valid && ff_req_ready && !pq_full && rf_idle;
    assign qh_ready = pq_chase[pq_h[0]] || (qh_d == 3'd1) || (qh_d == 3'd2);
    // A run record is reused by the run after next (the one-bit tag), and the blend pipelines (OBMC, inter-intra, masked)
    // read the record of their words for a few cycles after the run's last word and its done. mc_filt's done comes one
    // cycle after the last word since the output FIFO (rung B), so a start right behind it took the record while those
    // words were still in the pipelines and they were written with the next run's plane and origin (2026-11-10, card
    // census 15: 30 Argon streams; test211 frame 1, the last two words of an inter-intra chroma run landed in the other
    // chroma plane). The start waits while words of the record it would take are still on their way.
    logic        rec_held;
    assign rec_held = (mc_out_valid || !out_drained) && (mc_out_tag == srun);
    assign run_go = !pq_empty && qh_ready && mc_h_ready && !run_v && !rec_held && !(ach_head && lb_out);
    generate for (genvar p = 0; p < NBQ; p++) begin : g_pq_pend
        assign pq_pend[p] = (pq_n != 2'd0 && pq_slot[pq_h[0]] == SW'(p)) || (pq_n == 2'd2 && pq_slot[!pq_h[0]] == SW'(p));
    end endgenerate
    // Four run records (two from 2026-11-08 to 2026-11-23; mc_filt allows four runs alive): mc_filt overlaps the horizontal pass of run n + 1 with the vertical pass of run n, so a
    // start may come while the previous run still outputs. The record of a start goes to rq_*[srun]; the output path reads
    // r_* = the record of the run whose outputs arrive (mc_out_tag, which mc_filt returns with every output word).
    // Between runs the tag keeps the last run's value, so the blend pipelines draining after its last word still see it
    // (the next run's first word comes at least 13 cycles later: the vertical drain and pipeline fill).
    logic [PXW-1:0] rq_px [0:3], rq_py [0:3], rq_bx [0:3], rq_by [0:3];
    logic [1:0]  rq_pl [0:3]; logic rq_sx [0:3], rq_sy [0:3], rq_l [0:3];
    logic        rq_ob_active [0:3], rq_ob_pass [0:3]; logic [5:0] rq_ob_mlen [0:3];
    logic        rq_ii_active [0:3], rq_ii_wedge [0:3]; logic [3:0] rq_ii_mode [0:3]; logic [2:0] rq_ii_lsh [0:3];
    logic        rq_mb_active [0:3], rq_mb_diff [0:3]; logic rq_mask_type [0:3]; logic [SW-1:0] rq_slot [0:3];
    logic [PXW-1:0] r_px, r_py, r_bx, r_by;                  // run record of the outputs: strip origin, plane block origin
    logic [1:0]  r_pl; logic r_sx, r_sy, r_l;
    logic        r_ob_active, r_ob_pass; logic [5:0] r_ob_mlen;
    logic        r_ii_active, r_ii_wedge; logic [3:0] r_ii_mode; logic [2:0] r_ii_lsh;
    logic        r_mb_active, r_mb_diff;
    assign r_px = rq_px[mc_out_tag]; assign r_py = rq_py[mc_out_tag]; assign r_bx = rq_bx[mc_out_tag]; assign r_by = rq_by[mc_out_tag];
    assign r_pl = rq_pl[mc_out_tag]; assign r_sx = rq_sx[mc_out_tag]; assign r_sy = rq_sy[mc_out_tag]; assign r_l = rq_l[mc_out_tag];
    assign r_ob_active = rq_ob_active[mc_out_tag]; assign r_ob_pass = rq_ob_pass[mc_out_tag]; assign r_ob_mlen = rq_ob_mlen[mc_out_tag];
    assign r_ii_active = rq_ii_active[mc_out_tag]; assign r_ii_wedge = rq_ii_wedge[mc_out_tag]; assign r_ii_mode = rq_ii_mode[mc_out_tag]; assign r_ii_lsh = rq_ii_lsh[mc_out_tag];
    assign r_mb_active = rq_mb_active[mc_out_tag]; assign r_mb_diff = rq_mb_diff[mc_out_tag];
    logic r_mask_type; assign r_mask_type = rq_mask_type[mc_out_tag];
    logic [9:0]  mc_xf0, mc_yf0;                             // startX & 1023, startY & 1023 of the strip
    logic [2:0]  mc_mode;
    logic [135:0] mc_out_pair;                               // 2 lists x 4 lanes x 17-bit signed
    logic [6:0]  mc_out_x, mc_out_y; logic [4*PW-1:0] mc_out_pix4; logic [3:0] mc_out_mask;
    logic [PXW-1:0] mc_ox; logic [1:0] mc_osh;              // output sample x, and its lane shift within the 4-group
    // OBMC (7.11.3.10, stage 2b.1): after a plane's own prediction, each overlap neighbour of b.obmc predicts a
    // (predW x predH) region with its own motion (single, through the same fetch / filter) and the frame memory is
    // read-modify-written: fb = Round2(m fb + (64 - m) pred, 6) with Obmc_Mask[predH][row] (above) / [predW][col] (left)
    logic        ob_active, ob_done, ob_pass;               // in an overlap prediction; both passes done for this plane; 0 above, 1 left
    logic [2:0]  ob_k;                                       // entry index within the pass
    logic [4:0]  mc_psz;                                     // the plane's block size (the above pass needs >= BLOCK_8X8)
    logic [5:0]  ob_mlen;                                    // mask length (predH above, predW left)
    logic        ob_rd_v, ob_rd2_v, ob_rd3_v, ob_wr_v;       // read-modify-write pipeline: A (read issued), A2, A3 (data lands: two-cycle read), B (write)
    logic [4*PW-1:0] ob_a2_pix; logic [PXW-1:0] ob_a2_x, ob_a2_y; logic [3:0] ob_a2_be; logic [6:0] ob_a2_m [4];
    logic [PXW-1:0] ob_a3_x, ob_a3_y; logic [3:0] ob_a3_be; logic [6:0] ob_a3_m [4];
    logic [PW+5:0] ob_a3_e [4];                               // (64 - m) a + 32 of the A3 group, formed a clock before the blend
    logic [4*PW-1:0] ob_a_pix, ob_b_pix;
    logic [PW+5:0] ob_b_s [4], ob_b_c [4];                     // the blended group before its last addition: sum and carry (K60-256)
    logic [PXW-1:0] ob_a_x, ob_a_y, ob_b_x, ob_b_y;
    logic [3:0]  ob_a_be, ob_b_be;
    logic [6:0]  ob_a_m [4];                                 // per-lane mask values
    // Masked compound (7.11.3.12 - 7.11.3.14, stage 2b.2): the block's luma mask in 8 banks (row parity, x & 3) of 7 bits,
    // entry (y >> 1) * 32 + (x >> 2): luma reads one value per lane, 4:2:0 chroma averages the four luma values of its
    // 2x2 (two reads per bank), 4:2:2 the two of its row. WEDGE is filled from the master masks before the prediction,
    // DIFFWTD from the luma pair output as it is blended; list 1 of a masked block runs mc_filt in mode 4 (pair) and the
    // blend fb = clip(Round2(m p0 + (64 - m) p1, 6 + post)) happens here.
    // block RAM by attribute (K60-146): Vivado chose LUT RAM in one OOC and 16 RAMB18 in the next; OOC at the card's
    // generics: block 156,540 LUT, 140 tiles; distributed 162,393 LUT, 132 tiles (5,853 LUT for 8 tiles)
    logic        mk_we [8];
    logic [10:0] mk_waddr [8];
    logic [6:0]  mk_wdata [8];
    logic [10:0] mk_ra0 [8], mk_ra1 [8];                    // two read ports per bank
    logic [6:0]  mk_q0 [8], mk_q1 [8];
    logic        mb_active;                                  // the block is a masked compound (WEDGE / DIFFWTD)
    logic        mb_diff;                                    // DIFFWTD (else WEDGE)
    logic [6:0]  mk_x, mk_y;                                 // wedge fill position (luma, block-relative)
    logic [2:0]  mk_d;                                       // wedge master direction
    logic [5:0]  mk_xoff, mk_yoff;
    logic        mk_inv;
    // One mask store for the NBQ blocks: the fill's first write waits until every block taken before this one has
    // landed, so no queued or running masked run of theirs still reads the store (the block FSM takes no further block
    // while it fills, and a DIFFWTD mask is written by the block's own luma run, after every earlier run's outputs)
    logic        mk_hold;
    assign mk_hold = (mk_x == 7'd0) && (mk_y == 7'd0) && !prev_done;
    logic        filt_free;                                  // no run in flight and the blend pipelines drained
    logic        mb_a_v, mb_b_v;                             // masked blend pipeline: A (the mask data lands, blend), B (write)
    assign out_drained = !ob_rd_v && !ob_rd2_v && !ob_rd3_v && !ob_wr_v && !mb_a_v && !mb_b_v;   // fm2: three read stages
    assign filt_free = !mc_busy && !run_v && out_drained;
    logic [SW-1:0] mc_tag_slot;                              // the block slot of the run being started (declared before its use:
    assign mc_tag_slot = rq_slot[mc_tag];                    // Vivado binds an identifier used before its declaration to an implicit net, Synth 8-6901)
    assign ach_head = !pq_empty && (pq_pl[pq_h[0]] != 2'd0);
    assign lb_v_hold = ((rs != R_IDLE) && !tx_quiet && tx_ch) || tx_want_ch || (ach_n != 3'd0) || !out_drained || ach_head || lb_slow_h;
    // +mc_ahead (simulation): reconstruction takes no block in 512 of 1024 clocks, so the parser and motion compensation get ahead of it, and
    // the chroma lane's words wait up to 3000 clocks more, but not where a chroma block ends beside a luma block. Either may happen at any
    // time, so the pictures are the same; words that wait there on their own are rare (docs/key-frames.md, step n)
`ifndef SYNTHESIS
    logic mc_ahead; int ma_n, ma_c; initial mc_ahead = $test$plusargs("mc_ahead");
    always_ff @(posedge clk) begin
        ma_n <= (rst || !lb_mc_pf[3]) ? 0 : (ma_n < 3000) ? ma_n + 1 : ma_n;
        ma_c <= rst ? 0 : ma_c + 1;
    end
    assign lb_slow_h = mc_ahead && !o_chl && (ma_n < 3000);
    assign tx_stop = mc_ahead && ma_c[9];
`else
    assign lb_slow_h = 1'b0; assign tx_stop = 1'b0;
`endif
    assign mc_o_hold = ((rs != R_IDLE) && !tx_quiet) || tx_want;
    assign lb_out = fb4c_we;
    // a run in its start cycle has left the queue (pq_pend) but is not counted yet (runs_started follows mc_start): without
    // the mc_start term the block read as landed for that one cycle, and the next block's wedge mask fill, which only
    // holds its first write, started under a queued inter-intra run of the previous block and overwrote its mask
    // (2026-11-09, Argon test6641 frame 1: the early block take puts the next block in B_MC_MASK at that moment)
    // (the chroma lane's runs count the same way: queued, starting, started and finished)
    generate for (genvar p = 0; p < NBQ; p++) begin : g_pred_done
        assign pred_done[p] = (runs_started[p] == runs_done[p]) && out_drained && !pq_pend[p] && !(mc_start && (mc_tag_slot == SW'(p))) && !lb_pend[p] && !(lb_start && (lb_start_slot == SW'(p)));
    end endgenerate
    logic blk_last_run, blk_ready_set;
    // the tracker: runs started per slot (with the start pulse), runs finished per slot (mc_filt done, the run's
    // record says which block); the block is ready once its last run has started and all of its runs are done
    always_ff @(posedge clk) begin
        if (rst) begin
            runs_started <= '{default: 8'd0}; runs_done <= '{default: 8'd0}; blk_last_started <= '{default: 1'b0}; blk_ready_q <= '{default: 1'b1};
        end else begin
            for (int p = 0; p < NBQ; p++) begin             // both lanes may start or finish a run of one slot in a cycle
                runs_started[p] <= runs_started[p] + 8'(mc_start && (mc_tag_slot == SW'(p))) + 8'(lb_start && (lb_start_slot == SW'(p)));
                runs_done[p] <= runs_done[p] + 8'(mc_done && (rq_slot[mc_done_tag] == SW'(p))) + 8'(lb_done && (lb_done_slot == SW'(p)));
            end
            if (blk_take) begin blk_ready_q[nb_slot] <= 1'b0; blk_last_started[nb_slot] <= 1'b0; end
            if (blk_last_run) blk_last_started[cur_slot] <= 1'b1;
            if (blk_last_run_q) blk_last_started[blk_last_slot_q] <= 1'b1;
            if (blk_ready_set) blk_ready_q[cur_slot] <= 1'b1;
            for (int p = 0; p < NBQ; p++)
                if (blk_last_started[p] && pred_done[p] && !(blk_take && (SW'(p) == nb_slot))) blk_ready_q[p] <= 1'b1;
        end
    end
    logic signed [17:0] mb_a_d [4];                          // the A group's first - second prediction, formed with the A register
    logic signed [17:0] mb_a_k [4];                          // its second prediction p1 with the blend's rounding in: (64 p1 + 2^(post + 5)) / 64
    logic        mb_a_diff;                                  // the A group's mask is the DIFFWTD one of mb_a_dm
    logic [PXW-1:0] mb_a_x, mb_a_y, mb_b_x, mb_b_y;
    logic [3:0]  mb_a_be, mb_b_be;
    logic [4*PW-1:0] mb_b_lo, mb_b_pix;                          // the B group's blend before the clamp, and after it
    logic [3:0]  mb_b_neg, mb_b_ovf;                         // the lanes whose blend is below zero / above pix_max
    // One array per bank, each in its own generate scope (K60-184): as one two-dimensional array written and read in a
    // loop, the chip flow's front end took the eight banks for a 2 x 57,344-bit array read without a register
    // (114,688 flip-flops and their multiplexers); Vivado made block RAM of either form.
    generate for (genvar gk = 0; gk < 8; gk++) begin : g_mk
        (* ram_style = "block" *) logic [6:0] mem [0:2047];
        always_ff @(posedge clk) begin
            if (mk_we[gk]) mem[mk_waddr[gk]] <= mk_wdata[gk];
            mk_q0[gk] <= mem[mk_ra0[gk]];
            mk_q1[gk] <= mem[mk_ra1[gk]];
`ifndef SYNTHESIS
            if (px_pkg::sram_clash(mk_we[gk] && mk_waddr[gk] == mk_ra0[gk])) mk_q0[gk] <= ~mem[mk_ra0[gk]];
            if (px_pkg::sram_clash(mk_we[gk] && mk_waddr[gk] == mk_ra1[gk])) mk_q1[gk] <= ~mem[mk_ra1[gk]];
`endif
        end
    end endgenerate
    // Inter-intra (7.11.3.1 / 7.11.3.13, stage 2b.3): the plane's intra prediction (ipred through the transform flow with
    // a virtual transform record of the block size, written into the frame memory first), then the single inter
    // prediction blended in through the OBMC read-modify-write path: fb = Round2(m intra + (64 - m) inter, 6), m from
    // Ii_Weights_1d (sizeScale = 128 / max(w, h) of the plane block) or the wedge buffer (wedge_interintra)
    logic        ii_active, ii_wedge, ii_req, ii_done;
    logic [1:0]  ii_pl;
    logic [PXW-1:0] ii_x, ii_y;
    logic [4:0]  ii_txsz;
    logic [3:0]  ii_mode;                                    // ipred mode: DC 0, V 1, H 2, SMOOTH 9
    logic [2:0]  ii_lsh;                                     // log2(sizeScale)
    function automatic logic [2:0] ii_scale_shift(input logic [7:0] w, input logic [7:0] h);   // log2(128 / max(w, h))
        logic [7:0] m;
        m = (w > h) ? w : h;
        if (m >= 8'd128) return 3'd0;
        if (m >= 8'd64) return 3'd1;
        if (m >= 8'd32) return 3'd2;
        if (m >= 8'd16) return 3'd3;
        if (m >= 8'd8) return 3'd4;
        if (m >= 8'd4) return 3'd5;
        return 3'd6;
    endfunction
    function automatic logic [6:0] diff_mask(input logic signed [16:0] p0, input logic signed [16:0] p1, input logic [3:0] bd,
                                             input logic mtype);
        logic signed [17:0] d;
        logic [17:0] a;
        logic [6:0] m;
        d = 18'(p0) - 18'(p1);
        a = (d < 0) ? 18'(-d) : 18'(d);
        a = (bd == 4'd8) ? (a + 18'd8) >> 4 : (a + 18'd32) >> 6;                       // Round2(diff, bd - 8 + InterPostRound), 8 or 10 bits
        m = (a[17:4] + 14'd38 > 14'd64) ? 7'd64 : 7'(a[17:4] + 14'd38);                // clip3(0, 64, 38 + diff / 16)
        return mtype ? 7'd64 - m : m;
    endfunction
    function automatic logic [6:0] obmc_mask(input logic [5:0] len, input logic [5:0] i);
        case (len)
            6'd2:  return (i == 0) ? 7'd45 : 7'd64;
            6'd4:  case (i) 6'd0: return 7'd39; 6'd1: return 7'd50; 6'd2: return 7'd59; default: return 7'd64; endcase
            6'd8:  case (i) 6'd0: return 7'd36; 6'd1: return 7'd42; 6'd2: return 7'd48; 6'd3: return 7'd53; 6'd4: return 7'd57; 6'd5: return 7'd61; default: return 7'd64; endcase
            6'd16: case (i) 6'd0: return 7'd34; 6'd1: return 7'd37; 6'd2: return 7'd40; 6'd3: return 7'd43; 6'd4: return 7'd46; 6'd5: return 7'd49;
                            6'd6: return 7'd52; 6'd7: return 7'd54; 6'd8: return 7'd56; 6'd9: return 7'd58; 6'd10: return 7'd60; 6'd11: return 7'd61; default: return 7'd64; endcase
            default: case (i) 6'd0: return 7'd33; 6'd1: return 7'd35; 6'd2: return 7'd36; 6'd3: return 7'd38; 6'd4: return 7'd40; 6'd5: return 7'd41; 6'd6: return 7'd43;
                              6'd7: return 7'd44; 6'd8: return 7'd45; 6'd9: return 7'd47; 6'd10: return 7'd48; 6'd11: return 7'd50; 6'd12: return 7'd51; 6'd13: return 7'd52;
                              6'd14: return 7'd53; 6'd15: return 7'd55; 6'd16: return 7'd56; 6'd17: return 7'd57; 6'd18: return 7'd58; 6'd19: return 7'd59;
                              6'd20: return 7'd60; 6'd21: return 7'd60; 6'd22: return 7'd61; 6'd23: return 7'd62; default: return 7'd64; endcase
        endcase
    endfunction
    logic        pw_we, pw_buf, pw_list; logic [6:0] pw_row; logic [4:0] pw_w4;
    logic [((HW8 != 0) ? 3 : 2)-1:0] pw_n, rf_pw_n; logic [((HW8 != 0) ? 32 : 16)*PW-1:0] pw_dq, rf_pw_dq;   // ref_fetch writes up to four words a cycle (2026-11-23; HW8: eight); the ring loader single words

`ifndef SYNTHESIS
    // sim only: runs started on each lane (the test prints the last line: is the chroma lane in use?)
    int lane_runs [2];
    always_ff @(posedge clk) begin
        if (rst) lane_runs <= '{default: 0};
        else begin
            if (mc_start) lane_runs[0] <= lane_runs[0] + 1;
            if (lb_start) lane_runs[1] <= lane_runs[1] + 1;
            if (lb_start && (lane_runs[1] % 1000) == 0) $display("[lane] t=%0t runs started: lane A %0d, chroma lane %0d", $time, lane_runs[0], lane_runs[1]);
        end
    end
    // sim only: warped strips asked for; of units over 32, those of 64 and those cut to 32 x 32 (rtl/warp_strip.sv); and the
    // global-motion parameters warp_setup found valid, one a list. Never cleared: the bench reads differences (TS_NEED_WARP)
    int warp_n [4];
    initial warp_n = '{default: 0};
    always_ff @(posedge clk)
        if (!rst && bst == B_MC_STRIP2 && mc_warp) begin
            warp_n[0] <= warp_n[0] + 1;
            if (mc_uw > 8'd32 || mc_uh > 8'd32) begin
                if (mc_ss == 3'd6) warp_n[1] <= warp_n[1] + 1;
                if (mc_ss == 3'd5) warp_n[2] <= warp_n[2] + 1;
            end
        end
    always_ff @(posedge clk) if (!rst && bst == B_MC_WSET_W && ws_done && ws_mode && ws_valid) warp_n[3] <= warp_n[3] + 1;
    final $display("[warp %m] strips %0d, of units over 32: 64 x 64 %0d, cut to 32 x 32 %0d; global set-ups %0d", warp_n[0], warp_n[1], warp_n[2], warp_n[3]);
`endif
    assign lb_ok = (mc_pl != 2'd0) && !mc_ibc && (b.motion_mode != 2'd1) && !ii_active && !mb_active && !ob_active;
    generate if (1) begin : g_inter
    // the two lanes' reference fetches share the read master (rtl/rf_axi_mux.sv): lane 0 this module's, lane 1 the chroma lane's;
    // with RCH2 each has its own (K60-162): lane 0 m_axi_*, lane 1 m_axi2_*, no mux and no register stage between
    logic [39:0] la_araddr [2]; logic [7:0] la_arlen [2]; logic [1:0] la_arvalid, la_arready, la_rvalid;
    logic [2:0] lb_arsize; logic [1:0] lb_arburst; logic [3:0] lb_arcache; logic lb_rready;   // as lane 0's (constants)
    logic [511:0] lb_rdata; logic [1:0] lb_rresp; logic lb_rlast;                                                    // lane 1's read data
    if (RCH2 == 0) begin : g_rmux
        rf_axi_mux u_rmux (.clk, .rst, .s_araddr(la_araddr), .s_arlen(la_arlen), .s_arvalid(la_arvalid), .s_arready(la_arready), .s_rvalid(la_rvalid),
            .m_araddr(m_axi_araddr), .m_arlen(m_axi_arlen), .m_arvalid(m_axi_arvalid), .m_arready(m_axi_arready), .m_rlast(m_axi_rlast), .m_rvalid(m_axi_rvalid));
        assign lb_rdata = m_axi_rdata; assign lb_rresp = m_axi_rresp; assign lb_rlast = m_axi_rlast;
        assign m_axi2_araddr = '0; assign m_axi2_arlen = '0; assign m_axi2_arsize = '0; assign m_axi2_arburst = '0;
        assign m_axi2_arcache = '0; assign m_axi2_arvalid = 1'b0; assign m_axi2_rready = 1'b0;
    end else begin : g_rch2
        assign m_axi_araddr = la_araddr[0]; assign m_axi_arlen = la_arlen[0]; assign m_axi_arvalid = la_arvalid[0];
        assign la_arready[0] = m_axi_arready; assign la_rvalid[0] = m_axi_rvalid;
        assign m_axi2_araddr = la_araddr[1]; assign m_axi2_arlen = la_arlen[1]; assign m_axi2_arvalid = la_arvalid[1];
        assign la_arready[1] = m_axi2_arready; assign la_rvalid[1] = m_axi2_rvalid;
        assign m_axi2_arsize = lb_arsize; assign m_axi2_arburst = lb_arburst; assign m_axi2_arcache = lb_arcache;
        assign m_axi2_rready = lb_rready;
        assign lb_rdata = m_axi2_rdata; assign lb_rresp = m_axi2_rresp; assign lb_rlast = m_axi2_rlast;
    end
    mc_lane #(.PXW(PXW), .FBX(FBX), .FBY(FBY), .RING(REF_RING), .HW8(HW8), .PK10(PK10), .NBQ(NBQ)) u_lb (.clk, .rst, .bit_depth(hdr.bit_depth),
        .req_valid(lb_req_valid), .req_acc(lb_acc), .req_lst(rf_lst), .req_fmt16(ref_fmt16), .req_pk10(ref_pk10), .req_base(rf_base), .req_stride(rf_stride), .req_lastx(rf_lastx), .req_lasty(rf_lasty),
        .req_x0(rf_x0), .req_y0(rf_y0), .req_w(rf_w), .req_h(rf_h), .req_r_lo(rf_r_lo), .req_r_hi(rf_r_hi),
        .q_chase(mc_warp || ((sc_xs == 12'd1024) && (sc_ys == 12'd1024))), .q_trim(mc_trim), .q_warp(mc_warp), .q_sw(mc_sw), .q_sh(mc_sh), .q_i0(u_i0), .q_i1(u_i1),
        .q_xf0(mc_xf0), .q_yf0(mc_yf0), .q_xs(sc_xs), .q_ys(sc_ys), .q_wa(w_al[mc_l]), .q_wb(w_be[mc_l]), .q_wg(w_ga[mc_l]), .q_wd(w_de[mc_l]), .q_wx(mc_wx), .q_wy(mc_wy), .q_dxc(wp_dxc), .q_dyr(wp_dyr), .q_dxr(wp_dxr), .q_dyc(wp_dyc),
        .q_mode(mc_mode), .q_wt0(mc_wt0), .q_wt1(mc_wt1), .q_px(mc_px), .q_py(mc_py), .q_pl(mc_pl), .q_slot(cur_slot),
        .start(lb_start), .start_slot(lb_start_slot), .done(lb_done), .done_slot(lb_done_slot), .pend(lb_pend), .v_hold(lb_v_hold), .v_active(lb_v_active), .err(lb_err),
        .mc_pf(lb_mc_pf), .rf_pf(),
        .w_we(fb4c_we), .w_plane(fb4c_plane), .w_x(fb4c_x), .w_y(fb4c_y), .w_data(fb4c_wdata), .w_be(fb4c_be), .wb_we(fb4d_we), .wb_x(fb4d_x), .wb_data(fb4d_wdata),
        .m_axi_araddr(la_araddr[1]), .m_axi_arlen(la_arlen[1]), .m_axi_arsize(lb_arsize), .m_axi_arburst(lb_arburst), .m_axi_arcache(lb_arcache),
        .m_axi_arvalid(la_arvalid[1]), .m_axi_arready(la_arready[1]), .m_axi_rdata(lb_rdata), .m_axi_rresp(lb_rresp), .m_axi_rlast(lb_rlast), .m_axi_rvalid(la_rvalid[1]), .m_axi_rready(lb_rready));
    logic rf_pw_we, ff_pw_we, rf_pw_list; logic [6:0] rf_pw_row, ff_pw_row; logic [4:0] rf_pw_w4, ff_pw_w4; logic [16*PW-1:0] ff_pw_dq;
    logic [$bits(pw_n)-1:0] ff_pw_n;
    logic rf_pw_buf, ff_pw_buf; logic [1:0] mc_buf_busy;
    assign pw_we = rf_pw_we || ff_pw_we;
    assign pw_buf = ff_pw_we ? ff_pw_buf : rf_pw_buf;               // both loaders name the buffer per request
    assign pw_list = !ff_pw_we && rf_pw_list; assign pw_row = ff_pw_we ? ff_pw_row : rf_pw_row;
    assign pw_w4 = ff_pw_we ? ff_pw_w4 : rf_pw_w4; assign pw_dq = mc_ibad ? {((HW8 != 0) ? 32 : 16){PW'(1) << (hdr.bit_depth - 4'd1)}} : ff_pw_we ? (((HW8 != 0) ? 32 : 16)*PW)'(ff_pw_dq) : rf_pw_dq;
    assign pw_n = ff_pw_we ? ff_pw_n : rf_pw_n;
    ref_fetch #(.RING(REF_RING), .HW8(HW8), .PK10(PK10)) u_rf (.clk, .rst,
        .req_valid(rf_req_valid && !pq_full && ff_idle && !ibc_wait), .req_ready(rf_req_ready), .req_lst(rf_lst), .req_fmt16(mc_ibc ? cur_fmt16 : ref_fmt16),
        .req_pk10(mc_ibc ? cur_pk10 : ref_pk10), .req_base(rf_base),
        .req_stride(rf_stride), .req_lastx(rf_lastx), .req_lasty(rf_lasty), .req_x0(rf_x0), .req_y0(rf_y0),
        .req_w(rf_w), .req_h(rf_h), .req_r_lo(rf_r_lo), .req_r_hi(rf_r_hi), .req_trim_x(mc_trim[0]), .req_buf(pbuf), .req_seq(acc_cnt), .chase_v(mc_h_chase), .chase_seq(mc_h_seq),
        .buf_busy(mc_buf_busy), .done(rf_done), .err(rf_err), .perf_flags(rf_pf),
        .m_axi_araddr(la_araddr[0]), .m_axi_arlen(la_arlen[0]), .m_axi_arsize, .m_axi_arburst, .m_axi_arcache, .m_axi_arvalid(la_arvalid[0]), .m_axi_arready(la_arready[0]),
        .m_axi_rdata, .m_axi_rresp, .m_axi_rlast, .m_axi_rvalid(la_rvalid[0]), .m_axi_rready,
        .patch_we(rf_pw_we), .patch_buf(rf_pw_buf), .patch_list(rf_pw_list), .patch_seq(rf_pw_seq), .patch_row(rf_pw_row), .patch_w4(rf_pw_w4), .patch_n(rf_pw_n), .patch_dq(rf_pw_dq));
    ibc_fetch #(.FBX(FBX), .FBY(FBY), .NW($bits(pw_n))) u_ff (.clk, .rst,
        .req_valid(ff_req_valid && !pq_full && rf_idle), .req_ready(ff_req_ready), .req_plane(mc_pl), .req_x0(rf_x0[15:0]), .req_y0(rf_y0[15:0]),
        .req_w(rf_w), .req_hx(!mc_trim[0]), .req_r_lo(ff_r_lo), .req_r_hi(ff_r_hi), .req_buf(pbuf), .buf_busy(mc_buf_busy), .done(ff_done),
        .fb_re(ff_fb_re), .fb_ph(ff_fb_ph), .fb_plane(ff_fb_plane), .fb_x(ff_fb_x), .fb_y(ff_fb_y), .fb_rdata16,
        .patch_we(ff_pw_we), .patch_buf(ff_pw_buf), .patch_row(ff_pw_row), .patch_w4(ff_pw_w4), .patch_n(ff_pw_n), .patch_dq(ff_pw_dq));
    mc_filt #(.HW8(HW8)) u_mc (.clk, .rst,
        .patch_we(pw_we), .patch_buf(pw_buf), .patch_list(pw_list), .patch_seq(rf_pw_seq), .patch_row(pw_row), .patch_w4(pw_w4), .patch_n(pw_n), .patch_dq(pw_dq),
        .start(mc_start), .run_tag(mc_tag), .lst(st_l), .rbuf(run_buf), .chase(st_chase), .run_seq(st_seq), .trim(st_trim), .h_chase(mc_h_chase), .h_seq(mc_h_seq),
        .w(st_sw), .h(st_sh), .interp_x(st_i1), .interp_y(st_i0),
        .x_frac0(st_xf0), .y_frac0(st_yf0), .x_step(st_xs), .y_step(st_ys),
        .warp(st_warp), .w_alpha(st_wa), .w_beta(st_wb), .w_gamma(st_wg), .w_delta(st_wd), .w_x(st_wx), .w_y(st_wy), .w_dxc(st_dxc), .w_dyc(st_dyc), .w_dxr(st_dxr), .w_dyr(st_dyr),
        .bit_depth(hdr.bit_depth), .mode(st_mode), .wt0(st_wt0), .wt1(st_wt1), .busy(mc_busy), .h_ready(mc_h_ready), .h_buf_busy(mc_buf_busy), .done(mc_done), .done_tag(mc_done_tag), .v_active(mc_v_active), .perf_flags(mc_pf), .v_hold(mc_o_hold),
        .out_wait(!out_drained), .out_valid(mc_out_valid), .out_tag(mc_out_tag), .out_x(mc_out_x), .out_y(mc_out_y), .out_pix4(mc_out_pix4), .out_mask(mc_out_mask), .out_pair(mc_out_pair),
        .direct(mc_direct), .out_valid_b(mc_out_valid_b), .out_pix4_b(),
        .wide(mc_wide), .out_wide(mc_out_wide), .out_n(mc_out_n), .out_pix16(mc_out_pix16));
    end else begin : g_nointer
        assign rf_req_ready = 1'b1; assign rf_done = 1'b0; assign rf_err = 1'b0;
        assign ff_req_ready = 1'b1; assign ff_done = 1'b0; assign ff_fb_re = 1'b0; assign ff_fb_plane = 2'd0; assign ff_fb_x = '0; assign ff_fb_y = '0;
        assign m_axi_araddr = '0; assign m_axi_arlen = '0; assign m_axi_arsize = '0; assign m_axi_arburst = '0;
        assign m_axi_arcache = '0; assign m_axi_arvalid = 1'b0; assign m_axi_rready = 1'b0;
        assign m_axi2_araddr = '0; assign m_axi2_arlen = '0; assign m_axi2_arsize = '0; assign m_axi2_arburst = '0;
        assign m_axi2_arcache = '0; assign m_axi2_arvalid = 1'b0; assign m_axi2_rready = 1'b0;
        assign pw_we = 1'b0; assign pw_buf = 1'b0; assign pw_list = 1'b0; assign pw_row = '0; assign pw_w4 = '0; assign pw_n = '0; assign pw_dq = '0;
        assign lb_acc = 1'b0; assign lb_start = 1'b0; assign lb_start_slot = '0; assign lb_done = 1'b0; assign lb_done_slot = '0; assign lb_v_active = 1'b0; assign lb_err = 1'b0;
        assign lb_pend = '0; assign lb_mc_pf = '0; assign fb4c_we = 1'b0; assign fb4c_plane = '0; assign fb4c_x = '0; assign fb4c_y = '0; assign fb4c_wdata = '0; assign fb4c_be = '0;
        assign fb4d_we = 1'b0; assign fb4d_x = '0; assign fb4d_wdata = '0;
        assign mc_busy = 1'b0; assign mc_h_ready = 1'b1; assign mc_done = 1'b0; assign mc_done_tag = 2'd0; assign mc_v_active = 1'b0; assign mc_out_valid = 1'b0; assign mc_out_valid_b = 1'b0; assign mc_out_wide = 1'b0; assign mc_out_n = '0; assign mc_out_pix16 = '0; assign mc_out_tag = 2'd0; assign mc_out_x = '0; assign mc_out_y = '0;
        assign mc_out_pix4 = '0; assign mc_out_mask = '0; assign mc_out_pair = '0; assign mc_pf = '0; assign rf_pf = '0;
    end endgenerate

    // 7.11.3.15 distance weights: {BckWeight (list 1), FwdWeight (list 0)} from the order-hint distances
    function automatic int rel_dist(input ihdr_t ih, input logic [7:0] oa, input logic [7:0] ob);
        int diff, m;
        if (!ih.enable_order_hint) return 0;
        diff = int'(oa) - int'(ob);
        m = 1 << (int'(ih.order_hint_bits) - 1);
        return (diff & (m - 1)) - (diff & m);
    endfunction
    // The distance weights (7.11.3.15) in two cycles: dist_abs (the relative distance of each reference, absolute,
    // clamped) is registered at B_MC_INIT, dist_weights (the ordered compares and the table) the cycle after; the
    // filter latches the weights at its start, many cycles later. In one cycle, from the block record's ref0 through
    // the order-hint pick, the differences, the products and the compares into the filter's weight register was 31
    // logic levels (-0.68 ns at 100 MHz routed).
    function automatic logic [4:0] dist_abs(input ihdr_t ih, input logic [3:0] r);
        int dd;
        dd = rel_dist(ih, ih.order_hints[8 * (int'(r) - 1) +: 8], ih.order_hint);
        if (dd < 0) dd = -dd;
        if (dd > 31) dd = 31;
        return 5'(dd);
    endfunction
    function automatic logic [9:0] dist_weights(input logic [4:0] dist0, input logic [4:0] dist1);
        int d0, d1, i, c0, c1;
        logic order, found;
        logic [4:0] qdw [4][2];
        logic [4:0] qdl [4][2];
        qdw = '{'{5'd2, 5'd3}, '{5'd2, 5'd5}, '{5'd2, 5'd7}, '{5'd1, 5'd31}};
        qdl = '{'{5'd9, 5'd7}, '{5'd11, 5'd5}, '{5'd12, 5'd4}, '{5'd13, 5'd3}};
        d0 = int'(dist1); d1 = int'(dist0);
        order = (d0 <= d1);
        i = 3; found = 1'b0;
        if (d0 != 0 && d1 != 0)
            for (int k = 0; k < 3; k++)
                if (!found) begin
                    c0 = int'(qdw[k][order]); c1 = int'(qdw[k][!order]);
                    if (order ? (d0 * c0 > d1 * c1) : (d0 * c0 < d1 * c1)) begin i = k; found = 1'b1; end
                end
        return {qdl[i][!order], qdl[i][order]};
    endfunction
    function automatic logic [1:0] gm_type_of(input ihdr_t ih, input logic [3:0] r);
        return ih.gm_type[2 * (int'(r) - 1) +: 2];
    endfunction

    logic [MIW-1:0] sb_r, sb_c;
    logic [5:0] sb_size4;
    logic [PW-1:0] pix_max;
    logic [7:0]  nb_ay, nb_ly, nb_auv, nb_luv;
    logic [5:0]  wr_i;                                     // row counter for the map write
    logic        wr_j;                                     // word half
    logic [MIW-1:0] a_r_uv, a_c_uv, l_r_uv, l_c_uv;           // 7.11.2.8 chroma neighbour positions
    always_comb begin
        a_r_uv = b.r - MIW'(1); a_c_uv = b.c;
        if (hdr.ssx && !b.c[0]) a_c_uv = b.c + MIW'(1);
        if (hdr.ssy && b.r[0]) a_r_uv = b.r - MIW'(2);
        l_r_uv = b.r; l_c_uv = b.c - MIW'(1);
        if (hdr.ssx && b.c[0]) l_c_uv = b.c - MIW'(2);
        if (hdr.ssy && !b.r[0]) l_r_uv = b.r + MIW'(1);
    end
    logic [5:0] wr_n;
    assign wr_n = (bw4 > 6'd16) ? 6'd16 : bw4;
    // read address by state: each state's read lands in mm_rdata during the next state
    always_comb begin
        case (bst)
            B_FT0: mm_addr = mm_index(b.r - MIW'(1), b.c);
            B_FT1: mm_addr = mm_index(b.r, b.c - MIW'(1));
            B_FT2: mm_addr = mm_index(a_r_uv, a_c_uv);
            B_FT3: mm_addr = mm_index(l_r_uv, l_c_uv);
            B_FT4: mm_addr = mm_index(b.r, b.c);
            B_WR_W: mm_addr = (bw4 > 6'd16 && !wr_j) ? mm_index(b.r + MIW'(wr_i), b.c + MIW'(16)) : mm_index(b.r + MIW'(wr_i) + MIW'(1), b.c);
            default: mm_addr = mm_index(b.r + MIW'(wr_i), b.c + (wr_j ? MIW'(16) : MIW'(0)));   // B_WR: the word being merged
        endcase
    end

`ifndef SYNTHESIS
    // no neighbour's mode is read from a row that a later one has replaced
    int mm_tag [0:MWORDS-1];                               // the row each word was last written for
    int mm_wrow, mm_rrow, mm_rtag;
    always_ff @(posedge clk) begin
        if (bst == B_WR) mm_wrow <= int'(b.r) + int'(wr_i);
        if (mm_we) mm_tag[mm_waddr] <= mm_wrow;
        mm_rtag <= mm_tag[mm_addr];
        mm_rrow <= (bst == B_FT0) ? int'(b.r) - 1 : (bst == B_FT1) ? int'(b.r) : (bst == B_FT2) ? int'(a_r_uv) : int'(l_r_uv);
        if (!rst && mm_rtag != mm_rrow && ((bst == B_FT1 && av_u) || (bst == B_FT2 && av_l) || (bst == B_FT3 && av_uc) || (bst == B_FT4 && av_lc)))
            $fatal(1, "recon_top: mode of row %0d read for the block at (%0d,%0d), its word holds row %0d", mm_rrow, b.r, b.c, mm_rtag);
    end
`endif
    assign mi_blk_r = b.r; assign mi_blk_c = b.c; assign mi_blk_bw4 = bw4; assign mi_blk_bh4 = bh4;
    // cdef_idx bookkeeping: clear on sb_start (uses sb_r/sb_c), set with the block record (superblock-relative units)
    logic [MIW-1:0] sb_mask;
    assign sb_mask = hdr.sb128 ? ~MIW'(31) : ~MIW'(15);
    // A superblock start has two halves. The cdef_idx clear belongs to the block FSM's side (the block record sets
    // the units after it) and is done early when the next block is taken across the start (nb_sb_ack); the BlockDecoded
    // reset belongs to the transform FSM and stays with the event at the head (sb_start), where it then no longer waits
    // for the block FSM.
    logic sb_clr;
    assign sb_clr = sb_start && !ev_sb_early;
    assign mi_cd_clr = sb_clr || nb_sb_ack;
    assign mi_cd_row64 = nb_sb_ack ? SBW'(nb_sb_r >> 4) : sb_clr ? SBW'(sb_r >> 4) : SBW'((b.r & sb_mask) >> 4);
    assign mi_cd_col64 = nb_sb_ack ? SBW'(nb_sb_c >> 4) : sb_clr ? SBW'(sb_c >> 4) : SBW'((b.c & sb_mask) >> 4);
    assign mi_cd_mask = hdr.sb128 ? b.cdef_units : 4'b0001;
    assign mi_cd_idx = b.cdef_idx;
    assign mi_blk_data = '{bsize: b.bsize, skip: b.skip, seg: b.seg, delta_lf: b.delta_lf, ref0: 3'(b.ref0),
                           mode_type: (b.ymode >= 5'd13 && b.ymode != 5'd15 && b.ymode != 5'd23)};   // 7.14.4 modeType
    always_ff @(posedge clk) begin
        mm_we <= 1'b0; mi_blk_we <= 1'b0; mi_cd_we <= 1'b0; mc_start <= 1'b0; ii_req <= 1'b0; blk_last_run <= 1'b0; blk_ready_set <= 1'b0; blk_last_run_q <= 1'b0;
        if (mc_busy) run_v <= 1'b0;
        if (rf_done) done_cnt <= done_cnt + 3'd1;
        if (ff_done) ff_done_cnt <= ff_done_cnt + 3'd1;
        ach_n <= ach_n + 3'(run_go && ach_head) - 3'(mc_done && (rq_pl[mc_done_tag] != 2'd0));
        if (!rst && run_go) begin
            // the run thread: the oldest queued run's patch is in and the horizontal side is free; mc_filt samples st_* with
            // mc_start next cycle, the output path reads the record rq_*[srun] (as before)
            mc_start <= 1'b1; run_v <= 1'b1; mc_tag <= srun; srun <= srun + 2'd1;
            mc_direct <= !pq_ob_active[pq_h[0]] && !pq_ii_active[pq_h[0]] && !pq_mb_active[pq_h[0]]; run_buf <= pq_buf[pq_h[0]];
            // wide: the strip starts on a group and its widest entry (four words, or all of a strip under 16 wide) ends
            // inside the aligned run of 16 it starts in
            mc_wide <= (pq_px[pq_h[0]][1:0] == 2'd0)
                       && ((pq_sw[pq_h[0]] >= 7'd13) ? (pq_px[pq_h[0]][3:2] == 2'd0) : (3'(pq_px[pq_h[0]][3:2]) + 3'((pq_sw[pq_h[0]] + 7'd3) >> 2) <= 3'd4));
            st_chase <= pq_chase[pq_h[0]]; st_seq <= pq_seq[pq_h[0]]; st_trim <= pq_trim[pq_h[0]];
            st_l <= pq_l[pq_h[0]]; st_warp <= pq_warp[pq_h[0]]; st_sw <= pq_sw[pq_h[0]]; st_sh <= pq_sh[pq_h[0]];
            st_i0 <= pq_i0[pq_h[0]]; st_i1 <= pq_i1[pq_h[0]]; st_xf0 <= pq_xf0[pq_h[0]]; st_yf0 <= pq_yf0[pq_h[0]]; st_xs <= pq_xs[pq_h[0]]; st_ys <= pq_ys[pq_h[0]];
            st_wa <= pq_wa[pq_h[0]]; st_wb <= pq_wb[pq_h[0]]; st_wg <= pq_wg[pq_h[0]]; st_wd <= pq_wd[pq_h[0]]; st_wx <= pq_wx[pq_h[0]]; st_wy <= pq_wy[pq_h[0]];
            st_dxc <= pq_dxc[pq_h[0]]; st_dyr <= pq_dyr[pq_h[0]]; st_dxr <= pq_dxr[pq_h[0]]; st_dyc <= pq_dyc[pq_h[0]];
            st_mode <= pq_mode[pq_h[0]]; st_wt0 <= pq_wt0[pq_h[0]]; st_wt1 <= pq_wt1[pq_h[0]];
            rq_px[srun] <= pq_px[pq_h[0]]; rq_py[srun] <= pq_py[pq_h[0]]; rq_bx[srun] <= pq_bx[pq_h[0]]; rq_by[srun] <= pq_by[pq_h[0]]; rq_pl[srun] <= pq_pl[pq_h[0]];
            rq_sx[srun] <= pq_sx[pq_h[0]]; rq_sy[srun] <= pq_sy[pq_h[0]]; rq_l[srun] <= pq_l[pq_h[0]];
            rq_ob_active[srun] <= pq_ob_active[pq_h[0]]; rq_ob_pass[srun] <= pq_ob_pass[pq_h[0]]; rq_ob_mlen[srun] <= pq_ob_mlen[pq_h[0]];
            rq_ii_active[srun] <= pq_ii_active[pq_h[0]]; rq_ii_wedge[srun] <= pq_ii_wedge[pq_h[0]]; rq_ii_mode[srun] <= pq_ii_mode[pq_h[0]]; rq_ii_lsh[srun] <= pq_ii_lsh[pq_h[0]];
            rq_mb_active[srun] <= pq_mb_active[pq_h[0]]; rq_mb_diff[srun] <= pq_mb_diff[pq_h[0]]; rq_mask_type[srun] <= pq_mask_type[pq_h[0]]; rq_slot[srun] <= pq_slot[pq_h[0]];
            if (pq_last[pq_h[0]]) begin blk_last_run_q <= 1'b1; blk_last_slot_q <= pq_slot[pq_h[0]]; end
            pq_h <= pq_h + 2'd1;
        end
        if (rst || frame_start) mc_unsup <= 1'b0;             // (a block of the new frame is still to come)
        if (rst) begin
            bst <= B_IDLE; rf_req_valid <= 1'b0; run_v <= 1'b0; pbuf <= 1'b0; srun <= 2'd0; mc_tag <= 2'd0; cur_slot <= '0;
            ff_req_valid <= 1'b0; ff_acc_cnt <= 3'd0; ff_done_cnt <= 3'd0; ibc_mixed <= 1'b0; ibc_wait <= 1'b0; mc_ibc <= 1'b0; mc_ibad <= 1'b0;
            acc_cnt <= 3'd0; done_cnt <= 3'd0; pq_h <= 2'd0; pq_t <= 2'd0; pq_last <= '{default: 1'b0};
            lb_req_valid <= 1'b0; ach_n <= 3'd0;
            ws_start <= 1'b0;                                // a reset between the start and its clear left warp_setup a stale start (2026-10-30 audit)
        end else if (int'(bst) >= int'(B_MC_INIT)) begin
            // motion compensation states (inter blocks)
            case (bst)
                // ---- inter prediction (stage 2a): see the declarations above
                B_MC_INIT: if (!b.intrabc || (rs == R_IDLE && prev_done && !tx_pending_other)) begin   // a block copy reads the current frame
                    logic comp;
                    comp = !b.intrabc && (b.ref1 >= 4'd1) && (b.ref1 <= 4'd7);
                    mc_comp <= comp; mc_ibc <= b.intrabc; mc_ibad <= b.intrabc && (b.mv_row == 18'sd0) && (b.mv_col == 18'sd0);
                    mc_bmode <= (b.compound_type == 3'd4) ? 2'd3 : 2'd2;
                    dw_d0 <= dist_abs(ihdr, b.ref0); dw_d1 <= dist_abs(ihdr, b.ref1);   // mc_wt0 / mc_wt1 follow a cycle later
                    if (comp && b.compound_type == 3'd3) mc_unsup <= 1'b1;
                    // warp candidates (7.11.3.1): LOCALWARP (list 0), or GLOBALMV / GLOBAL_GLOBALMV with a non-translational
                    // gm_type and an unscaled reference; never with force_integer_mv. warp_setup settles the validity.
                    w_cand[0] <= !b.intrabc && !ihdr.force_integer_mv && (b.motion_mode == 2'd2
                                 || ((b.ymode == 5'd15 || b.ymode == 5'd23) && gm_type_of(ihdr, b.ref0) > 2'd1 && !ihdr.ref_scaled[int'(b.ref0) - 1]));
                    w_cand[1] <= !ihdr.force_integer_mv && comp
                                 && (b.ymode == 5'd15 || b.ymode == 5'd23) && gm_type_of(ihdr, b.ref1) > 2'd1 && !ihdr.ref_scaled[int'(b.ref1) - 1];
                    wl <= 1'b0; w_use[0] <= 1'b0; w_use[1] <= 1'b0;
                    mc_pl <= 2'd0; ob_active <= 1'b0; ob_done <= 1'b0; mb_active <= 1'b0;
                    ii_active <= b.interintra && !b.intrabc; ii_wedge <= b.interintra && !b.intrabc && b.wedge_interintra;
                    ii_mode <= (b.interintra_mode == 2'd0) ? 4'd0 : (b.interintra_mode == 2'd1) ? 4'd1 : (b.interintra_mode == 2'd2) ? 4'd2 : 4'd9;
                    if ((comp && (b.compound_type == 3'd0 || b.compound_type == 3'd1)) || (b.interintra && !b.intrabc && b.wedge_interintra)) begin
                        logic [10:0] cb;
                        logic [1:0] shape;
                        logic [7:0] bw, bh;
                        mb_active <= comp; mb_diff <= comp && (b.compound_type == 3'd1);
                        bw = 8'(num4x4w(b.bsize)) << 2; bh = 8'(num4x4h(b.bsize)) << 2;
                        shape = (bh4 > bw4) ? 2'd0 : (bh4 < bw4) ? 2'd1 : 2'd2;
                        cb = wedge_codebook(shape, b.wedge_index);
                        mk_d <= cb[10:8];
                        mk_xoff <= 6'(8'd32 - ((8'(cb[7:4]) * bw) >> 3)); mk_yoff <= 6'(8'd32 - ((8'(cb[3:0]) * bh) >> 3));
                        mk_inv <= (b.wedge_sign != wedge_flip(b.bsize, b.wedge_index));
                        mk_x <= 7'd0; mk_y <= 7'd0;
                        after_wset <= ((comp && b.compound_type == 3'd0) || (b.interintra && !b.intrabc && b.wedge_interintra)) ? B_MC_MASK : B_MC_PL;
                    end else after_wset <= B_MC_PL;
                    bst <= B_MC_WSET;
                end
                B_MC_WSET: begin                                                     // warp parameters of list wl, if a candidate
                    if (w_cand[wl]) begin
                        ws_start <= 1'b1; ws_mode <= !(wl == 1'b0 && b.motion_mode == 2'd2);
                        bst <= B_MC_WSET_W;
                    end else if (wl) bst <= after_wset;
                    else wl <= 1'b1;
                end
                B_MC_WSET_W: begin
                    ws_start <= 1'b0;
                    if (ws_done) begin
                        w_use[wl] <= ws_valid;
                        for (int j = 0; j < 6; j++) w_p[wl][j] <= 24'(signed'(ws_p[24 * j +: 24]));
                        w_al[wl] <= ws_alpha; w_be[wl] <= ws_beta; w_ga[wl] <= ws_gamma; w_de[wl] <= ws_delta;
                        if (wl) bst <= after_wset;
                        else begin wl <= 1'b1; bst <= B_MC_WSET; end
                    end
                end
                B_MC_MASK: if (!mk_hold) begin
                    // the wedge mask of the block, four luma samples a cycle (wedge blocks are at most 32 x 32); the first write
                    // waits for the masked outputs of the blocks before it (mk_hold: the bank addresses are block-relative)
                    if (mk_x + 7'd4 < (8'(num4x4w(b.bsize)) << 2)) mk_x <= mk_x + 7'd4;
                    else begin mk_x <= 7'd0; if (mk_y + 7'd1 < (8'(num4x4h(b.bsize)) << 2)) mk_y <= mk_y + 7'd1; else bst <= B_MC_PL; end
                end
                B_MC_PL: begin
                    logic sx, sy;
                    logic [4:0] psz;
                    logic cmv_units;
                    sx = (mc_pl != 2'd0) && hdr.ssx; sy = (mc_pl != 2'd0) && hdr.ssy;
                    psz = subsampled_size(b.bsize, sx, sy);
                    mc_sx <= sx; mc_sy <= sy; mc_psz <= psz;
                    mc_pw <= 8'(num4x4w(psz)) << 2; mc_ph <= 8'(num4x4h(psz)) << 2;
                    mc_bx <= PXW'((PXW'(b.c) >> sx) << 2); mc_by <= PXW'((PXW'(b.r) >> sy) << 2);
                    // chroma of a sub-8x8 luma block: per-luma-4x4 units from b.cmv unless someUseIntra
                    cmv_units = (mc_pl != 2'd0) && ((bw4 == 6'd1 && hdr.ssx) || (bh4 == 6'd1 && hdr.ssy)) && !b.cmv_intra && !b.intrabc;
                    mc_cmv <= cmv_units;
                    if (cmv_units) begin
                        mc_uw <= (8'(num4x4w(b.bsize)) << 2) >> sx; mc_uh <= (8'(num4x4h(b.bsize)) << 2) >> sy;
                        mc_uc <= (bw4 == 6'd1 && hdr.ssx) ? 2'd2 : 2'd1; mc_ur <= (bh4 == 6'd1 && hdr.ssy) ? 2'd2 : 2'd1;
                    end else begin
                        mc_uw <= 8'(num4x4w(psz)) << 2; mc_uh <= 8'(num4x4h(psz)) << 2;
                        mc_uc <= 2'd1; mc_ur <= 2'd1;
                    end
                    mc_ui <= 2'd0; mc_uj <= 2'd0;
                    if (b.interintra && !b.intrabc) begin
                        ii_pl <= mc_pl; ii_x <= PXW'((PXW'(b.c) >> sx) << 2); ii_y <= PXW'((PXW'(b.r) >> sy) << 2);
                        ii_txsz <= max_tx_size_rect(psz);
                        ii_lsh <= ii_scale_shift(8'(num4x4w(psz)) << 2, 8'(num4x4h(psz)) << 2);
                        // The intra prediction writes the frame memory on fb4, the port the previous plane's run and its
                        // blend pipelines (ob_wr_v / mb_b_v, which take the port) may still be writing: since the block-ahead
                        // fetch (fc34a84) the sequencer gets here while that run is in flight, and an intra write that lost
                        // the port was dropped (Argon test7588_6663 frame 8, plane 2 (0,79): the census-7 narrow-chroma
                        // diffs, 2026-11-07). The request waits for the filter and its blends to drain.
                        if (filt_free && pq_empty && rs == R_IDLE && prev_done && !tx_pending_other && !lb_v_active) begin ii_req <= 1'b1; bst <= B_MC_II; end
                    end else bst <= B_MC_UNIT;
                end
                B_MC_II: if (ii_done) bst <= B_MC_UNIT;                              // the intra prediction is in the frame memory
                B_MC_UNIT: begin
                    int k;
                    logic [75:0] u;
                    k = int'(mc_ui) * int'(mc_uc) + int'(mc_uj);
                    u = b.sh.cmv.units[76 * k[1:0] +: 76];
                    if (mc_cmv) begin
                        u_ref0 <= u[3:0]; u_ref1 <= u[7:4]; u_mv0r <= u[23:8]; u_mv0c <= u[39:24]; u_mv1r <= u[55:40]; u_mv1c <= u[71:56];
                        u_i0 <= u[73:72]; u_i1 <= u[75:74];
                    end else begin
                        u_ref0 <= b.ref0; u_ref1 <= b.ref1; u_mv0r <= 16'(b.mv_row); u_mv0c <= 16'(b.mv_col);
                        u_mv1r <= 16'(b.mv1_row); u_mv1c <= 16'(b.mv1_col); u_i0 <= b.intrabc ? 2'd3 : b.interp0; u_i1 <= b.intrabc ? 2'd3 : b.interp1;
                    end
                    mc_ux <= mc_bx + PXW'(mc_uj) * PXW'(mc_uw); mc_uy <= mc_by + PXW'(mc_ui) * PXW'(mc_uh);
                    begin
                        logic uw; logic [2:0] ss_n;
                        // warp needs a plane block of at least 8 x 8 (sub-8x8 chroma units never warp)
                        uw = (w_use[0] || (mc_comp && w_use[1])) && !mc_cmv && mc_uw >= 8'd8 && mc_uh >= 8'd8;
                        unit_warp <= uw;
                        ss_n = (uw && HW8 != 2) ? 3'd3 : (mc_scl || (uw && ((w_use[0] && !w_fit[0]) || (mc_comp && w_use[1] && !w_fit[1])))) ? 3'd5 : 3'd6;
                        mc_ss <= ss_n;
                        mc_nsc <= 5'((mc_uw + (8'd1 << ss_n) - 8'd1) >> ss_n); mc_nsr <= 5'((mc_uh + (8'd1 << ss_n) - 8'd1) >> ss_n);
                    end
                    mc_sr <= 5'd0; mc_sc <= 5'd0; mc_l <= 1'b0;
                    bst <= B_MC_STRIP;
                end
                B_MC_STRIP: begin
                    // the strip's geometry and this list's reference position. Unscaled reference (7.11.3.3 with
                    // xScale = yScale = 1 << 14): integer part x + ((2 mv) >> subX) >> 4, phase its low 4 bits, step 1024.
                    // Frames with a scaled reference take the general path: strips of 32, startX / startY of the UNIT from
                    // origX * xScale (this cycle), rounded and offset by the strip's columns in steps in B_MC_STRIP2.
                    logic [7:0] rem_w, rem_h;
                    logic signed [19:0] mvx2, mvy2;
                    logic [3:0] rref;
                    logic [2:0] slot;
                    logic [15:0] dw, dh, xsc, ysc;
                    logic [PXW-1:0] px, py;
                    logic [6:0] sw, sh;
                    logic signed [21:0] ox, oy;
                    logic [2:0] ss;
                    logic [7:0] smax;
                    logic signed [21:0] srcx, srcy;
                    ss = mc_ss;
                    smax = 8'd1 << ss;
                    rem_w = mc_uw - (8'(mc_sc) << ss); rem_h = mc_uh - (8'(mc_sr) << ss);
                    sw = (rem_w > smax) ? 7'(smax) : 7'(rem_w); sh = (rem_h > smax) ? 7'(smax) : 7'(rem_h);
                    px = mc_ux + (PXW'(mc_sc) << ss); py = mc_uy + (PXW'(mc_sr) << ss);
                    mc_sw <= sw; mc_sh <= sh; sc_sw <= sw; sc_sh <= sh;
                    mc_px <= px; mc_py <= py;
                    mvx2 = (20'(mc_l ? u_mv1c : u_mv0c) * 20'sd2) >>> mc_sx;
                    mvy2 = (20'(mc_l ? u_mv1r : u_mv0r) * 20'sd2) >>> mc_sy;
                    rref = mc_l ? u_ref1 : u_ref0;
                    slot = (rref == 4'd0) ? 3'd0 : ref_slot[3 * (int'(rref) - 1) +: 3];
                    rf_base <= ref_planes[72 * (3 * int'(slot) + int'(mc_pl)) +: 40];
                    rf_stride <= ref_planes[72 * (3 * int'(slot) + int'(mc_pl)) + 40 +: 32];
                    dw = ref_dims[32 * int'(slot) +: 16]; dh = ref_dims[32 * int'(slot) + 16 +: 16];
                    if (mc_ibc) begin
                        // intra block copy (7.11.3.2, refIdx -1): the current picture's own flush layout; RefUpscaledWidth[-1]
                        // = MiCols * MI_SIZE, the height likewise (the decoded area, not the visible picture)
                        rf_base <= cur_planes[72 * int'(mc_pl) +: 40];
                        rf_stride <= cur_planes[72 * int'(mc_pl) + 40 +: 32];
                        dw = 16'(hdr.mi_cols) << 2; dh = 16'(hdr.mi_rows) << 2;
                    end
                    rf_lastx <= ((dw + 16'(mc_sx)) >> mc_sx) - 16'd1; rf_lasty <= ((dh + 16'(mc_sy)) >> mc_sy) - 16'd1;
                    rf_lst <= mc_l;
                    // every request: all rows from ref_fetch (the intra block copy split below overrides). These were set only on
                    // the unscaled path, so a scaled-reference or warp strip kept the row range of the last intra block copy:
                    // after a copy from the picture's top edge (kk = 3) the next scaled strip fetched a three-row patch
                    // (2026-10-31: test5466 frame 4 after test5366's 2048-wide copy frames on the card; random-init sims too).
                    rf_r_lo <= 7'd0; rf_r_hi <= 7'd0; ff_r_lo <= 7'd0; ff_r_hi <= 7'd0;
                    mc_trim <= 2'b00;
                    mc_mode <= ob_active ? 3'd0 : mc_l ? (mb_active ? 3'd4 : 3'(mc_bmode)) : (mc_comp ? 3'd1 : 3'd0);
                    mc_warp <= unit_warp && w_use[mc_l];
                    if (unit_warp && w_use[mc_l]) begin
                        // block_warp (7.11.3.5): the first 8x8's centre in luma units through the affine model (16.16);
                        // the region of the strip's 8x8s comes in B_MC_STRIP2
                        srcx = 22'((22'(px) + 22'd4) << mc_sx); srcy = 22'((22'(py) + 22'd4) << mc_sy);
                        sc_ma0 <= w_p[mc_l][2]; sc_ma1 <= w_p[mc_l][3]; sc_cx <= 39'(signed'(w_p[mc_l][0]));
                        sc_mb0 <= w_p[mc_l][4]; sc_mb1 <= w_p[mc_l][5]; sc_cy <= 39'(signed'(w_p[mc_l][1]));
                        sc_n0 <= srcx; sc_n1 <= srcy;
                        sc_xs <= 12'd1024; sc_ys <= 12'd1024; mc_xf0 <= 10'd32; mc_yf0 <= 10'd32;
                    end else if (!mc_scl) begin
                        // a whole-sample vector part: no margin in that direction (phase 0 copies the centre sample);
                        // in y the unit's own rows 3 .. h + 2 of the patch, else all rows
                        mc_trim <= {mvy2[3:0] == 4'd0, mvx2[3:0] == 4'd0};
                        mc_xf0 <= {mvx2[3:0], 6'b100000}; mc_yf0 <= {mvy2[3:0], 6'b100000}; sc_xs <= 12'd1024; sc_ys <= 12'd1024;
                        rf_x0 <= 17'(signed'({2'b0, px})) + 17'(mvx2 >>> 4);
                        rf_y0 <= 17'(signed'({2'b0, py})) + 17'(mvy2 >>> 4);
                        rf_w <= sw; rf_h <= sh;
                        if (mc_ibc) begin
                            // Its rows are the unit's own h, one more with a half sample in y (subsampled chroma: two taps), in the
                            // patch from row 3 on: the first k are gone from the chip (ref_fetch), the others are the loader's. A
                            // half-sample run filters h + 7 rows; the rows nobody writes meet taps of 0.
                            // (which is which: B_MC_STRIP2, from the source's position)
                        end else begin
                            rf_r_lo <= (mvy2[3:0] == 4'd0) ? 7'd3 : 7'd0; rf_r_hi <= (mvy2[3:0] == 4'd0) ? sh + 7'd3 : 7'd0;
                        end
                    end else begin
                        // origX = (x << 4) + ((2 mv) >> subX) + 8 for the unit; baseX = origX * xScale - (8 << 14)
                        xsc = ref_scales[32 * int'(slot) +: 16]; ysc = ref_scales[32 * int'(slot) + 16 +: 16];
                        ox = (22'(signed'({7'b0, mc_ux})) <<< 4) + 22'(mvx2) + 22'sd8;
                        oy = (22'(signed'({7'b0, mc_uy})) <<< 4) + 22'(mvy2) + 22'sd8;
                        sc_ma0 <= 24'(signed'({1'b0, xsc})); sc_ma1 <= 24'sd0; sc_cx <= -39'sd131072;
                        sc_mb0 <= 24'sd0; sc_mb1 <= 24'(signed'({1'b0, ysc})); sc_cy <= -39'sd131072;
                        sc_n0 <= ox; sc_n1 <= oy;
                        sc_xs <= 12'((xsc + 16'd8) >> 4); sc_ys <= 12'((ysc + 16'd8) >> 4);         // Round2Signed(xScale, 4)
                    end
                    bst <= ((unit_warp && w_use[mc_l]) || mc_scl) ? B_MC_STRIPM : B_MC_STRIP2;
                end
                B_MC_STRIPM: begin
                    sc_bx <= 39'(sc_ma0) * 39'(sc_n0) + 39'(sc_ma1) * 39'(sc_n1) + sc_cx;
                    sc_by <= 39'(sc_mb0) * 39'(sc_n0) + 39'(sc_mb1) * 39'(sc_n1) + sc_cy;
                    bst <= B_MC_STRIP2;
                end
                B_MC_STRIP2: begin
                    if (mc_warp) begin
                        rf_x0 <= wp_x0; rf_y0 <= wp_y0; rf_w <= wp_w; rf_h <= wp_h; mc_wx <= wp_wx; mc_wy <= wp_wy;
`ifndef SYNTHESIS
                        if (wp_w > 7'd64 || wp_h > 7'd65) $fatal(1, "recon_top: a warped strip of %0d x %0d needs %0d x %0d reference samples: more than the patch holds", mc_sw, mc_sh, 8'(wp_w) + 8'd8, 8'(wp_h) + 8'd7);
`endif
                    end else if (mc_scl) begin
                        // startX = Round2Signed(baseX, 8) + 32, then the strip's offset in steps; the patch covers
                        // (((w - 1) xStep + 1023) >> 10) + 8 reference columns (rows likewise): ref_fetch's w + 7
                        logic signed [31:0] stx, sty;
                        logic [18:0] cw, ch;
                        // the strip's offset in steps: strips are 32 wide in a frame with scaled references (HW8 = 0: 8 wide
                        // when the unit's other list warps): test10310 frame 2, GLOBAL_GLOBALMV compound of a global
                        // warp (list 0) and a 5.5x scaled reference (list 1), read 32 px too far from the second strip on
                        stx = round2s8(sc_bx) + 32'sd32 + 32'(signed'({20'b0, sc_xs})) * 32'(signed'(32'(mc_sc) << mc_ss));
                        sty = round2s8(sc_by) + 32'sd32 + 32'(signed'({20'b0, sc_ys})) * 32'(signed'(32'(mc_sr) << mc_ss));
                        rf_x0 <= 17'(stx >>> 10); rf_y0 <= 17'(sty >>> 10);
                        mc_xf0 <= stx[9:0]; mc_yf0 <= sty[9:0];
                        cw = 19'(sc_sw - 7'd1) * 19'(sc_xs) + 19'd1023; ch = 19'(sc_sh - 7'd1) * 19'(sc_ys) + 19'd1023;
                        rf_w <= 7'(cw[18:10] + 9'd1); rf_h <= 7'(ch[18:10] + 9'd1);
                    end
                    if (mc_ibc) begin rf_r_lo <= 7'd3; rf_r_hi <= 7'd3 + ibc_kk; ff_r_lo <= 7'd3 + ibc_kk; ff_r_hi <= 7'd3 + ibc_nrow; end
                    rf_req_valid <= !lb_ok && (!mc_ibc || (ibc_kk != 7'd0));
                    lb_req_valid <= lb_ok;
                    ff_req_valid <= mc_ibc && (ibc_kk == 7'd0);
                    // the last superblock row and the last column of what comes from DRAM: the request waits until they are there (a superblock may
                    // start before: only the copies that read there wait, K60-255). A column past the picture's edge: until the row is
                    ibc_row <= ibc_lrow; ibc_col <= SBW'((ibc_xr << mc_sx) >> 6); ibc_wait <= mc_ibc && (ibc_kk != 7'd0);
                    ibc_mixed <= mc_ibc && (ibc_kk != 7'd0) && (ibc_kk != ibc_nrow);
                    bst <= B_MC_FETCH;
                end
                B_MC_FETCH: begin
                    // Issue thread (step C2): the engine accepts the request once its address side is idle and the run queue has
                    // room; the run is queued (the run thread starts it when its patch is in) and the strip iteration moves on.
                    // A block copy's rows on the chip come through the loader instead (ff_take); with rows from both, ref_fetch goes
                    // first and the loader's request takes the patch and queues the run.
                    if (lb_acc) begin lb_req_valid <= 1'b0; bst <= B_MC_NEXT; end      // the chroma lane has the strip and its run
                    if (rows_out > ibc_row || (rows_out == ibc_row && (cols_out > ibc_col || ib_nocol))) ibc_wait <= 1'b0;
                    if (rf_take) begin
                        rf_req_valid <= 1'b0; acc_cnt <= acc_cnt + 3'd1;
                        ff_req_valid <= ibc_mixed;
                    end
                    if (ff_take) begin ff_req_valid <= 1'b0; ff_acc_cnt <= ff_acc_cnt + 3'd1; end
                    if ((rf_take && !ibc_mixed) || ff_take) begin
                        pbuf <= !pbuf;
                        pq_has_rf[pq_t[0]] <= rf_take; pq_seq[pq_t[0]] <= rf_take ? acc_cnt : ff_acc_cnt; pq_buf[pq_t[0]] <= pbuf; pq_last[pq_t[0]] <= 1'b0; pq_slot[pq_t[0]] <= cur_slot;
                        // (a block copy with a half sample in y has rows nobody writes: its run cannot follow the writer)
                        pq_chase[pq_t[0]] <= rf_take && (mc_warp || ((sc_xs == 12'd1024) && (sc_ys == 12'd1024))) && !(mc_ibc && !mc_trim[1]); pq_trim[pq_t[0]] <= mc_trim;
                        pq_l[pq_t[0]] <= mc_l; pq_warp[pq_t[0]] <= mc_warp; pq_sw[pq_t[0]] <= mc_sw; pq_sh[pq_t[0]] <= mc_sh;
                        pq_i0[pq_t[0]] <= u_i0; pq_i1[pq_t[0]] <= u_i1; pq_xf0[pq_t[0]] <= mc_xf0; pq_yf0[pq_t[0]] <= mc_yf0; pq_xs[pq_t[0]] <= sc_xs; pq_ys[pq_t[0]] <= sc_ys;
                        pq_wa[pq_t[0]] <= w_al[mc_l]; pq_wb[pq_t[0]] <= w_be[mc_l]; pq_wg[pq_t[0]] <= w_ga[mc_l]; pq_wd[pq_t[0]] <= w_de[mc_l]; pq_wx[pq_t[0]] <= mc_wx; pq_wy[pq_t[0]] <= mc_wy;
                        pq_dxc[pq_t[0]] <= wp_dxc; pq_dyr[pq_t[0]] <= wp_dyr; pq_dxr[pq_t[0]] <= wp_dxr; pq_dyc[pq_t[0]] <= wp_dyc;
                        pq_mode[pq_t[0]] <= mc_mode; pq_wt0[pq_t[0]] <= mc_wt0; pq_wt1[pq_t[0]] <= mc_wt1;
                        pq_px[pq_t[0]] <= mc_px; pq_py[pq_t[0]] <= mc_py; pq_bx[pq_t[0]] <= mc_bx; pq_by[pq_t[0]] <= mc_by; pq_pl[pq_t[0]] <= mc_pl;
                        pq_sx[pq_t[0]] <= mc_sx; pq_sy[pq_t[0]] <= mc_sy;
                        pq_ob_active[pq_t[0]] <= ob_active; pq_ob_pass[pq_t[0]] <= ob_pass; pq_ob_mlen[pq_t[0]] <= ob_mlen;
                        pq_ii_active[pq_t[0]] <= ii_active; pq_ii_wedge[pq_t[0]] <= ii_wedge; pq_ii_mode[pq_t[0]] <= ii_mode; pq_ii_lsh[pq_t[0]] <= ii_lsh;
                        pq_mb_active[pq_t[0]] <= mb_active; pq_mb_diff[pq_t[0]] <= mb_diff; pq_mask_type[pq_t[0]] <= b.mask_type;
                        pq_t <= pq_t + 2'd1;
                        bst <= B_MC_NEXT;
                    end
                end
                B_MC_NEXT: begin
                    // all strips of the unit first (an OBMC neighbour unit is up to 64 tall / wide: two strips in a frame
                    // with scaled references), then the other list, the next OBMC neighbour, the next unit
                    if (mc_comp && !mc_l) begin mc_l <= 1'b1; bst <= B_MC_STRIP; end
                    else if (mc_sc + 5'd1 < mc_nsc) begin mc_sc <= mc_sc + 5'd1; mc_l <= 1'b0; bst <= B_MC_STRIP; end
                    else if (mc_sr + 5'd1 < mc_nsr) begin mc_sc <= 5'd0; mc_sr <= mc_sr + 5'd1; mc_l <= 1'b0; bst <= B_MC_STRIP; end
                    else if (ob_active) begin ob_k <= ob_k + 3'd1; bst <= B_MC_OB; end
                    else if (mc_uj + 2'd1 < mc_uc) begin mc_uj <= mc_uj + 2'd1; bst <= B_MC_UNIT; end
                    else if (mc_ui + 2'd1 < mc_ur) begin mc_uj <= 2'd0; mc_ui <= mc_ui + 2'd1; bst <= B_MC_UNIT; end
                    else bst <= B_MC_PLEND;
                end
                B_MC_PLEND: begin
                    if (b.motion_mode == 2'd1 && !b.intrabc && !ob_done) begin ob_done <= 1'b1; ob_pass <= 1'b0; ob_k <= 3'd0; bst <= B_MC_OB; end
                    else begin
                        ob_done <= 1'b0; ob_active <= 1'b0;
                        if (mc_pl < (b.has_chroma ? 2'd2 : 2'd0)) begin mc_pl <= mc_pl + 2'd1; bst <= B_MC_PL; end
                        else bst <= B_MC_DRAIN;
                    end
                end
                B_MC_DRAIN: begin
                    // the block's last run: still queued (the newest entry is this block's and not starting now: its start pulses
                    // blk_last_run_q with the block's slot), else started already or starting this cycle
                    if (!pq_empty && pq_slot[!pq_t[0]] == cur_slot && !(pq_n == 2'd1 && run_go)) pq_last[!pq_t[0]] <= 1'b1;
                    else blk_last_run <= 1'b1;
                    bst <= B_IDLE;
                end
                B_MC_OB: begin
                    // the next overlap neighbour of this pass (above: entries 0 .. 3, needs the plane block >= BLOCK_8X8; left: 4 .. 7)
                    logic [50:0] e;
                    logic [7:0] pw, ph, sw4;
                    e = b.sh.obmc[BREC_X * int'(ob_k) + 51 * int'(ob_pass) +: 51];
                    ob_active <= 1'b1;
                    if (ob_k == 3'd4 || !e[0] || (!ob_pass && mc_psz < 5'd3)) begin
                        if (!ob_pass) begin ob_pass <= 1'b1; ob_k <= 3'd0; end
                        else begin ob_active <= 1'b0; bst <= B_MC_PLEND; end
                    end else begin
                        sw4 = 8'(e[10:6]) << 2;                                         // step4 * MI_SIZE
                        if (!ob_pass) begin
                            pw = (sw4 >> mc_sx); if (pw > mc_pw) pw = mc_pw;             // min(w, (step4 * 4) >> subX)
                            ph = (8'd32 >> mc_sy); if (ph > (mc_ph >> 1)) ph = mc_ph >> 1; // min(h >> 1, 32 >> subY)
                            mc_ux <= mc_bx + PXW'((PXW'(e[5:1]) << 2) >> mc_sx); mc_uy <= mc_by;
                            ob_mlen <= 6'(ph);
                        end else begin
                            pw = (8'd32 >> mc_sx); if (pw > (mc_pw >> 1)) pw = mc_pw >> 1;
                            ph = (sw4 >> mc_sy); if (ph > mc_ph) ph = mc_ph;
                            mc_ux <= mc_bx; mc_uy <= mc_by + PXW'((PXW'(e[5:1]) << 2) >> mc_sy);
                            ob_mlen <= 6'(pw);
                        end
                        mc_uw <= pw; mc_uh <= ph;
                        u_ref0 <= e[14:11]; u_mv0r <= e[30:15]; u_mv0c <= e[46:31]; u_i0 <= e[48:47]; u_i1 <= e[50:49];
                        mc_ss <= mc_scl ? 3'd5 : 3'd6;
                        unit_warp <= 1'b0;                                           // OBMC neighbour predictions never warp
                        mc_nsc <= mc_scl ? 5'((pw + 8'd31) >> 5) : 5'd1; mc_nsr <= mc_scl ? 5'((ph + 8'd31) >> 5) : 5'd1;
                        mc_sr <= 5'd0; mc_sc <= 5'd0; mc_l <= 1'b0;
                        bst <= B_MC_STRIP;
                    end
                end
                default: bst <= B_IDLE;
            endcase
        end else case (bst)
            B_IDLE: if (blk_take) begin
                b <= nb_blk; bq[nb_slot] <= nb_blk; cur_slot <= nb_slot; bst <= B_FT0;
            end
            // four neighbour-mode reads (issued by the combinational mm_addr; captured in the following state):
            // above Y, left Y, above UV, left UV
            B_FT0: if (!mi_blk_busy && !mi_blk_we) begin mi_blk_we <= 1'b1; mi_cd_we <= b.cdef_valid; bst <= B_FT1; end   // per-4x4 LF state + cdef_idx
            B_FT1: begin nb_ay <= mm_rdata[8 * b.c[3:0] +: 8]; bst <= B_FT2; end
            B_FT2: begin nb_ly <= mm_rdata[8 * 4'(b.c - MIW'(1)) +: 8]; bst <= B_FT3; end
            B_FT3: begin nb_auv <= mm_rdata[8 * a_c_uv[3:0] +: 8]; bst <= B_FT4; end
            B_FT4: begin
                nb_luv <= mm_rdata[8 * l_c_uv[3:0] +: 8];
                ftq_y[cur_slot] <= (av_u && is_smooth(nb_ay[3:0])) || (av_l && is_smooth(nb_ly[3:0]));
                wr_i <= 6'd0; wr_j <= 1'b0;
                bst <= B_WR;                             // mm_addr = first word to merge into; read lands in B_WR
            end
            B_WR: begin
                if (wr_i == 6'd0 && !wr_j) ftq_uv[cur_slot] <= (av_uc && is_smooth(nb_auv[7:4])) || (av_lc && is_smooth(nb_luv[7:4]));
                mm_we <= 1'b1; mm_waddr <= mm_addr;
                mm_wdata <= mm_merge(mm_rdata, wr_j ? 4'd0 : b.c[3:0], wr_n, {b.uvmode, b.ymode[3:0]});
                bst <= B_WR_W;
            end
            B_WR_W: begin
                // advance: second word of a >16-wide block, next row, or done (the next word's read is in flight)
                if (bw4 > 6'd16 && !wr_j) begin
                    wr_j <= 1'b1; bst <= B_WR;
                end else if (wr_i + 6'd1 < bh4) begin
                    wr_j <= 1'b0; wr_i <= wr_i + 6'd1; bst <= B_WR;
                end else if (b.intrabc || blk_inter) begin
                    bst <= B_MC_INIT;                                    // intra block copy goes through the MC path too (patch loaders)
                end else if (prev_done) begin                   // intra: its edge reads need the blocks before it landed
                    blk_ready_set <= 1'b1; bst <= B_IDLE;
                end
            end
            default: bst <= B_IDLE;
        endcase
    end

    // warp_setup: the affine parameters and shear of the list being set up (B_MC_WSET); local from the record's
    // least-squares sums (list 0, LOCALWARP), global from ihdr.gm_params of the list's reference
    assign ws_ref = wl ? b.ref1 : b.ref0;
    assign ws_midx = 16'({b.c, 2'b00}) + 16'({bw4, 1'b0}) - 16'd1;
    assign ws_midy = 16'({b.r, 2'b00}) + 16'({bh4, 1'b0}) - 16'd1;
    assign ws_gm = ihdr.gm_params[144 * (int'(ws_ref) - 1) +: 144];
    generate if (1) begin : g_ws
    warp_setup u_ws (
        .clk, .rst, .start(ws_start), .mode(ws_mode),
        .ls_a00(b.sh.ls.sums[0 +: 32]), .ls_a01(b.sh.ls.sums[32 +: 32]), .ls_a11(b.sh.ls.sums[64 +: 32]), .ls_bx0(b.sh.ls.sums[96 +: 32]),
        .ls_bx1(b.sh.ls.sums[128 +: 32]), .ls_by0(b.sh.ls.sums[160 +: 32]), .ls_by1(b.sh.ls.sums[192 +: 32]),
        .mv_row(16'(b.mv_row)), .mv_col(16'(b.mv_col)), .mid_x(ws_midx), .mid_y(ws_midy), .gm_p(ws_gm),
        .busy(), .done(ws_done), .valid(ws_valid), .p(ws_p),
        .alpha(ws_alpha), .beta(ws_beta), .gamma(ws_gamma), .delta(ws_delta));
    end else begin : g_nows
        assign ws_done = 1'b0; assign ws_valid = 1'b0; assign ws_p = '0;
        assign ws_alpha = '0; assign ws_beta = '0; assign ws_gamma = '0; assign ws_delta = '0;
    end endgenerate

`ifndef SYNTHESIS
    int sh_fault; initial if (!$value$plusargs("sh_fault=%d", sh_fault)) sh_fault = 0;   // the planted faults (dec_top, fc_rstore, ibc_*)
`endif
    // the A3 clock's part: m f as seven rows, with (64 - m) a + 32 as the eighth, through four levels of carry-save adders.
    // All of it modulo 2^(PW + 6), in which the true sum, at most 64 x (2^PW - 1) + 32, fits
    function automatic logic [2*PW+11:0] ob_fa(input logic [PW+5:0] x, input logic [PW+5:0] y, input logic [PW+5:0] z);
        return {((x & y) | (x & z) | (y & z)) << 1, x ^ y ^ z};                  // {carry, sum}
    endfunction
    logic [2*PW+11:0] ob_csa [4];
    always_comb for (int l = 0; l < 4; l++) begin
        logic [PW+5:0] r [8];
        logic [2*PW+11:0] t0, t1, t2, t3, t4;
        for (int i = 0; i < 7; i++) r[i] = ob_a3_m[l][i] ? ((PW+6)'(fb_rdata4[l*PW +: PW]) << i) : '0;
        r[7] = ob_a3_e[l];
        t0 = ob_fa(r[0], r[1], r[2]);            t1 = ob_fa(r[3], r[4], r[5]);
        t2 = ob_fa(t0[PW+5:0], t0[2*PW+11:PW+6], t1[PW+5:0]); t3 = ob_fa(t1[2*PW+11:PW+6], r[6], r[7]);
        t4 = ob_fa(t2[PW+5:0], t2[2*PW+11:PW+6], t3[PW+5:0]);
        ob_csa[l] = ob_fa(t4[PW+5:0], t4[2*PW+11:PW+6], t3[2*PW+11:PW+6]);
    end
    // OBMC read-modify-write pipeline: A = the prediction group and its mask values (the frame memory read is issued
    // from these registers), B = the blended group to write. One group per cycle.
    logic [PXW-1:0] mb_bx, mb_by;                            // block-relative position of the output group (plane samples)
    assign mb_bx = r_px - r_bx + PXW'(mc_out_x);
    assign mb_by = r_py - r_by + PXW'(mc_out_y);
    logic [6:0]  mb_wm [4];                                  // the mask values of the A group's lanes, from the banks
    always_ff @(posedge clk) begin
        ob_rd_v <= 1'b0; ob_rd2_v <= 1'b0; ob_rd3_v <= 1'b0; ob_wr_v <= 1'b0;
        if (!rst) begin
            if (mc_out_valid && (r_ob_active || r_ii_active)) begin
                ob_rd_v <= 1'b1;
                ob_a_pix <= mc_out_pix4 << (PW * mc_osh);
                ob_a_be <= mc_out_mask << mc_osh;
                ob_a_x <= {mc_ox[PXW-1:2], 2'b00}; ob_a_y <= r_py + PXW'(mc_out_y);
                for (int l = 0; l < 4; l++) begin
                    logic [6:0] i, j;
                    i = 7'(mb_by); j = 7'(mb_bx) + 7'(l) - 7'(mc_osh);                     // block-relative position (plane samples)
                    if (r_ob_active) ob_a_m[l] <= r_ob_pass ? obmc_mask(r_ob_mlen, 6'(mc_out_x + 7'(l) - 7'(mc_osh))) : obmc_mask(r_ob_mlen, 6'(mc_out_y));
                    else if (r_ii_wedge) ob_a_m[l] <= 7'd0;                                  // from the wedge buffer, in the A cycle
                    else case (r_ii_mode)
                        4'd1: ob_a_m[l] <= ii_weight(i << r_ii_lsh);                          // II_V_PRED
                        4'd2: ob_a_m[l] <= ii_weight(j << r_ii_lsh);                          // II_H_PRED
                        4'd9: ob_a_m[l] <= ii_weight(((i < j) ? i : j) << r_ii_lsh);          // II_SMOOTH_PRED
                        default: ob_a_m[l] <= 7'd32;                                        // II_DC_PRED
                    endcase
                end
            end
            // the frame memory read issued from the A registers lands two cycles later (two-cycle read since 2026-10-31):
            // A2 and A3 hold the group meanwhile, and the blend uses fb_rdata4 in the A3 cycle
            ob_rd2_v <= ob_rd_v; ob_a2_pix <= ob_a_pix; ob_a2_x <= ob_a_x; ob_a2_y <= ob_a_y; ob_a2_be <= ob_a_be;
            if (r_ii_active && r_ii_wedge) ob_a2_m <= mb_wm;                                   // the wedge buffer's values for the A group
            else ob_a2_m <= ob_a_m;
            ob_rd3_v <= ob_rd2_v; ob_a3_x <= ob_a2_x; ob_a3_y <= ob_a2_y; ob_a3_be <= ob_a2_be; ob_a3_m <= ob_a2_m;
            // The blend is m f + (64 - m) a + 32 with f the frame memory's read data, which lands late in the A3 clock.
            // (64 - m) a + 32 needs only the group and its mask, which are registered a clock earlier: it is formed in
            // the A2 clock (K60-183), and the A3 clock has one product with the late operand and one addition. (It was
            // both products, their sum and the rounding behind the read data: 2.59 ns in the decoder's Nangate45 run.)
            // Since K60-256 the A3 clock only adds the product's rows and that term up to a sum and a carry; the one carry-propagating
            // addition is in the B clock, on the way to the write port. The read data crosses the die from the row store's memories
            // (docs/no-fb0.md), the write clock had 0.3 ns of logic. The two registers load and hold exactly as the result's did.
            for (int l = 0; l < 4; l++) ob_a3_e[l] <= ((PW+6)'(64) - (PW+6)'(ob_a2_m[l])) * (PW+6)'(ob_a2_pix[l*PW +: PW]) + (PW+6)'(32);
            if (ob_rd3_v) begin
                ob_wr_v <= 1'b1; ob_b_x <= ob_a3_x; ob_b_y <= ob_a3_y; ob_b_be <= ob_a3_be;
                for (int l = 0; l < 4; l++) begin
                    ob_b_s[l] <= ob_csa[l][PW+5:0];
                    ob_b_c[l] <=
`ifndef SYNTHESIS
                        (sh_fault == 9) ? '0 :                                        // +sh_fault=9: the carry is dropped
`endif
                        ob_csa[l][2*PW+11:PW+6];
                end
            end
        end
    end

    // the B clock's part: the addition and the rounding shift, straight to the write port
    always_comb for (int l = 0; l < 4; l++) ob_b_pix[l*PW +: PW] = PW'((ob_b_s[l] + ob_b_c[l]) >> 6);
`ifndef SYNTHESIS
    // What the one register of the result held until K60-256, loaded under the same condition, against the pair, in every clock:
    // also those without a write, so a hold that differs shows. And what was blended, by kind and bit depth.
    logic ob_nofatal; initial ob_nofatal = $test$plusargs("ob_nofatal");                 // leave it to the picture comparison
    logic [4*PW-1:0] ob_ref; logic ob_ref_v;
    int ob_n [2][8], ob_held;                                // [8 bit, 10 bit][OBMC above, left; inter-intra DC, V, H, smooth, wedge; -]
    logic [2:0] ob_kind;
    always_comb
        if (r_ob_active) ob_kind = r_ob_pass ? 3'd1 : 3'd0;
        else if (r_ii_wedge) ob_kind = 3'd6;
        else case (r_ii_mode) 4'd1: ob_kind = 3'd3; 4'd2: ob_kind = 3'd4; 4'd9: ob_kind = 3'd5; default: ob_kind = 3'd2; endcase
    always_ff @(posedge clk) begin
        if (rst) ob_ref_v <= 1'b0;
        else if (ob_rd3_v) begin
            ob_ref_v <= 1'b1;
            for (int l = 0; l < 4; l++) ob_ref[l*PW +: PW] <= PW'(((PW+6)'(ob_a3_m[l]) * (PW+6)'(fb_rdata4[l*PW +: PW]) + ob_a3_e[l]) >> 6);
        end
        if (ob_ref_v && !ob_rd3_v) ob_held <= ob_held + 1;
        if (ob_ref_v && ob_b_pix !== ob_ref && !ob_nofatal)
            $fatal(1, "recon_top: the blend's sum and carry give %h, one register gave %h (write %b)", ob_b_pix, ob_ref, ob_wr_v);
        if (!rst && mc_out_valid && (r_ob_active || r_ii_active)) ob_n[hdr.bit_depth != 4'd8][ob_kind] <= ob_n[hdr.bit_depth != 4'd8][ob_kind] + 1;
    end
    final if (ob_held != 0) for (int d = 0; d < 2; d++)
        $display("[blend] %0d bit: groups OBMC above %0d, left %0d; inter-intra DC %0d, V %0d, H %0d, smooth %0d, wedge %0d; clocks held %0d",
                 d == 0 ? 8 : 10, ob_n[d][0], ob_n[d][1], ob_n[d][2], ob_n[d][3], ob_n[d][4], ob_n[d][5], ob_n[d][6], ob_held);
`endif

    // mask bank ports: the wedge fill (B_MC_MASK) writes four luma samples a cycle; a masked block's pair output reads
    // the mask of its group in the same cycle (luma: one value per lane; 4:2:0 chroma: the four luma values of each
    // lane's 2x2 -> both row-parity banks, two column words per x bank; 4:2:2: the two of its row) and, for DIFFWTD
    // luma, writes the mask it computes from the pair. The data lands with the A stage, which blends; B writes.
    logic [6:0] mb_dm [4];                                   // DIFFWTD luma: the mask of the current group
    logic [6:0] wv [4];                                      // the wedge fill's four master values
    always_comb begin
        logic [10:0] rowbase, colw;
        rowbase = 11'd0; colw = 11'd0;
        for (int k = 0; k < 8; k++) begin mk_we[k] = 1'b0; mk_waddr[k] = 11'd0; mk_wdata[k] = 7'd0; mk_ra0[k] = 11'd0; mk_ra1[k] = 11'd0; end
        for (int l = 0; l < 4; l++) mb_dm[l] = 7'd0;
        for (int l = 0; l < 4; l++) wv[l] = wedge_master(mk_d, 6'(mk_yoff + 6'(mk_y)), 6'(mk_xoff + 6'(mk_x) + 6'(l)));
        if (bst == B_MC_MASK && !mk_hold) begin
            for (int l = 0; l < 4; l++) begin
                mk_we[(mk_y[0] ? 4 : 0) + l] = 1'b1;
                mk_waddr[(mk_y[0] ? 4 : 0) + l] = 11'(mk_y[6:1]) * 11'd32 + 11'(mk_x[6:2]);
                mk_wdata[(mk_y[0] ? 4 : 0) + l] = mk_inv ? 7'd64 - wv[l] : wv[l];
            end
        end
        if (mc_out_valid && (r_mb_active || (r_ii_active && r_ii_wedge))) begin
            if (r_pl == 2'd0 || !(r_sx || r_sy)) begin
                // luma (or 4:4:4 chroma): the row's parity banks, one lane per x bank
                rowbase = 11'(mb_by[PXW-1:1]) * 11'd32 + 11'(mb_bx[PXW-1:2]);
                for (int l = 0; l < 4; l++) begin
                    mk_ra0[(mb_by[0] ? 4 : 0) + l] = rowbase;
                    if (r_pl == 2'd0 && r_mb_active && r_mb_diff) begin
                        mb_dm[l] = diff_mask(signed'(mc_out_pair[17*l +: 17]), signed'(mc_out_pair[68 + 17*l +: 17]), hdr.bit_depth, r_mask_type);
                        mk_we[(mb_by[0] ? 4 : 0) + l] = 1'b1; mk_waddr[(mb_by[0] ? 4 : 0) + l] = rowbase; mk_wdata[(mb_by[0] ? 4 : 0) + l] = mb_dm[l];
                    end
                end
            end else begin
                // subsampled chroma: luma columns 2x .. 2x + 7 = column words 2k and 2k + 1 of every x bank (k = x >> 2)
                colw = 11'(mb_bx[PXW-1:2]) << 1;
                if (r_sy) begin                                   // 4:2:0: luma rows 2y and 2y + 1 = row word y, both parities
                    rowbase = 11'(mb_by) * 11'd32;
                    for (int k = 0; k < 8; k++) begin mk_ra0[k] = rowbase + colw; mk_ra1[k] = rowbase + colw + 11'd1; end
                end else begin                                     // 4:2:2: luma row y, its parity's banks
                    rowbase = 11'(mb_by[PXW-1:1]) * 11'd32;
                    for (int k = 0; k < 4; k++) begin mk_ra0[(mb_by[0] ? 4 : 0) + k] = rowbase + colw; mk_ra1[(mb_by[0] ? 4 : 0) + k] = rowbase + colw + 11'd1; end
                end
            end
        end
    end
    // the masked blend pipeline: A (the mask data of the group lands, blend), B (write)
    logic        mb_a_sub, mb_a_sy, mb_a_p;                  // the A group's plane kind: subsampled, 4:2:0, row parity
    logic [8:0] mb_sum4 [4], mb_sum2 [4];                    // the 4:2:0 / 4:2:2 luma sums of each lane's group
    always_comb begin
        int hi;
        hi = mb_a_p ? 4 : 0;
        for (int l = 0; l < 4; l++) begin
            int lo;
            lo = ((l & 1) != 0) ? 2 : 0;                          // lanes 0, 2 use x banks 0 / 1; lanes 1, 3 use 2 / 3
            mb_sum4[l] = (l < 2) ? 9'(mk_q0[lo]) + 9'(mk_q0[lo + 1]) + 9'(mk_q0[4 + lo]) + 9'(mk_q0[5 + lo])
                                 : 9'(mk_q1[lo]) + 9'(mk_q1[lo + 1]) + 9'(mk_q1[4 + lo]) + 9'(mk_q1[5 + lo]);
            mb_sum2[l] = (l < 2) ? 9'(mk_q0[hi + lo]) + 9'(mk_q0[hi + lo + 1]) : 9'(mk_q1[hi + lo]) + 9'(mk_q1[hi + lo + 1]);
            if (!mb_a_sub) mb_wm[l] = mk_q0[hi + l];
            else if (mb_a_sy) mb_wm[l] = 7'((mb_sum4[l] + 9'd2) >> 2);   // 4:2:0: four values, column word by lane >> 1
            else mb_wm[l] = 7'((mb_sum2[l] + 9'd1) >> 1);                 // 4:2:2: two values of the row's parity
        end
    end
    logic [6:0]  mb_a_dm [4];
    logic        bd8_q;                                      // 8 bits a sample, registered
    always_ff @(posedge clk) begin
        mb_a_v <= 1'b0; mb_b_v <= 1'b0;
        if (!rst) begin
            if (mc_out_valid && (r_ii_active && r_ii_wedge)) begin                  // flags only: the RMW path blends
                mb_a_sub <= (r_pl != 2'd0) && (r_sx || r_sy); mb_a_sy <= r_sy; mb_a_p <= mb_by[0];
            end
            if (mc_out_valid && r_mb_active) begin
                mb_a_v <= 1'b1; mb_a_diff <= (r_pl == 2'd0) && r_mb_diff;
                for (int l = 0; l < 4; l++) begin
                    mb_a_d[l] <= 18'(signed'(mc_out_pair[17*l +: 17])) - 18'(signed'(mc_out_pair[68 + 17*l +: 17]));
                    mb_a_k[l] <= 18'(signed'(mc_out_pair[68 + 17*l +: 17])) + 18'sd8;
                end
                mb_a_x <= {mc_ox[PXW-1:2], 2'b00}; mb_a_y <= r_py + PXW'(mc_out_y); mb_a_be <= mc_out_mask << mc_osh;
                mb_a_sub <= (r_pl != 2'd0) && (r_sx || r_sy); mb_a_sy <= r_sy; mb_a_p <= mb_by[0];
                mb_a_dm <= mb_dm;
            end
            if (mb_a_v) begin
                mb_b_v <= 1'b1; mb_b_x <= mb_a_x; mb_b_y <= mb_a_y; mb_b_be <= mb_a_be;
                for (int l = 0; l < 4; l++) begin
                    logic [6:0] m;
                    logic signed [23:0] s;
                    m = mb_a_diff ? mb_a_dm[l] : mb_wm[l];
                    // m p0 + (64 - m) p1 is m (p0 - p1) + 64 p1 (K60-183; modulo 2^24, in which the sum fits). The mask
                    // value m is the late operand (the mask banks' read data and the 4:2:0 average behind it); the
                    // difference is formed a clock earlier, with the A register (mb_a_d), and the product is written as
                    // its seven rows, one for each bit of m, so that they, 64 p1 and the rounding are one carry-save
                    // sum behind a single AND with the late bit. (The same sum written with `*` measured 0.35 ns
                    // longer, 2.41 ns against 2.06 for the path alone in Nangate45.)
                    // K60-221: this was still recon_top's slowest path in the whole decoder (2.50 ns). The rounding
                    // constant is a multiple of 64, so it is added to p1 a clock earlier (mb_a_k); the shift is
                    // 10 (6 and the 4 of a compound block's InterPostRound); and only the clamp's two
                    // conditions are formed here, from the sum's top bits, while the clamp itself follows the register.
                    s = 24'(mb_a_k[l]) <<< 6;
                    for (int k = 0; k < 7; k++) s = s + ((24'(mb_a_d[l]) <<< k) & {24{m[k]}});
                    mb_b_lo[l*PW +: PW] <= s[PW+9:10];
                    // above pix_max: a bit at or over the bit depth is set in s >> 10
                    mb_b_neg[l] <= s[23];
                    mb_b_ovf[l] <= (s[22:20] != 3'd0) || (bd8_q && s[19:18] != 2'd0);
                end
            end
        end
    end

    always_comb
        for (int l = 0; l < 4; l++) mb_b_pix[l*PW +: PW] = mb_b_neg[l] ? PW'(0) : mb_b_ovf[l] ? pix_max : mb_b_lo[l*PW +: PW];
    // the bit depth is the frame header's: it stands long before the first block, so its decoding is a register
    always_ff @(posedge clk) bd8_q <= hdr.bit_depth == 4'd8;
`ifndef SYNTHESIS
    always_ff @(posedge clk) begin
        if (!rst && mb_a_v && (bd8_q != (hdr.bit_depth == 4'd8) || mb_a_diff != ((r_pl == 2'd0) && r_mb_diff))) $fatal(1, "recon_top: the blend's record or bit depth moved under it");
    end
`endif

    // ================================================================ BlockDecoded flags + MaxLuma
    // [plane][y+1] is a 34-bit row, bit x+1, for y,x in -1..32. Rows, not bits, are the unit of update: a
    // transform block marks its area with up to 16 row ORs of a shifted mask. (Per-bit writes with computed
    // indices were 256 decoders over 3,468 cells and synthesis never finished.)
    // [plane][y+1] is a 34-bit row, bit x+1, for y,x in -1..32: 102 rows (plane*34 + y+1) in a dual-read
    // distributed RAM. A row not written since the superblock start reads as its 5.11.3 initial value
    // (bdf_wr tracks that), so sb_start clears 102 bits, not 102 rows. A transform block marks its area in
    // fin_on's clocks with one read-modify-write per row (step_y clocks). Was 3,468 flip-flops of OR/mux logic (5k LUTs,
    // 2026-10-13); before that, per-bit writes with computed indices never finished synthesis.
    (* ram_style = "distributed" *) logic [33:0] bdf_m [0:127];
    logic [101:0] bdf_wr;
    logic [6:0]   bdf_a_rd, bdf_a_bl, bdf_a_fin;      // row addresses: read port A (above-right / FIN rmw), below-left, FIN write
    logic [5:0]   bdf_y_rd;
    logic [33:0]  bdf_row_a, bdf_row_bl;
    // The block's bookkeeping runs beside its prediction (K60-212): its area is marked here a row a clock from the clock
    // after R_SETUP on (fin_on, row fy; until then a state of its own, R_FIN, behind the add), and its transform size
    // goes to the mode-info writer as soon as that is free (mi_pend). Nothing reads either before the next transform
    // block's R_SETUP, and R_SETUP registers the block's own flags (above_lim_r, left_lim_r), so read port A is free
    // after it. bk_ok: this clock ends the bookkeeping (or it is done), and t may be replaced at its end.
    // An intra block that goes through the loader is marked in the loader's order instead (K60-274): from the clock after its own
    // L_SETUP on (fin_l: the area is lt's, which stands longer than its rows take), so the next block may be loaded before
    // this one is taken.
    logic         fin_on, fin_last, fin_l, mi_pend, bk_ok;
    logic [4:0]   fy;                                  // fin_on's row counter
    logic [MIW-1:0] l_sb_r, l_sb_c;                    // the superblock's position, latched at sb_start (sb_r/sb_c are the event head's)
    assign sb_size4 = hdr.sb128 ? 6'd32 : 6'd16;
    // 5.11.3 clear_block_decoded_flags: the row a superblock starts with (above row decoded up to the frame
    // edge; left column available where the frame extends, the corner below the superblock's last row cleared)
    function automatic logic [33:0] bdf_init_row(input logic [1:0] p, input logic [5:0] yy1);   // yy1 = y+1
        logic sx, sy;
        logic [MIW-1:0] sbw4, sbh4;
        logic [5:0] lim_x, lim_y;
        logic [33:0] v;
        int yy;
        sx = (p != 0) && hdr.ssx; sy = (p != 0) && hdr.ssy;
        sbw4 = (hdr.mi_col_end - l_sb_c) >> sx;
        sbh4 = (hdr.mi_row_end - l_sb_r) >> sy;
        lim_x = sb_size4 >> sx; lim_y = sb_size4 >> sy;
        yy = int'(yy1) - 1;
        v = '0;
        if (yy <= int'(lim_y)) begin
            if (yy < 0) begin
                for (int xx = -1; xx <= 32; xx++) if (xx <= int'(lim_x) && (xx < 0 || xx < int'(sbw4))) v[xx + 1] = 1'b1;
            end else if (yy < int'(sbh4) && yy != int'(lim_y)) v[0] = 1'b1;
        end
        return v;
    endfunction
    logic [PXW-1:0] max_luma_w, max_luma_h;

    // ================================================================ transform-block state
    tx_rec_t     t;
    // The edge loader (K60-274): it reads the edges of transform block lt into one of the predictor's two sets. It works
    // through the blocks in decode order, each into the other set than the one before: the block just taken, or, while an
    // intra block t is on its way, the event at the head of the queue and then the one after it (up to 16x16, predicted from
    // their edges, their superblock begun, nothing of an earlier inter block on its way). A loaded block that cannot start yet
    // waits (w_v: its set is w_set) and leaves the loader to the next one, whose set is free once the block predicted
    // from it has read its edges (s_busy). ld_u: blocks loaded or being loaded that are not taken yet. The predictor starts the oldest one:
    // that is t whenever t waits for its edges or its residual (R_SETUP, R_EDGE).
    // What the predictor is told about a block is noted beside its set (ps). Samples of earlier blocks that are not written yet
    // are waited for (ld_dep).
    typedef enum logic [1:0] {L_IDLE, L_SETUP, L_RUN} lst_t;
    lst_t        lst;
`ifndef SYNTHESIS
    // planted (tools/check_faults.sh): 1: the edge loader does not wait for the blocks before it, 2: a transform does not wait for the residual in its
    // place, 3: the add stays on one half of the store behind an inter block
    int rc_fault; initial if (!$value$plusargs("rc_fault=%d", rc_fault)) rc_fault = 0;
`endif
    typedef struct packed { logic [1:0] plane; logic [PXW-1:0] x, y; logic [4:0] txsz; } ld_tx_t;
    ld_tx_t      lt;                                         // what the loader reads of the block's record
`ifndef SYNTHESIS
    tx_rec_t     lt_rec;                                     // the whole record, for the checks below
`endif
    logic [SW-1:0] ld_slot;
    blk_rec_t    lbt;                                      // its block's record
    logic        ld_ii, ld_set;                            // an inter-intra prediction's edges; the predictor's set
    logic [1:0]  ld_u;
    logic        w_v, w_set, f_set, p_run;                 // f_set: the set of the block to start next, p_run: of the one started last
    logic [1:0]  s_busy;
    logic        t_ld;                                     // t went through the loader (an intra block without palette)
    logic        ld_free, ld_can, ld_take, ld_ii_go, ld_beg, ld_nset, ld_done, ld_go, ld_rd, ld_dep, ld_port, p_start, t_intra;
    typedef struct packed {
        logic [3:0] mode; logic dc_only, use_fi; logic [2:0] fi_mode; logic signed [2:0] angle; logic [2:0] l2w, l2h; logic [1:0] run_off;
        logic have_l, have_a, ft; logic [6:0] above_px, left_px; logic signed [11:0] thr;
    } ps_t;
    ps_t         ps [2], ps_n;
    assign lbt = bq[ld_slot];
    logic        sub_x, sub_y;
    logic [6:0]  tw_px, th_px;                             // transform width / height in pixels
    logic [2:0]  l2w, l2h;
    logic [2:0]  xw_cl2;                                   // log2 of the coefficient width of xt: the row stride is a power of two
    // the quantizer-matrix level base as a table (qm_lvl 0..14 x 6688): written as a product it was a multiplier in
    // front of the ROM address; with the row stride as a shift the scan ROM -> address -> qm ROM path drops its DSP
    // (18 levels, -0.32 ns on the K26 at 100 MHz)
    function automatic logic [16:0] qm_lvl_base(input logic [3:0] lvl);
        case (lvl)
            4'd0: return 17'd0;
            4'd1: return 17'(1 * QM_LEVEL_STRIDE);
            4'd2: return 17'(2 * QM_LEVEL_STRIDE);
            4'd3: return 17'(3 * QM_LEVEL_STRIDE);
            4'd4: return 17'(4 * QM_LEVEL_STRIDE);
            4'd5: return 17'(5 * QM_LEVEL_STRIDE);
            4'd6: return 17'(6 * QM_LEVEL_STRIDE);
            4'd7: return 17'(7 * QM_LEVEL_STRIDE);
            4'd8: return 17'(8 * QM_LEVEL_STRIDE);
            4'd9: return 17'(9 * QM_LEVEL_STRIDE);
            4'd10: return 17'(10 * QM_LEVEL_STRIDE);
            4'd11: return 17'(11 * QM_LEVEL_STRIDE);
            4'd12: return 17'(12 * QM_LEVEL_STRIDE);
            4'd13: return 17'(13 * QM_LEVEL_STRIDE);
            4'd14: return 17'(14 * QM_LEVEL_STRIDE);
            default: return 17'(15 * QM_LEVEL_STRIDE);
        endcase
    endfunction
    logic [4:0]  step_x, step_y;                           // in 4x4 units
    logic [MIW-1:0] mi_row, mi_col;                           // luma MI position of the tx block
    logic [5:0]  sb_row_p, sb_col_p;                       // (row & sbMask) >> sub, plane units
    logic [33:0] fin_mask;                                 // the transform block's columns as bdf bits (x+1): one shifter
    // the loader's view of lt
    logic        ld_sx, ld_sy, ld_cfl;
    logic [6:0]  ld_w, ld_h;
    logic [5:0]  ld_row_p, ld_col_p;
    assign fin_mask = ((34'd1 << (fin_l ? 5'(ld_w >> 2) : step_x)) - 34'd1) << ((fin_l ? ld_col_p : sb_col_p) + 6'd1);
    logic [MIW-1:0] ld_mr, ld_mc;
    logic [PXW-1:0] ld_bx, ld_by;
    logic [PXW-1:0] max_x, max_y;                             // last valid pixel index in the plane
    logic [PXW-1:0] base_x, base_y;                           // block origin in plane pixels
    logic        is_pal, is_cfl;
    logic [3:0]  mode;
    // The edge samples a block's prediction reads (K60-173): the above row to w, and on to w + h only for a
    // directional mode below 90 degrees; the left column to h, and on to h + w only above 180 degrees. Until then
    // every block loaded w + h of each.
    logic        need_ar, need_bl;
    logic        have_l, have_a, have_ar, have_bl;
    logic        have_l_r, have_a_r;                       // the flags a cycle late, for the edge read addresses (the block
                                                           // record is loaded at R_SETUP, R_EDGE comes cycles later): the
                                                           // availability compares into the frame memory's address was 19 levels
    always_ff @(posedge clk) begin have_l_r <= have_l; have_a_r <= have_a; end
    logic [PXW-1:0] above_lim, left_lim, lim_a1, lim_a2, lim_l1, lim_l2;
    // The limits are constant over a transform block (geometry, the flag rows, the picture edge) and are only used
    // by the edge gather: registered in R_SETUP, so the per-cycle read coordinate is an add and a compare on
    // registers. Computed in front of the frame memory's address every cycle, the chain transform-size register ->
    // availability flag -> limit -> clamp -> window line -> UltraRAM address was the 80 MHz window build's worst
    // path (-1.03 ns, 2026-10-17).
    logic [PXW-1:0] above_lim_r, left_lim_r;
    always_comb begin
        bdf_y_rd  = fin_on ? 6'((fin_l ? ld_row_p : sb_row_p) + 6'd1 + 6'(fy)) : ld_row_p;
        bdf_a_rd  = 7'((fin_on && !fin_l) ? t.plane : lt.plane) * 7'd34 + 7'(bdf_y_rd);
        bdf_a_bl  = 7'(lt.plane) * 7'd34 + 7'(ld_row_p) + 7'(ld_h >> 2) + 7'd1;
        bdf_a_fin = bdf_a_rd;
        bdf_row_a  = bdf_wr[bdf_a_rd] ? bdf_m[bdf_a_rd] : bdf_init_row((fin_on && !fin_l) ? t.plane : lt.plane, bdf_y_rd);
        bdf_row_bl = bdf_wr[bdf_a_bl] ? bdf_m[bdf_a_bl] : bdf_init_row(lt.plane, 6'(ld_row_p + 6'(ld_h >> 2) + 6'd1));
    end
    always_ff @(posedge clk) if (fin_on) bdf_m[bdf_a_fin] <= bdf_row_a | fin_mask;
    assign fin_last = (fy + 5'd1 >= (fin_l ? 5'(ld_h >> 2) : step_y));
    assign bk_ok = (!fin_on || fin_last || fin_l) && !mi_pend;
    // availability beyond the block (above-right, below-left) from the flags, and the sample limits
    // (its own block: geometry -> flag rows -> availability, no scheduling cycle)
    always_comb begin
        have_ar = bdf_row_a[ld_col_p + 6'(ld_w >> 2) + 6'd1];  // read port A shows row ld_row_p while fin_on is low (L_SETUP)
        have_bl = bdf_row_bl[ld_col_p];
        // the flags are the late operands (t.x / t.y -> flag row -> bit): both limits are formed and clipped beside them
        // and the flag only picks one (K60-221: 2.37 ns with the addition and the compare behind the flag)
        lim_a1 = lt.x + PXW'(ld_w) - PXW'(1);     lim_l1 = lt.y + PXW'(ld_h) - PXW'(1);
        lim_a2 = lt.x + PXW'(ld_w) * 2 - PXW'(1); lim_l2 = lt.y + PXW'(ld_h) * 2 - PXW'(1);
        if (lim_a1 > max_x) lim_a1 = max_x;
        if (lim_a2 > max_x) lim_a2 = max_x;
        if (lim_l1 > max_y) lim_l1 = max_y;
        if (lim_l2 > max_y) lim_l2 = max_y;
        above_lim = have_ar ? lim_a2 : lim_a1;
        left_lim = have_bl ? lim_l2 : lim_l1;
    end
    logic [6:0]  above_px, left_px;
    logic [8*PW-1:0] pal_cols;
    always_comb begin
        sub_x = (t.plane != 2'd0) && hdr.ssx;
        sub_y = (t.plane != 2'd0) && hdr.ssy;
        tw_px = tx_width(t.txsz); th_px = tx_height(t.txsz);
        l2w = tx_w_log2(t.txsz); l2h = tx_h_log2(t.txsz);
        xw_cl2 = (tx_w_log2(xt.txsz) > 3'd5) ? 3'd5 : tx_w_log2(xt.txsz);
        step_x = 5'(tw_px >> 2); step_y = 5'(th_px >> 2);
        mi_row = MIW'((t.y << sub_y) >> 2); mi_col = MIW'((t.x << sub_x) >> 2);
        sb_row_p = 6'((mi_row & MIW'(hdr.sb128 ? 31 : 15)) >> sub_y);
        sb_col_p = 6'((mi_col & MIW'(hdr.sb128 ? 31 : 15)) >> sub_x);
        base_x = PXW'((PXW'(bt.c) >> sub_x) << 2); base_y = PXW'((PXW'(bt.r) >> sub_y) << 2);
        is_pal = !ii_run && ((t.plane == 2'd0) ? (bt.pal_y != 4'd0) : (bt.pal_uv != 4'd0));
        is_cfl = !ii_run && (t.plane != 2'd0) && (bt.uvmode == UV_CFL_PRED);
        pal_cols = (t.plane == 2'd0) ? bt.sh.pal.col_y : (t.plane == 2'd1) ? bt.sh.pal.col_u : bt.sh.pal.col_v;
    end

    // the same for the loader's block: what its prediction reads, and the predictor's parameters
    always_comb begin
        ld_sx = (lt.plane != 2'd0) && hdr.ssx; ld_sy = (lt.plane != 2'd0) && hdr.ssy;
        ld_w = tx_width(lt.txsz); ld_h = tx_height(lt.txsz);
        ld_mr = MIW'((lt.y << ld_sy) >> 2); ld_mc = MIW'((lt.x << ld_sx) >> 2);
        ld_row_p = 6'((ld_mr & MIW'(hdr.sb128 ? 31 : 15)) >> ld_sy);
        ld_col_p = 6'((ld_mc & MIW'(hdr.sb128 ? 31 : 15)) >> ld_sx);
        max_x = PXW'(((PXW'(hdr.mi_cols) << 2) >> ld_sx) - PXW'(1));
        max_y = PXW'(((PXW'(hdr.mi_rows) << 2) >> ld_sy) - PXW'(1));
        ld_bx = PXW'((PXW'(lbt.c) >> ld_sx) << 2); ld_by = PXW'((PXW'(lbt.r) >> ld_sy) << 2);
        ld_cfl = !ld_ii && (lt.plane != 2'd0) && (lbt.uvmode == UV_CFL_PRED);
        mode = ld_ii ? ii_mode : (lt.plane == 2'd0) ? lbt.ymode[3:0] : (ld_cfl ? DC_PRED : lbt.uvmode);
        begin
            logic signed [2:0] ad;
            logic dirm;
            ad = ld_ii ? 3'sd0 : (lt.plane == 2'd0) ? lbt.angle_y : lbt.angle_uv;
            dirm = is_dir(mode) && !(!ld_ii && (lt.plane == 2'd0) && lbt.use_fi);
            need_ar = dirm && (mode == 4'd3 || mode == 4'd8 || (mode == 4'd1 && ad < 3'sd0));     // D45, D67, V - n
            need_bl = dirm && (mode == 4'd7 || (mode == 4'd2 && ad > 3'sd0));                     // D203, H + n
        end
        have_l = ((lt.plane == 2'd0) ? tavp_l[ld_slot] : tavp_lc[ld_slot]) || (lt.x > ld_bx);
        have_a = ((lt.plane == 2'd0) ? tavp_u[ld_slot] : tavp_uc[ld_slot]) || (lt.y > ld_by);
        above_px = (PXW'(ld_w) < max_x - lt.x + PXW'(1)) ? ld_w : 7'(max_x - lt.x + PXW'(1));
        left_px  = (PXW'(ld_h) < max_y - lt.y + PXW'(1)) ? ld_h : 7'(max_y - lt.y + PXW'(1));
    end

    // ---------------------------------------------------------------- dequant parameters (per tx block: the residual path's, xt)
    logic [7:0]  x_qidx;                                      // xt's block's quantiser index and segment, latched with it
    logic [2:0]  x_seg;
    logic [7:0]  qindex, dc_qi, ac_qi;
    logic [12:0] dc_q, ac_q, dc_q_r, ac_q_r;                  // at most 5347 and 7312: the 8- and 10-bit tables (checked below)
    logic [3:0]  qm_lvl;
    logic        use_qm, use_qm_r;
    logic [1:0]  bd_idx;
    logic [1:0]  dq_shift;
    logic signed [10:0] q_base;
    logic signed [6:0] d_dc, d_ac;
    always_comb begin
        q_base = 11'(signed'({3'b0, hdr.delta_q_present ? x_qidx : hdr.base_q_idx}));
        if (hdr.seg_enabled && rh.seg_altq_en[x_seg]) qindex = clip255(q_base + 11'(signed'(rh.seg_altq[9 * x_seg +: 9])));
        else qindex = 8'(q_base);
        case (xt.plane)
            2'd0: begin d_dc = rh.dq_ydc; d_ac = 7'sd0; end
            2'd1: begin d_dc = rh.dq_udc; d_ac = rh.dq_uac; end
            default: begin d_dc = rh.dq_vdc; d_ac = rh.dq_vac; end
        endcase
        dc_qi = clip255(11'(signed'({3'b0, qindex})) + 11'(d_dc));
        ac_qi = clip255(11'(signed'({3'b0, qindex})) + 11'(d_ac));
        bd_idx = {1'b0, hdr.bit_depth[1]};                     // the tables of 8 and 10 bits
        dc_q = 13'(dc_qlookup(bd_idx, dc_qi));
        ac_q = 13'(ac_qlookup(bd_idx, ac_qi));
        qm_lvl = rh.qm_level[(int'(xt.plane) * 8 + int'(x_seg)) * 4 +: 4];
        use_qm = rh.using_qmatrix && (xt.txtype < IDTX) && (qm_lvl < 4'd15);
        case (xt.txsz)
            5'd3, 5'd9, 5'd10, 5'd17, 5'd18: dq_shift = 2'd1;    // TX_32X32, 16X32, 32X16, 16X64, 64X16
            5'd4, 5'd11, 5'd12: dq_shift = 2'd2;                 // TX_64X64, 32X64, 64X32
            default: dq_shift = 2'd0;
        endcase
    end
`ifndef SYNTHESIS
    initial for (int q = 0; q < 512; q++)                     // every entry the two tables can give
        if (dc_qlookup({1'b0, q[8]}, q[7:0]) >= 15'd8192 || ac_qlookup({1'b0, q[8]}, q[7:0]) >= 15'd8192) $fatal(1, "recon_top: a quantiser of more than 13 bits (%0d)", q);
`endif
    logic flip_ud, flip_lr;
    always_comb begin
        flip_ud = (t.txtype == 4'd4) || (t.txtype == 4'd6) || (t.txtype == 4'd8) || (t.txtype == 4'd14);   // FLIPADST_DCT, FLIPADST_FLIPADST, FLIPADST_ADST, V_FLIPADST
        flip_lr = (t.txtype == 4'd5) || (t.txtype == 4'd6) || (t.txtype == 4'd7) || (t.txtype == 4'd15);   // DCT_FLIPADST, FLIPADST_FLIPADST, ADST_FLIPADST, H_FLIPADST
    end

    // ================================================================ sub-blocks
    typedef struct packed { logic [PXW-1:0] x, y; logic [1:0] plane; logic [6:0] tw, th; logic fud, flr, dir, none; } o_rec_t;
    o_rec_t o, o_t;                                     // the block whose samples are added (step n, below)
    // itx2d
    logic res_re;                                       // the residual is read: a run read back, or one of an intra block with coefficients (K60-283)
    logic [6:0] itx_less; logic itx_dc;                      // how much shorter the transform that starts is than its size's bound
    logic itx_we, itx_clr, itx_start, itx_done; logic [9:0] itx_addr; logic [TW-1:0] itx_data; logic [5:0] res_row;
    logic signed [7:0] res_off; logic [16*TW-1:0] res_data16; logic [15:0] res_be16;   // the residual of a run of 16 picture samples (K60-139)
    itx2d #(.TW(TW), .NLANES(ITX_LANES), .ITX_UNROLL(ITX_UNROLL)) u_itx (.clk, .rst, .coef_clr(itx_clr), .coef_we(itx_we), .coef_addr(itx_addr), .coef_data(itx_data),
                            .start(itx_start), .tx_sz(xt.txsz), .tx_type(xt.lossless ? 4'd0 : xt.txtype), .bit_depth(hdr.bit_depth), .lossless(xt.lossless),
                            .busy(), .done(itx_done), .t_less(itx_less), .t_dc(itx_dc), .coef_buf(x_buf), .res_buf(a_buf), .res_re, .res_row,
                            .res_off, .res_flip(o.flr), .res_tw(o.tw), .res_data16, .res_be16);
    // ipred
    logic edge_we, edge_we4, ip_start, ip_done, ip_ov; logic [1:0] edge_side; logic [7:0] edge_idx; logic [PW-1:0] edge_data; logic [4*PW-1:0] edge_data4; logic [16*PW-1:0] ip_pix16; logic [15:0] ip_be16; logic [5:0] ip_ox, ip_oy; logic [PW-1:0] ip_dc;
    logic ft_sel;
    assign ft_sel = (is_dir(mode) && !((lt.plane == 2'd0) && lbt.use_fi)) ? ((lt.plane == 2'd0) ? ftq_y[ld_slot] : ftq_uv[ld_slot]) : 1'b0;
    logic ip_rd_end;                                         // the predictor is done with the started block's edges (a few clocks ahead: ipred)
    logic s_free;                                            // p_run may be the next block's set by then (o_end)
    logic ip_near, ip_rd_set;                                // it ends within 3 clocks; the set ip_rd_end frees
    ps_t pp;                                                 // the started block's
    assign s_free = ip_rd_set;
    assign pp = ps[p_run];
    assign ps_n = '{mode: mode, dc_only: ld_cfl, use_fi: !ld_ii && (lt.plane == 2'd0) && lbt.use_fi, fi_mode: lbt.fi_mode,
                    angle: ld_ii ? 3'sd0 : (lt.plane == 2'd0) ? lbt.angle_y : lbt.angle_uv, l2w: tx_w_log2(lt.txsz), l2h: tx_h_log2(lt.txsz), run_off: lt.x[3:2],
                    have_l: have_l, have_a: have_a, ft: ft_sel, above_px: above_px, left_px: left_px, thr: rb_thr(lt.txsz)};
    always_ff @(posedge clk) if (lst == L_RUN) ps[ld_set] <= ps_n;       // lt stands: the last clock's is the first's
    ipred #(.NL(IP_LANES)) u_ip (.clk, .rst, .edge_we, .edge_side, .edge_idx, .edge_data, .edge_we4, .edge_data4, .edge_set(ld_set),
                           .edge_log2w(tx_w_log2(lt.txsz)), .edge_log2h(tx_h_log2(lt.txsz)),
                           .start(ip_start), .start_set(p_run), .mode(pp.mode), .dc_only(pp.dc_only), .use_filter_intra(pp.use_fi), .filter_intra_mode(pp.fi_mode),
                           .angle_delta(pp.angle), .log2w(pp.l2w), .log2h(pp.l2h), .run_off(pp.run_off), .bit_depth(hdr.bit_depth),
                           .have_left(pp.have_l), .have_above(pp.have_a), .filter_type(pp.ft), .edge_filter_en(rh.enable_intra_edge_filter),
                           .above_px(pp.above_px), .left_px(pp.left_px), .busy(), .done(ip_done), .rd_end(ip_rd_end), .near_end(ip_near), .rd_set(ip_rd_set), .dc_out(ip_dc),
                           .out_valid(ip_ov), .out_x(ip_ox), .out_y(ip_oy), .out_pix16(ip_pix16), .out_be16(ip_be16));
    // cfl
    // The luma under the chroma block is read in aligned runs of 16 samples (the residual add's read) and handed to
    // the block as it arrives; the DC prediction is the predictor's value (dc_only), not read back (K60-174).
    logic cl_lwe, cl_start, cl_done, cl_ov; logic [16*PW-1:0] cl_pix16; logic [15:0] cl_be16; logic [4:0] cl_ox, cl_oy;
    logic        cq_v, cq2_v, cq_dy, cq2_dy, cl_dy, cl_end;      // a luma run read: issued, a cycle on (two-cycle read)
    logic [4:0]  cq_i, cq2_i;
    logic [1:0]  cq_k, cq2_k, cl_k, cl_nrun;
    logic [PXW-1:0] lx0, ly0;
    assign lx0 = PXW'(t.x << sub_x); assign ly0 = PXW'(t.y << sub_y);
    logic [6:0] l_av_w, l_av_h;
    assign l_av_w = 7'(max_luma_w - lx0); assign l_av_h = 7'(max_luma_h - ly0);
    assign cl_nrun = (7'(tw_px << sub_x) <= 7'd16) ? 2'd0 : 2'((7'(tw_px << sub_x) >> 4) - 7'd1);   // the region's runs of 16, less one
    cfl #(.EL(4)) u_cfl (.clk, .rst, .luma_we(cl_lwe), .luma_data16(fb_rdata16), .luma_row(cq2_i), .luma_run(cq2_k), .luma_second(cq2_dy),
                          .luma_off((7'(tw_px << sub_x) < 7'd16) ? lx0[3:2] : 2'd0),
                          .start(cl_start), .log2w(l2w), .log2h(l2h), .sub_x, .sub_y, .alpha((t.plane == 2'd1) ? bt.cfl_u : bt.cfl_v),
                          .bit_depth(hdr.bit_depth), .luma_avail_w(l_av_w), .dc(ip_dc), .run_off(t.x[3:2]), .busy(), .done(cl_done),
                          .out_valid(cl_ov), .out_x(cl_ox), .out_y(cl_oy), .out_pix16(cl_pix16), .out_be16(cl_be16));
    // quantizer matrix ROM
    logic [16:0] qm_addr; logic [7:0] qm_data;
    qm_rom u_qm (.clk, .addr(qm_addr), .data(qm_data));

    // ================================================================ per-transform-block FSM
    // cycle counters per transform-FSM state and per block-FSM state: where reconstruction's clocks go. Never reset
    // except by rst (the host resets the decoder before every frame, so a read after the frame is the frame's
    // histogram). The testbench reads them through the hierarchy; the host reads one at a time through perf_sel /
    // perf_val (dec_host PERF_SEL / PERF_VAL, 2026-11-20: at the 4K size four engines wait on reconstruction for 91 %
    // of a frame, and which state that is could only be seen in simulation). The states are counted a clock late, from
    // registers, so the counters hang off nothing that is timing-critical.
    // an intra block's residual is added on the way out of the predictor or CfL (K60-274; the assignments are below)
    logic t_dir;                                           // t is one: set in R_SETUP
    logic t_rb;                                            // t is an intra block that is read back after all (chosen as its prediction starts)
    logic dir_ov, dir_last, dir_ok, dir_go, dir_wait;              // a run of it leaves; the last one, whose residual is read now
    // The next intra block is taken beside the last clocks of this one (K60-274 step n, docs/key-frames.md): t and rs are the new block's
    // while the predictor still hands over the old one's last runs. o_end: that is so, to the old block's ip_done. The adder's side works
    // from o, which follows t a clock behind and stands still meanwhile. o_res: the oldest finished residual is the old block's.
    // o_tail: samples of the old block may still be on their way to the picture.
    logic   o_end, o_res, o_go, o_open, ip_end;
`ifndef SYNTHESIS
    logic n_off; initial n_off = $test$plusargs("n_off");     // the clocks of before, to tell whose a wrong picture is
`else
    localparam logic n_off = 1'b0;
`endif
    logic [31:0] perf_rs [0:31];
    logic [31:0] perf_bst [0:31];
    logic [4:0]  perf_rs_q, perf_bst_q;
    logic [31:0] perf_why [0:7];
    logic [31:0] perf_mc [0:31];                             // inside motion compensation (below)
    logic [7:1]  perf_c;
    logic        perf_run;
    always_ff @(posedge clk) begin
        perf_rs_q <= dir_wait ? 5'(R_RESID) : 5'(rs); perf_bst_q <= 5'(bst); perf_run <= !rst;
        if (rst) begin
            for (int i = 0; i < 32; i++) perf_rs[i] <= 32'd0;
            for (int i = 0; i < 32; i++) perf_bst[i] <= 32'd0;
        end else if (perf_run) begin
            perf_rs[perf_rs_q] <= perf_rs[perf_rs_q] + 32'd1;
            perf_bst[perf_bst_q] <= perf_bst[perf_bst_q] + 32'd1;
        end
        perf_val <= perf_sel[6] ? perf_mc[perf_sel[4:0]] : perf_sel[5] ? perf_bst[perf_sel[4:0]] : (perf_sel[4:0] >= 5'd25) ? perf_why[perf_sel[2:0]] : perf_rs[perf_sel[4:0]];
        // why an FSM sits idle with work queued (the transform FSM's unused indices 25 .. 31), from registered conditions
        perf_c <= {ev_valid && (ev_kind == 2'd2),                                                       // 31: a superblock start waits for both FSMs
                   !ev_valid,                                                                           // 30: nothing offered (empty, or held outside: dec_top's counters)
                   (rs == R_IDLE) && ev_valid && (ev_kind == 2'd0) && !blk_ready_q[ev_slot],             // 29: a transform block waits for its block's prediction
                   (rs == R_IDLE) && tx_want,   // 28: ... for the MC output to drain
                   (bst == B_IDLE) && nb_valid && blk_ready_q[nb_slot] && (rs != R_IDLE) && (tx_slot == nb_slot),                // 27: the next block waits for the transform FSM on its slot
                   (bst == B_IDLE) && ev_valid && nb_valid && !blk_ready_q[nb_slot],                     // 26: the next block waits for the block before it to land
                   (bst == B_IDLE) && ev_valid && !nb_valid};                                           // 25: no block record to take
        if (rst) for (int i = 0; i < 8; i++) perf_why[i] <= 32'd0;
        else for (int i = 1; i < 8; i++) if (perf_c[i]) perf_why[i] <= perf_why[i] + 32'd1;
    end
    // Inside motion compensation (PERF_SEL 64 + 0 .. 27; 2026-11-21): B_MC_FETCH waits for the fetch engine to take the
    // strip AND for room in the run queue, so its 59 % of a 4K frame did not say whether the reference fetch or the
    // filter sets the pace. Conditions registered first, counted a clock late, since the decoder's reset.
    logic [31:0] perf_m;
    logic        perf_pipe;                                  // something is in the fetch engine, the run queue or the filter
    assign perf_pipe = mc_busy || !pq_empty || !rf_pf[5];
    always_ff @(posedge clk) begin
        perf_m <= {(lb_mc_pf[2] || lb_mc_pf[3]) && lb_v_hold,                          // 31: the chroma lane has output words, or a run between its filter's sides, while its output is held (the transform FSM or a chroma run of this lane has the chroma write streams)
                   lb_mc_pf[1],                                                      // 30: the chroma lane's vertical side busy
                   lb_mc_pf[0],                                                      // 29: its horizontal side busy
                   lb_req_valid && !lb_acc,                                          // 28: a strip waits for the chroma lane to take it
                   rf_pf[5] && mc_busy,                                             // 27: the filter works, the fetch engine is idle
                   !rf_pf[5] && !mc_busy,                                            // 26: the fetch engine works, the filter is idle
                   !rf_pf[5] && mc_busy,                                             // 25: both work
                   (bst == B_IDLE) && ev_valid && !nb_valid && !perf_pipe,           // 24: no block record to take, nothing in the MC pipeline
                   (bst == B_IDLE) && ev_valid && !nb_valid && perf_pipe,            // 23: no block record to take, the MC pipeline still at work
                   mc_out_valid,                                                     // 22: clocks with a filter output word
                   pw_we && (pw_n != '0),                                            // 21: patch writes of more than one word
                   pw_we,                                                            // 20: patch writes (one to four 4-sample words each, HW8: to eight; the intra block copy's included)
                   (m_axi_rvalid && m_axi_rready) || (m_axi2_rvalid && m_axi2_rready),       // 19: the reference fetch's own read beats (RCH2: clocks with a beat on either channel)
                   (m_axi_arvalid && m_axi_arready) || (m_axi2_arvalid && m_axi2_arready),   // 18: its reads (a patch row or part of one each; RCH2: clocks with a read taken on either channel)
                   rf_pf[5],                                                         // 17: fetch engine idle (nothing outstanding)
                   rf_pf[4],                                                         // 16: its writer waits for the patch buffer the filter reads
                   rf_pf[3],                                                         // 15: rows on their way, none complete: waiting for data
                   rf_pf[2],                                                         // 14: its writer busy
                   rf_pf[1],                                                         // 13: its address side waits for a line buffer (ring full)
                   rf_pf[0],                                                         // 12: its address side idle
                   !out_drained,                                                     // 11: the output and blend pipelines hold words
                   !mc_busy,                                                         // 10: the filter idle
                   mc_pf[3],                                                         //  9: the filter's output FIFO not empty
                   mc_pf[2],                                                         //  8: a run waits between the filter's two sides
                   mc_pf[1] && mc_pf[0],                                             //  7: both sides of the filter busy
                   mc_pf[1],                                                         //  6: the vertical side busy
                   mc_pf[0],                                                         //  5: the horizontal side busy
                   !pq_empty && qh_ready && mc_h_ready && (run_v || rec_held),       //  4: a queued run waits for the blend pipelines / the start handshake
                   !pq_empty && qh_ready && !mc_h_ready,                             //  3: a queued run waits for the filter's horizontal side
                   !pq_empty && !qh_ready,                                           //  2: a queued run waits for its patch
                   (bst == B_MC_FETCH) && rf_req_valid && !pq_full && !rf_req_ready, //  1: the strip waits for the fetch engine
                   (bst == B_MC_FETCH) && rf_req_valid && pq_full};                  //  0: the strip waits for room in the run queue
        if (rst) for (int i = 0; i < 32; i++) perf_mc[i] <= 32'd0;
        else for (int i = 0; i < 32; i++) if (perf_m[i]) perf_mc[i] <= perf_mc[i] + 32'd1;
    end
    logic tx_take, tx_pop;
    // The transform FSM can take an event: idle, or in a block's last clock (K60-212; until then every block went
    // through R_FIN, R_MIW and two clocks of R_IDLE). A block without coefficients ends in R_RESID, its last sample
    // written the clock before; one with coefficients ends at the earliest in R_ADD_LAST3: its last run is written the
    // clock after (R_ADD_LAST4's), which is the next block's R_SETUP, and that block's first read of the frame memory
    // comes in the clock after that and sees it (fc_rstore: a write of clock t is seen by the reads of t + 1).
    // An intra block's residual is added on the way (t_dir, K60-274): it ends in R_RESID too, the clock its last run is in
    // the adder, and that run is written in the next block's R_SETUP as well.
    // Only a transform event is taken this way: everything else that waits for R_IDLE finds all samples written.
    logic tx_open, tx_none;
    assign tx_none = t.skip || (t.nnz == 11'd0);
    assign tx_open = tx_stop ? 1'b0 : (rs == R_IDLE) || (bk_ok && ((rs == R_RESID && (tx_none || t_dir) && !ii_run) || rs == R_ADD_LAST3 || rs == R_ADD_LAST4 || rs == R_MIW || o_open));
    // ... or beside its last clocks in the predictor: this one is added on the way (t_dir), the next one is loaded or being loaded
    assign o_open = (rs == R_IP_W) && ip_near && !o_end && t_dir && (ld_u != 2'd0) && !n_off;
    assign o_go   = tx_take && (rs == R_IP_W) && !ip_done;
    assign ip_end = ip_done && !o_end;                       // the block that ends is t
    assign o_t = '{x: t.x, y: t.y, plane: t.plane, tw: tw_px, th: th_px, fud: flip_ud, flr: flip_lr, dir: t_dir, none: tx_none};
    always_ff @(posedge clk) begin
        if (!o_end) o <= o_t;
        o_end  <= !rst && (o_go || (o_end && !ip_done));
        o_res  <= !rst && (o_go ? !tx_none : (o_res && !ip_done));
        o_tail <= !rst && ((tx_take && (rs == R_IP_W)) || o_end);
    end
    assign sb_start = ev_valid && (ev_kind == 2'd2) && (rs == R_IDLE) && ((bst == B_IDLE) || ev_sb_early);
    assign sb_r = ev_sb_r; assign sb_c = ev_sb_c;
    // the block FSM takes the next untaken block record, past the transform events still queued for the current block
    // (early block take, 2026-11-09); NBQ - 1 blocks ahead at most (rec_fifo offers no more), and the block whose slot
    // it reuses must have landed. A transform event waits for ITS block's prediction (the record's slot), not the block
    // FSM's current block.
    // and never into the record slot the transform FSM is still reading: with the early take the block NBQ on (same
    // slot) becomes visible as soon as the current block's last transform event is popped, while that event is still in
    // progress on bq[slot] (2026-11-09: the left-column availability flipped mid-edge-preparation, dec_top seed 3 444)
    // across a superblock start (rec_fifo nb_sb): one cycle for that superblock's cdef_idx clear, then the take
    logic blk_take_ok;
    assign blk_take_ok = ev_valid && nb_valid && (bst == B_IDLE) && blk_ready_q[nb_slot] && !((rs != R_IDLE) && (tx_slot == nb_slot));
    assign nb_sb_ack = blk_take_ok && nb_sb;
    assign blk_take = blk_take_ok && !nb_sb;
    assign o_blk_take = blk_take; assign o_blk_ready = blk_ready_q;
    assign nb_pop = blk_take && !nb_at_head;
    tx_rec_t c_tx;                                           // the loader's next block's transform, set below
    logic tx_drained, ev_intra, c_drained;                              // nothing of motion compensation is on its way that the event at the head could meet
    assign tx_drained = out_drained && !mc_out_valid && (mc_o_hold || !mc_v_active) && ((ev_tx.plane == 2'd0) || (!lb_out && (lb_v_hold || !lb_v_active)));
    assign c_drained = out_drained && !mc_out_valid && (mc_o_hold || !mc_v_active) && ((c_tx.plane == 2'd0) || (!lb_out && (lb_v_hold || !lb_v_active)));   // the same for the loader's next block
    logic tx_early;
`ifdef SYNTHESIS
    assign tx_early = 1'b0;
`else
    int f1_fault; initial if (!$value$plusargs("f1_fault=%d", f1_fault)) f1_fault = 0;
    assign tx_early = (f1_fault == 8);                        // a planted fault: a transform event does not wait for its block's prediction, so a row can start before it is in
`endif
    assign tx_take = ev_valid && (ev_kind == 2'd0) && tx_open && (blk_ready_q[ev_slot] || tx_early) && (tx_nowr || tx_drained);
    assign tx_ch = (t.plane != 2'd0) || (o_tail && (o.plane != 2'd0));
    always_ff @(posedge clk) begin
        tx_want    <= !rst && ev_valid && (ev_kind == 2'd0) && blk_ready_q[ev_slot] && !tx_nowr && !tx_take;
        tx_want_ch <= !rst && ev_valid && (ev_kind == 2'd0) && blk_ready_q[ev_slot] && !tx_nowr && !tx_take && (ev_tx.plane != 2'd0);
    end
    assign tx_pop = tx_take;                                 // popped at take since 2026-11-08 (was at R_MIW: it kept the next block behind the adds)
    assign ev_pop = sb_start || (blk_take && nb_at_head) || tx_pop || (ev_valid && ev_taken);   // a taken block record at the head pops as a no-op
    logic [6:0]  ci, cj;                                   // generic pixel / coefficient counters (row, col)
    // The residual path starts on the event at the head as soon as it has finished the block before (K60-212, K60-218), and
    // then on the one behind it (K60-274 step t: xc_*, the path's next block; x_u says which). A block without coefficients is
    // passed. A palette block waits for its colour map read, as before, and is not passed: coefficients leave the store in the
    // order of the events. itx2d keeps two residuals. A block is dequantised at once but not transformed (x_hold) while two
    // finished ones are unread; a block 64 wide with more than (0, 0) takes the whole store: it, and the block after it, wait
    // until every residual ahead has been read. (The add reads its last run the clock after R_ADD_LAST. A transform started
    // there stores its first column many clocks later, but a lone (0, 0) does not: with two unread the wait lasts until a_buf turns.)
    logic ev_coded, ev_pal;
    assign ev_coded = ev_valid && (ev_kind == 2'd0) && !(ev_tx.skip || (ev_tx.nnz == 11'd0));
    assign ev_pal = !(bq[ev_slot].is_inter || bq[ev_slot].intrabc) && ((ev_tx.plane == 2'd0) ? (bq[ev_slot].pal_y != 4'd0) : (bq[ev_slot].pal_uv != 4'd0));
    tx_rec_t       xc_tx;
    logic [SW-1:0] xc_slot;
    logic          xc_v, xc_coded, xc_pal, x_pass, x_hold, x_h2;
    logic          t_off;
`ifndef SYNTHESIS
    initial t_off = $test$plusargs("t_off");                 // the clocks of before, to tell whose a wrong picture is
`else
    assign t_off = 1'b0;
`endif
    assign xc_tx    = x_u[0] ? n2_tx : ev_tx;
    assign xc_slot  = x_u[0] ? n2_slot : ev_slot;
    assign xc_v     = (x_u == 2'd0) ? (ev_valid && (ev_kind == 2'd0)) : (x_u == 2'd1) && n2_valid && !t_off;
    assign xc_coded = !(xc_tx.skip || (xc_tx.nnz == 11'd0));
    assign xc_pal   = !(bq[xc_slot].is_inter || bq[xc_slot].intrabc) && ((xc_tx.plane == 2'd0) ? (bq[xc_slot].pal_y != 4'd0) : (bq[xc_slot].pal_uv != 4'd0));
    assign x_pass   = xc_v && !xc_coded;
    // The loader's next block (c_*): the event at the head, or, with that one loaded and not taken, the one after it. Ahead of its
    // take a block is loaded only behind blocks that went through the loader too (t_ld; the head, if it is loaded, did). Across a
    // superblock's start it cannot be: that event is then the head, or n2 is not valid.
    assign ev_intra = !(bq[ev_slot].is_inter || bq[ev_slot].intrabc) && !ev_pal;
    logic [SW-1:0] c_slot;
    logic          c_v, c_intra, c_small, ld_small;
    assign c_tx = (ld_u != 2'd0) ? n2_tx : ev_tx;
    assign c_slot = (ld_u != 2'd0) ? n2_slot : ev_slot;
    assign c_v = (ld_u == 2'd0) ? (ev_valid && (ev_kind == 2'd0) && t_ld && (rs != R_IDLE)) : ((ld_u == 2'd1) && n2_valid);
    assign c_intra = !(bq[c_slot].is_inter || bq[c_slot].intrabc) && ((c_tx.plane == 2'd0) ? (bq[c_slot].pal_y == 4'd0) : (bq[c_slot].pal_uv == 4'd0));
    assign c_small = (tx_width(c_tx.txsz) <= 7'd16) && (tx_height(c_tx.txsz) <= 7'd16);
    assign ld_small = ld_ii_go ? (tx_width(ii_txsz) <= 7'd16) && (tx_height(ii_txsz) <= 7'd16) : c_small;
    assign ld_ii_go = (rs == R_IDLE) && ii_req && !tx_take;
    assign ld_take = tx_take && ev_intra && (ld_u == 2'd0);                  // a block taken that is not loaded yet
    assign ld_free = (lst == L_IDLE) || (ld_done && !w_v);
    assign ld_can = ld_free && !s_busy[!ld_set] && c_v && blk_ready_q[c_slot] && c_intra && c_drained && c_small && !(tx_take && ld_u == 2'd0) && (!fin_on || fin_last);
    assign ld_beg = ld_can || ld_take || ld_ii_go;
    assign ld_nset = !ld_set && ld_small;                                   // the other set, if the block fits set 1; a larger one starts when the blocks before are done
    assign x_free  = (xs == X_IDLE) || ((xs == X_W) && itx_done);
    assign x_go_ev = x_free && xc_v && xc_coded && !xc_pal && !x_owed;
    assign x_go_t  = x_owed && (rs == R_PAL_LAST);
    assign x_done_nx = x_done_n + 2'(itx_done) - 2'(rs == R_ADD_LAST || dir_last);
    assign x_both  = (xt.txsz == 5'd4 || xt.txsz == 5'd12 || xt.txsz == 5'd18)        // TX_64X64, 64X32, 64X16
                     && !((xt.nnz == 11'd1) && x_pos0 && (xt.txtype == 4'd0));
    // the oldest finished residual is t's, or the ending block's and the next one t's: blocks finish in the order they are added
    assign x_rdy   = (o_res ? x_done_n[1] : (x_done_n != 2'd0)) || itx_done;
    // Intra blocks (K60-274): the residual is added to the prediction as it leaves the predictor or CfL, so the block is
    // written once and not read back (t_dir). That needs the residual to be there as the predictor or CfL starts (dir_ok).
    // If it is late, two ways are left: wait for it, or predict beside the transform, write the prediction as it is and have
    // R_ADD read it back (t_rb). Waiting costs what is left of the residual's time, reading back the add's clocks: a block
    // waits if the residual comes sooner (x_soon). A small block that meets an idle reconstruction is read back (its
    // residual was started at its take; waiting would cost up to 72 clocks), a large one waits (an add of 64x64: 256 clocks).
    // Blocks predicted into the picture otherwise (motion compensation, block copy, palette) always go through R_ADD:
    // straight from R_SETUP when their residual is there. (In these states x_rdy is t's own residual: a block with
    // coefficients is started at its take at the latest, a palette block's when its colour map has been read.)
    assign dir_ov   = ((rs == R_IP_W || o_end) && ip_ov) || (rs == R_CFL_W && cl_ov);
    assign dir_last = o_end ? o_res && ip_done : t_dir && !tx_none && ((rs == R_IP_W && ip_done && !is_cfl) || (rs == R_CFL_W && cl_done));
    assign dir_ok   = tx_none || x_rdy;
    // What is left of the residual's time. From its start to itx_done a block takes at most
    //   its coefficients (one popped a clock) + 5 (xs: two clocks until the last one is through, X_DQ_LAST, X_DQ_LAST2, the start register)
    //   + min(height, 32) + levels + 2 (itx2d's row pass: a row a clock, the engine's levels, the end of the pass)
    //   + 1 (S_GSZ) + width + levels + 1 (the column pass; done rises in the clock before its last store),
    // levels as in itx_unr: 2, 5, 7, 8, 10 at most for 4, 8, 16, 32, 64 (DCT 2, 4, 6, 8, 10, ADST8 5, ADST16 7; itx_row counts as
    // one). x_left counts down from the coefficients, the rest is in the block's threshold. Rows without a coefficient and the
    // two shortcuts make it shorter. That is known when the transform starts, and x_left is corrected in the clock after
    // (x_less, x_dc): a block of (0, 0) alone is always worth waiting for from then on (no threshold is below -43).
    // It decides about clocks only: a block that waits waits until x_rdy.
    logic        x_corr, x_dc;
    logic [6:0]  x_less;
    logic signed [11:0] x_left, t_thr;
    logic        x_soon;
    function automatic logic signed [11:0] itx_k(input logic [4:0] z);       // the bound without the coefficients
        logic [6:0] zw, zh;
        zw = tx_width(z); zh = tx_height(z);
        itx_k = 12'sd9 + $signed(12'(zw)) + $signed(12'(zh[6] ? 7'd32 : zh)) + itx_lv(zw) + itx_lv(zh);
    endfunction
    function automatic logic signed [11:0] itx_lv(input logic [6:0] n);
        itx_lv = n[6] ? 12'sd10 : n[5] ? 12'sd8 : n[4] ? 12'sd7 : n[3] ? 12'sd5 : 12'sd2;
    endfunction
    function automatic logic signed [11:0] rb_thr(input logic [4:0] z);      // the add's clocks + 3, less that bound
        logic [6:0] zw, zh;
        zw = tx_width(z); zh = tx_height(z);
        rb_thr = $signed(12'(zw[6] ? {zh, 2'b00} : zw[5] ? {1'b0, zh, 1'b0} : {2'b00, zh})) + 12'sd3 - itx_k(z);
    endfunction
    // simulation: +rb_any lets one block in eight that should wait be read back, a clock drawn at random. The wait rule is about clocks only, so
    // the picture must be the same; without this no suite has a residual that comes one clock behind the decision (K60-274)
    logic        rb_any;
`ifndef SYNTHESIS
    logic        rb_on; initial begin rb_on = $test$plusargs("rb_any"); rb_any = 1'b0; end
    always @(posedge clk) rb_any <= rb_on && ($urandom_range(7) == 0);
`else
    assign rb_any = 1'b0;
`endif
    logic        x_stall;                                    // the transform waits until a residual before it has been read: the time stands
    assign x_hold  =
`ifndef SYNTHESIS
        (rc_fault == 2) ? 1'b0 :
`endif
        (x_both || x_both_q) ? (x_done_nx != 2'd0) : (x_done_n[1] && !dir_last) || x_h2;
    assign x_stall = (xs == X_DQ_LAST2) && x_hold;
    // In the clock of the correction (x_corr) x_left is still the old bound: nobody decides on it, the choice comes a clock later.
    assign x_soon = (x_left <= t_thr) || x_corr;
    assign dir_go = dir_ok || !x_soon || rb_any;                       // CfL's start: t's threshold
    logic signed [11:0] l_thr;                               // the predictor's start: the threshold of the block that starts next
    assign f_set = w_v ? w_set : ld_set;
    assign l_thr = ps[f_set].thr;
    logic        dir_go_l;
    assign dir_go_l = dir_ok || !((x_left <= l_thr) || x_corr) || rb_any;
    rst_t rs_add;
    assign rs_add = (!tx_none && x_rdy) ? R_ADD : R_RESID;
    logic [8:0]  ek, n_edges;                              // edge entry counter: 0 .. n_edges (the corner)
    logic        ep_valid, ep_const;                       // edge pipeline register
    // above-row groups: entries 0 .. w+h-1 are gathered 4 per read (aligned at t.x); entries past AboveRow's last
    // available sample (above_lim) replicate it, which may lie in an earlier group (last_above)
    logic        ep_grp, ep_rep;                           // landing is a group of the above row; the group is one sample four times
    logic        ep_l4, ep2_l4;                            // landing is a group of the left column (K60-274 step b)
    logic [PXW-1:0] ep_xb;                                    // x of the group's first sample
    logic [PW-1:0] last_above;
    logic [PW-1:0] e_rd;                                     // an edge read's answer: the frame memory's, or the unfiltered
    logic [4*PW-1:0] e_rd4;                                    // last-line copy's for the line above a superblock row
    assign e_rd  = el_sel ? el_rdata  : fb_rdata;
    assign e_rd4 = el_sel ? el_rdata4 : fb_rdata4;
    logic [8:0]  n_above;                                  // above entries, n_edges - n_above left ones: registered in R_SETUP
    logic [1:0]  ep_side; logic [7:0] ep_idx; logic [PW-1:0] ep_val;
    logic        ep2_valid, ep2_const, ep2_grp, ep2_rep;   // the edge pipeline's second stage: the read lands two cycles after
    logic [PXW-1:0] ep2_xb; logic [1:0] ep2_side; logic [7:0] ep2_idx; logic [PW-1:0] ep2_val;   // its issue (2026-10-31)
    assign dir_wait = (!dir_go_l && rs == R_EDGE && (w_v || ld_done) && !is_cfl) || (!dir_go && rs == R_CFL_L && cl_end && !cq_v && !cq2_v);   // counted as R_RESID
    logic        px_valid;                                 // generic 1-deep read pipeline
    logic [6:0]  px_i, px_j;
    logic        p_valid;                                  // dequant / add pipelines: previous position issued
    logic [6:0]  pci;
    logic        d_valid;                                  // dequant pipeline of the residual FSM: previous position issued
    logic [6:0]  dci, dcj;
    logic        p2_valid; logic [6:0] p2ci;               // the add pipeline's extra stage (two-cycle read)
    // The residual add walks a transform block's rows in aligned runs of 16 picture samples (K60-139): aro is the
    // run's first sample minus the block's (a multiple of 4 from -12; aro0 for the row's first run), p_ro / p2_ro
    // the same for the runs in the pipeline. Until 2026-12-01 it walked groups of 4 (cj), 4 samples a clock.
    logic signed [7:0] aro, aro0, p_ro, p2_ro;
    assign aro0 = 8'sd0 - $signed({4'b0000, t.x[3:0]});
    // dequant visits the block's non-zero coefficients only (K60-201): its xt.nnz entries of the engine's coefficient
    // store, popped one a clock (registered read) -> position -> quantiser-matrix read -> dequant -> itx coefficient
    // write at that position. The transform engine's array is cleared per block (itx_clr, beside its first pop), so positions
    // never written are zero. (Until then: the scan index 0 .. eob - 1 through a scan ROM here, each position read
    // from coef_rd's positional slots, a clock for every zero.)
    logic [10:0] dq_n;                                     // entries popped so far
    logic        sd_valid;                                 // an entry was popped last cycle (it is on cq_data now)
    logic [6:0]  sc_ci, sc_cj;                             // its coefficient row / column
    logic signed [20:0] pq;                                // its value, beside pci
    assign cq_pop = (xs == X_DQ) && (dq_n < xt.nnz);
    always_comb begin
        sc_ci = 7'(cq_data[30:21] >> xw_cl2);
        sc_cj = 7'(cq_data[30:21] & ((10'd1 << xw_cl2) - 10'd1));
    end
    logic [PW-1:0] mid_m1, mid_p1, mid;
    assign mid = PW'(13'd1 << (hdr.bit_depth - 4'd1));
    assign mid_m1 = mid - PW'(1);
    assign mid_p1 = mid + PW'(1);
    assign pix_max = PW'((13'd1 << hdr.bit_depth) - 13'd1);

    // edge entry k -> (side, idx, is_const, const value, read coordinates)
    logic        e_const;
    logic        e_l4, e_col;                              // four entries of the left column: read as a column, or one sample (a constant) four times
    logic [1:0]  e_side;
    logic [7:0]  e_idx;
    logic [PW-1:0] e_val;
    logic [PXW-1:0] e_rx, e_ry;
    always_comb begin
        e_l4 = 1'b0; e_col = 1'b0;
        e_const = 1'b0; e_side = 2'd0; e_idx = 8'd0; e_val = '0; e_rx = lt.x; e_ry = lt.y;
        if (ek < n_above) begin
            e_side = 2'd0; e_idx = 8'(ek);
            if (have_a) begin
                e_rx = (lt.x + PXW'(ek) > above_lim_r) ? above_lim_r : lt.x + PXW'(ek); e_ry = lt.y - PXW'(1);
            end else if (have_l) begin
                e_rx = lt.x - PXW'(1); e_ry = lt.y;
            end else begin e_const = 1'b1; e_val = mid_m1; end
        end else if (ek < n_edges) begin
            e_side = 2'd1; e_idx = 8'(ek - n_above); e_l4 = 1'b1;
            if (have_l) begin                                // past the last available sample: that one
                e_col = !(lt.y + PXW'(e_idx) > left_lim_r);
                e_rx = lt.x - PXW'(1); e_ry = e_col ? lt.y + PXW'(e_idx) : left_lim_r;
            end else if (have_a) begin
                e_rx = lt.x; e_ry = lt.y - PXW'(1);
            end else begin e_const = 1'b1; e_val = mid_p1; end
        end else begin
            e_side = 2'd2; e_idx = 8'd0;
            if (have_a && have_l) begin e_rx = lt.x - PXW'(1); e_ry = lt.y - PXW'(1); end
            else if (have_a) begin e_rx = lt.x; e_ry = lt.y - PXW'(1); end
            else if (have_l) begin e_rx = lt.x - PXW'(1); e_ry = lt.y; end
            else begin e_const = 1'b1; e_val = mid; end
        end
    end
    // the read of entry ek, and whether it needs a sample that is not written yet. ld_o: blocks that went through the loader and are not
    // written whole, lt the youngest of them; g_q: the ones before lt, the oldest first. land counts the rows written of the oldest
    // (blocks are written in order), a row of clock w being read from w + 1 on; of the one after it nothing is written.
    typedef struct packed {logic [1:0] pl; logic [PXW-1:0] x, y; logic [6:0] w, h;} geo_t;
    logic [PXW-1:0] ld_rx, ld_ry;
    logic [6:0]  land;
    logic [1:0]  ld_o, ld_o1;
    logic        l_end;                                      // the last run of the oldest one is written in this clock
    geo_t        g_q [2];
    logic        dep_t, dep_a;                               // on the oldest one, on the one after it
    assign ld_o1 = ld_o - 2'(l_end);
    function automatic logic in_geo(input geo_t g, input logic [1:0] pl, input logic [PXW-1:0] x, input logic [PXW-1:0] y);
        logic [PXW-1:0] dx, dy;
        dx = {2'b00, x[PXW-1:2]} - {2'b00, g.x[PXW-1:2]}; dy = y - g.y;
        in_geo = (pl == g.pl) && (dx < PXW'(g.w[6:2])) && (dy < PXW'(g.h));
    endfunction
    always_comb begin
        ld_rd = 1'b0; ld_rx = e_rx; ld_ry = e_ry;
        if (lst == L_RUN) begin
            if (ek < n_above) begin                          // above row: one aligned group of 4 a read
                ld_rd = have_a_r || have_l_r;
                ld_rx = have_a_r ? lt.x + PXW'(ek) : lt.x - PXW'(1); ld_ry = have_a_r ? lt.y - PXW'(1) : lt.y;
            end else ld_rd = (ek <= n_edges) && !e_const;
        end
        dep_t = (ld_o >= 2'd2) && in_geo(g_q[0], lt.plane, ld_rx, ld_ry) && (PXW'((ld_ry | PXW'({2{e_col}})) - g_q[0].y) >= PXW'(land));
        dep_a = (ld_o == 2'd3) && in_geo(g_q[1], lt.plane, ld_rx, ld_ry);
        ld_dep = ld_rd && (dep_t || dep_a);
`ifndef SYNTHESIS
        if (rc_fault == 1) ld_dep = 1'b0;
`endif
    end
    // another reader has the port: CfL's luma, a block copy, a blend
    assign ld_port = (rs == R_CFL_L && !cl_end) || (rs == R_ADD) || ff_fb_re || ob_rd_v;
    assign ld_go   = (lst == L_RUN) && (ek <= n_edges) && !ld_port && !ld_dep;
    assign ld_done = (lst == L_RUN) && (ek > n_edges) && !ep_valid && !ep2_valid;      // the last edge write has landed
    assign t_intra = ii_run || (!bt.intrabc && !bt.is_inter && !is_pal);
    assign p_start = (w_v || ld_done) && ((rs == R_SETUP && t_intra) || rs == R_EDGE) && (is_cfl || dir_go_l);

    // dequant datapath, two stages behind the qm read: pq (the entry's value, registered beside its position) and
    // qm_data are valid for the position issued the cycle before; stage 1 forms the effective quantiser (qm multiply)
    // and registers it with the coefficient and position, stage 2 multiplies, shifts, clamps and writes the itx bank.
    // (In one cycle the two chained
    // multiplies into the bank RAM were the decoder's worst path, -3.8 ns at 100 MHz.)
    // Stage 3 (2026-11-17): the product is registered (dq_full_r, the multiplier's own output register) and the
    // absolute value, shift, clamp and the bank write follow the clock after; q_eff_r -> the 40-bit multiply -> clamp ->
    // the transform engine's write vector was 18 levels and 249 near-critical endpoints of the routed 100 MHz image.
    // R_DQ_LAST2 is the extra clock the last coefficient needs to land.
    logic        dq_v3;
    logic [6:0]  dq_ci3, dq_cj3;
    logic signed [37:0] dq_full_r;
    logic [15:0] q_eff, q_eff_r;                            // at most 7312 (the table's last entry at 10 bits) x 255 / 32
    logic signed [20:0] q_data_r;
    logic        dq_v2;                                     // stage 2 holds a coefficient to write
    logic [6:0]  dq_ci2, dq_cj2;
    logic signed [37:0] dq_full;
    logic signed [TW-1:0] dq_out;
    always_comb begin
        begin
            logic [12:0] qv;
            logic [20:0] prod;
            qv = (dci == 7'd0 && dcj == 7'd0) ? dc_q_r : ac_q_r;  // dequant of the position issued last cycle
            prod = 21'(qv) * 21'(qm_data);
            q_eff = use_qm_r ? 16'((prod + 21'd16) >> 5) : 16'(qv);
        end
        dq_full = 38'(q_data_r) * 38'(signed'({1'b0, q_eff_r}));
        dq_out = dq_clip(dq_full_r, dq_shift, pix_max[PW-1]);     // (|x| & 0xFFFFFF) >> dq_shift with the sign of x, clipped to 8 + BitDepth bits
    end
    // The transform block's quantisers are registered (K60-183): dc_q / ac_q follow from the block's record and the
    // tile's header through the segment's quantiser index, two clamps and the 256-entry tables, and stood in front
    // of the quantiser-matrix multiply in every dequant clock (2.86 ns in the decoder to q_eff_r). They are constant
    // over the transform block, which is latched (xt, x_qidx, x_seg) two clocks before its first coefficient is
    // dequantised (the pop, its read, its position), so a register loaded every clock holds them by then.
    // And so is the block's place in the quantiser matrices (K60-317): in the clock of the address the coefficient comes out of its queue, through the
    // engine select, and only the position is its own. One register is enough however small the blocks are: a coefficient's address is used in X_DQ
    // (sd_valid), the next block starts from X_IDLE or the end of X_W, and X_DQ_LAST and X_DQ_LAST2 lie between; a block without coefficients (x_pass)
    // leaves xt alone. The next block's first address is used in its second clock of X_DQ, when the register has taken what xt holds since the first.
    logic [16:0] qm_base, qm_base_r;
    assign qm_base = qm_lvl_base(qm_lvl) + ((xt.plane != 2'd0) ? 17'(QM_PLANE_STRIDE) : 17'd0) + 17'(qm_offset(xt.txsz));
`ifndef SYNTHESIS
    logic [16:0] qm_addr_q;                                   // the word in qm_data
    logic        x_once;                                      // a residual was started since the reset
    logic [16:0] qm_base_q; int qm_fault; initial if (!$value$plusargs("qm_fault=%d", qm_fault)) qm_fault = 0;    // planted: the base a clock late, so a block's first coefficient has the last block's
`endif
    always_ff @(posedge clk) begin
        dc_q_r <= dc_q; ac_q_r <= ac_q; use_qm_r <= use_qm; qm_base_r <= qm_base;
`ifndef SYNTHESIS
        qm_addr_q <= qm_addr;
        qm_base_q <= qm_base; if (qm_fault != 0) qm_base_r <= qm_base_q;
        if (!rst && sd_valid && xs == X_DQ && use_qm && qm_fault < 2 && qm_addr != qm_base + (17'(sc_ci) << xw_cl2) + 17'(sc_cj))
            $fatal(1, "recon_top: the quantiser matrix is read at %0d, the coefficient at %0d, %0d of the block needs %0d", qm_addr, sc_ci, sc_cj, qm_base + (17'(sc_ci) << xw_cl2) + 17'(sc_cj));
        if (rst) x_once <= 1'b0; else if (x_go_ev || x_go_t) x_once <= 1'b1;      // sd_valid has no reset: before the first start after one it may be anything, and the start clears it
        if (!rst && (x_go_ev || x_go_t) && ((sd_valid && x_once) || d_valid || dq_v2 || dq_v3)) $fatal(1, "recon_top: a residual starts with a coefficient of the one before still at the dequantiser");
        if (!rst && d_valid && (xs == X_DQ || xs == X_DQ_LAST) && use_qm_r && 32'(qm_addr_q) >= 30 * QM_PLANE_STRIDE) $fatal(1, "recon_top: qm_rom was read at %0d, past its end", qm_addr_q);     // K60-303
        if (!rst && d_valid && (xs == X_DQ || xs == X_DQ_LAST) && {dc_q_r, ac_q_r, use_qm_r} !== {dc_q, ac_q, use_qm})
            $fatal(1, "recon_top: the registered quantisers (%0d, %0d, qm %b) are not the transform block's (%0d, %0d, qm %b)", dc_q_r, ac_q_r, use_qm_r, dc_q, ac_q, use_qm);
`endif
    end
    always_ff @(posedge clk) begin                            // dequant stage 1 -> 2
        dq_v2 <= d_valid && (xs == X_DQ || xs == X_DQ_LAST) && !rst;
        dq_ci2 <= dci; dq_cj2 <= dcj; q_eff_r <= q_eff; q_data_r <= pq;
        dq_v3 <= dq_v2 && !rst; dq_ci3 <= dq_ci2; dq_cj3 <= dq_cj2; dq_full_r <= dq_full;
    end
    // recon add datapath: residual columns cj .. cj+3 of row ci map to the aligned picture group starting at
    // row ci and the run at offset aro are being read, (pci, p_ro) is the run being added and written; a horizontally
    // flipped transform is mirrored inside itx2d's residual port (res_flip), so the picture is walked left to right
    logic [6:0]  add_yy;
    // The written group's picture position, registered with pci: the flip arithmetic and the block offset
    // then sit a cycle ahead of the frame memory's write address (31 logic levels from the transform-size register
    // to the UltraRAM address pin was the core build's worst clock-crossing path at 100 MHz).
    logic [FBX-1:0] padd_x_r;
    logic [FBY-1:0] padd_y_r;
    logic [FBX-1:0] p2add_x_r; logic [FBY-1:0] p2add_y_r;
    // The sum is registered too and written the cycle after: the residual read out of the transform engine's
    // banks, the add, the clamp and the frame memory's write-port mux and capture were one path (0.00 ns at 80 MHz,
    // 2026-10-18). Groups of a block are each written once and read (for the prediction) before their own add, so
    // the later landing changes nothing; R_ADD_LAST .. R_ADD_LAST4 drain the last write.
    // Stages: R_ADD issues the read of row ci, run aro -> p: (pci, p_ro) issued -> p2: res_row / res_off out,
    // prediction fb_rdata16 in -> q: prediction held in fb16_q, residual res_data16 / res_be16 in, sum -> a: add_r
    // written with abe_r (the samples of the run that lie inside the block).
    logic           q_valid;
    logic [16*PW-1:0]   fb16_q;
    logic [FBX-1:0] qadd_x_r;
    logic [FBY-1:0] qadd_y_r;
    logic           a_valid;
    logic [16*PW-1:0]   add_r;
    logic [15:0]    abe_r;
    logic [FBX-1:0] aadd_x_r;
    logic [FBY-1:0] aadd_y_r;
    logic [PXW-1:0] ip_wx, cl_wx;                             // the picture x of the predictor's group, of CfL's
    assign ip_wx = o.x + PXW'(ip_ox);
    assign cl_wx = o.x + PXW'(cl_ox);
    // K60-274: a run of an intra block enters at q beside its residual: dir_ov -> res_row / res_off out, q: the prediction in
    // fb16_q, residual in, sum -> a: written. q_be are its samples; without coefficients the residual is masked (q_zero).
    logic           q_dir, q_zero;
    logic           q_eol, q_end, a_eol, a_end;              // the run ends a row, the block (for the loader: K60-274)
    assign l_end = a_valid && a_end;
    logic [3:0]     dir_lp;                                  // the lane of a row's last sample in its last run
    logic           add_eol;                                 // the run read back is the last of its row
    assign add_eol = (p2_ro + 8'sd16 >= $signed({1'b0, tw_px}));
    assign dir_lp = (o.tw >= 7'd16) ? 4'd15 : 4'(o.x[3:0] + 4'(o.tw) - 4'd1);
    logic [15:0]    q_be;
    logic [1:0]     qadd_pl_r;
    logic [5:0]     dir_y;                                   // the run's row in the block
    logic [PXW-1:0] dir_x;                                   // the picture x of its first sample
    assign dir_y = (rs == R_CFL_W) ? 6'(cl_oy) : ip_oy;
    assign dir_x = (rs == R_CFL_W) ? cl_wx : ip_wx;
    logic [1:0]     aadd_pl_r;                              // the last run is written when t may hold the next block
    assign add_yy = flip_ud ? 7'(th_px - 7'd1 - ci) : ci;
    logic [16*PW-1:0] add_out16;
    always_comb begin
        for (int m = 0; m < 16; m++) add_out16[m*PW +: PW] = add_clip(fb16_q[m*PW +: PW], res_data16[m * TW +: TW] & {TW{!q_zero}}, pix_max[PW-1]);
    end
`ifndef SYNTHESIS
    initial if (TW != RESW) $fatal(1, "recon_top: a residual of %0d bits, px_pkg::add_clip takes %0d", TW, RESW);
    always_ff @(posedge clk) if (!rst && (q_valid || dq_v3) && pix_max != PW'(255) && pix_max != PW'(1023)) $fatal(1, "recon_top: the largest sample is %0d", pix_max);
`endif
    always_ff @(posedge clk) begin                            // residual stage: the prediction group read last cycle waits
        p2_valid <= p_valid && !rst;  // the prediction read lands two cycles after the
        p2add_x_r <= padd_x_r; p2add_y_r <= padd_y_r; p2ci <= pci; p2_ro <= p_ro;   // issue (2026-10-31): one more stage, res_row from p2
        q_valid <= (p2_valid || dir_ov) && !rst;   // for the residual (itx2d answers a cycle
        fb16_q <= fb_rdata16; qadd_x_r <= p2add_x_r; qadd_y_r <= p2add_y_r;   // after res_row since 2026-10-26)
        q_eol <= (dir_ov && o.dir && ((rs == R_CFL_W) ? cl_be16[dir_lp] && 3'(cl_ox[4]) == 3'((o.tw - 7'd1) >> 4) : ip_be16[dir_lp] && 3'(ip_ox[5:4]) == 3'((o.tw - 7'd1) >> 4)))
                 || (p2_valid && t_rb && !flip_ud && add_eol);   // a row of t is written for good: with its residual (from below upwards: only the end counts)
        q_end <= (dir_ov && o.dir && ((rs == R_CFL_W) ? cl_done : ip_done)) || (p2_valid && t_rb && add_eol && (p2ci == th_px - 7'd1));
        q_dir <= dir_ov; q_zero <= dir_ov && !(o.dir && !o.none); q_be <= (rs == R_CFL_W) ? cl_be16 : ip_be16; qadd_pl_r <= o.plane;
        if (dir_ov) begin
            fb16_q <= (rs == R_CFL_W) ? cl_pix16 : ip_pix16;
            qadd_x_r <= FBX'({dir_x[PXW-1:4], 4'd0}); qadd_y_r <= FBY'(o.y + PXW'(dir_y));
        end
    end
    always_ff @(posedge clk) begin                            // add stage: the sum, written the cycle after
        a_valid <= q_valid && !rst; a_eol <= q_eol && !rst; a_end <= q_end && !rst;
        add_r <= add_out16; abe_r <= q_dir ? q_be : res_be16; aadd_x_r <= qadd_x_r; aadd_y_r <= qadd_y_r; aadd_pl_r <= qadd_pl_r;
    end

    // the luma row of chroma row ci: the last available row (pair) again below the available luma (the spec's
    // Min(lumaY, MaxLumaH - (1 << subY)))
    logic [6:0] cl_ly, cl_ly_lim;
    always_comb begin
        cl_ly_lim = l_av_h - (7'd1 << sub_y);
        cl_ly = 7'(ci << sub_y);
        if (cl_ly > cl_ly_lim) cl_ly = cl_ly_lim;
    end
`ifndef SYNTHESIS
    // the predictor's group lies in one run of 16: a block narrower than 16 sits at a multiple of its width
    always_ff @(posedge clk)
        if (!rst && dir_ov && ip_ov && (ip_be16 == 16'd0 || (ip_be16[15] && ip_be16[0] && ip_be16 != 16'hFFFF)
                                              || 32'(ip_wx[3:0]) + 32'($countones(ip_be16)) > 32'd16 || !ip_be16[ip_wx[3:0]]))
            $fatal(1, "recon_top: intra group at x %0d (block x %0d, w %0d) does not fit its run of 16: be %h", ip_wx, o.x, o.tw, ip_be16);
`endif
`ifndef SYNTHESIS
    // K60-274: which way the intra blocks with a residual go, by prediction kind, and in which clock the residual came
    // (dec_top's and dec_host's logs; the suites must have seen both ways of every kind that has them)
    int ch_n [2][8][2]; int ch_at [2][5]; logic x_dn_q, x_dn_qq;
    initial begin ch_n = '{default: 0}; ch_at = '{default: 0}; end
    always @(posedge clk) begin                               // not always_ff: the counts run on over resets (until 2026-12-29 the lines spoke of a run's last stream only)
        x_dn_q <= itx_done && !rst; x_dn_qq <= x_dn_q && !rst;
        if (!rst) begin
            if (((ip_start && !is_cfl) || cl_start) && !ii_run && !tx_none) begin      // the clock after the decision
                automatic int k = is_cfl ? 6 : (t.plane == 2'd0 && bt.use_fi) ? 7 : (mode == 4'd0) ? 0 : (mode == 4'd1 || mode == 4'd2) ? ((((t.plane == 2'd0) ? bt.angle_y : bt.angle_uv) == 3'sd0) ? 1 : 2)
                                  : (mode <= 4'd8) ? 3 : (mode <= 4'd11) ? 4 : 5;
                ch_n[hdr.bit_depth != 4'd8][k][t_rb] <= ch_n[hdr.bit_depth != 4'd8][k][t_rb] + 1;
                // the residual: there two clocks or more before the decision, one before, in its clock, one after, later
                ch_at[t_rb][t_rb ? (itx_done ? 3 : 4) : x_dn_q ? 2 : (x_dn_qq ? 1 : 0)] <= ch_at[t_rb][t_rb ? (itx_done ? 3 : 4) : x_dn_q ? 2 : (x_dn_qq ? 1 : 0)] + 1;
                if (t_dir == t_rb) $fatal(1, "recon_top: an intra block with a residual goes both ways or none (added on the way %b, read back %b)", t_dir, t_rb);
            end
            if (rs == R_ADD && !p_valid && t_dir) $fatal(1, "recon_top: a block is read back whose residual is added on the way");
        end
    end
    final begin
        for (int d = 0; d < 2; d++) if (ch_n[d][0][0] + ch_n[d][1][0] + ch_n[d][2][0] + ch_n[d][3][0] + ch_n[d][4][0] + ch_n[d][5][0] + ch_n[d][2][1] + ch_n[d][3][1] + ch_n[d][4][1] + ch_n[d][5][1] + ch_n[d][0][1] + ch_n[d][1][1] + ch_n[d][6][0] + ch_n[d][6][1] != 0)
            $display("[rc] residual added on the way / read back, %s bit: dc %0d/%0d vh %0d/%0d vh+angle %0d/%0d dir %0d/%0d smooth %0d/%0d paeth %0d/%0d fi %0d/%0d cfl %0d/%0d", (d == 0) ? "8" : "10-12",
                     ch_n[d][0][0], ch_n[d][0][1], ch_n[d][1][0], ch_n[d][1][1], ch_n[d][2][0], ch_n[d][2][1], ch_n[d][3][0], ch_n[d][3][1], ch_n[d][4][0], ch_n[d][4][1], ch_n[d][5][0], ch_n[d][5][1], ch_n[d][7][0], ch_n[d][7][1], ch_n[d][6][0], ch_n[d][6][1]);
        if (ch_at[0][0] + ch_at[0][1] + ch_at[0][2] + ch_at[1][3] + ch_at[1][4] != 0)
            $display("[rc] predictions by their residual's clock against the decision: before %0d, -1 %0d, 0 %0d, +1 %0d, later %0d", ch_at[0][0], ch_at[0][1], ch_at[0][2], ch_at[1][3], ch_at[1][4]);
    end
    // K60-212: a block leaves with its bookkeeping done and the add pipeline at its last stage, and its residual read
    always_ff @(posedge clk) if (!rst && tx_take) begin
        if (mi_pend || (fin_on && !fin_l && !fin_last)) $fatal(1, "recon_top: a transform block taken over the bookkeeping of the one before (fin %b row %0d, mi %b)", fin_on, fy, mi_pend);
        if (ev_coded && (x_u == 2'd0) && !x_go_ev && !ev_pal) $fatal(1, "recon_top: a transform block with coefficients taken and its residual not started (xs %0d)", xs);
        if (p_valid || p2_valid) $fatal(1, "recon_top: a transform block taken with a run of the one before still unread");
    end
    // K60-274, clocks only: a residual comes within its bound
    int ck_dn; logic ck_dc;                                  // clocks since the transform's start; it is a lone (0, 0)
    int ck_sl, ck_sn, ck_ss; logic [4:0] ck_sz; logic [3:0] ck_ty;   // how far the bound was above the residual's end: most, blocks, sum
    final if (ck_sn != 0) $display("[rc] residual's bound above its end: mean %0d.%0d clocks over %0d blocks, most %0d (size %0d, type %0d)", ck_ss / ck_sn, (10 * ck_ss / ck_sn) % 10, ck_sn, ck_sl, ck_sz, ck_ty);
    int ch_wt, ch_wn;                                        // clocks blocks waited for a late residual, and blocks
    always_ff @(posedge clk) if (rst) begin ch_wt <= 0; ch_wn <= 0; end else begin
        if (x_corr && (x_go_ev || x_go_t)) $fatal(1, "recon_top: a residual starts in the clock the one before is corrected");
        ck_dn <= itx_start ? 0 : ck_dn + 1; if (itx_start) ck_dc <= itx_dc;
        if (p_start && !is_cfl && !dir_ok && x_corr && !rb_on) $fatal(1, "recon_top: performance check, the picture is not at risk: a block is read back on a bound that is being corrected");
        if (ITX_UNROLL != 0 && itx_done) begin
            if (ck_dc ? (ck_dn > 5) : (x_left + itx_k(xt.txsz) < 12'sd0))
                $fatal(1, "recon_top: performance check, the picture is not at risk: the residual of a block (size %0d, type %0d, %0d coefficients) took %0d clocks more than its bound", xt.txsz, xt.txtype, xt.nnz, ck_dc ? ck_dn - 5 : -int'(x_left + itx_k(xt.txsz)));
            // ... and not much later than it says: the bound counts the longest transform of the size, an identity has one level a pass
            if (!ck_dc && x_left + itx_k(xt.txsz) > itx_lv(tx_width(xt.txsz)) + itx_lv(tx_height(xt.txsz)) - 12'sd1)
                $fatal(1, "recon_top: performance check, the picture is not at risk: the residual of a block (size %0d, type %0d, %0d coefficients) came %0d clocks before its bound", xt.txsz, xt.txtype, xt.nnz, int'(x_left + itx_k(xt.txsz)));
            if (!ck_dc && int'(x_left + itx_k(xt.txsz)) > ck_sl) begin ck_sl <= int'(x_left + itx_k(xt.txsz)); ck_sz <= xt.txsz; ck_ty <= xt.txtype; end
            if (!ck_dc) begin ck_sn <= ck_sn + 1; ck_ss <= ck_ss + int'(x_left + itx_k(xt.txsz)); end
        end
        ch_wt <= ch_wt + int'(dir_wait); ch_wn <= ch_wn + int'(dir_wait && perf_rs_q != 5'(R_RESID));
    end
    final if (ch_wn != 0) $display("[rc] waited for a late residual: %0d blocks, %0d clocks", ch_wn, ch_wt);
    // ... and an add runs on its own block's residual, finished and in a half no transform is writing
    tx_rec_t x_tag [2]; logic x_fin [2], x_wh [2];                   // the block whose residual a half holds or gets; it is finished; it has the whole store
    // Step n: whose samples the predictor hands over, noted apart from the rules above. Its start is 2 clocks after p_start, and so long
    // after it anything that leaves the predictor is still the block before.
    tx_rec_t a_tag; logic a_dir, a_set, a_v1; o_rec_t a_o;
    logic [FBY-1:0] a_y0, q_y0;
    assign o_chl = o_tail && (o.plane != 2'd0) && (t.plane == 2'd0);   // a chroma block ends beside a luma block (also for +mc_ahead)
    logic [2*MIW-1:0] nn_cb;
    int nn_n [2][3], nn_64, nn_ch, nn_cl, nn_lh, nn_bk, nn_rs, nn_t2;       // blocks taken 3 (2, 1) clocks before the end, by bit depth; the rare pairs; resets within
    always    @(posedge clk) begin                              // not always_ff: the counts run on over resets
        a_v1 <= ip_start && !rst;
        if (a_v1) begin a_tag <= t; a_dir <= t_dir; a_set <= p_run; a_o <= o_t; end
        q_y0 <= FBY'(o.y); a_y0 <= q_y0;
        if (rst) begin if (o_end) nn_rs <= nn_rs + 1; nn_t2 <= 0; end
        else begin
            nn_t2 <= o_end ? nn_t2 + 1 : 0;
            if (o_end && ip_done) nn_n[hdr.bit_depth != 4'd8][(nn_t2 > 2) ? 2 : nn_t2] <= nn_n[hdr.bit_depth != 4'd8][(nn_t2 > 2) ? 2 : nn_t2] + 1;
            if (o_go) begin
                if (tw_px == 7'd64 && ev_tx.txsz == 5'd0) nn_64 <= nn_64 + 1;
                if (t.plane == 2'd0 && ev_tx.plane != 2'd0) nn_ch <= nn_ch + 1;
                if (t.plane != 2'd0 && ev_tx.plane == 2'd0) nn_cl <= nn_cl + 1;
            end
            if (lb_mc_pf[3] && o_chl && !tx_quiet && !tx_want_ch && ach_n == 3'd0 && out_drained && !ach_head) nn_lh <= nn_lh + 1;
            if (o_open && !bk_ok && !tx_stop && ev_valid && ev_kind == 2'd0 && blk_ready_q[ev_slot] && (tx_nowr || tx_drained)) nn_bk <= nn_bk + 1;
            // no superblock, and so no tile, starts beside the end of a block (sb_start waits for R_IDLE, tile_engines changes the lane when !busy)
            nn_cb <= {hdr.mi_col_start, hdr.mi_col_end};
            if (sb_start && o_tail) $fatal(1, "recon_top: a superblock starts beside the end of a block");
            if (o_tail && nn_cb != {hdr.mi_col_start, hdr.mi_col_end}) $fatal(1, "recon_top: the tile columns change beside the end of a block");
            if (tx_take && o_end) $fatal(1, "recon_top: a block is taken while the one before the last still ends");
            if (o_go && (!ev_intra || is_cfl || ii_run || t_rb || !t_dir)) $fatal(1, "recon_top: a block is taken beside the end of one that does not allow it (next intra %b, cfl %b, inter-intra %b, read back %b)", ev_intra, is_cfl, ii_run, t_rb);
            if (o_end && nn_t2 > 2) $fatal(1, "recon_top: a block ends more than 3 clocks after the next one was taken");
            if (ip_ov && !dir_ov) $fatal(1, "recon_top: samples leave the predictor and nobody takes them (rs %0d)", rs);
            if (ip_ov && rs != R_CFL_W && o != a_o) $fatal(1, "recon_top: samples of the block at (%0d,%0d) plane %0d are added as the block's at (%0d,%0d) plane %0d", a_tag.x, a_tag.y, a_tag.plane, o.x, o.y, o.plane);
            if (cl_ov && o != o_t) $fatal(1, "recon_top: samples of CfL are added as another block's");
            if (ip_done && (ip_end != (a_tag == t && a_dir == t_dir && !o_end))) $fatal(1, "recon_top: the end of the block at (%0d,%0d) is taken for the end of the one at (%0d,%0d)", a_tag.x, a_tag.y, t.x, t.y);
            if (rs == R_IP_W && ip_end && a_tag != t) $fatal(1, "recon_top: a block ends with the samples of the one before");
            if (ip_rd_end && s_free != a_set) $fatal(1, "recon_top: the edges of the wrong block are given free (set %b)", s_free);
            if (p_start && !tx_none && !is_cfl && x_rdy && !itx_done && !(x_fin[a_buf ^ o_res] && x_tag[a_buf ^ o_res] == t)) $fatal(1, "recon_top: a prediction starts on a residual that is not finished (half %b)", a_buf ^ o_res);
            if (fb4c_we && a_valid && aadd_pl_r != 2'd0) $fatal(1, "recon_top: the chroma lane writes beside the residual add of a chroma block");
            if ((ld_can || ld_take) && ld_o1 == 2'd3) $fatal(1, "recon_top: a fourth block is loaded with three not written");
        end
    end
    initial begin nn_n = '{default: 0}; nn_64 = 0; nn_ch = 0; nn_cl = 0; nn_lh = 0; nn_bk = 0; nn_rs = 0; end
    final if (nn_n[0][0] + nn_n[0][1] + nn_n[0][2] + nn_n[1][0] + nn_n[1][1] + nn_n[1][2] != 0)
        $display("[rc] taken beside the end of the block before, 3/2/1 clocks: 8 bit %0d/%0d/%0d, 10-12 bit %0d/%0d/%0d; 4x4 after 64 wide %0d, chroma after luma %0d, luma after chroma %0d; motion compensation's chroma waiting for the ending block alone %0d clocks; the next block for the bookkeeping alone %0d clocks; %0d resets within",
                 nn_n[0][2], nn_n[0][1], nn_n[0][0], nn_n[1][2], nn_n[1][1], nn_n[1][0], nn_64, nn_ch, nn_cl, nn_lh, nn_bk, nn_rs);
    always_ff @(posedge clk) if (!rst) begin
        if (itx_start) begin x_tag[x_buf] <= xt; x_fin[x_buf] <= 1'b0; x_wh[x_buf] <= x_both_q; end else if (itx_done) x_fin[x_buf] <= 1'b1;   // at the start: the residual before it in this half may be read until then
        if (rs == R_ADD && ci == 7'd0 && !p_valid && (x_tag[a_buf] != t || x_done_n == 2'd0)) $fatal(1, "recon_top: the add starts on another block's residual (half %b, finished %0d)", a_buf, x_done_n);
        // the add's last run is read in R_ADD_LAST2 (p2_valid). A transform of the whole store, or behind one (x_wh), may start in that very clock: it clears vflat at its end and writes later (K60-274)
        if ((rs == R_ADD || rs == R_ADD_LAST || (p2_valid && !(itx_start && (x_both_q || x_wh[a_buf])))) && xs == X_W && (x_buf == a_buf || x_both_q || x_wh[a_buf])) $fatal(1, "recon_top: a transform writes the residual the add reads (half %b, whole store %b)", x_buf, x_both_q);
        if (dir_ov && !o.none && o.dir && (x_tag[a_buf] != ((rs == R_CFL_W) ? t : a_tag) || x_done_n == 2'd0)) $fatal(1, "recon_top: a prediction meets another block's residual (half %b, finished %0d)", a_buf, x_done_n);
        if (dir_ov && !o.none && o.dir && xs == X_W && (x_buf == a_buf || x_both_q || x_wh[a_buf])) $fatal(1, "recon_top: a transform writes the residual the prediction meets (half %b, whole store %b)", x_buf, x_both_q);
        if (dir_ov && (p_valid || p2_valid)) $fatal(1, "recon_top: a predicted run meets a run read back in the adder");
        if (itx_start && !x_both_q && (xt.txsz == 5'd4 || xt.txsz == 5'd12 || xt.txsz == 5'd18) && !u_itx.dc_ok)
            $fatal(1, "recon_top: a transform 64 wide started in half of the residual store");
        if (x_go_t && !x_free) $fatal(1, "recon_top: a palette block's residual started over another (xs %0d)", xs);
        if (x_owed && !is_pal) $fatal(1, "recon_top: a residual owed by a block that is not a palette block");
    end
    // Step t: the residual path's own list of the events it has started or passed, against the events as they are taken
    typedef struct packed {tx_rec_t tx; logic [7:0] q; logic [2:0] s;} xl_t;
    xl_t xl [$];
    int tn_b, tn_p, tn_pb, tn_h, tn_hc, tn_h2, tn_t, tn_rs, tn_bt, tn_w; logic tn_hq;
    initial begin tn_b = 0; tn_p = 0; tn_pb = 0; tn_h = 0; tn_hc = 0; tn_h2 = 0; tn_t = 0; tn_rs = 0; tn_bt = 0; tn_w = 0; tn_hq = 1'b0; end
    always @(posedge clk) begin                               // not always_ff: the counts run on over resets
        if (rst) begin
            if (x_u == 2'd2) tn_rs <= tn_rs + 1;
            xl.delete(); tn_hq <= 1'b0;
        end else begin
            if (x_go_ev || x_pass) xl.push_back('{tx: xc_tx, q: 8'(bq[xc_slot].qidx), s: 3'(bq[xc_slot].seg)});
            if (tx_take) begin
                if (ev_pal && ev_coded) begin
                    if (xl.size() != 0) $fatal(1, "recon_top: the residual path passed a palette block with coefficients (%0d ahead)", xl.size());
                end else if (xl.size() == 0) $fatal(1, "recon_top: a block is taken that the residual path neither started nor passed");
                else begin
                    if (xl[0].tx != ev_tx) $fatal(1, "recon_top: the residual path's next event is not the one that is taken");
                    if (xl[0].q != 8'(bq[ev_slot].qidx) || xl[0].s != 3'(bq[ev_slot].seg)) $fatal(1, "recon_top: a residual was started with another block's quantiser");
                    xl.delete(0);
                end
            end
            if (x_u > 2'd2 || (x_u != 2'd0 && x_owed && x_go_ev)) $fatal(1, "recon_top: the residual path is %0d events ahead", x_u);
            if (x_go_ev && x_go_t) $fatal(1, "recon_top: two residuals start in one clock");
            if (x_go_ev && x_u == 2'd1) begin tn_b <= tn_b + 1; if (tx_take) tn_t <= tn_t + 1; if (n2_slot != ev_slot) tn_bt <= tn_bt + 1; end
            if (itx_start && p2_valid && x_both_q) tn_w <= tn_w + 1;
            if (x_pass) begin if (x_u == 2'd0) tn_p <= tn_p + 1; else tn_pb <= tn_pb + 1; end
            tn_hq <= x_stall && !(x_both || x_both_q);
            if (x_stall && !(x_both || x_both_q)) begin tn_hc <= tn_hc + 1; if (!tn_hq) tn_h <= tn_h + 1; if (x_h2) tn_h2 <= tn_h2 + 1; end
        end
    end
    // the list is as long as x_u says (looked at between the clocks)
    always @(negedge clk) if (!rst && xl.size() != int'(x_u)) $fatal(1, "recon_top: the residual path is %0d events ahead and says %0d", xl.size(), x_u);
    final if (tn_b + tn_p + tn_w != 0)
        $display("[rc] residual path: %0d started two ahead (%0d of another coding block, %0d in the clock of a take), %0d passed at the head, %0d behind it; %0d held %0d clocks for the store, %0d of them after an add; %0d resets with two ahead; %0d whole-store transforms started as an add read its last run",
                 tn_b, tn_bt, tn_t, tn_p, tn_pb, tn_h, tn_hc, tn_h2, tn_rs, tn_w);
    // CfL: a group lies in one run of 16, and the luma region starts at a multiple of its width (of 16 if wider)
    always_ff @(posedge clk) if (!rst) begin
        if (rs == R_CFL_W && cl_ov && (32'(cl_wx[3:0]) + 32'($countones(cl_be16)) > 32'd16 || !cl_be16[cl_wx[3:0]]))
            $fatal(1, "recon_top: CfL group at x %0d (block x %0d, w %0d) does not fit its run of 16: be %h", cl_wx, t.x, tw_px, cl_be16);
        if (rs == R_CFL_L && ((7'(tw_px << sub_x) >= 7'd16) ? (lx0[3:0] != 4'd0) : (32'(lx0[3:0]) + 32'(tw_px << sub_x) > 32'd16)))
            $fatal(1, "recon_top: CfL luma region at x %0d, %0d wide, is not in one run of 16 / not aligned", lx0, tw_px << sub_x);
    end
`endif
    // ---------------------------------------------------------------- combinational outputs
    always_comb begin
        fb_re = 1'b0; fb_plane = t.plane; fb_x = '0; fb_y = '0; fb_edge = 1'b0; fb_col = 1'b0;
        fb2_we = 1'b0; fb2_plane = t.plane; fb2_x = '0; fb2_y = '0; fb2_wdata = '0;
        fb4_we = 1'b0; fb4_plane = t.plane; fb4_x = '0; fb4_y = '0; fb4_wdata = '0; fb4_be = 4'hF;
        fb_ph = 4'hF; fb_r16 = 1'b0; fb16_we = 1'b0; fb16_plane = t.plane; fb16_x = '0; fb16_y = '0; fb16_wdata = '0; fb16_be = '0;
        edge_we = 1'b0; edge_side = ep2_side; edge_idx = ep2_idx; edge_data = ep2_const ? ep2_val : e_rd;
        edge_we4 = 1'b0;
        for (int l = 0; l < 4; l++) begin                                    // group lanes with the clamp to above_lim
            logic [PXW-1:0] gx;
            gx = ep2_xb + PXW'(l);
            if (ep2_const) edge_data4[l * PW +: PW] = ep2_val;
            else if (ep2_rep) edge_data4[l * PW +: PW] = e_rd;
            else if (ep2_l4) edge_data4[l * PW +: PW] = fb_rcol[l * PW +: PW];
            else if (gx <= above_lim_r) edge_data4[l * PW +: PW] = e_rd4[l * PW +: PW];
            else if (above_lim_r >= ep2_xb) edge_data4[l * PW +: PW] = e_rd4[32'(above_lim_r - ep2_xb) * PW +: PW];
            else edge_data4[l * PW +: PW] = last_above;
        end
        itx_we = 1'b0; itx_addr = 10'd0; itx_data = '0;
        cl_lwe = cq2_v;                                   // a CfL luma run lands two cycles after its read
        res_re = p2_valid || (dir_ov && o.dir && !o.none);     // (o: the block the samples belong to, t may be the next one's already: K60-274 n)
        res_row = p2ci[5:0]; res_off = p2_ro;   // residual of the run whose prediction lands this cycle (two-cycle read)
        if (dir_ov) begin                       // or of the run that leaves the predictor or CfL
            res_row = o.fud ? 6'(7'(o.th - 7'd1) - 7'(dir_y)) : dir_y;
            res_off = 8'sd0 - $signed({4'b0000, o.x[3:0]}) + $signed({2'b00, (rs == R_CFL_W) ? {1'b0, cl_ox[4]} : ip_ox[5:4], 4'd0});
        end
        pm_plane = (t.plane != 2'd0); pm_x = 6'(t.x - base_x + PXW'(cj)); pm_y = 6'(t.y - base_y + PXW'(ci));
        qm_addr = qm_base_r + 17'(cq_data[30:21]);      // the position is row x width + column already
        itx_clr = x_first;
        // dequant: one non-zero coefficient per clock, by the residual FSM (K60-206)
        if (dq_v3 && (xs == X_DQ || xs == X_DQ_LAST || xs == X_DQ_LAST2)) begin itx_we = 1'b1; itx_addr = {dq_ci3[4:0], dq_cj3[4:0]}; itx_data = dq_out; end
        // the edge loader's read; whoever else reads takes the port, and the loader waits (ld_port). An entry not to be read
        // yet (ld_dep) is not asked for: a read in vain would keep the filter chain off the row store's bank. Only the request
        // and the loader's step hang on that, not the address.
        if (ld_rd) begin fb_re = !ld_dep; fb_col = e_col; fb_edge = !e_col; fb_plane = lt.plane; fb_x = FBX'(ld_rx); fb_y = FBY'(ld_ry); end
        if (ep2_valid && !ep2_grp && !ep2_l4) edge_we = 1'b1;       // the corner
        if (ep2_valid && (ep2_grp || ep2_l4)) edge_we4 = 1'b1;
        case (rs)
            R_PAL, R_PAL_LAST: begin
                // pm_idx holds the index for (px_i, px_j) issued last cycle
                if (px_valid) begin
                    fb2_we = 1'b1; fb2_x = FBX'(t.x + PXW'(px_j)); fb2_y = FBY'(t.y + PXW'(px_i));
                    fb2_wdata = pal_cols[PW * pm_idx +: PW];
                end
            end
            R_CFL_L: if (!cl_end) begin
                // the luma (plane 0) under chroma row ci: run cl_k of the region, the upper or the lower row of the pair
                fb_edge = 1'b0; fb_col = 1'b0; fb_plane = 2'd0; fb_re = 1'b1; fb_r16 = 1'b1;
                fb_x = FBX'({lx0[PXW-1:4], 4'd0}) + FBX'({cl_k, 4'd0}); fb_y = FBY'(ly0 + PXW'(cl_ly) + PXW'(cl_dy));
                if (7'(tw_px << sub_x) < 7'd16) fb_ph = ((7'(tw_px << sub_x) == 7'd4) ? 4'h1 : 4'h3) << lx0[3:2];
            end
            // dequant: one non-zero coefficient per clock
            // residual add: read the run of 16 at (row ci, offset aro), write the run added three cycles before
            R_ADD: begin fb_edge = 1'b0; fb_col = 1'b0; fb_plane = t.plane; fb_re = 1'b1; fb_r16 = 1'b1; fb_x = FBX'(t.x + PXW'(aro)); fb_y = FBY'(t.y + PXW'(add_yy));
                for (int c = 0; c < 4; c++) fb_ph[c] = (aro[7:2] + 6'(c)) < 6'(tw_px >> 2); end     // (a negative offset, before the block, is a large number)
            default: ;
        endcase
        // the adder's runs: an intra block's prediction with its residual, and the residual add of the others (outside the
        // case: a block's last run is written in R_ADD_LAST4, or in the next block's R_SETUP)
        if (a_valid) begin fb16_we = 1'b1; fb16_plane = aadd_pl_r; fb16_x = aadd_x_r; fb16_y = aadd_y_r; fb16_wdata = add_r; fb16_be = abe_r; end
        // intra block copy: the loader's reads on the MC path own the read port while the transform FSM is idle
        if (ff_fb_re) begin fb_edge = 1'b0; fb_col = 1'b0; fb_re = 1'b1; fb_r16 = 1'b1; fb_ph = ff_fb_ph; fb_plane = ff_fb_plane; fb_x = ff_fb_x; fb_y = ff_fb_y; end
        // motion compensation output: 4 samples at (strip origin + out_x, + out_y); a 2-wide unit at an x offset of 2
        // within its 4-group is lane-shifted (the frame memory's 4-wide port is aligned)
        mc_ox = r_px + PXW'(mc_out_x);
        mc_osh = mc_ox[1:0];
        if (mc_out_valid && mc_out_wide) begin
            // a wide run's entry: its words in the aligned run of 16 they start in (pc_fb4 below: never with another write of port 0)
            fb16_we = 1'b1; fb16_plane = r_pl; fb16_x = FBX'({mc_ox[PXW-1:4], 4'd0}); fb16_y = FBY'(r_py + PXW'(mc_out_y));
            fb16_wdata = (16*PW)'(mc_out_pix16) << (4*PW * mc_ox[3:2]);
            fb16_be = 16'((mc_out_n == 2'd3) ? 16'hFFFF : (mc_out_n == 2'd2) ? 16'h0FFF : (mc_out_n == 2'd1) ? 16'h00FF : 16'h000F) << (4 * mc_ox[3:2]);
        end else if (mc_out_valid && !r_ob_active && !r_ii_active && !(r_mb_active && r_l)) begin
            fb4_we = 1'b1; fb4_plane = r_pl;
            fb4_x = FBX'({mc_ox[PXW-1:2], 2'b00}); fb4_y = FBY'(r_py + PXW'(mc_out_y));
            fb4_wdata = mc_out_pix4 << (PW * mc_osh); fb4_be = mc_out_mask << mc_osh;
        end
        // OBMC: read the group to blend (stage A), write the blended group (stage B)
        if (ob_rd_v) begin fb_edge = 1'b0; fb_col = 1'b0; fb_re = 1'b1; fb_r16 = 1'b0; fb_plane = r_pl; fb_x = FBX'(ob_a_x); fb_y = FBY'(ob_a_y); end
        if (ob_wr_v) begin fb4_we = 1'b1; fb4_plane = r_pl; fb4_x = FBX'(ob_b_x); fb4_y = FBY'(ob_b_y); fb4_wdata = ob_b_pix; fb4_be = ob_b_be; end
        if (mb_b_v) begin fb4_we = 1'b1; fb4_plane = r_pl; fb4_x = FBX'(mb_b_x); fb4_y = FBY'(mb_b_y); fb4_wdata = mb_b_pix; fb4_be = mb_b_be; end
    end
`ifndef SYNTHESIS
    // K60-245 (simulation only): the reader behind fb_re and the samples of the aligned run of 16 it uses.
    // 0 edge, 2 CfL luma, 3 residual add, 4 intra block copy, 5 overlapped / inter-intra blend (1: edge_line's, dec_top)
    logic [2:0] sh_kind; logic [15:0] sh_be;
    always_comb begin
        sh_kind = 3'd7; sh_be = '0;
        if (ob_rd_v) begin sh_kind = 3'd5; sh_be = 16'(ob_a_be) << {ob_a_x[3:2], 2'b00}; end
        else if (ff_fb_re) begin
            sh_kind = 3'd4;
            // none of it when the vector is not allowed: the patch is grey (mc_ibad)
            for (int l = 0; l < 16; l++) sh_be[l] = !mc_ibad && (17'({ff_fb_x[FBX-1:4], 4'(l)}) >= 17'(FBX'(g_inter.u_ff.sh_x0)))
                                                    && (17'({ff_fb_x[FBX-1:4], 4'(l)}) < 17'(FBX'(g_inter.u_ff.sh_x0)) + 17'(g_inter.u_ff.sh_n));
        end else if (ld_rd && !ld_port) begin
            sh_kind = 3'd0;
            if (ld_dep) sh_be = '0;                          // not asked for
            else if (ek < n_above && have_a_r) begin
                for (int l = 0; l < 4; l++) sh_be[{fb_x[3:2], 2'(l)}] = (PXW'({fb_x[FBX-1:2], 2'(l)}) <= above_lim_r);
            end else sh_be[fb_x[3:0]] = 1'b1;
        end else if (rs == R_CFL_L && fb_re) begin
            sh_kind = 3'd2;
            for (int l = 0; l < 16; l++) sh_be[l] = (PXW'({fb_x[FBX-1:4], 4'(l)}) >= lx0) && (PXW'({fb_x[FBX-1:4], 4'(l)}) < lx0 + PXW'(l_av_w))
                                                    && (PXW'({fb_x[FBX-1:4], 4'(l)}) < lx0 + PXW'(tw_px << sub_x));
        end else if (rs == R_ADD) begin
            sh_kind = 3'd3;
            for (int l = 0; l < 16; l++) sh_be[l] = (PXW'({fb_x[FBX-1:4], 4'(l)}) >= t.x) && (PXW'({fb_x[FBX-1:4], 4'(l)}) < t.x + PXW'(tw_px));
        end
    end
    // K60-274: every sample the loader has read for a block is still what a read in front of the prediction would give: no
    // write reaches one of them from the clock of its read on until the block's prediction starts. (Its own list: dec_top's
    // comparison reads a second memory with the same writes in the same clocks, and would be wrong together with it.)
    typedef struct packed {logic [1:0] pl; logic [FBX-5:0] r; logic [FBY-1:0] y; logic [15:0] be; logic col;} lr_t;
    lr_t lr_l [2][160]; int lr_n [2];   // a list a set of edges
    tx_rec_t l_tag [2];                                      // the block whose edges a set holds
    logic l_run2;
    // counted through resets (the host resets the decoder before a frame): the loader held back by the samples of the block before
    // (rule 5 of docs/key-frames.md), of the one between (6), by an edge set in use (8), by an inter block at the head with an intra block behind
    // it (11); blocks loaded two ahead; resets that found a block waiting and another half loaded (18)
    int lx_t, lx_a, lx_s, lx_i, lx_2, lx_r;
    int ld_n, ld_na, ld_nd, ld_np;                           // blocks loaded, ahead; clocks a sample was waited for, the port was
    function automatic logic lr_hit1(input lr_t e, input logic we, input logic [1:0] pl, input logic [FBX-1:0] x, input logic [FBY-1:0] y, input logic [15:0] be);
        lr_hit1 = we && e.pl == pl && (e.y == y || (e.col && e.y[FBY-1:2] == y[FBY-1:2])) && e.r == x[FBX-1:4] && |(e.be & be);
    endfunction
    logic lr_v; lr_t lr_new;                                 // the read of this clock, whose own clock's writes count too
    assign lr_v = ld_go && ld_rd;
    assign lr_new = '{pl: fb_plane, r: fb_x[FBX-1:4], y: fb_y, be: sh_be, col: fb_col};
    always_ff @(posedge clk) if (!rst && fb_re && fb_r16) for (int l = 0; l < 16; l++) if (sh_be[l] && !fb_ph[l / 4]) $fatal(1, "recon_top: sample %0d of a run is used and its group is not read (reader %0d)", l, sh_kind);
    always_ff @(posedge clk) begin
        lx_r <= lx_r + int'(rst && w_v && lst == L_RUN);
        if (!rst) begin
            lx_t <= lx_t + int'(lst == L_RUN && ld_dep && dep_t && !ld_port); lx_a <= lx_a + int'(lst == L_RUN && ld_dep && dep_a && !ld_port);
            lx_s <= lx_s + int'(ld_free && c_v && s_busy[!ld_set] && blk_ready_q[c_slot] && c_intra && c_small);
            lx_i <= lx_i + int'(ld_free && ld_u == 2'd0 && rs != R_IDLE && !t_ld && !ii_run && n2_valid && blk_ready_q[n2_slot] && !bq[n2_slot].is_inter && !bq[n2_slot].intrabc);
            lx_2 <= lx_2 + int'(ld_can && ld_u == 2'd1);
        end
    end
    always_ff @(posedge clk) if (rst) begin lr_n <= '{default: 0}; ld_n <= 0; ld_na <= 0; ld_nd <= 0; ld_np <= 0; l_run2 <= 1'b0; end else begin
        if (lr_v) lr_l[ld_set][lr_n[ld_set]] <= lr_new;
        for (int g = 0; g < 2; g++) for (int i = 0; i <= lr_n[g]; i++) if (i < lr_n[g] || (lr_v && ld_set == 1'(g))) begin
            automatic lr_t e = (i < lr_n[g]) ? lr_l[g][i] : lr_new;
            if (lr_hit1(e, fb16_we, fb16_plane, fb16_x, fb16_y, fb16_be) || lr_hit1(e, fb4_we, fb4_plane, fb4_x, fb4_y, 16'(fb4_be) << {fb4_x[3:2], 2'b00})
                || lr_hit1(e, fb2_we, fb2_plane, fb2_x, fb2_y, 16'd1 << fb2_x[3:0])
                || lr_hit1(e, fb4c_we, fb4c_plane, fb4c_x, fb4c_y, 16'(fb4c_be) << {fb4c_x[3:2], 2'b00}) || lr_hit1(e, fb4d_we, fb4c_plane, fb4d_x, fb4c_y, 16'hF << {fb4d_x[3:2], 2'b00}))
                $fatal(1, "recon_top: an edge sample of the block at (%0d,%0d) plane %0d was read before it was written: run %0d line %0d be %h", l_tag[g].x, l_tag[g].y, l_tag[g].plane, e.r, e.y, e.be);
        end
        for (int g = 0; g < 2; g++) lr_n[g] <= ((p_start && f_set == 1'(g)) || (lst == L_SETUP && ld_set == 1'(g))) ? 0 : lr_n[g] + int'(lr_v && ld_set == 1'(g));
        // step b: the left column lies in the block's own superblock row (so the row store has all of it), whole 4x4 rows at a time
        if (lst == L_RUN && ek >= n_above && ek < n_edges && have_l) begin
            if ((ld_ry >> ((hdr.sb128 ? 7 : 6) - 32'(lt.plane != 2'd0 && hdr.ssy))) != (lt.y >> ((hdr.sb128 ? 7 : 6) - 32'(lt.plane != 2'd0 && hdr.ssy))))
                $fatal(1, "recon_top: a left edge sample at line %0d of the block at (%0d,%0d) plane %0d is in another superblock row", ld_ry, lt.x, lt.y, lt.plane);
            if (left_lim_r[1:0] != 2'd3 || lt.x[1:0] != 2'd0 || lt.y[1:0] != 2'd0 || e_idx[1:0] != 2'd0) $fatal(1, "recon_top: a left edge that is not whole 4x4 rows (last line %0d, block at (%0d,%0d))", left_lim_r, lt.x, lt.y);
        end
        if (lst == L_SETUP) begin ld_n <= ld_n + 1; if (ld_u != 2'd0) ld_na <= ld_na + 1; l_tag[ld_set] <= lt_rec; end
        if (lst == L_RUN && ld_dep && !ld_port) ld_nd <= ld_nd + 1;
        if (ld_rd && ld_port) ld_np <= ld_np + 1;
        if (lst == L_SETUP && fin_on) $fatal(1, "recon_top: the loader looks at the decoded flags while they are being written");
        // rules 1, 2: every block of the loader is marked, and before the next one looks
        l_run2 <= (lst == L_SETUP) && !ld_ii;
        if (l_run2 && !(fin_on && fin_l && lst == L_RUN)) $fatal(1, "recon_top: a loaded block is not marked in the decoded flags");
        if (rs == R_SETUP && !ii_run && !t_intra && fin_on) $fatal(1, "recon_top: a block is marked at its take while the loader marks another");
        // rule 3: a block is loaded in its own superblock
        if (lst == L_SETUP && !ld_ii && (((ld_mr ^ l_sb_r) & ~MIW'(hdr.sb128 ? 31 : 15)) != '0 || ((ld_mc ^ l_sb_c) & ~MIW'(hdr.sb128 ? 31 : 15)) != '0))
            $fatal(1, "recon_top: the block at (%0d,%0d) plane %0d is loaded in the superblock of (%0d,%0d)", lt.x, lt.y, lt.plane, l_sb_r, l_sb_c);
        // rules 3, 4, 18: nothing loaded, waiting or not written whole is left at a superblock's start
        if (sb_start && (lst != L_IDLE || w_v || ld_u != 2'd0 || s_busy != 2'd0 || ld_o1 != 2'd0)) $fatal(1, "recon_top: a superblock starts with a block in the loader (state %0d, waiting %b, ahead %0d, sets %b, not written %0d)", lst, w_v, ld_u, s_busy, ld_o);
        if ((ld_take || ld_ii_go) && ((lst != L_IDLE) || w_v || s_busy != 2'd0)) $fatal(1, "recon_top: a block taken while the loader holds another (state %0d, waiting %b, sets %b)", lst, w_v, s_busy);
        if (ld_beg && s_busy[ld_nset]) $fatal(1, "recon_top: a block is loaded into the edges of another (set %b)", ld_nset);
        // the blocks loaded ahead are the events at the head (the second one behind its block record, for the clock that pops it)
        if (ld_u != 2'd0 && ev_valid && !(ev_kind == 2'd1 && ev_taken) && !(ev_kind == 2'd0 && ev_tx == ((ld_u == 2'd2 || (lst == L_IDLE)) ? l_tag[(ld_u == 2'd2) ? !ld_set : ld_set] : lt_rec))) $fatal(1, "recon_top: the event whose edges are loaded ahead left the head");
        // rules 9, 16: the block started is t, in its own set, with its own threshold
        if (p_start && (l_tag[f_set] != t || l_thr != rb_thr(t.txsz))) $fatal(1, "recon_top: a prediction starts on another block's edges (set %b)", f_set);
        // rule 17: the record of a block that is loaded stands until its prediction starts
        if (blk_take && ((lst != L_IDLE && ld_slot == nb_slot) || ((w_v || ld_u != 2'd0) && ev_valid && ev_kind == 2'd0 && ev_slot == nb_slot))) $fatal(1, "recon_top: a block is taken into the record of a loaded one (slot %0d)", nb_slot);
        if (ld_o == 2'd0 && l_end) $fatal(1, "recon_top: the end of a block nobody loaded is written");
        if (a_valid && a_eol && aadd_y_r != FBY'(a_y0 + FBY'(land))) $fatal(1, "recon_top: the rows of a prediction are not written in order");
    end
    final if (lx_2 + lx_t + lx_s != 0) $display("[rc] edge loader, all frames: %0d blocks two ahead; held %0d clocks for the block before, %0d for the one between, %0d by the edge set, %0d behind an inter block; %0d resets with one waiting and one half loaded", lx_2, lx_t, lx_a, lx_s, lx_i, lx_r);
    // What tx_drained guards in ld_can: no load may start while the prediction of a block taken earlier has not landed. No suite
    // brings the case tx_drained holds back (counted: ld_dr), so the rule is checked here, whatever the stream (K60-274).
    // ld_iw: intra blocks held for 3 clocks or more by an inter block in the same plane that waits for its residual; a shorter
    // wait does no harm without the rule (the residual's addition then holds the read port).
    longint ld_seq, ld_sq [0:NBQ-1]; logic ld_early, ld_hold; int ld_dr, ld_iw, ld_iwn;
    always_comb begin
        ld_early = 1'b0;
        for (int p = 0; p < NBQ; p++) if (ld_sq[p] < ld_sq[c_slot] && !pred_done[p]) ld_early = 1'b1;
        ld_hold = ld_free && (!fin_on || fin_last) && ev_valid && (ev_kind == 2'd0) && (ld_u == 2'd0 || c_v) && blk_ready_q[c_slot] && c_intra && !tx_take && c_small;
    end
    always_ff @(posedge clk) if (rst) begin ld_seq <= 1; ld_sq <= '{default: 0}; ld_dr <= 0; ld_iw <= 0; ld_iwn <= 0; end else begin
        if (blk_take) begin ld_seq <= ld_seq + 1; ld_sq[nb_slot] <= ld_seq; end
        if ((ld_can || ld_take) && ld_early)
            $fatal(1, "recon_top: a load starts for the block at (%0d,%0d) plane %0d while an earlier block's prediction is on its way", c_tx.x, c_tx.y, c_tx.plane);
        if (ld_hold && !c_drained && (t_dir || t_rb) && rs != R_IDLE && rs != R_SETUP && rs != R_EDGE) ld_dr <= ld_dr + 1;
        ld_iwn <= (ld_hold && tx_drained && rs == R_RESID && !t_dir && !t_rb && ld_u == 2'd0 && ev_tx.plane == t.plane) ? ld_iwn + 1 : 0;
        if (ld_iwn == 2 && ld_hold && tx_drained && rs == R_RESID && !t_dir && !t_rb && ld_u == 2'd0 && ev_tx.plane == t.plane) ld_iw <= ld_iw + 1;
    end
    final if (ld_n != 0) $display("[rc] edge loader: %0d blocks, %0d of them ahead; %0d clocks waiting for a sample, %0d for the port; %0d held behind an inter block's residual, %0d clocks for motion compensation",
                                  ld_n, ld_na, ld_nd, ld_np, ld_iw, ld_dr);
`endif
`ifndef SYNTHESIS
    // where the block copies' clocks go (simulation only; dec_top prints it with its frame line)
    int ib_old;                                              // superblocks between a copy and what its loader reads; the copy's place, kept from its request
    logic [2*MIW-1:0] ib_bq; logic ib_bs; always_ff @(posedge clk) begin ib_bq <= {b.r, b.c}; ib_bs <= mc_ibc; end
    logic [MIW-1:0] ib_r, ib_c; always_ff @(posedge clk) if (ff_take) begin ib_r <= b.r; ib_c <= b.c; end
    always_comb begin
        automatic int l = hdr.sb128 ? 7 : 6, s = int'(ff_fb_plane != 2'd0);
        ib_old = (int'(ib_r) * 4 / (1 << l) - (int'(ff_fb_y) << (s & int'(hdr.ssy))) / (1 << l)) * ((int'(hdr.mi_cols) * 4 + (1 << l) - 1) / (1 << l))
                 + int'(ib_c) * 4 / (1 << l) - (int'(ff_fb_x) << (s & int'(hdr.ssx))) / (1 << l);
    end
    // sources at the two ends of what the store holds: read from the oldest superblock still there, from DRAM though only one older
    int ib_far [2];
    always_ff @(posedge clk) begin
        automatic int l = hdr.sb128 ? 7 : 6, n = hdr.sb128 ? SB_HOLD : 4 * SB_HOLD, w = (int'(hdr.mi_cols) * 4 + (1 << l) - 1) >> l;
        automatic int bk = ((int'(b.r) * 4) >> l) * w + ((int'(b.c) * 4) >> l) - (int'(ibc_x0) >> l);       // less the source's row times w: superblocks back
        automatic int fl = 0; for (int i = 0; i < 5; i++) if (ibc_hit[i]) fl = int'(ibc_cand[i]);
        if (rst) ib_far <= '{default: 0};
        else if (bst == B_MC_STRIP2 && mc_ibc) begin
            if (ibc_kk != ibc_nrow && bk - ((fl > (int'(rf_y0) << mc_sy) ? fl : int'(rf_y0) << mc_sy) >> l) * w == n - 1) ib_far[0] <= ib_far[0] + 1;
            if (ibc_kk != 7'd0 && bk - (((int'(rf_y0) + int'(ibc_kk) - 1) << mc_sy) >> l) * w == n) ib_far[1] <= ib_far[1] + 1;
        end
    end
    int ib_n [3]; int ib_smp, ib_rd, ib_blk, ib_st [9], ib_all; bst_t ib_bst;
    // 0 waits for the blocks before it, 1 set-up of the strips, 2 a request waits for ref_fetch, 3 .. for the loader, 4 .. for the
    // other of the two to finish, 5 .. for room in the queue or a patch buffer, 6 the block's last runs, 7 a request taken, 8 waits for a row to reach DRAM
    always_ff @(posedge clk) begin
        ib_bst <= bst;
        if (rst) begin ib_n <= '{default: 0}; ib_st <= '{default: 0}; ib_smp <= 0; ib_rd <= 0; ib_blk <= 0; ib_all <= 0; end
        else begin
            if (ff_fb_re) ib_rd <= ib_rd + 1;
            // ibc_here's registers have followed the block by the clock in which its answer is used
            if (bst == B_MC_STRIP2 && mc_ibc && ({b.r, b.c} != ib_bq || !ib_bs)) $fatal(1, "recon_top: a block copy's strip one clock after its block");
            // no sample of a superblock the row store has given away (or may have, by its own count) is read back: +sh_fault=4
            if (ff_fb_re && FRAME_WIN > 0 && !(&ff_fb_x[FBX-1:4]) && ib_old >= (hdr.sb128 ? SB_HOLD : 4 * SB_HOLD))
                $fatal(1, "recon_top: a block copy at 4x4 row %0d column %0d reads x %0d y %0d of plane %0d from the row store, %0d superblocks back", ib_r, ib_c, ff_fb_x, ff_fb_y, ff_fb_plane, ib_old);
            if (ff_take) begin ib_n[ibc_mixed ? 2 : 0] <= ib_n[ibc_mixed ? 2 : 0] + 1; ib_smp <= ib_smp + int'(rf_w) * int'(ff_r_hi - ff_r_lo); end
            if (rf_take && mc_ibc && !ibc_mixed) ib_n[1] <= ib_n[1] + 1;
            if (bst == B_MC_INIT && ib_bst != B_MC_INIT && b.intrabc) ib_blk <= ib_blk + 1;
            if (int'(bst) >= int'(B_MC_INIT) && ((bst == B_MC_INIT) ? b.intrabc : mc_ibc)) begin
                ib_all <= ib_all + 1;
                if (bst == B_MC_INIT) ib_st[0] <= ib_st[0] + 1;
                else if (bst == B_MC_DRAIN) ib_st[6] <= ib_st[6] + 1;
                else if (bst != B_MC_FETCH) ib_st[1] <= ib_st[1] + 1;
                else if (rf_take || ff_take) ib_st[7] <= ib_st[7] + 1;
                else if (rf_req_valid && ibc_wait) ib_st[8] <= ib_st[8] + 1;
                else if (pq_full || (ff_req_valid && rf_idle && g_inter.mc_buf_busy[pbuf])) ib_st[5] <= ib_st[5] + 1;
                else if (rf_req_valid) ib_st[ff_idle ? 2 : 4] <= ib_st[ff_idle ? 2 : 4] + 1;
                else ib_st[rf_idle ? 3 : 4] <= ib_st[rf_idle ? 3 : 4] + 1;
            end
        end
    end
`endif
    assign busy = (rs != R_IDLE) || (xs != X_IDLE) || (x_done_n != 2'd0) || (bst != B_IDLE) || !all_ready || a_valid || mi_blk_busy || mi_tx_busy;
`ifndef SYNTHESIS
    // a direct run of more than one word a row is wide (mc_wide), so no second word ever comes beside the first
    always_ff @(posedge clk) begin
        if (!rst && mc_out_valid_b) $fatal(1, "recon_top: a second motion-compensation word in a clock (x %0d)", mc_ox);
        if (!rst && mc_start && mc_direct && !mc_wide && st_sw > 7'd4) $fatal(1, "recon_top: a direct strip %0d wide that is not wide", st_sw);
    end
    // a wide entry belongs to a direct run and ends inside its aligned run of 16
    always_ff @(posedge clk)
        if (!rst && mc_out_valid && mc_out_wide && (r_ob_active || r_ii_active || r_mb_active || mc_osh != 2'd0 || (3'(mc_ox[3:2]) + 3'(mc_out_n) > 3'd3)))
            $fatal(1, "recon_top: a wide motion-compensation entry that is not direct or leaves its run of 16 (x %0d, %0d words)", mc_ox, mc_out_n + 1);
`endif
`ifndef SYNTHESIS
    // Shared-port claims (simulation only). The frame-memory ports fb4 / fb2 (writes) and fb (reads) are driven from
    // several places in the combinational block above, last assignment wins, so two claims in one cycle are one access
    // silently dropped. 2026-11-07: since the block-ahead fetch (fc34a84) the next plane's inter-intra intra write (R_IP_W)
    // could meet the previous plane's blend write (ob_wr_v) on fb4; Argon test7588_6663 frame 8 lost chroma (0,79) that
    // way (fixed in B_MC_PL). Fatal, so a twin or the nightly fails on the first collision whatever the pixels do.
    logic [4:0] pc_fb4; logic [1:0] pc_fb2; logic [5:0] pc_fb;
    always_comb begin
        pc_fb4 = {1'b0,
                  a_valid,
                  mc_out_valid && !r_ob_active && !r_ii_active && !(r_mb_active && r_l),
                  ob_wr_v, mb_b_v};
        pc_fb2 = {(rs == R_PAL || rs == R_PAL_LAST) && px_valid, 1'b0};
        pc_fb  = {ld_rd && !ld_port,
                  (rs == R_CFL_L) && !cl_end, 1'b0, rs == R_ADD,
                  ff_fb_re, ob_rd_v};
    end
    always_ff @(posedge clk) if (!rst) begin
        if ($countones(pc_fb4) > 1) $fatal(1, "[rc] t=%0t fb4 write port claimed twice: ip %0d add %0d mc %0d ob %0d mb %0d (rs %0d bst %0d)", $time, pc_fb4[4], pc_fb4[3], pc_fb4[2], pc_fb4[1], pc_fb4[0], rs, bst);
        if ($countones(pc_fb2) > 1) $fatal(1, "[rc] t=%0t fb2 write port claimed twice: pal %0d cfl %0d (rs %0d bst %0d)", $time, pc_fb2[1], pc_fb2[0], rs, bst);
        if ($countones(pc_fb) > 1)  $fatal(1, "[rc] t=%0t fb read port claimed twice: claims %b (edge cfl_l cfl_d add ff ob_rd; rs %0d bst %0d)", $time, pc_fb, rs, bst);
    end
    // heartbeat (simulation only): where reconstruction stands every 2^18 cycles while busy, for a twin that stalls silently
    int rc_hb;
    always_ff @(posedge clk) begin
        rc_hb <= rst ? 0 : rc_hb + 1;
        if (sb_start)
            $display("[rc] t=%0t sb_start (%0d,%0d) hdr cols %0d..%0d rows %0d..%0d", $time, ev_sb_r, ev_sb_c, hdr.mi_col_start, hdr.mi_col_end, hdr.mi_row_start, hdr.mi_row_end);
        if (busy && rc_hb[17:0] == 18'd0) begin
            $display("[rc] t=%0t hb: rs %0d bst %0d blk_ready %0d mi_blk_busy %0d mi_tx_busy %0d | sb (%0d,%0d) hdr cols %0d..%0d rows %0d..%0d sb128 %0d | ev valid %0d kind %0d",
                     $time, rs, bst, blk_ready, mi_blk_busy, mi_tx_busy, l_sb_r, l_sb_c, hdr.mi_col_start, hdr.mi_col_end, hdr.mi_row_start, hdr.mi_row_end, hdr.sb128, ev_valid, ev_kind);
        end
    end
    // the MC fetch wait, for a heartbeat stuck in B_MC_FETCH (2026-10-31: test4592, the nightly's whole-picture intrabc
    // hang): which loader is waited for, its state and the patch rows each was asked for. The loaders only exist in the
    // inter build (g_inter), so the display lives in a generate: the intra-only build (K26) has no g_inter to name.
    generate if (1) begin : g_hb_mc
        always_ff @(posedge clk)
            if (busy && rc_hb[17:0] == 18'd0 && bst == B_MC_FETCH)
                $display("[rc]   mc_fetch: ibc %0d | rf req_valid %0d ready %0d asked %0d done %0d st %0d rows [%0d,%0d) x0 %0d y0 %0d w %0d h %0d | loader req_valid %0d ready %0d asked %0d done %0d reads %0d rows [%0d,%0d)",
                         mc_ibc, rf_req_valid, rf_req_ready, acc_cnt, done_cnt, g_inter.u_rf.st, rf_r_lo, rf_r_hi, rf_x0, rf_y0, rf_w, rf_h,
                         ff_req_valid, ff_req_ready, ff_acc_cnt, ff_done_cnt, g_inter.u_ff.act, ff_r_lo, ff_r_hi);
    end endgenerate
`endif
    assign mi_tx_plane = t.plane; assign mi_tx_sz = t.txsz;
    assign mi_tx_row = MIW'(t.y >> 2); assign mi_tx_col = MIW'(t.x >> 2);          // plane 4x4 units
    assign mi_tx_w4 = step_x; assign mi_tx_h4 = step_y;

    // ---------------------------------------------------------------- sequential
    always_ff @(posedge clk) begin
        itx_start <= 1'b0; ip_start <= 1'b0; cl_start <= 1'b0; mi_tx_we <= 1'b0; ii_done <= 1'b0;
        ep2_l4 <= ep_l4;
        ep2_valid <= ep_valid && !rst; ep2_const <= ep_const; ep2_grp <= ep_grp; ep2_rep <= ep_rep;   // second stages (two-cycle read)
        ep2_xb <= ep_xb; ep2_side <= ep_side; ep2_idx <= ep_idx; ep2_val <= ep_val;
        cq2_v <= cq_v && !rst; cq2_i <= cq_i; cq2_k <= cq_k; cq2_dy <= cq_dy;
        if (rst) begin
            p_valid <= 1'b0; ep_valid <= 1'b0;                   // left at 1 by a reset in the middle of an add, or by the power-up, p_valid went on writing until the first block's own add (K60-293)
            lst <= L_IDLE; ld_ii <= 1'b0; ld_set <= 1'b0; ld_u <= '0; ld_o <= '0; land <= '0; w_v <= 1'b0; w_set <= 1'b0; s_busy <= '0; p_run <= 1'b0; t_ld <= 1'b0; fin_l <= 1'b0;
            rs <= R_IDLE; xs <= X_IDLE; x_first <= 1'b0; x_buf <= 1'b1; a_buf <= 1'b0; x_done_n <= '0; x_both_q <= 1'b0; d_valid <= 1'b0; max_luma_w <= PXW'(0); max_luma_h <= PXW'(0); ii_run <= 1'b0; t_dir <= 1'b0; t_rb <= 1'b0; x_left <= '0; t_thr <= '0; tx_quiet <= 1'b0; cq_v <= 1'b0; x_u <= 2'd0; x_h2 <= 1'b0; x_owed <= 1'b0;
            bdf_wr <= '0; fin_on <= 1'b0; mi_pend <= 1'b0; fy <= '0; l_sb_r <= '0; l_sb_c <= '0;
        end else begin
            // 5.11.3 clear_block_decoded_flags at each superblock start
            if (sb_start) begin bdf_wr <= '0; l_sb_r <= sb_r; l_sb_c <= sb_c; end
            // the block's bookkeeping, beside the states below: its area a row a clock (rows sb_row_p+1 .. sb_row_p+step_y:
            // the RAM write and the row read on port A follow fy above), its transform size to the mode-info writer
            // (LoopfilterTxSizes over its area; mi_tx_* are t's, which holds still in the clock mi_tx_we is high)
            if (fin_on) begin
                bdf_wr[bdf_a_fin] <= 1'b1;
                if (fin_last) begin fin_on <= 1'b0; fy <= '0; end else fy <= fy + 5'd1;
            end
            if (mi_pend && !mi_tx_busy && !mi_tx_we) begin mi_tx_we <= 1'b1; mi_pend <= 1'b0; end
            if (rs != R_ADD) aro <= aro0;                            // the add begins at the first run of row 0
            case (rs)
                R_IDLE: if (ii_req && !tx_take) begin
                    tx_quiet <= 1'b0;
                    // inter-intra: the intra prediction of the plane block through the edge / ipred flow
                    t <= '{plane: ii_pl, x: ii_x, y: ii_y, txsz: ii_txsz, txtype: 4'd0, skip: 1'b1, lossless: 1'b0, nnz: 11'd0};
                    ii_run <= 1'b1; rs <= R_SETUP; t_ld <= 1'b0;
                end
                R_SETUP: begin
                    if (!ii_run) begin
                        mi_pend <= 1'b1;
                        if (!t_intra) begin fin_on <= 1'b1; fin_l <= 1'b0; end     // the loader's blocks: in L_SETUP
                        if (t.plane == 2'd0) begin max_luma_w <= t.x + PXW'(tw_px); max_luma_h <= t.y + PXW'(th_px); end
                    end
                    ci <= 7'd0; cj <= 7'd0; px_valid <= 1'b0;
                    cl_k <= 2'd0; cl_dy <= 1'b0; cl_end <= 1'b0;
                    t_dir <= !ii_run && !bt.intrabc && !bt.is_inter && !is_pal; t_rb <= 1'b0;
                    if (ii_run) rs <= p_start ? R_IP_W : R_EDGE;        // inter-intra: the intra prediction of the block
                    else if (bt.intrabc || bt.is_inter) rs <= rs_add;  // predicted whole by the block copy / motion compensation (this event's block)
                    else if (is_pal) rs <= R_PAL;
                    else rs <= p_start ? R_IP_W : R_EDGE;               // its edges may be there already
                end
                // ---- palette prediction: issue map read for (ci, cj), write the previous pixel
                R_PAL: begin
                    px_valid <= 1'b1; px_i <= ci; px_j <= cj;
                    if (cj + 7'd1 < tw_px) cj <= cj + 7'd1;
                    else begin
                        cj <= 7'd0;
                        if (ci + 7'd1 < th_px) ci <= ci + 7'd1;
                        else rs <= R_PAL_LAST;
                    end
                end
                R_PAL_LAST: begin px_valid <= 1'b0; ci <= 7'd0; cj <= 7'd0; rs <= R_RESID; end
                // ---- edge preparation (7.11.2.1), pipelined: issue entry ek, write entry ek-1
                R_EDGE: if (p_start) rs <= R_IP_W;             // the loader (below) reads them
                R_IP_W: if (ip_end) begin
                    ci <= 7'd0; cj <= 7'd0; px_valid <= 1'b0;
                    rs <= is_cfl ? R_CFL_L : t_dir ? R_RESID : rs_add;
                end
                // ---- CfL: load the luma region, then the DC prediction, run, write back
                // (R_CFL_D / R_CFL_D2, the DC prediction read back a sample a clock, are not entered since K60-174; the
                // names stay because the host reads the state counters by index)
                R_CFL_L: begin
                    cq_v <= !cl_end; cq_i <= ci[4:0]; cq_k <= cl_k; cq_dy <= cl_dy;
                    if (!cl_end) begin
                        if (sub_y && !cl_dy) cl_dy <= 1'b1;
                        else begin
                            cl_dy <= 1'b0;
                            if (cl_k != cl_nrun) cl_k <= cl_k + 2'd1;
                            else begin
                                cl_k <= 2'd0;
                                if (ci + 7'd1 < th_px) ci <= ci + 7'd1;
                                else cl_end <= 1'b1;
                            end
                        end
                    end else if (!cq_v && !cq2_v && dir_go) begin        // the last run has been handed over
                        cl_start <= 1'b1; cl_end <= 1'b0; ci <= 7'd0; rs <= R_CFL_W;
                        if (!dir_ok) begin t_dir <= 1'b0; t_rb <= 1'b1; end
                    end
                end
                R_CFL_W: if (cl_done) begin ci <= 7'd0; cj <= 7'd0; rs <= t_dir ? R_RESID : rs_add; end
                // ---- residual: dequantised and transformed by the residual FSM xs beside the prediction states (K60-206);
                // here the block waits for it (R_DQ .. R_ITX_W are no longer entered: the names stay because the host
                // reads the state counters by index)
                R_RESID: begin
                    ci <= 7'd0; cj <= 7'd0; p_valid <= 1'b0;
                    if (ii_run) begin ii_run <= 1'b0; ii_done <= 1'b1; rs <= R_IDLE; end   // its last run is written in the next clock
                    else if (tx_none || t_dir) rs <= bk_ok ? R_IDLE : R_MIW;
                    else if (x_rdy) rs <= R_ADD;
                end
                R_ADD: begin                             // read the run at (row ci, offset aro); an earlier run is added and written this cycle
                    p_valid <= 1'b1; pci <= ci; p_ro <= aro;
                    padd_x_r <= FBX'(t.x + PXW'(aro));
                    padd_y_r <= FBY'(t.y + PXW'(flip_ud ? {th_px - 7'd1 - ci} : ci));
                    if (aro + 8'sd16 < $signed({1'b0, tw_px})) aro <= aro + 8'sd16;
                    else if (ci + 7'd1 < th_px) begin aro <= aro0; ci <= ci + 7'd1; end
                    else rs <= R_ADD_LAST;
                end
                R_ADD_LAST: begin p_valid <= 1'b0; rs <= R_ADD_LAST2; end
                R_ADD_LAST2: begin rs <= R_ADD_LAST3; end
                R_ADD_LAST3: begin rs <= R_ADD_LAST4; end
                R_ADD_LAST4: rs <= bk_ok ? R_IDLE : R_MIW;      // one more drain state: the last run is written in this clock
                // ---- the block's samples are written, its bookkeeping is not done (R_FIN is no longer entered: the name stays
                // because the host reads the state counters by index)
                R_MIW: if (bk_ok) rs <= R_IDLE;
                default: rs <= R_IDLE;
            endcase
            // a transform event is taken, from R_IDLE or in the last clock of the block before (tx_open)
            if (tx_take) begin t <= ev_tx; t_slot <= ev_slot; rs <= R_SETUP; tx_quiet <= tx_nowr; t_ld <= ev_intra; end
            // ---- the edge loader (7.11.2.1), pipelined: issue entry ek, write entry ek-2
            ep_valid <= 1'b0;
            if (ep2_valid && ep2_grp && !ep2_const && !ep2_rep && above_lim_r >= ep2_xb && above_lim_r <= ep2_xb + PXW'(3))
                last_above <= e_rd4[32'(above_lim_r - ep2_xb) * PW +: PW];
            case (lst)
                L_SETUP: begin
                    ek <= 9'd0; lst <= L_RUN;
                    if (!ld_ii) begin fin_on <= 1'b1; fin_l <= 1'b1; end
                    n_above <= 9'(ld_w) + (need_ar ? 9'(ld_h) : 9'd0);
                    n_edges <= 9'(ld_w) + 9'(ld_h) + (need_ar ? 9'(ld_h) : 9'd0) + (need_bl ? 9'(ld_w) : 9'd0);
                    above_lim_r <= above_lim; left_lim_r <= left_lim;
                end
                L_RUN: begin
                    if (ld_go) begin
                        ep_valid <= 1'b1;
                        if (ek < n_above) begin                              // above row, groups of 4
                            ep_grp <= 1'b1; ep_l4 <= 1'b0; ep_side <= 2'd0; ep_idx <= 8'(ek); ep_xb <= lt.x + PXW'(ek);
                            ep_const <= !have_a_r && !have_l_r; ep_val <= mid_m1; ep_rep <= !have_a_r && have_l_r;
                            ek <= ek + 9'd4;
                        end else begin
                            ep_grp <= 1'b0; ep_l4 <= e_l4; ep_rep <= !e_col; ep_side <= e_side; ep_idx <= e_idx; ep_const <= e_const; ep_val <= e_val;
                            ek <= ek + (e_l4 ? 9'd4 : 9'd1);             // left column, groups of 4; then the corner
                        end
                    end
                    if (ld_done && (!w_v || p_start)) lst <= L_IDLE;      // it starts, or waits (below)
                end
                default: ;
            endcase
            // the start of the oldest loaded block; the one behind it becomes the oldest
            if (p_start) begin
                ip_start <= 1'b1; p_run <= f_set; t_thr <= l_thr;
                if (!is_cfl && !dir_ok) begin t_dir <= 1'b0; t_rb <= 1'b1; end
            end
            if (ld_done && (p_start ? w_v : !w_v)) begin w_v <= 1'b1; w_set <= ld_set; end
            else if (p_start) w_v <= 1'b0;
            if (ip_rd_end) s_busy[s_free] <= 1'b0;
            if (ld_beg) begin
                lst <= L_SETUP; ld_set <= ld_nset; s_busy[ld_nset] <= 1'b1; ld_ii <= ld_ii_go;
                if (ld_ii_go) begin
                    lt <= '{plane: ii_pl, x: ii_x, y: ii_y, txsz: ii_txsz};
`ifndef SYNTHESIS
                    lt_rec <= '{plane: ii_pl, x: ii_x, y: ii_y, txsz: ii_txsz, txtype: 4'd0, skip: 1'b1, lossless: 1'b0, nnz: 11'd0};
`endif
                    ld_slot <= cur_slot;
                end else begin
                    lt <= '{plane: c_tx.plane, x: c_tx.x, y: c_tx.y, txsz: c_tx.txsz}; ld_slot <= c_slot;
`ifndef SYNTHESIS
                    lt_rec <= c_tx;
`endif
                end
            end
            ld_u <= ld_u + 2'(ld_can) - 2'(tx_take && ld_u != 2'd0);
            // the blocks not written yet: rows of the oldest, and what lies before the block that is loaded next (lt until now)
            if (l_end) land <= 7'd0; else if (a_valid && a_eol) land <= land + 7'd1;
            ld_o <= ld_o1 + 2'(ld_can || ld_take);
            if (l_end) g_q[0] <= g_q[1];
            if ((ld_can || ld_take) && ld_o1 != 2'd0) g_q[ld_o1[1]] <= '{pl: lt.plane, x: lt.x, y: lt.y, w: ld_w, h: ld_h};
            // ---- the residual path of the transform block in xt, beside the block FSM (K60-206): clear the transform's
            // array, pop and dequantise the block's non-zero coefficients, run the transform, hold the result until the
            // add has read it. It reads nothing of the picture or the prediction.
            x_first <= 1'b0;
            x_done_n <= x_done_nx;
            if (x_go_ev || x_go_t) x_left <= $signed({1'b0, x_go_ev ? xc_tx.nnz : t.nnz}); 
            else if (x_corr && x_dc) x_left <= -12'sd64;
            else if (x_left > -12'sd128 && !x_stall) x_left <= x_left - (x_corr ? $signed({5'd0, x_less}) + 12'sd1 : 12'sd1);
            x_corr <= itx_start; x_less <= itx_less; x_dc <= itx_dc;
            if (rs == R_ADD_LAST3 || dir_last) a_buf <= !a_buf;              // t's last run was read the clock before
`ifndef SYNTHESIS
            if (rc_fault == 3 && bt.is_inter) a_buf <= a_buf;
`endif
            case (xs)
                X_IDLE: ;
                X_DQ: begin                              // pop an entry (cq_pop); the entry popped before is on cq_data: its position reads qm; the one before that is dequantised
                    sd_valid <= cq_pop;
                    if (cq_pop) dq_n <= dq_n + 11'd1;
                    if (sd_valid) x_pos0 <= (cq_data[30:21] == 10'd0);
                    d_valid <= sd_valid; dci <= sc_ci; dcj <= sc_cj; pq <= $signed(cq_data[20:0]);
                    if (!cq_pop && !sd_valid) xs <= X_DQ_LAST;
                end
                X_DQ_LAST: begin d_valid <= 1'b0; xs <= X_DQ_LAST2; end
                X_DQ_LAST2:                              // the last coefficient is on itx2d's write port in the first clock of this state
                    if (!x_hold) begin itx_start <= 1'b1; xs <= X_W; x_both_q <= x_both; end
                X_W: if (itx_done) xs <= X_IDLE;
                default: xs <= X_IDLE;
            endcase
            if (x_go_ev || x_go_t) begin xs <= X_DQ; x_buf <= !x_buf; x_first <= 1'b1; d_valid <= 1'b0; sd_valid <= 1'b0; dq_n <= 11'd0; end
            if (x_go_ev) begin xt <= xc_tx; x_qidx <= bq[xc_slot].qidx; x_seg <= bq[xc_slot].seg; end
            x_u <= (x_u == 2'd0 && tx_take) ? 2'd0 : x_u + 2'(x_go_ev || x_pass) - 2'(tx_take);   // the head taken as it is started or passed: none is ahead
            x_h2 <= x_done_n[1] && (rs == R_ADD_LAST);
            if (x_go_t) begin xt <= t; x_qidx <= bt.qidx; x_seg <= bt.seg; x_owed <= 1'b0; end
            else if (tx_take) x_owed <= ev_coded && (x_u == 2'd0) && !x_go_ev;
        end
    end
endmodule
