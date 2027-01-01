// Motion compensation filter (spec 7.11.3.4 block_inter_prediction): the separable 8-tap interpolation of one
// prediction unit of up to 64 x 64 samples from a patch of reference samples, four output columns per clock, with
// the compound blend (7.11.3.1: AVERAGE and DISTANCE) of two such predictions. Unscaled references stream (one
// group of four columns per clock in both passes); scaled references (x_step / y_step != 1024, 7.11.3.3) use the
// same datapath with per-lane source positions and filter phases, at a lower rate (below).
//
// Patch (written by ref_fetch, or the testbench): per list, rows 0 .. nrow - 1 of the clamped reference region
// starting at (x0 - 3, y0 - 3), 4 samples per 48-bit word, 18 words per row; x0 / y0 = startX >> 10 / startY >> 10
// of 7.11.3.3 and the fractions x_frac0 / y_frac0 = startX & 1023 / startY & 1023 come with the run. The writer
// must fill words 0 .. ngrp + 1 of every row (ngrp = ceil(w / 4): the four lanes of the last group read past w + 6)
// unscaled, and words 0 .. ceil(cols / 4) - 1 scaled, cols = (((w - 1) x_step + 1023) >> 10) + 8; rows:
// nrow = (((h - 1) y_step + 1023) >> 10) + 8 (= h + 7 unscaled; intermediateHeight of the spec).
// Scaled units are at most 32 x 32 (recon_top splits larger ones): then cols <= 70 and nrow <= 70 fit the patch.
//
// A run (start, with the list to filter) is two passes:
//   horizontal: for every patch row r and output column c (position p_c = x_frac0 + x_step c, source column
//       (p_c >> 10) + t - 3 = patch sample (p_c >> 10) + t): strip[r][c] =
//       Round2(sum_t taps[(p_c >> 6) & 15][t] * patch[r][(p_c >> 10) + t], InterRound0), 16-bit signed;
//   vertical: output row i (q_i = y_frac0 + y_step i): p = Round2(sum_t taps[(q_i >> 6) & 15][t] * strip[(q_i >> 10) + t][c],
//       InterRound1);
//       mode 0 (single): out = clip(p)                   (InterPostRound is 0 for a single prediction)
//       mode 1 (park):   pred[i][c] = p                  (list 0 of a compound block)
//       mode 2 (avg):    out = clip(Round2(pred + p, 1 + InterPostRound))
//       mode 3 (dist):   out = clip(Round2(wt0 * pred + wt1 * p, 4 + InterPostRound)), with wt0 + wt1 = 16
//       mode 4 (pair):   out_pair = {p (list 1), pred (list 0)} unblended, 17-bit signed lanes, for a masked blend outside
//       (compound intermediates exceed 16 bits for extreme 10-bit content: up to ~40000 with the sharp filter)
// Filters: interp_x / interp_y are the block's interp_filter[1] / [0] (0 EIGHTTAP, 1 SMOOTH, 2 SHARP, 3 BILINEAR);
// the 4-tap rows (4, 5) replace EIGHTTAP / SHARP and SMOOTH when w (resp. h) <= 4. Rounding (7.11.3.2, 8 and
// 10 bits): InterRound0 = 3, InterRound1 = 11 single / 7 compound, so InterPostRound of a compound block is 4.
// Output: 4 samples at (out_x .. out_x + 3, out_y) with a lane mask (w = 2 predicts two columns), unit-relative,
// in group-major order (all rows of group 0, then group 1, ...).
// Warp (warp = 1): the 8 x 8s of block_warp (15 rows, 2 groups; 8 output rows) with Warped_Filters taps per sample from
// (sx4, alpha, beta) and (sy4, gamma, delta); the blend modes apply as for any unit. HW8 = 0: one 8 x 8 a run, from a
// 15-row x 4-word patch at (ix4 - 7, iy4 - 7). HW8 = 2 (2026-12-27, K60-275): a run is a strip of up to 64 x 64 (w and h
// multiples of 8) from one patch, its 8 x 8s in raster order, each a pass of 15 clocks on either side:
//   - w_x / w_y are the first 8 x 8's ix4 - 7 / iy4 - 7 relative to the patch, in 1/65536 sample. The next ones follow by
//     adders (w_dxc, w_dyc a column, w_dxr, w_dyr a row: the affine matrix), not by the block's multipliers;
//   - an 8 x 8 needs 15 samples from any column on: up to five consecutive words, read in one cycle (each lane memory at
//     octet o or o + 1), turned to the first of them and shifted by 0 .. 3 samples (wsmp);
//   - the strip buffers take turns by 8 x 8 as they do by run: each is handed to the vertical side by itself (q_* with
//     its place in the strip: q_bx, q_by), the run's done marker follows its last one;
//   - whoever asks for the run makes sure that the patch holds every 8 x 8 (72 x 72: recon_top's strip size).
// Four words a cycle (two since 2026-11-09, rungs A and B of the 8-sample datapath; four since 2026-11-23, K60-86):
// the patch, the strip buffer and the parked prediction are stored as word quads (four lane memories, one address per
// quad). The writer may deliver up to four words of a row in one cycle (patch_n + 1 words on patch_dq, from a word
// that is a multiple of 4). The horizontal pass of an unscaled or warp run reads a patch quad a cycle and produces
// four groups a cycle (128 products): quad k completes groups 4k - 2 .. 4k + 1. Its vertical pass reads a strip quad a
// cycle and computes groups g .. g + 3 (four windows, 128 products). Scaled runs (2026-12-31, K60-300):
// with HW8 = 2 the horizontal pass reads the eight words from the one that holds a pair of groups' first sample on, as a warp
// run does, and makes the two groups on lane sets 0, 1; with HW8 = 0 it keeps one word and one group a cycle, on lane set 0.
// Scaled down the column, the vertical pass takes strip quads too: a strip row or an output row a cycle, four groups at once.
// Chasing runs (2026-11-24, K60-94). An unscaled or warp run of a ref_fetch request may start before its patch is in
// (chase, with the request's number run_seq): its horizontal pass reads quad (row, k) once the writer has written it,
// so the patch write and the horizontal pass overlap instead of following one another (the writer and the pass both
// take a quad a cycle; start to start was 311 clocks on the crop clip where either alone is ~200). The writer's rows
// carry their request's number (patch_seq) and must come in order, whole quads at a time, as ref_fetch delivers
// them; the single-word writers (the block-copy loader, the scaled path's reads) are never chased.
// Eight words in, four groups a cycle (HW8 = 2; K60-153, K60-94). On a 4K clip the patch writer at a quad a clock was the
// pace of inter prediction, and quad reads waste the filter: the four lane sets make four groups a cycle, but a group needs
// the two words after its own, so a row of ngrp groups took ceil((ngrp + 2) / 4) reads: 2, 3, 5 at w = 16, 32, 64 for 1, 2, 4
// quads of output. With HW8 = 2 the patch is stored as word octets (eight lane memories, one address per octet, 3 octets a
// row). The writer may deliver up to eight words of a row in a cycle (from a word that is a multiple of 8; up to four from
// a multiple of 4 and single words as before, into the lanes of their octet). The horizontal pass keeps its four lane sets:
// emission e of a row makes groups 4e .. 4e + 3 from the six words 4e .. 4e + 5, so a row is ceil(ngrp / 4) cycles, trimmed
// or not, and every strip write is one whole quad. Even e: the words are the first six of octet e / 2; odd e: the last four
// of the octet read before (kept in W1 .. W4) and the first two of octet (e + 1) / 2, or of nothing when the row's last group
// needs neither. A chasing run follows the writer octet by octet (the writer's rows then come whole octets at a time). The
// strip and everything behind it are as with HW8 = 0, the quad datapath above. (HW8 = 1 made eight
// groups a cycle; HW8 = 2 took its place, and it was removed on 2026-12-31: K60-222.)
// Trimmed runs (trim, 2026-12-05, K60-175, docs/mc-floor.md). The filter row of phase 0 is {0, 0, 0, 128, 0, 0, 0, 0} in
// every filter set: a pass whose phase is 0 copies its centre sample, and the three samples before and four after it
// are fetched, written and multiplied by zero. An unscaled run (not warp) may say so:
//   trim[1] (the vertical phase is 0): the patch has rows 3 .. h + 2 only. The horizontal pass takes those h rows
//       and the vertical pass reads them with the tap 128 on the row just read, so both are h rows, not h + 7.
//   trim[0] (the horizontal phase is 0): the patch starts at column x0, not x0 - 3, and a row is words 0 .. ngrp - 1.
//       Group g is word g, so a quad read completes the groups of its own four words and
//       a row is ceil(ngrp / 4) reads, not ceil((ngrp + 2) / 4): the lane sets of the last two groups of a read take
//       their sample from the read itself instead of the words kept from the read before.
// The products and the rounding are the ones of an untrimmed run (128 x sample, the other seven taps 0), so the
// outputs are the same bits. The writer (ref_fetch: req_trim_x, and rows 3 .. h + 2 by its row range) and the
// run must agree; recon_top asks for both from the motion vector's low bits.
// The outputs go through a FIFO (OUT_FIFO entries of one to four words) and leave one word a cycle, or two for a run
// whose words go straight to the frame memory (direct: its second write port takes the word at out_x + 4), in the order (group g, row i) .. (group g + 3, row i), (g, i + 1), ...;
// a wide run (wide, with direct; K60-175) gives a whole entry in one cycle: the words of groups g .. g + out_n of the row
// (out_wide, out_pix16), for the frame memory's 16-sample port;
// the vertical side stalls while the FIFO is nearly full. done is an entry of the FIFO as well: it pulses after the
// run's last output word has left (a parked run: when its marker reaches the head), and busy / v_active stay up
// until the FIFO is empty.
// Cycles, unscaled: R ceil((ngrp + 2) / 4) + 5 horizontal + R ceil(ngrp / 4) + 9 vertical, R = h + 7 rows (trimmed:
// R = h with trim[1], ceil(ngrp / 4) reads a row in the horizontal pass with trim[0]), and ngrp h output
// words at one a cycle (two of a direct run, an entry of four of a wide one): a 64 x 64 unit is 360 + 293 cycles of filtering and 1,024 of output (512 direct, 256 wide), the passes and the
// output of consecutive runs overlapping. Scaled, HW8 = 2: nrow ceil(ngrp / 2) horizontal; vertical, scaled down the
// column: for every four groups the strip rows and the output rows that complete without a new one, one a cycle (docs/scaled-prediction.md).
module mc_filt
  import px_pkg::*;
  import mc_tables_pkg::*;
#(
    parameter int HW8 = 0                      // 0: four patch words a cycle in; 2: eight in, four groups out of every read (K60-94)
) (
    input  logic          clk,
    input  logic          rst,
    // ---- patch write port ----
    input  logic          patch_we,
    input  logic          patch_buf,           // which of the two patch buffers (block-ahead fetch: one is written while the other is run)
    input  logic          patch_list,
    input  logic [6:0]    patch_row,           // 0 .. 71
    input  logic [4:0]    patch_w4,            // the first word written, 0 .. 17 (samples 4 w4 .. 4 w4 + 3)
    input  logic [((HW8 != 0) ? 3 : 2)-1:0] patch_n,   // words written - 1; more than one word only from a patch_w4 that is a multiple of 4 (HW8: more than four only from a multiple of 8)
    input  logic [((HW8 != 0) ? 32 : 16)*PW-1:0] patch_dq,   // words patch_w4 .. patch_w4 + patch_n, the first in the low bits
    input  logic [2:0]    patch_seq,           // the request the written row belongs to (recon_top's accept count; ref_fetch's rows only)
    // ---- run (parameters sampled at start) ----
    input  logic          start,
    input  logic [1:0]    run_tag,             // returned with the run's outputs (out_tag): recon_top's run record index
    input  logic          v_hold,              // no output word leaves the FIFO in this clock (recon_top: the transform FSM has the frame memory's ports, or is waiting for them); until K60-94 (2026-12-23) it kept runs out of the vertical side
    input  logic          lst,                 // the patch list to filter
    input  logic          rbuf,                // the patch buffer to filter from
    input  logic          chase,               // the run may start before its patch is complete: the horizontal pass follows the writer (unscaled / warp runs of ref_fetch requests)
    input  logic [2:0]    run_seq,             // the request whose rows the run filters (with chase)
    input  logic [1:0]    trim,                // the patch has no margin for a pass whose phase is 0: [0] columns from x0, ngrp words a row; [1] rows 3 .. h + 2 only (unscaled runs, not warp)
    output logic          h_chase,             // the horizontal side is on a chasing run of request h_seq: ref_fetch's writer may write that request's rows into the buffer being read
    output logic [2:0]    h_seq,
    output logic [1:0]    h_buf_busy,          // per patch buffer: the horizontal side reads it (or a start claims it this cycle); ref_fetch's writer waits
    input  logic [6:0]    w,                   // 2, 4, 8, .. 64 (<= 32 when scaled)
    input  logic [6:0]    h,
    input  logic [1:0]    interp_x,            // interp_filter[1]
    input  logic [1:0]    interp_y,            // interp_filter[0]
    input  logic [9:0]    x_frac0,             // startX & 1023 (unscaled: phase << 6 | 32)
    input  logic [9:0]    y_frac0,
    input  logic [11:0]   x_step,              // 1/1024 sample per output column; 1024 = unscaled (64 .. 2048)
    input  logic [11:0]   y_step,
    // ---- warped motion (7.11.3.5 block_warp; the fractions and steps are ignored) ----
    input  logic          warp,
    input  logic signed [9:0] w_alpha, w_beta, w_gamma, w_delta,    // setup_shear's, in units of 64 (warp_setup)
    input  logic [21:0]   w_x,                 // the first 8x8's projected position less 7 samples, from the patch's first column (6.16; HW8 = 0: the integer part 0)
    input  logic [21:0]   w_y,                 // ... from the patch's first row
    input  logic signed [14:0] w_dxc,          // from an 8x8 to the one right of it: x by 8 + 8 w_dxc / 65536, y by 4 w_dyc / 65536
    input  logic signed [16:0] w_dyc,
    input  logic signed [15:0] w_dxr,          // to the one below: x by 4 w_dxr / 65536, y by 8 + 8 w_dyr / 65536
    input  logic signed [14:0] w_dyr,
    input  logic [3:0]    bit_depth,
    input  logic [2:0]    mode,                // 0 single, 1 park, 2 average, 3 distance, 4 pair (masked blends outside)
    input  logic          direct,              // the run's output words go straight to the frame memory (no blend outside): two of them may leave in a cycle
    input  logic [4:0]    wt0,                 // distance weights (Quant_Dist_Lookup): parked list, this list
    input  logic [4:0]    wt1,
    output logic          busy,
    output logic          h_ready,             // the horizontal side can take a run: idle, previous run handed to the vertical side
    output logic          done,
    output logic [1:0]    done_tag,            // the tag of the run that just finished (with done)
    output logic          v_active,            // a run is in or waiting for the vertical side (it will write the frame buffer)
    output logic [3:0]    perf_flags,          // for recon_top's counters: {output FIFO not empty, a run waits between the sides, vertical side busy, horizontal side busy}
    // ---- output stream (modes 0, 2, 3) ----
    input  logic          out_wait,            // recon_top's blend pipelines hold words of an earlier run: the first word of a run waits
    output logic          out_valid,
    output logic [1:0]    out_tag,
    output logic [6:0]    out_x,
    output logic [6:0]    out_y,
    output logic [4*PW-1:0] out_pix4,
    output logic [3:0]    out_mask,
    output logic [135:0]  out_pair,            // mode 4: lane l: list 0 at [17l +: 17], list 1 at [68 + 17l +: 17] (signed)
    // a second word in the same cycle (direct runs, 2026-11-23, K60-92): the next group of the same row, at out_x + 4,
    // all four lanes; only with out_valid
    output logic          out_valid_b,
    output logic [4*PW-1:0] out_pix4_b,
    // a wide run (K60-175): the run's FIFO entries leave whole, one a cycle. With out_valid and out_wide the cycle
    // carries the groups out_x / 4 .. out_x / 4 + out_n of row out_y in out_pix16 (word j at [j*4*PW +: 4*PW]), all
    // lanes; out_pix4 is word 0 and out_valid_b stays 0. The user must have room for the entry in one 16-sample write:
    // recon_top asks for wide only when the strip's words of an entry lie in one aligned run of 16.
    input  logic          wide,
    output logic          out_wide,
    output logic [1:0]    out_n,
    output logic [16*PW-1:0] out_pix16
);
    localparam int PATCH_WPR = 18;                        // words per patch row
    localparam int PATCH_ROWS = 72;
    localparam int NP = (HW8 != 0) ? 8 : 4;               // patch words a cycle: the lane memories of the patch
    localparam int LSP = $clog2(NP);
    localparam int NS = 4;                                // the lane sets of the horizontal pass and the lane memories of the strip
    localparam int LSW = $clog2(NS);
    if (HW8 != 0 && HW8 != 2) begin : g_hw8_bad $error("mc_filt: HW8 is 0 or 2, not %0d", HW8); end
    localparam int PATCH_QPR = (PATCH_WPR + NP - 1) / NP; // 5: word quads per patch row (HW8: 3 octets)
    localparam int PATCH_LQ = PATCH_ROWS * PATCH_QPR;     // 360: quads of one list (HW8: 216 octets)
    localparam int PATCH_QN = 4 * PATCH_LQ;               // 1440 (HW8: 864): two buffers of two lists (the fetch of strip n + 1 fills one buffer while strip n runs from the other)
    localparam int STRIP_ROWS = 71;                       // nrow <= 71
    localparam int GRP = 16;                              // groups per row (64 / 4)
    localparam int LS0 = (HW8 == 2) ? 0 : 2;              // the lane set of a read's first strip lane

    // ================================================================ memories
    // The patch as word quads (2026-11-23, K60-87): words 4q .. 4q + 3 of a row in four memories, one address per quad,
    // so the writer can deliver four words a cycle (HW8: octets, words 8q .. 8q + 7 in eight memories). The memories
    // are g_patch[lane].mem below, with the ports.
    // intermediate strip: 4 x 16-bit signed per word (a group), as quads like the patch (groups 4q .. 4q + 3 of a row in
    // four memories, g_strip[lane].mem); two buffers: the horizontal pass of run n + 1 writes one
    // while the vertical pass of run n reads the other. The parked prediction is quads in both forms.
    localparam int STRIP_QPR = GRP / NS;                  // 4: group quads per strip row
    localparam int STRIP_LQ = STRIP_ROWS * STRIP_QPR;     // 284: quads of one strip buffer
    logic [67:0]     pred_m0 [0:64*GRP/4-1];              // parked list-0 prediction: 4 x 17-bit signed per word, as quads
    logic [67:0]     pred_m1 [0:64*GRP/4-1];
    logic [67:0]     pred_m2 [0:64*GRP/4-1];
    logic [67:0]     pred_m3 [0:64*GRP/4-1];
    localparam int OUT_FIFO = 256;                        // output FIFO entries of up to four words (a 64 x 64 run is 16 x 64 words = 256 entries)
    localparam int FCW = $clog2(OUT_FIFO) + 1;            // entry counter width

    localparam int PAW = $clog2(PATCH_QN);                // 11 (HW8: 10): patch address
    localparam int SAW = $clog2(2 * STRIP_LQ);            // 10: strip address
    function automatic logic [PAW-1:0] patch_addr(input logic bf, input logic l, input logic [6:0] r, input logic [2:0] q);
        return PAW'(bf) * PAW'(2 * PATCH_LQ) + PAW'(l) * PAW'(PATCH_LQ) + PAW'(r) * PAW'(PATCH_QPR) + PAW'(q);
    endfunction

    // a single word goes to the memory of its lane; a write of several words (from a multiple of 4) to lanes 0 .. patch_n
    // (HW8: to the lanes from the word's own on, 0 .. patch_n or 4 .. 4 + patch_n of the octet)
    logic [PAW-1:0] patch_waddr;
    logic [NP-1:0] patch_lwe;
    logic [4*PW-1:0] patch_ld [0:NP-1];
    assign patch_waddr = patch_addr(patch_buf, patch_list, patch_row, 3'(patch_w4 >> LSP));
    always_comb begin
        for (int j = 0; j < NP; j++) begin
            if (HW8 != 0) begin
                // lanes j of the low half always take word j of patch_dq; those of the high half word j - 4 when the write starts at the octet's fifth word
                patch_lwe[j] = patch_we && ((patch_n == '0) ? (patch_w4[LSP-1:0] == LSP'(j))
                                                            : ((j >= 4 || !patch_w4[2]) && (4'(j) <= 4'({patch_w4[2], 2'b00}) + 4'(patch_n))));
                patch_ld[j]  = (patch_n == '0) ? patch_dq[0 +: 4*PW] : (j >= 4 && patch_w4[2]) ? patch_dq[(j & 3)*4*PW +: 4*PW] : patch_dq[j*4*PW +: 4*PW];
            end else begin
                patch_lwe[j] = patch_we && ((patch_n == '0) ? (patch_w4[LSP-1:0] == LSP'(j)) : (LSP'(j) <= LSP'(patch_n)));
                patch_ld[j]  = (patch_n == '0) ? patch_dq[0 +: 4*PW] : patch_dq[j*4*PW +: 4*PW];
            end
        end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && patch_we && (patch_n != '0) && (patch_w4[1:0] != 2'd0)) $fatal(1, "mc_filt: patch write of several words not from a multiple of 4");
    always_ff @(posedge clk) if (!rst && patch_we && (6'(patch_w4[LSP-1:0]) + 6'(patch_n) >= 6'(NP))) $fatal(1, "mc_filt: patch write across the end of its quad / octet");
`endif

    // ================================================================ run parameters
    logic        p_list;
    logic        p_buf;
    logic        p_chase;                                // the run follows the writer (K60-94)
    logic [2:0]  p_seq;
    // The writer's progress per patch buffer: the request whose rows were written last and the next quad it will write
    // (rows in order, quads of a row in order). A chasing run reads quad (hr, hk) only once it lies behind that point
    // (the registers follow a write by one clock, as the memory's registered read does). The mark is dropped when the
    // horizontal side finishes a run on the buffer: only the run of a request reads its rows, so a mark never outlives them.
    logic        nx_v [0:1];
    logic [2:0]  nx_seq [0:1];
    logic [6:0]  nx_row [0:1];
    logic [2:0]  nx_q [0:1];                             // (HW8: the next octet)
    logic        p_scaled;                               // x_step or y_step != 1024
    logic        p_quad;                                 // unscaled or warp: the horizontal pass takes a word quad a cycle
    logic        p_warp;                                 // block_warp: 15 x 8 horizontal, 8 x 8 vertical, per-sample taps; on the pair path since 2026-11-12
    logic        p_tx, p_ty;                             // trimmed in x / in y (trim, sampled at start)
    logic signed [9:0] p_wa, p_wb, p_wg, p_wd;
    // the warp run's place: the 8 x 8 the horizontal pass is on, its position in the patch (p_wx, p_wy) and that of the first of its row
    logic [21:0] p_wx, p_wy, p_wx0, p_wy0, n_wx, n_wy;
    logic signed [14:0] p_dxc, p_dyr;  logic signed [15:0] p_dxr;  logic signed [16:0] p_dyc;
    logic [2:0]  p_bx, p_by, p_nbx, p_nby;               // its column and row in 8 x 8s; the run's last ones
    logic        p_first, p_lastb;                       // the run's first 8 x 8 / its last
    logic [3:0]  hwr;                                    // its row, 0 .. 14 (hr: the patch row)
    logic        w_brow;                                 // it is the last of its row
    assign w_brow  = (p_bx == p_nbx);
    assign p_lastb = !p_warp || (w_brow && (p_by == p_nby));
    assign n_wx = w_brow ? p_wx0 + (22'(p_dxr) <<< 2) : p_wx + 22'd524288 + (22'(p_dxc) <<< 3);
    assign n_wy = w_brow ? p_wy0 + 22'd524288 + (22'(p_dyr) <<< 3) : p_wy + (22'(p_dyc) <<< 2);
    logic [4:0]  p_ngrp;                                 // ceil(w / 4)
    logic [6:0]  p_h;
    logic [6:0]  p_nrow;                                 // patch / strip rows to filter
    logic [3:0]  p_bd;
    logic [2:0]  p_mode;
    logic        p_direct, q_direct, v_direct;           // two output words a cycle (direct, not a pair run, not 2 wide)
    logic        p_wide, q_wide, v_wide;                 // ... and its entries whole (wide)
    logic [4:0]  p_wt0;
    logic [3:0]  p_mask;
    logic [2:0]  p_fidx, p_fidy;                         // filter rows of the two passes
    logic [9:0]  p_yf0;
    logic [11:0] p_xs, p_ys;
    logic signed [8:0] tx [0:7];                         // taps of the two passes, unscaled (one phase per run)
    logic signed [8:0] ty [0:7];
    // The two passes of consecutive runs overlap (2026-11-08): the horizontal side runs on p_* (sampled at start); when its
    // last strip word has landed the run is handed over (q_*: one pending run) and the vertical side copies it into v_*
    // when it is free. At most one run in each side, so the filter holds two runs in flight.
    logic [1:0]  p_tag, q_tag, v_tag;
    logic        q_sb;                                   // strip buffer of the pending run
    logic        q_scaled, v_scaled, q_warp, v_warp;     // scaled down the column: a run scaled across only (super-resolution) has one phase and a row a row, as an unscaled one (K60-300)
    logic        q_ty, v_ty;                             // the run's strip has rows 3 .. h + 2 only (trimmed in y)
    logic [6:0]  v_r0;                                   // the strip row that completes output row 0: 7, trimmed in y 3
    assign v_r0 = v_ty ? 7'd3 : 7'd7;
    logic signed [9:0] q_wg, q_wd, v_wg, v_wd;
    logic [15:0] q_wsy, v_wsy;
    logic [2:0]  q_bx, q_by, v_bx, v_by;                 // the 8 x 8's place in the strip (0 unless warp)
    logic        q_cont, q_lastb, v_lastb;               // it belongs to the run of the one before; it is the run's last
    logic [4:0]  q_ngrp, v_ngrp;
    logic [6:0]  q_h, v_h, q_nrow, v_nrow;
    logic [3:0]  q_bd, v_bd;
    logic [2:0]  q_mode, v_mode;
    logic [4:0]  q_wt0, v_wt0;
    logic [3:0]  q_mask, v_mask;
    logic [2:0]  q_fidy, v_fidy;
    logic [9:0]  q_yf0, v_yf0;
    logic [11:0] q_ys, v_ys;
    logic signed [8:0] qty [0:7];
    logic signed [8:0] vty [0:7];
    // scaled: per output group, the four lanes' patch sample offsets and phases, and the last patch word they need
    logic [6:0]  g_int [0:GRP-1][0:3];
    logic [3:0]  g_ph  [0:GRP-1][0:3];
    logic [4:0]  g_lw  [0:GRP-1];

    function automatic logic [2:0] filt_id(input logic [1:0] interp, input logic is_small);
        if (!is_small) return 3'(interp);
        case (interp)
            2'd1: return 3'd5;                           // EIGHTTAP_SMOOTH -> 4-tap smooth
            2'd3: return 3'd3;                           // BILINEAR
            default: return 3'd4;                        // EIGHTTAP, EIGHTTAP_SHARP -> 4-tap regular
        endcase
    endfunction

    // ================================================================ control
    // H_RUN and V_RUN (the warp path at one word / one group a cycle) are no longer entered: warp runs take the pair
    // path since 2026-11-12. The enumerators stay so the profilers' state indices do not move.
    typedef enum logic [2:0] {H_IDLE, H_PRE, H_RUN, H_RUNS, H_DRAIN, H_RUN4} hst_t;   // horizontal side
    typedef enum logic [2:0] {V_IDLE, V_RUN, V_RUNS, V_DRAIN, V_RUN4} vst_t;         // vertical side
    hst_t hst;
    vst_t vst;
    logic        pend;                                   // a run waits between the sides (its strip is complete)
    logic        hb, vb;                                 // strip buffer written by the horizontal side / read by the vertical side
    logic [2:0]  hdrain;                                 // horizontal pipeline drain after the last word issued
    // the testbench's profiler reads `st` through the hierarchy: the vertical side's state, S_H while the horizontal side
    // runs and the vertical side idles (so S_IDLE still means the filter is doing nothing)
    typedef enum logic [2:0] {S_IDLE, S_PRE, S_H, S_HS, S_V, S_VS, S_DRAIN} st_t;
    st_t st;
    always_comb begin
        case (vst)
            V_RUN:   st = S_V;
            V_RUN4:  st = S_V;
            V_RUNS:  st = S_VS;
            V_DRAIN: st = S_DRAIN;
            default: st = (hst == H_IDLE && !pend) ? S_IDLE : (hst == H_PRE) ? S_PRE : (hst == H_RUNS) ? S_HS : S_H;
        endcase
    end
    // cycle counter per state (simulation profiling, TS_PERF=1; read through the hierarchy by the testbench; not in the netlist)
`ifndef SYNTHESIS
    logic [31:0] perf_st [0:31];
    always_ff @(posedge clk) begin
        if (rst) perf_st <= '{default: 32'd0};
        else perf_st[5'(st)] <= perf_st[5'(st)] + 32'd1;
    end
`endif
`ifndef SYNTHESIS
    // runs started by trim (none, x, y, both) and wide runs: simulation only, printed when the simulation ends
    int trim_runs [4]; int wide_runs;
    always_ff @(posedge clk) begin
        if (rst) begin trim_runs <= '{default: 0}; wide_runs <= 0; end
        else if (start) begin
            trim_runs[trim] <= trim_runs[trim] + 1;
            if (wide && direct && (mode != 3'd4) && !(w == 7'd2 && !warp)) wide_runs <= wide_runs + 1;
        end
    end
    final $display("[mc_filt %m] runs by trim: none %0d, x %0d, y %0d, both %0d; wide runs %0d", trim_runs[0], trim_runs[1], trim_runs[2], trim_runs[3], wide_runs);
`endif
    logic [6:0] hr;                                      // horizontal: patch row
    logic [4:0] hk;                                      // horizontal: next word of the row to read (H_RUN4: next quad; HW8: next octet)
    logic [4:0] hg;                                      // horizontal, scaled: the group being completed
    logic [4:0] pg;                                      // S_PRE: group whose positions are computed
    logic [16:0] ppos;                                   // S_PRE: position of lane 0 of group pg
    logic [4:0] vg;                                      // vertical: group
    logic [6:0] vk;                                      // vertical: strip row read (0 .. nrow - 1; scaled: the next one to read)
    logic [6:0] vi;                                      // vertical, scaled: output row
    logic [16:0] vpos;                                   // vertical, scaled: q_i = y_frac0 + y_step i
    logic [3:0] drain;
    // ---------------------------------------------------------------- output FIFO (pair entries, one word a cycle out)
    typedef struct packed {
        logic [1:0]   nw;                                // words - 1: groups g .. g + nw of row y
        logic         two;                               // the words may leave two a cycle
        logic         four;                              // the entry leaves whole (a wide run)
        logic         fin;                               // the run's done marker (no words)
        logic [1:0]   tag;
        logic [3:0]   mask;
        logic [6:0]   y;
        logic [4:0]   g;
        logic [16*PW-1:0] pix;
        logic [4*136-1:0] pair;
    } fent_t;
    fent_t       fifo_ram [0:OUT_FIFO-1];
    fent_t       f_d, f_q, f_cur;                        // entry being written / read ahead / being emitted
    logic        f_we, f_qv, f_curv;  logic [1:0] f_sel;
    logic        f_first;                                // the next output word is the first of its run
    logic [$clog2(OUT_FIFO)-1:0] f_wp, f_rp;
    logic [FCW-1:0] f_cnt;                  // entries in the memory, not yet read ahead
    logic        f_stall, f_empty;
    assign f_stall = (f_cnt >= FCW'(OUT_FIFO - 12));   // the vertical pipeline holds up to 6 entries in flight
    assign f_empty = (f_cnt == '0) && !f_qv && !f_curv && !f_we;
    assign busy = (hst != H_IDLE) || pend || (vst != V_IDLE) || !f_empty;
    // At most four runs alive (started, done not yet pulsed; two until 2026-11-23, when a ready patch waited a third of
    // a frame for the output of two runs to leave at one word a cycle): recon_top keeps four run records, selected by the two-bit
    // tag, and a run's output words stay in the FIFO after the vertical side has moved on, so a third run started
    // then would take the record its words still need (2026-11-09: every inter suite failed without this)
    logic [2:0]  alive;
    // Turnaround (K60-94, 2026-12-23). A run used to leave a side only when the side's pipeline had emptied: seven clocks
    // without a patch read between two runs of the horizontal side, nine without a strip read between two of the
    // vertical one, in runs that are 11 rows of one group for a 4 x 4 chroma block. Now
    //   - the horizontal side hands a run over in the clock after its last patch read (T). The run's last strip word can be
    //     read from T + 7 on, the vertical side's first read is at T + 3 + hdrain at the earliest and the last row of the
    //     first quad comes nrow - 1 reads later, so five rows need no wait and h_owe is what fewer rows lack (a run of
    //     2 or 4 rows, trimmed in y). The strip buffer of a word goes down the pipeline with it (h*_b); the run's
    //     other parameters are used last in T + 2, and a start changes them from T + 3 on. Scaled runs wait as before.
    //   - the vertical side takes the next run from T + 2 on (T its last strip read; v_take). The parameters used behind
    //     the products are a copy (x_*) that follows the run down the pipeline, and the done marker is written behind the
    //     run's last word instead of after a fixed drain. A list 1 run reads the words list 0 parked: its first
    //     output row is read seven clocks after its first strip row unless it is trimmed in y, and then rows of its first
    //     quad follow their writes only from 8 rows on; shorter ones, and scaled runs, wait for the pipeline.
    logic        v_take, v_cont;
    logic        v_end;                                  // the vertical side is on the last strip row of its pass
    logic [2:0]  h_owe;
    assign h_owe  = (p_ty && (p_h < 7'd5)) ? 3'(7'd5 - p_h) : 3'd0;
    assign v_take = pend && ((vst == V_IDLE) || ((vst == V_DRAIN) && ((drain <= 4'd4) || q_cont) && !(q_ty && (q_h < 7'd8))));
    // The next 8 x 8 of the same run follows in the clock after the last read of the one before.
    assign v_end  = (vst == V_RUN4) && (vk == v_nrow - 7'd1);
    assign v_cont = v_end && !f_stall && pend && q_cont;
    assign h_ready = (hst == H_IDLE) && (!pend || v_take) && (alive < 3'd4);
    assign h_buf_busy = ((hst != H_IDLE) ? (2'b01 << p_buf) : 2'b00) | (start ? (2'b01 << rbuf) : 2'b00);
    assign v_active = pend || (vst != V_IDLE) || !f_empty;
    assign perf_flags = {!f_empty, pend, vst != V_IDLE, hst != H_IDLE};
    logic [2:0]  h_rq;                                   // H_RUN4: the quad (HW8: octet) of the row to read
    logic        h_last;                                 // H_RUN4: hk is the row's last read
    // HW8 = 2: emission hk makes groups 4 hk .. 4 hk + 3. An odd one has words 4 hk .. 4 hk + 3 from the octet before; it
    // reads the next octet for the two words after them, unless the row has none (the writer never writes it then, and a
    // chasing run would wait for it for ever)
    if (HW8 == 2) begin : g_hrq
        assign h_rq = 3'((hk + 5'(!p_tx && (6'(p_ngrp) + 6'd2 > {hk[3:0] + 4'd1, 2'b00}))) >> 1);
        assign h_last = (hk == 5'((p_ngrp - 5'd1) >> 2));
    end else begin : g_hrq
        assign h_rq = hk[2:0];
        assign h_last = (hk == (p_tx ? 5'((6'(p_ngrp) - 6'd1) >> LSW) : 5'((6'(p_ngrp) + 6'd1) >> LSW)));   // the quad holding word ngrp + 1 (trimmed in x: word ngrp - 1): the row's last groups
    end
    logic        h_av;                                   // H_RUN4: the quad to read is in the patch
    logic [2:0]  h_lq;                                   // the last quad / octet the read needs
    assign h_lq = (HW8 == 2 && p_warp) ? 3'((7'(p_wx[21:16]) + 7'd14) >> 5) : h_rq;
    assign h_av = !p_chase || (nx_v[p_buf] && (nx_seq[p_buf] == p_seq)
                               && ((hr < nx_row[p_buf]) || ((hr == nx_row[p_buf]) && (h_lq < nx_q[p_buf]))));
    // The strip buffer a pass writes is free once the pass before it has gone to the vertical side (pend low). The
    // first row may go a clock early, with the vertical side on its last read of that buffer: its words land six clocks later.
    logic        h_go;
    assign h_go = h_av && (!pend || (p_warp && (hwr == 4'd0) && v_end));
    assign h_chase = (hst != H_IDLE) && p_chase;
    assign h_seq = p_seq;

    // ---------------------------------------------------------------- memory ports
    // every memory is four lanes at one quad address: a quad pass takes all four, a single-word (scaled, HW8 = 0) read of the patch the lane it asked for
    logic [PAW-1:0] prd_addr;  logic [PAW-1:0] prd_al [0:NP-1];  logic [4*PW-1:0] prd_q, prd_q1;   // patch read (registered data; q1 = one cycle later, with the h1 tags)
    logic [4*PW-1:0] prl_q [0:NP-1];
    logic [4*PW-1:0] prl_q1 [0:NP-1];
    logic [LSP-1:0] prd_ls;
    logic [SAW-1:0] srd_addr;                            // strip read (q1 with the v1 tags)
    logic [63:0] so_q [0:NS-1];                          // the strip lanes at srd_addr
    logic [63:0] sl_q [0:3];                             // the quad the vertical pass reads
    logic [63:0] sl_q1 [0:3];
    logic [SAW-1:0] swr_a01, swr_a23;                       // strip write: lanes 0, 1 at one quad address, lanes 2, 3 at another
    logic [63:0] sw_d [0:NS-1];  logic [NS-1:0] sw_we;
    logic [7:0]  pdr_addr;                               // parked prediction read (q1 with the v1 tags)
    logic [67:0] pl_q [0:3];
    logic [67:0] pl_q1 [0:3];
    logic [7:0]  pwr_addr;  logic [67:0] pk_d [0:3];  logic [3:0] pk_we;
    logic [6:0]  srd_row;
    // the tags of a read, set in its clock: h0_gv, v0_gv say which lane sets have a group (the scaled path across: lane sets 0, 1, HW8 = 0: 0), v0_p that the
    // run uses parked words (modes 2 and up). They are the clock enables of the data registers behind (K60-283)
    logic        h0_v, h0_rd, h0_em, h0_q, h0_s;  logic [NS-1:0] h0_gv;   // h0_s: a scaled read of two groups (HW8 = 2)
   
    logic        v0_v, v0_rd, v0_c, v0_p;  logic [3:0] v0_gv;
    logic [6:0]  v_row;  logic [4:0] v_grp;              // unscaled: the output row and group of the strip row and group being read
    assign v_row = v_warp ? {1'b0, v_by, 3'(vk - v_r0)} : vk - v_r0;
    assign v_grp = v_warp ? {1'b0, v_bx, 1'b0} : vg;
    // the memories are read when a pass issues a read (h0_v, v0_v are set in that clock) and at no other time (K60-283)
    // scaled: output row vi ends with strip row vs_end. The seven before it stay in the window and rows are read in order, each once (K60-300;
    // until then all eight were read for every output row). An output row that ends with the row of the one before (y_step < 1024) reads none
    logic [6:0]  vs_end;  logic vs_rd, vs_c;
    assign vs_end = vpos[16:10] + 7'd7;
    assign vs_rd  = (vk <= vs_end);
    assign vs_c   = (vk >= vs_end);
    logic        prd_re, srd_re, pdr_re;
    assign prd_re = (hst == H_RUN4 && h_go) || hst == H_RUNS;
    logic        p_ring;                                 // HW8 = 2: a warp or scaled run reads eight words from any word on
    assign p_ring = (HW8 == 2) && (p_warp || p_scaled);
    assign srd_re = (vst == V_RUN4 || (vst == V_RUNS && vs_rd)) && !f_stall;
    assign pdr_re = (vst == V_RUN4 || (vst == V_RUNS && vs_c)) && !f_stall;    // the parked words go by output rows
    // one memory a lane: the patch (written by the patch port), the strip (the last two lanes at the address before:
    // the horizontal pass completes two groups of the quad / octet before with every one it reads)
    for (genvar gl = 0; gl < NP; gl++) begin : g_patch
        logic [4*PW-1:0] mem [0:PATCH_QN-1];
        always_ff @(posedge clk) begin
            if (patch_lwe[gl]) mem[patch_waddr] <= patch_ld[gl];
            if (prd_re) prl_q[gl] <= mem[prd_al[gl]];
`ifdef HELD_JUNK
            else prl_q[gl] <= (4*PW)'({2{$urandom}});
`endif
`ifndef SYNTHESIS
            if (px_pkg::sram_clash(prd_re && patch_lwe[gl] && patch_waddr == prd_al[gl])) prl_q[gl] <= ~mem[prd_al[gl]];
`endif
        end
    end
    for (genvar gl = 0; gl < NS; gl++) begin : g_strip
        logic [63:0] mem [0:2*STRIP_LQ-1];
        always_ff @(posedge clk) begin
            if (sw_we[gl]) mem[(gl < NS - 2) ? swr_a01 : swr_a23] <= sw_d[gl];
            if (srd_re) so_q[gl] <= mem[srd_addr];
`ifdef HELD_JUNK
            else so_q[gl] <= {2{$urandom}};
`endif
`ifndef SYNTHESIS
            if (px_pkg::sram_clash(srd_re && sw_we[gl] && ((gl < NS - 2) ? swr_a01 : swr_a23) == srd_addr)) so_q[gl] <= ~mem[srd_addr];
`endif
        end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst) begin               // neither depth is a power of two (K60-303)
        for (int j = 0; j < NP; j++) begin
            if (patch_lwe[j] && 32'(patch_waddr) >= PATCH_QN) $fatal(1, "mc_filt: patch memory %0d is written at %0d, past its end", j, patch_waddr);
            if (prd_re && 32'(prd_al[j]) >= PATCH_QN) $fatal(1, "mc_filt: patch memory %0d is read at %0d, past its end", j, prd_al[j]);
        end
        for (int j = 0; j < NS; j++)
            if (sw_we[j] && 32'((j < NS - 2) ? swr_a01 : swr_a23) >= 2 * STRIP_LQ) $fatal(1, "mc_filt: strip memory %0d is written at %0d, past its end", j, (j < NS - 2) ? swr_a01 : swr_a23);
        // a run's vertical pass reads a strip word, and a list 1 run a parked word, some clocks after it was written (the counts at v_take and h_owe). Too early
        // is a wrong picture; in the very clock of the write it is one in the chip only
        for (int j = 0; j < NS; j++) if (!rst && srd_re && sw_we[j] && ((j < NS - 2) ? swr_a01 : swr_a23) == srd_addr) $fatal(1, "mc_filt: strip memory %0d is read at %0d in the clock of its write", j, srd_addr);
        if (!rst && pdr_re && v_mode >= 3'd2 && pk_we != '0 && pwr_addr == pdr_addr) $fatal(1, "mc_filt: the parked words at %0d are read in the clock of their write", pdr_addr);
        if (srd_re && 32'(srd_addr) >= 2 * STRIP_LQ) $fatal(1, "mc_filt: the strip memories are read at %0d, past their end", srd_addr);
    end
`endif
    for (genvar gl = 0; gl < 4; gl++) begin : g_sq
        assign sl_q[gl] = so_q[gl];
    end
    always_ff @(posedge clk) begin
        prd_ls <= hk[LSP-1:0];
        if (pk_we[0]) pred_m0[pwr_addr] <= pk_d[0];
        if (pk_we[1]) pred_m1[pwr_addr] <= pk_d[1];
        if (pk_we[2]) pred_m2[pwr_addr] <= pk_d[2];
        if (pk_we[3]) pred_m3[pwr_addr] <= pk_d[3];
        if (pdr_re && v_mode >= 3'd2) begin
            pl_q[0] <= pred_m0[pdr_addr]; pl_q[1] <= pred_m1[pdr_addr]; pl_q[2] <= pred_m2[pdr_addr]; pl_q[3] <= pred_m3[pdr_addr];
        end
`ifdef HELD_JUNK
        else for (int j = 0; j < 4; j++) pl_q[j] <= 68'({3{$urandom}});
`endif
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(pdr_re && v_mode >= 3'd2 && pk_we[0] && pwr_addr == pdr_addr)) pl_q[0] <= ~pred_m0[pdr_addr];
        if (px_pkg::sram_clash(pdr_re && v_mode >= 3'd2 && pk_we[1] && pwr_addr == pdr_addr)) pl_q[1] <= ~pred_m1[pdr_addr];
        if (px_pkg::sram_clash(pdr_re && v_mode >= 3'd2 && pk_we[2] && pwr_addr == pdr_addr)) pl_q[2] <= ~pred_m2[pdr_addr];
        if (px_pkg::sram_clash(pdr_re && v_mode >= 3'd2 && pk_we[3] && pwr_addr == pdr_addr)) pl_q[3] <= ~pred_m3[pdr_addr];
`endif
        // clocked for the words of a read only, by the read's tags (h0, v0): the pass that uses them, the lane sets that exist (K60-283)
        if (h0_v && h0_rd && !h0_q) prd_q1 <= prd_q;
        if (h0_v && h0_rd && h0_q) for (int j = 0; j < NP; j++) prl_q1[j] <= prl_q[j];
        for (int j = 0; j < 4; j++) begin
            if (v0_v && v0_rd && v0_gv[j]) sl_q1[j] <= sl_q[j];                                // held until the next row is in: output rows without a read use it again
            if (v0_v && v0_c && v0_p) pl_q1[j] <= pl_q[j];
        end
`ifdef HELD_JUNK
        if (!(h0_v && h0_rd && !h0_q)) prd_q1 <= (4*PW)'({2{$urandom}});
        if (!(h0_v && h0_rd && h0_q)) for (int j = 0; j < NP; j++) prl_q1[j] <= (4*PW)'({2{$urandom}});
        for (int j = 0; j < 4; j++) if (!(v0_v && v0_c && v0_p)) pl_q1[j] <= 68'({3{$urandom}});
`endif
    end
    assign prd_q = prl_q[prd_ls];
    always_comb begin
        prd_addr = patch_addr(p_buf, p_list, hr, p_ring ? {2'b00, p_wx[21]} : p_quad ? h_rq : 3'(hk >> LSP));
        // (a warp read: words q .. q + 4, q = p_wx[21:18]; the lanes before q's own have the next octet's)
        for (int j = 0; j < NP; j++) prd_al[j] = prd_addr + PAW'(p_ring && (4'(j) < {1'b0, p_wx[20:18]}));
        srd_row  = vk;
        srd_addr = SAW'(vb) * SAW'(STRIP_LQ) + SAW'(srd_row) * SAW'(STRIP_QPR) + SAW'(vg >> LSW);
        pdr_addr = (v_scaled ? 8'(vi) : 8'(v_row)) * 8'(GRP / 4) + 8'(v_grp[4:2]);
    end

    // ---------------------------------------------------------------- horizontal pass pipeline
    // h0: read issued (hr, hk), or (scaled) an emit-only cycle for a group whose words are already in the window
    // h1: prd_q1 is word hk of row hr; the window W0 .. W4 holds the previous words (W4 = newest); the 32 samples
    //     and taps of the group are selected and registered
    // h2: 32 products registered      h3: sums rounded      h4: strip[r][g] written
    // Quad reads (H_RUN4, the *_q tags; 2026-11-23, K60-88): h1: prl_q1[0..3] is quad k of row r (words 4k .. 4k + 3), W3 / W4
    // the last two words of the quad before. Group g needs words g .. g + 2, so quad k completes groups 4k - 2 .. 4k + 1:
    // lane set j (0 .. 3) is group 4k - 2 + j, its taps samples 4j + l + t of the 24-sample window {W3, W4, quad}; h*_gv
    // says which of the four exist (>= 0 and < ngrp). Four pipelines (128 products), and the four strip words are written
    // in the h4 cycle: groups 4k - 2, 4k - 1 are lanes 2, 3 of strip quad k - 1, groups 4k, 4k + 1 lanes 0, 1 of quad k.
    // The scaled path uses lane sets 0, 1 (HW8 = 2: the *_s tags, groups 2 hk, 2 hk + 1), HW8 = 0 lane set 0 (one word, one group a cycle).
    logic [6:0] h0_r;  logic [4:0] h0_k, h0_g;
    logic        h1_v, h1_rd, h1_em, h1_q, h1_s, h2_s, h3_s, h4_s;  logic [NS-1:0] h1_gv;  logic [6:0] h1_r;  logic [4:0] h1_k, h1_g;
    logic [4*PW-1:0] W1, W2, W3, W4;
    logic        h2_v, h2_q;  logic [NS-1:0] h2_gv;  logic [6:0] h2_r;  logic [4:0] h2_k, h2_g;
    logic [PW-1:0]      hsamp [0:NS-1][0:3][0:7];        // [lane set][lane][tap]
    logic signed [8:0]  htap  [0:NS-1][0:3][0:7];
    logic        h3_v, h3_q;  logic [NS-1:0] h3_gv;  logic [6:0] h3_r;  logic [4:0] h3_k, h3_g;
    logic signed [PW+8:0] hp [0:NS-1][0:3][0:7];
    logic        h4_v, h4_q;  logic [NS-1:0] h4_gv;  logic [6:0] h4_r;  logic [4:0] h4_k, h4_g;
    logic signed [15:0] hs [0:NS-1][0:3];
    logic        h0_f;  logic [15:0] h0_sx;      // the 8 x 8's first row, its sx4
    logic        h0_b, h1_b, h2_b, h3_b, h4_b;           // the strip buffer the word goes to (hb is the next run's once the run is handed over)
    logic        h1_tx, h2_tx, h3_tx, h4_tx;             // the run's p_tx beside its words

    // the window of a quad / octet read: {W3, W4, the words just read} (W3 = oldest), sample s at [s*PW +: PW]
    logic [(NS+2)*4*PW-1:0] hwin;
    if (HW8 == 2) begin : g_win                              // words 4e .. 4e + 5 of the row
        assign hwin = h1_k[0] ? {prl_q1[1], prl_q1[0], W4, W3, W2, W1}
                              : {prl_q1[5], prl_q1[4], prl_q1[3], prl_q1[2], prl_q1[1], prl_q1[0]};
    end else begin : g_win
        always_comb begin
            hwin[0 +: 4*PW] = W3; hwin[4*PW +: 4*PW] = W4;
            for (int j = 0; j < NS; j++) hwin[(j + 2)*4*PW +: 4*PW] = prl_q1[j];
        end
    end

    // a warp read (HW8 = 2): samples h1_x .. h1_x + 14 of the lanes taken as a ring, i.e. the 8 x 8's row from ix4 - 7 on
    // A scaled read (HW8 = 2, K60-300): the samples from the first one of group 2 hk on, 22 for the eight lanes of two groups (x_step <= 2048);
    // lane i begins at sample h1_o[i] of them (0 .. 2 i), its phase is h1_p[i]. A warp run's lane i begins at sample i
    localparam int NWS = 22;
    logic [NWS*PW-1:0] wsmp;
    logic [3:0] h1_o [0:7];  logic [3:0] h1_p [0:7];
    logic [8*PW-1:0] lsmp [0:7];
    if (HW8 == 2) begin : g_wsmp
        logic [7*4*PW-1:0] wwd;
        logic [9:0] h0_fr;
        logic [4:0] h0_x, h1_x;                          // (beside h0_v, h1_v)
        always_ff @(posedge clk) begin
            h0_x <= p_wx[20:16]; h1_x <= h0_x; h0_fr <= p_wx[15:6];
            for (int i = 0; i < 8; i++) begin
                logic [14:0] pp;
                pp = 15'(h0_fr) + 15'(p_xs) * 15'(i);
                h1_o[i] <= p_warp ? 4'(i) : pp[13:10]; h1_p[i] <= pp[9:6];
            end
        end
        always_comb begin
            for (int k = 0; k < 7; k++) wwd[k*4*PW +: 4*PW] = prl_q1[LSP'(h1_x[4:2] + 3'(k))];
            for (int i = 0; i < NWS; i++) wsmp[i*PW +: PW] = wwd[(i + 32'(h1_x[1:0]))*PW +: PW];
        end
        for (genvar i = 0; i < 8; i++) begin : g_l
            logic [(2*i+1)*8*PW-1:0] ch;                 // the 2 i + 1 places lane i can begin at
            for (genvar k = 0; k <= 2*i; k++) begin : g_k assign ch[k*8*PW +: 8*PW] = wsmp[k*PW +: 8*PW]; end
            always_comb begin
                lsmp[i] = ch[0 +: 8*PW];
                for (int k = 1; k <= 2*i; k++) if (h1_o[i] == 4'(k)) lsmp[i] = ch[k*8*PW +: 8*PW];
            end
        end
    end else begin : g_wsmp
        assign wsmp = '0;
        for (genvar i = 0; i < 8; i++) begin : g_l assign lsmp[i] = '0; assign h1_o[i] = '0; assign h1_p[i] = '0; end
    end

    // sample s (0 .. 19) of the 20-sample window {a, b, c, d, e} (a = oldest)
    function automatic logic [PW-1:0] wsamp(input logic [4*PW-1:0] a, input logic [4*PW-1:0] b, input logic [4*PW-1:0] c,
                                            input logic [4*PW-1:0] d, input logic [4*PW-1:0] e, input logic [4:0] s);
        case (s[4:2])
            3'd0: return a[s[1:0]*PW +: PW];
            3'd1: return b[s[1:0]*PW +: PW];
            3'd2: return c[s[1:0]*PW +: PW];
            3'd3: return d[s[1:0]*PW +: PW];
            default: return e[s[1:0]*PW +: PW];
        endcase
    endfunction

    // Sample x tap, the tap only as wide as its place in the filter needs (K60-292; until then every multiplier took 9 bits). The
    // subpel taps are even, and lie in -4 .. 0, -2 .. 12, -24 .. 30, 8 .. 128 and mirrored (tap 4 at most 126: phase 0 has its 128 on tap 3);
    // the warp taps in -2 .. 4, -18 .. 8, -22 .. 127, -18 .. 127. wp: the lane set also filters warp runs. A trimmed pass has 128 on tap 0
    // (horizontal) or 7 (vertical), which none of these ranges hold: a bit of its own (copy), an AND and an OR behind the product, which is 0 then.
    // That every tap is in its range is proven from the tables (tools/equiv_width.py mc_filt_taps) and checked in simulation (tap_ok)
    function automatic logic signed [8:0] tap_n(input logic signed [8:0] v, input logic wp, input int t);
        if (wp) case (t)
            0, 7: tap_n = 9'(signed'(v[3:0]));
            1, 6: tap_n = 9'(signed'(v[5:0]));
            2, 5: tap_n = 9'(signed'(v[7:0]));
            default: tap_n = v;
        endcase
        else case (t)
            0, 7: tap_n = 9'(signed'({v[2:1], 1'b0}));
            1, 6: tap_n = 9'(signed'({v[4:1], 1'b0}));
            2, 5: tap_n = 9'(signed'({v[5:1], 1'b0}));
            3: tap_n = {1'b0, v[7:1], 1'b0};
            default: tap_n = {2'b0, v[6:1], 1'b0};
        endcase
    endfunction
    function automatic logic copy(input logic signed [8:0] v, input logic on); copy = on && !v[8] && v[7]; endfunction
    localparam int WPN = (HW8 == 2) ? 2 : NS;            // lane sets that filter warp runs: 0, 1 with HW8 = 2 (vertically always)
`ifndef SYNTHESIS
    function automatic logic tap_ok(input logic signed [8:0] v, input logic wp, input int t, input logic on);
        tap_ok = copy(v, on) ? (v == 9'sd128) : (v == tap_n(v, wp, t));
    endfunction
`endif
    // warp filter row for lane l of group g (i2 = 4 g + l - 4) at row i1 (horizontal: patch row - 7; vertical:
    // output row - 4): Round2(base + a i2 + b i1, 10) + 64, in 0 .. 192 when the shear is valid
    // The row term base + b i1 is the same for every lane of a pass row, so it is computed once a row (h_wrow, v_wrow: a
    // running sum since K60-275, a 16 x 8 product before) and each lane adds its own a i2 (area, K60-146 run 23: it was one
    // 16 x 8 product a lane, 32 a filter); 24-bit wrap-around sums, so the order of the additions does not change a bit.
    // (a, b in units of 64: the six bits below pass through)
    function automatic logic [7:0] warp_offs(input logic signed [23:0] row, input logic signed [9:0] a, input logic [4:0] g, input int l);
        logic signed [23:0] sx;
        sx = {18'(row >>> 6) + 18'(a) * 18'(signed'(5'(g) * 5'd4 + 5'(l) - 5'd4)), row[5:0]};
        return 8'(((sx + 24'sd512) >>> 10) + 24'sd64);
    endfunction

    // ---------------------------------------------------------------- vertical pass pipeline
    // v0: reads issued (strip row, vg) and the parked word (output row, vg); scaled: the strip rows
    //     in turn (v0_rd), those that complete an output row tagged to compute, and output rows without a read
    // v1: sl_q1 / pl_q1 are their data; 8-row window shift; samples and taps registered
    // v2: 32 products registered      v3: sums rounded (p); parked word delayed      v4: blend / clip / output, or park
    // Quad reads (V_RUN4, the *_q tags; 2026-11-23, K60-89): sl_q1[0..3] are groups g .. g + 3 of the strip row (g a multiple
    // of 4), pl_q1[0..3] their parked words; lane set j is group g + j with a window and products of its own (v*_gv: it
    // exists).
    logic        v1_p, v2_p, v3_p;  logic [6:0] v0_i;  logic [4:0] v0_g;  logic [3:0] v0_ph;
    logic        v1_v, v1_c;  logic [3:0] v1_gv;  logic [6:0] v1_i;  logic [4:0] v1_g;  logic [3:0] v1_ph;
    logic signed [23:0] h_wrow, v_wrow;                  // the warp row terms of the horizontal row h1_r and the vertical row v1_i
    always_ff @(posedge clk) begin
        if (h0_v) h_wrow <= h0_f ? {18'(h0_sx[15:6]) + 18'(p_wb) - (18'(p_wb) <<< 3), h0_sx[5:0]} : {18'(h_wrow >>> 6) + 18'(p_wb), h_wrow[5:0]};          // sx4 - 7 beta
        if (v0_v && v0_c) v_wrow <= (v0_i[2:0] == 3'd0) ? {18'(v_wsy[15:6]) - (18'(v_wd) <<< 2), v_wsy[5:0]} : {18'(v_wrow >>> 6) + 18'(v_wd), v_wrow[5:0]};   // sy4 - 4 delta
    end
    logic [63:0] vwin [0:3][0:6];                        // per lane set: the 7 strip words before the one just read ([0] = oldest)
    logic        v2_v;  logic [3:0] v2_gv;  logic [6:0] v2_i;  logic [4:0] v2_g;  logic [67:0] v2_pred [0:3];
    logic signed [15:0] vsamp [0:3][0:3][0:7];           // [lane set][lane][tap]
    logic signed [8:0]  vtap  [0:3][0:3][0:7];
    logic        v3_v;  logic [3:0] v3_gv;  logic [6:0] v3_i;  logic [4:0] v3_g;  logic [67:0] v3_pred [0:3];
    logic signed [24:0] vp [0:3][0:3][0:7];
    logic        v4_v;  logic [3:0] v4_gv;  logic [6:0] v4_i;  logic [4:0] v4_g;  logic [67:0] v4_pred [0:3];
    logic signed [16:0] vs [0:3][0:3];                   // the vertical output: 17 bits (compound intermediates)
    // the run parameters used from v3 on, a copy that a run's take loads three clocks later: the words of the run before
    // are past v4 then, and the run's own first word has not reached v3
    logic [2:0]  x_ld;
    logic [1:0]  x_tag, v5_tag;
    logic        x_direct, x_wide;
    logic [3:0]  x_bd, x_mask;
    logic        x_comp;                                 // a run of a compound block: InterRound1 is 7, not 11
    logic [2:0]  x_mode;
    logic [4:0]  x_wt0;
    logic        v0_l, v1_l, v2_l, v3_l, v4_l, v5_l;     // the run's last strip read; v5_l: its last word went to the FIFO last clock
    logic [PW-1:0] pix_max;
    assign pix_max = PW'((13'd1 << x_bd) - 13'd1);      // the vertical side clips
    // v5: the output word of a group: the blend of the parked word (modes 2, 3) with this list's sums, clipped
    function automatic logic [4*PW-1:0] blend4(input logic [67:0] vsum, input logic [67:0] pred, input logic [2:0] md,
                                               input logic [4:0] w0, input logic [PW-1:0] pmax);
        logic [4*PW-1:0] o;
        for (int l = 0; l < 4; l++) begin
            logic signed [21:0] b, p0, p1, w0s;
            w0s = 22'(signed'({1'b0, w0}));
            p0 = 22'(signed'(pred[l*17 +: 17]));
            p1 = 22'(signed'(vsum[l*17 +: 17]));
            case (md)
                3'd2: b = (p0 + p1 + 22'sd16) >>> 5;
                3'd3: b = ((p1 <<< 4) + w0s * (p0 - p1) + 22'sd128) >>> 8;   // the weights add up to 16. As signed: an unsigned operand would make the product unsigned
                default: b = p1;
            endcase
            o[l*PW +: PW] = (b < 22'sd0) ? PW'(0) : (b > 22'(pmax)) ? pmax : PW'(b);
        end
        return o;
    endfunction

    // rows the passes cover: (((h - 1) y_step + 1023) >> 10) + 8
    logic [18:0] nrow_calc;
    assign nrow_calc = 19'(h - 7'd1) * 19'(y_step) + 19'd1023;

    always_ff @(posedge clk) begin
        logic h_hand;                                    // a pass goes to the vertical side in this clock
        done <= 1'b0;
        sw_we <= '0; pk_we <= 4'b0000;
        out_valid <= 1'b0; out_valid_b <= 1'b0; out_wide <= 1'b0; f_we <= 1'b0;
        h0_v <= 1'b0; h0_q <= 1'b0; h0_s <= 1'b0; h0_gv <= '0; v0_v <= 1'b0; v0_l <= 1'b0; v0_gv <= 4'b0000;
        if (f_we) fifo_ram[f_wp] <= f_d;
        if (rst) begin
            f_wp <= '0; f_rp <= '0; f_cnt <= '0; f_qv <= 1'b0; f_curv <= 1'b0; f_sel <= 2'd0; alive <= 3'd0; f_first <= 1'b1;
            hst <= H_IDLE; vst <= V_IDLE; pend <= 1'b0; hb <= 1'b0; vb <= 1'b0; hdrain <= 3'd0;
            nx_v[0] <= 1'b0; nx_v[1] <= 1'b0; p_chase <= 1'b0;
            h1_v <= 1'b0; h2_v <= 1'b0; h3_v <= 1'b0; h4_v <= 1'b0;
            v1_v <= 1'b0; v2_v <= 1'b0; v3_v <= 1'b0; v4_v <= 1'b0;
            v1_l <= 1'b0; v2_l <= 1'b0; v3_l <= 1'b0; v4_l <= 1'b0; v5_l <= 1'b0; x_ld <= 3'd0;
        end else begin
            // ---------------- horizontal side: patch words in, strip words out. A run may start while the vertical side
            // still runs the previous one (the passes of consecutive runs overlap); it is handed over once its strip is complete
`ifndef SYNTHESIS
            if (start && !(hst == H_IDLE && (!pend || v_take))) $fatal(1, "mc_filt: start while not h_ready");
            if (v5_l && v4_v) $fatal(1, "mc_filt: a word in the done marker's clock");
            if (start && warp && (HW8 == 2) && ((w[2:0] != 3'd0) || (h[2:0] != 3'd0) || (w == 7'd0) || (h == 7'd0) || (w > 7'd64) || (h > 7'd64))) $fatal(1, "mc_filt: a warp strip of %0d x %0d", w, h);
            if (start && warp && (HW8 != 2) && ((w_x[21:16] != 6'd0) || (w_y[21:16] != 6'd0))) $fatal(1, "mc_filt: a warp run that does not start at its patch's corner");
            if (hst == H_RUN4 && h_go && p_warp && ((8'(p_wx[21:16]) + 8'd14 >= 8'd72) || (hr >= 7'd72))) $fatal(1, "mc_filt: a warp strip's 8 x 8 (%0d, %0d) needs patch column %0d, row %0d: more than the patch holds", p_bx, p_by, 8'(p_wx[21:16]) + 8'd14, hr);
            if (start && mode == 3'd3 && {1'b0, wt0} + {1'b0, wt1} != 6'd16) $fatal(1, "mc_filt: distance weights %0d and %0d", wt0, wt1);
            for (int j = 0; j < 2; j++) for (int l = 0; l < 4; l++) begin          // the table has 193 rows
                if (HW8 == 2 && h1_v && h1_em && h1_gv[j] && p_warp && warp_offs(h_wrow, p_wa, 5'(j), l) > 8'd192) $fatal(1, "mc_filt: horizontal warp filter %0d", warp_offs(h_wrow, p_wa, 5'(j), l));
                if (v1_v && v1_c && v1_gv[j] && v_warp && warp_offs(v_wrow, v_wg, 5'(j), l) > 8'd192) $fatal(1, "mc_filt: vertical warp filter %0d", warp_offs(v_wrow, v_wg, 5'(j), l));
            end
            for (int l = 0; l < 4; l++) for (int t = 0; t < 8; t++) begin
                for (int j = 0; j < NS; j++) if (h2_v && h2_gv[j] && !tap_ok(htap[j][l][t], j < WPN, t, t == 0)) $fatal(1, "mc_filt: horizontal tap %0d of lane set %0d is %0d, out of its range", t, j, htap[j][l][t]);
                for (int j = 0; j < 4; j++) if (v2_v && v2_gv[j] && !tap_ok(vtap[j][l][t], j < WPN, t, t == 7)) $fatal(1, "mc_filt: vertical tap %0d of lane set %0d is %0d, out of its range", t, j, vtap[j][l][t]);
            end
            if (start && alive == 3'd4 && !done) $fatal(1, "mc_filt: a fifth run started while four are alive");
            // the patch, and with HW8 = 2 the position's six integer bits (p_wx) and the 22 samples of a read (wsmp), hold no more; 7.11.3.3 allows a reference of twice to 1/16 the size
            if (start && !warp && ((x_step != 12'd1024) || (y_step != 12'd1024))
                && ((w > 7'd32) || (h > 7'd32) || (x_step > 12'd2048) || (y_step > 12'd2048) || (x_step < 12'd64) || (y_step < 12'd64)))
                $fatal(1, "mc_filt: a scaled run of %0d x %0d with steps %0d, %0d", w, h, x_step, y_step);
            if (start && (trim != 2'b00) && (warp || (x_step != 12'd1024) || (y_step != 12'd1024))) $fatal(1, "mc_filt: a trimmed run that is warp or scaled");
            if (start && ((trim[0] && (x_frac0[9:6] != 4'd0)) || (trim[1] && (y_frac0[9:6] != 4'd0)))) $fatal(1, "mc_filt: trimmed in a direction whose phase is not 0");
`endif
            h_hand = 1'b0;
            alive <= alive + 3'(start) - 3'(done);       // done is registered: the pulse visible this cycle
            case (hst)
                H_IDLE: if (start) begin
                    p_list <= lst; p_buf <= rbuf;
                    p_chase <= chase && (warp || ((x_step == 12'd1024) && (y_step == 12'd1024))); p_seq <= run_seq;
                    p_scaled <= !warp && ((x_step != 12'd1024) || (y_step != 12'd1024));
                    p_quad <= warp || ((x_step == 12'd1024) && (y_step == 12'd1024));
                    p_tx <= trim[0]; p_ty <= trim[1];
                    p_warp <= warp; p_wa <= w_alpha; p_wb <= w_beta; p_wg <= w_gamma; p_wd <= w_delta; 
                    p_wx <= (warp || HW8 != 2) ? w_x : {6'd0, x_frac0, 6'd0}; p_wy <= w_y; p_wx0 <= (warp || HW8 != 2) ? w_x : {6'd0, x_frac0, 6'd0}; p_wy0 <= w_y; p_dxc <= w_dxc; p_dyc <= w_dyc; p_dxr <= w_dxr; p_dyr <= w_dyr;
                    p_bx <= 3'd0; p_by <= 3'd0; p_first <= 1'b1; hwr <= 4'd0;
                    p_nbx <= (warp && HW8 == 2) ? 3'(w[6:3] - 4'd1) : 3'd0; p_nby <= (warp && HW8 == 2) ? 3'(h[6:3] - 4'd1) : 3'd0;
                    p_ngrp <= warp ? 5'd2 : 5'((w + 7'd3) >> 2); p_h <= warp ? 7'd8 : h;
                    p_nrow <= warp ? 7'd15 : trim[1] ? h + 7'd3 : 7'(nrow_calc[18:10] + 9'd8);   // the row after the last one (trimmed in y: rows 3 .. h + 2)
                    p_bd <= bit_depth; p_mode <= mode; p_direct <= direct && (mode != 3'd4) && !(w == 7'd2 && !warp);
                    p_wide <= wide && direct && (mode != 3'd4) && !(w == 7'd2 && !warp); p_wt0 <= wt0;
                    p_mask <= (w == 7'd2 && !warp) ? 4'b0011 : 4'b1111;
                    p_fidx <= filt_id(interp_x, w <= 7'd4); p_fidy <= filt_id(interp_y, h <= 7'd4);
                    p_yf0 <= y_frac0; p_xs <= x_step; p_ys <= y_step;
                    for (int t = 0; t < 8; t++) begin
                        // a trimmed pass: 128 on the sample it copies, the first of a horizontal window (the patch starts at
                        // x0), the last of a vertical one (the row just read)
                        tx[t] <= trim[0] ? ((t == 0) ? 9'sd128 : 9'sd0) : subpel_tap(filt_id(interp_x, w <= 7'd4), x_frac0[9:6], 3'(t));
                        ty[t] <= trim[1] ? ((t == 7) ? 9'sd128 : 9'sd0) : subpel_tap(filt_id(interp_y, h <= 7'd4), y_frac0[9:6], 3'(t));
                    end
                    p_tag <= run_tag;
                    hr <= warp ? 7'(w_y[21:16]) : trim[1] ? 7'd3 : 7'd0; hk <= 5'd0; hg <= 5'd0;
                    if (!warp && ((x_step != 12'd1024) || (y_step != 12'd1024))) begin
                        pg <= 5'd0; ppos <= 17'(x_frac0); hst <= (HW8 == 2) ? H_RUNS : H_PRE;
                    end else hst <= H_RUN4;
                end
                H_PRE: begin                             // one group per cycle: lane positions p = ppos + l x_step
                    for (int l = 0; l < 4; l++) begin
                        logic [16:0] p;
                        p = ppos + 17'(p_xs) * 17'(l);
                        g_int[pg[3:0]][l] <= p[16:10]; g_ph[pg[3:0]][l] <= p[9:6];
                        if (l == 3) g_lw[pg[3:0]] <= 5'((8'(p[16:10]) + 8'd7) >> 2);
                    end
                    ppos <= ppos + 17'(p_xs) * 17'd4;
                    if (pg == 5'(GRP - 1)) hst <= H_RUNS; else pg <= pg + 5'd1;
                end
                H_RUN4: if (h_go) begin                    // unscaled and warp: one word quad per cycle, groups 4 hk - 2 .. 4 hk + 1 emitted at quad hk (a chasing run: once the writer has passed it); HW8: groups 4 hk .. 4 hk + 3
                    h0_v <= 1'b1; h0_rd <= 1'b1; h0_q <= 1'b1; h0_em <= 1'b1; h0_r <= p_warp ? 7'(hwr) : hr; h0_k <= hk;
                    h0_f <= (hwr == 4'd0); h0_sx <= p_wx[15:0];
                    hwr <= hwr + 4'd1;
                    // trimmed in x: lane sets 2 .. NS - 1 are the groups of the read's first words as ever, lane sets 0, 1 the
                    // groups of its last two words (untrimmed they are the last two groups of the read before)
                    for (int j = 0; j < NS; j++)
                        h0_gv[j] <= (HW8 == 2) ? (8'(hk) * 8'd4 + 8'(j) < 8'(p_ngrp))
                                  : p_tx ? (8'(hk) * 8'(NS) + 8'((j + NS - 2) % NS) < 8'(p_ngrp))
                                         : ((8'(hk) * 8'(NS) + 8'(j) >= 8'd2) && (8'(hk) * 8'(NS) + 8'(j) < 8'(p_ngrp) + 8'd2));
                    if (h_last) begin
                        hk <= 5'd0;
                        if (p_warp ? (hwr == 4'd14) : (hr == p_nrow - 7'd1)) begin
                            hwr <= 4'd0;
                            if (p_lastb) begin hdrain <= h_owe; hst <= H_DRAIN; end
                            else begin                              // the next 8 x 8; this one goes to the vertical side
                                h_hand = 1'b1;
                                p_wx <= n_wx; p_wy <= n_wy; hr <= 7'(n_wy[21:16]); p_first <= 1'b0;
                                if (w_brow) begin p_wx0 <= n_wx; p_wy0 <= n_wy; p_bx <= 3'd0; p_by <= p_by + 3'd1; end
                                else p_bx <= p_bx + 3'd1;
                            end
                        end else hr <= hr + 7'd1;
                    end else hk <= hk + 5'd1;
                end
                H_RUNS: if (HW8 == 2) begin                // scaled: groups 2 hk, 2 hk + 1 a clock, from the eight words that hold them (p_wx: the first one's position)
                    h0_v <= 1'b1; h0_rd <= 1'b1; h0_q <= 1'b1; h0_em <= 1'b1; h0_s <= 1'b1; h0_r <= hr; h0_k <= hk;
                    h0_gv <= NS'({6'({hk, 1'b1}) < 6'(p_ngrp), 1'b1});
                    if (hk == 5'((p_ngrp - 5'd1) >> 1)) begin
                        hk <= 5'd0; p_wx <= p_wx0;
                        if (hr == p_nrow - 7'd1) begin hdrain <= 3'd0; hst <= H_DRAIN; end
                        else hr <= hr + 7'd1;
                    end else begin hk <= hk + 5'd1; p_wx <= p_wx + (22'(p_xs) << 9); end
                end else begin                             // scaled, HW8 = 0: read until group hg's last word is in, emit, next group
                    h0_v <= 1'b1; h0_r <= hr; h0_g <= hg; h0_gv <= NS'(1);
                    if (hk <= g_lw[hg[3:0]]) begin
                        h0_rd <= 1'b1; h0_k <= hk; h0_em <= (hk == g_lw[hg[3:0]]);
                        hk <= hk + 5'd1;
                    end else begin
                        h0_rd <= 1'b0; h0_k <= hk - 5'd1; h0_em <= 1'b1;
                    end
                    if (hk >= g_lw[hg[3:0]]) begin            // this cycle completes group hg
                        if (hg == p_ngrp - 5'd1) begin
                            hg <= 5'd0; hk <= 5'd0;
                            if (hr == p_nrow - 7'd1) begin hdrain <= 3'd4; hst <= H_DRAIN; end
                            else hr <= hr + 7'd1;
                        end else hg <= hg + 5'd1;
                    end
                end
                H_DRAIN: if (hdrain == 3'd0) begin                  // the strip may be read: it is complete before the reads that need it (h_owe)
                    nx_v[p_buf] <= 1'b0;                            // the buffer's rows are used up (a write this cycle sets the mark again, below)
                    h_hand = 1'b1;
                    hst <= H_IDLE;
                end else hdrain <= hdrain - 3'd1;
                default: hst <= H_IDLE;
            endcase
            if (h_hand) begin                                       // a pass goes to the vertical side: a run, or one 8 x 8 of a warp strip
                pend <= 1'b1; hb <= !hb; q_sb <= hb; q_tag <= p_tag;
                q_ty <= p_ty;
                q_scaled <= p_scaled && (p_ys != 12'd1024); q_warp <= p_warp; q_wg <= p_wg; q_wd <= p_wd; q_wsy <= p_wy[15:0]; q_bx <= p_bx; q_by <= p_by; q_cont <= !p_first; q_lastb <= p_lastb;
                q_ngrp <= p_ngrp; q_h <= p_h; q_nrow <= p_nrow; q_bd <= p_bd; q_mode <= p_mode; q_direct <= p_direct; q_wide <= p_wide; q_wt0 <= p_wt0;
                q_mask <= p_mask; q_fidy <= p_fidy; q_yf0 <= p_yf0; q_ys <= p_ys;
                for (int t = 0; t < 8; t++) qty[t] <= ty[t];
            end
            // the writer's progress (after the horizontal side's case: a write wins over the drop of the mark)
            if (patch_we) begin
                nx_v[patch_buf] <= 1'b1; nx_seq[patch_buf] <= patch_seq; nx_row[patch_buf] <= patch_row; nx_q[patch_buf] <= 3'(patch_w4 >> LSP) + 3'd1;
            end
            // ---------------- vertical side: strip words in, prediction out
            case (vst)
                V_IDLE, V_DRAIN: if (vst == V_DRAIN) begin          // (no run to take, else the load below): idle once the done marker is in the FIFO
                    if (drain == 4'd0) vst <= V_IDLE; else drain <= drain - 4'd1;
                end
                V_RUN4: if (!f_stall) begin                // unscaled and warp: a strip quad per cycle, groups vg .. vg + 3 (vg a multiple of 4)
                    // the strip is complete before any read of it that matters: the last horizontal write lands 4
                    // cycles after its issue, and the vertical pass reads rows 0 .. 6 first (written long before)
                    v0_v <= 1'b1; v0_rd <= 1'b1;
                    for (int j = 0; j < 4; j++) v0_gv[j] <= (6'(vg) + 6'(j) < 6'(v_ngrp));
                    // an output row with every strip row from row 7 on; trimmed in y: with every row (rows 3 .. h + 2,
                    // the tap 128 on the row just read)
                    v0_g <= v_grp; v0_c <= v_ty || (vk >= 7'd7); v0_i <= v_row; v0_ph <= v_yf0[9:6];
                    if (vk == v_nrow - 7'd1) begin
                        vk <= v_ty ? 7'd3 : 7'd0;
                        if (6'(vg) + 6'd4 >= 6'(v_ngrp)) begin drain <= 4'd5; v0_l <= v_lastb; vst <= V_DRAIN; end
                        else vg <= vg + 5'd4;
                    end else vk <= vk + 7'd1;
                end
                V_RUNS: if (!f_stall) begin                // scaled: a strip row or an output row a cycle, both where the row read completes one
                    v0_v <= 1'b1; v0_g <= vg;
                    for (int j = 0; j < 4; j++) v0_gv[j] <= (6'(vg) + 6'(j) < 6'(v_ngrp));
                    v0_rd <= vs_rd; v0_c <= vs_c; v0_i <= vi; v0_ph <= vpos[9:6];
                    if (vs_rd) vk <= vk + 7'd1;
                    if (vs_c) begin
                        if (vi == v_h - 7'd1) begin
                            vi <= 7'd0; vpos <= 17'(v_yf0); vk <= 7'd0;      // the next group fills the window anew
                            if (6'(vg) + 6'd4 >= 6'(v_ngrp)) begin drain <= 4'd5; v0_l <= 1'b1; vst <= V_DRAIN; end
                            else vg <= vg + 5'd4;
                        end else begin vi <= vi + 7'd1; vpos <= vpos + 17'(v_ys); end
                    end
                end
                default: vst <= V_IDLE;
            endcase

            if (v_take || v_cont) begin                          // take the pending run, or the next 8 x 8 of the run
                pend <= 1'b0; vb <= q_sb; v_tag <= q_tag;
                v_ty <= q_ty;
                v_scaled <= q_scaled; v_warp <= q_warp; v_wg <= q_wg; v_wd <= q_wd; v_wsy <= q_wsy; v_bx <= q_bx; v_by <= q_by; v_lastb <= q_lastb;
                v_ngrp <= q_ngrp; v_h <= q_h; v_nrow <= q_nrow; v_bd <= q_bd; v_mode <= q_mode; v_direct <= q_direct; v_wide <= q_wide; v_wt0 <= q_wt0;
                v_mask <= q_mask; v_fidy <= q_fidy; v_yf0 <= q_yf0; v_ys <= q_ys;
                for (int t = 0; t < 8; t++) vty[t] <= qty[t];
                vg <= 5'd0; vk <= q_ty ? 7'd3 : 7'd0; vi <= 7'd0; vpos <= 17'(q_yf0);
                vst <= q_scaled ? V_RUNS : V_RUN4;
            end

            v0_p <= (v_mode >= 3'd2); v1_p <= v0_p; v2_p <= v1_p; v3_p <= v2_p;

            // ---------------- horizontal pipeline: a stage's registers are clocked for a word of a lane set that exists
            h1_tx <= p_tx; h2_tx <= h1_tx; h3_tx <= h2_tx; h4_tx <= h3_tx;   // (used behind the products, when a start may have changed them)
            h1_s <= h0_s; h2_s <= h1_s; h3_s <= h2_s; h4_s <= h3_s;
            h0_b <= hb; h1_b <= h0_b; h2_b <= h1_b; h3_b <= h2_b; h4_b <= h3_b;
            h1_v <= h0_v; h1_rd <= h0_rd; h1_em <= h0_em; h1_r <= h0_r; h1_k <= h0_k; h1_g <= h0_g; h1_q <= h0_q; h1_gv <= h0_gv;
            if (h1_v && h1_rd) begin
                if (h1_q) begin
                    W3 <= prl_q1[NP-2]; W4 <= prl_q1[NP-1];                         // the quad's (octet's) last two words, for the next one
                    if (HW8 == 2) begin W1 <= prl_q1[NP-4]; W2 <= prl_q1[NP-3]; end  // (HW8 = 2: its last four)
                end
                else begin W1 <= W2; W2 <= W3; W3 <= W4; W4 <= prd_q1; end
            end
            h2_v <= h1_v && h1_em; h2_r <= h1_r; h2_g <= h1_g; h2_k <= h1_k; h2_q <= h1_q; h2_gv <= h1_gv;
            for (int j = 0; j < NS; j++) if (h1_v && h1_em && h1_gv[j])
                for (int l = 0; l < 4; l++)
                    for (int t = 0; t < 8; t++)
                        if (h1_q) begin
                            // quad reads: lane set j = group 4k - 2 + j, taps = samples 4j + l + t of {W3, W4, quad k}.
                            // One phase per unscaled run; a warp run has a filter row per sample
                            // (trimmed in x: only tap 0 counts, and lane sets 0, 1 are the groups of the read's last two words)
                            if (HW8 != 2 && j < 2 && t == 0) hsamp[j][l][t] <= p_tx ? hwin[(4 * (j + NS) + l)*PW +: PW] : hwin[(4 * j + l)*PW +: PW];
                            else hsamp[j][l][t] <= (HW8 == 2 && j < 2 && (p_warp || h1_s)) ? lsmp[(4 * j + l) & 7][t*PW +: PW] : hwin[(4 * j + l + t)*PW +: PW];
                            if (HW8 == 2)
                                // a warp run is one emission a row, its two groups lane sets 0, 1
                                htap[j][l][t]  <= (p_warp && (j < 2)) ? 9'(warp_tap(warp_offs(h_wrow, p_wa, 5'(j), l), 3'(t)))
                                                : (h1_s && (j < 2)) ? subpel_tap(p_fidx, h1_p[(4 * j + l) & 7], 3'(t)) : tx[t];
                            else
                                htap[j][l][t]  <= p_warp ? 9'(warp_tap(warp_offs(h_wrow, p_wa, 5'({h1_k[2:0], 2'b00}) + 5'(j) - 5'd2, l), 3'(t))) : tx[t];
                        end else if (HW8 != 2 && j == 0) begin
                            // scaled: window words kw - 4 .. kw = {W1 .. W4, prd_q1} on a read cycle (kw = h1_k), else
                            // {-, W1 .. W4}; lane l's first tap is sample g_int - 4 (kw - 4) of it. Without a read the group's last word is the
                            // one before's, so four lanes are less than four samples (x_step < 1024) and no lane begins in word kw - 4
                            logic [6:0] off;
                            off = g_int[h1_g[3:0]][l] + 7'd16 - {h1_k, 2'b00};
                            hsamp[j][l][t] <= h1_rd ? wsamp(W1, W2, W3, W4, prd_q1, 5'(off + 7'(t)))
                                                    : wsamp(W1, W1, W2, W3, W4, 5'(off + 7'(t)));
                            htap[j][l][t]  <= subpel_tap(p_fidx, g_ph[h1_g[3:0]][l], 3'(t));
`ifndef SYNTHESIS
                            if (!rst && h1_v && h1_em && !h1_rd && off < 7'd4) $fatal(1, "mc_filt: a scaled group without a read begins at sample %0d of the window", off);
`endif
                        end
            h3_v <= h2_v; h3_r <= h2_r; h3_g <= h2_g; h3_k <= h2_k; h3_q <= h2_q; h3_gv <= h2_gv;
            for (int j = 0; j < NS; j++) if (h2_v && h2_gv[j])
                for (int l = 0; l < 4; l++)
                    for (int t = 0; t < 8; t++)
                        hp[j][l][t] <= ((PW+9)'(signed'({1'b0, hsamp[j][l][t]})) * (PW+9)'(copy(htap[j][l][t], t == 0) ? 9'sd0 : tap_n(htap[j][l][t], j < WPN, t)))
                                       | (copy(htap[j][l][t], t == 0) ? {2'b00, hsamp[j][l][t], 7'd0} : '0);
            h4_v <= h3_v; h4_r <= h3_r; h4_g <= h3_g; h4_k <= h3_k; h4_q <= h3_q; h4_gv <= h3_gv;
            for (int j = 0; j < NS; j++) if (h3_v && h3_gv[j])
                for (int l = 0; l < 4; l++) begin
                    logic signed [PW+8:0] s;                         // the taps sum to 240 at most in absolute value
                    s = '0;
                    for (int t = 0; t < 8; t++) s = s + hp[j][l][t];
                    hs[j][l] <= 16'((s + (PW+9)'(4)) >>> 3);                  // InterRound0
                end
`ifdef HELD_JUNK
            for (int j = 0; j < NS; j++)
                for (int l = 0; l < 4; l++) begin
                    if (!(h1_v && h1_em && h1_gv[j])) for (int t = 0; t < 8; t++) begin hsamp[j][l][t] <= PW'($urandom); htap[j][l][t] <= 9'($urandom); end
                    if (!(h2_v && h2_gv[j])) for (int t = 0; t < 8; t++) hp[j][l][t] <= (PW+9)'($urandom);
                    if (!(h3_v && h3_gv[j])) hs[j][l] <= 16'($urandom);
                end
`endif
            if (h4_v) begin
                if (h4_q) begin
                    // lane sets 2, 3 (groups 4k, 4k + 1) are lanes 0, 1 of strip quad k; lane sets 0, 1 (groups 4k - 2, 4k - 1)
                    // lanes 2, 3 of quad k - 1: strip lane i takes lane set (i + 2) mod NS (HW8: lane set i, all of quad k)
                    swr_a01 <= SAW'(h4_b) * SAW'(STRIP_LQ) + SAW'(h4_r) * SAW'(STRIP_QPR) + SAW'(h4_s ? h4_k[3:1] : h4_k[2:0]);
                    // (trimmed in x: the last two lanes are groups of this read too)
                    swr_a23 <= SAW'(h4_b) * SAW'(STRIP_LQ) + SAW'(h4_r) * SAW'(STRIP_QPR) + SAW'(h4_s ? h4_k[3:1] : h4_k[2:0]) - ((h4_tx || HW8 == 2) ? SAW'(0) : SAW'(1));
                    for (int i = 0; i < NS; i++) begin
                        // (a scaled read's two groups are lane sets 0, 1: lanes 0, 1 or 2, 3 of the quad)
                        sw_we[i] <= h4_s ? (h4_gv[i & 1] && (h4_k[0] == 1'(i >> 1))) : h4_gv[(i + LS0) % NS];
                        sw_d[i]  <= h4_s ? {hs[i & 1][3], hs[i & 1][2], hs[i & 1][1], hs[i & 1][0]}
                                         : {hs[(i + LS0) % NS][3], hs[(i + LS0) % NS][2], hs[(i + LS0) % NS][1], hs[(i + LS0) % NS][0]};
                    end
                end else begin
                    // a single group (scaled) goes to the memory of its lane
                    swr_a01 <= SAW'(h4_b) * SAW'(STRIP_LQ) + SAW'(h4_r) * SAW'(STRIP_QPR) + SAW'(h4_g >> LSW);
                    swr_a23 <= SAW'(h4_b) * SAW'(STRIP_LQ) + SAW'(h4_r) * SAW'(STRIP_QPR) + SAW'(h4_g >> LSW);
                    sw_we <= NS'(1) << h4_g[LSW-1:0];
                    for (int j = 0; j < NS; j++) sw_d[j] <= {hs[0][3], hs[0][2], hs[0][1], hs[0][0]};
                end
            end

            // ---------------- vertical pipeline
            v1_l <= v0_l; v2_l <= v1_l; v3_l <= v2_l; v4_l <= v3_l; v5_l <= v4_l;
            x_ld <= {x_ld[1:0], v_take};
            if (x_ld[2]) begin
                x_tag <= v_tag; x_direct <= v_direct; x_wide <= v_wide; x_bd <= v_bd; x_mode <= v_mode; x_wt0 <= v_wt0;
                x_comp <= v_mode != 3'd0; x_mask <= v_mask;
            end
            v1_v <= v0_v; v1_c <= v0_c; v1_i <= v0_i; v1_g <= v0_g; v1_ph <= v0_ph; v1_gv <= v0_gv;
            // the window moves when the next row is loaded: sl_q1 is the eighth row until then
            begin
                for (int j = 0; j < 4; j++) if (v0_v && v0_rd && v0_gv[j]) begin
                    for (int i = 0; i < 6; i++) vwin[j][i] <= vwin[j][i + 1];
                    vwin[j][6] <= sl_q1[j];
                end
            end
            // output row i from the 8 strip rows {vwin[0..6], the word just read}
            v2_v <= v1_v && v1_c; v2_i <= v1_i; v2_g <= v1_g; v2_gv <= v1_gv;
            for (int j = 0; j < 4; j++) if (v1_v && v1_c && v1_gv[j]) begin
                if (v1_p) v2_pred[j] <= (v1_g[1] && (j < 2)) ? pl_q1[j | 2] : pl_q1[j];     // (an odd 8 x 8 of a warp strip: groups 2, 3 of the quad)
                for (int l = 0; l < 4; l++)
                    for (int t = 0; t < 8; t++) begin
                        vsamp[j][l][t] <= signed'((t < 7) ? vwin[j][t][l*16 +: 16] : sl_q1[j][l*16 +: 16]);
                        // a warp run is 8 wide: one strip quad a row, its two groups lane sets 0, 1, whatever HW8 (the vertical
                        // pass reads quads in every build). Lane sets 2, 3 must not look: their offset runs past the table
                        vtap[j][l][t]  <= (v_warp && (j < 2)) ? 9'(warp_tap(warp_offs(v_wrow, v_wg, 5'(j), l), 3'(t)))
                                        : v_scaled ? subpel_tap(v_fidy, v1_ph, 3'(t)) : vty[t];
                    end
            end
            v3_v <= v2_v; v3_i <= v2_i; v3_g <= v2_g; v3_gv <= v2_gv;
            for (int j = 0; j < 4; j++) if (v2_v && v2_gv[j]) begin
                if (v2_p) v3_pred[j] <= v2_pred[j];
                for (int l = 0; l < 4; l++)
                    for (int t = 0; t < 8; t++)
                        vp[j][l][t] <= (25'(vsamp[j][l][t]) * 25'(copy(vtap[j][l][t], t == 7) ? 9'sd0 : tap_n(vtap[j][l][t], j < WPN, t)))
                                       | (copy(vtap[j][l][t], t == 7) ? {{2{vsamp[j][l][t][15]}}, vsamp[j][l][t], 7'd0} : '0);
            end
            v4_v <= v3_v; v4_i <= v3_i; v4_g <= v3_g; v4_gv <= v3_gv;
            for (int j = 0; j < 4; j++) if (v3_v && v3_gv[j]) begin
                if (v3_p) v4_pred[j] <= v3_pred[j];
                for (int l = 0; l < 4; l++) begin
                    logic signed [27:0] s;
                    s = 28'sd0;
                    for (int t = 0; t < 8; t++) s = s + 28'(vp[j][l][t]);
                    vs[j][l] <= x_comp ? 17'((s + 28'sd64) >>> 7) : 17'((s + 28'sd1024) >>> 11);
                end
            end
`ifdef HELD_JUNK
            for (int j = 0; j < 4; j++) begin
                if (!(v1_v && v1_c && v1_gv[j] && v1_p)) v2_pred[j] <= 68'({3{$urandom}});
                if (!(v2_v && v2_gv[j] && v2_p)) v3_pred[j] <= 68'({3{$urandom}});
                if (!(v3_v && v3_gv[j] && v3_p)) v4_pred[j] <= 68'({3{$urandom}});
                for (int l = 0; l < 4; l++) begin
                    if (!(v1_v && v1_c && v1_gv[j])) for (int t = 0; t < 8; t++) begin vsamp[j][l][t] <= 16'($urandom); vtap[j][l][t] <= 9'($urandom); end
                    if (!(v2_v && v2_gv[j])) for (int t = 0; t < 8; t++) vp[j][l][t] <= 25'($urandom);
                    if (!(v3_v && v3_gv[j])) vs[j][l] <= 17'($urandom);
                end
            end
`endif
            // v5: park, or blend / clip into the output FIFO
            if (v4_v) begin
                if (x_mode == 3'd1) begin
                    // a quad (groups v4_g .. v4_g + 3, those that exist) to the lanes; a single group to the memory of its lane
                    pwr_addr <= 8'(v4_i) * 8'(GRP / 4) + 8'(v4_g[4:2]);
                    pk_we <= v4_g[1] ? {v4_gv[1:0], 2'b00} : v4_gv;
                    for (int j = 0; j < 4; j++)
                        pk_d[j] <= (v4_g[1] && (j >= 2)) ? {vs[j & 1][3], vs[j & 1][2], vs[j & 1][1], vs[j & 1][0]} : {vs[j][3], vs[j][2], vs[j][1], vs[j][0]};
                end else begin
                    f_we <= 1'b1;
                    f_d.nw <= v4_gv[3] ? 2'd3 : v4_gv[2] ? 2'd2 : v4_gv[1] ? 2'd1 : 2'd0;
                    f_d.fin <= 1'b0; f_d.tag <= x_tag; f_d.mask <= x_mask; f_d.two <= x_direct; f_d.four <= x_wide;
                    f_d.y <= v4_i; f_d.g <= v4_g;
                    for (int j = 0; j < 4; j++) begin
                        f_d.pix[j*4*PW +: 4*PW] <= blend4({vs[j][3], vs[j][2], vs[j][1], vs[j][0]}, v4_pred[j], x_mode, x_wt0, pix_max);
                        f_d.pair[j*136 +: 136]  <= {vs[j][3], vs[j][2], vs[j][1], vs[j][0], v4_pred[j]};
                    end
                end
            end

            // the run's done marker, in the clock after its last word (the next run's first word comes three later at the earliest)
            if (v4_v && v4_l) v5_tag <= x_tag;
            if (v5_l) begin f_we <= 1'b1; f_d <= '0; f_d.fin <= 1'b1; f_d.tag <= v5_tag; end

            // ---------------- output FIFO: entries in, one word a cycle out (f_q reads ahead of f_cur, so an entry of
            // n words costs n cycles)
            begin
                logic fin, take, rd;
                fin = 1'b0;
                // A run's words used to start at least 15 cycles after the previous run's last one (drain + warm-up), so the
                // read-modify-write blends of an OBMC / inter-intra / masked run (a few cycles behind their words) never met
                // the direct writes of the next run on the frame-memory port; out of the FIFO the runs are back to back,
                // so the first word of a run waits for those pipelines (2026-11-09: 'fb4 write port claimed twice: mc 1 ob 1')
                if (f_curv && (f_cur.fin || !(v_hold || (f_first && out_wait)))) begin      // (the done marker of a run is no word: it passes under v_hold)
                    if (f_cur.fin) begin done <= 1'b1; done_tag <= f_cur.tag; fin = 1'b1; f_first <= 1'b1; end
                    else begin
                        f_first <= 1'b0;
                        out_valid <= 1'b1; out_tag <= f_cur.tag; out_y <= f_cur.y; out_mask <= f_cur.mask;
                        out_x <= {f_cur.g, 2'b00} + {3'd0, f_sel, 2'b00};
                        out_pix4 <= f_cur.pix[32'(f_sel)*4*PW +: 4*PW]; out_pair <= f_cur.pair[32'(f_sel)*136 +: 136];
                        out_n <= f_cur.nw; out_pix16 <= f_cur.pix;
                        if (f_cur.four) begin out_wide <= 1'b1; fin = 1'b1; end         // the whole entry
                        else if (f_cur.two && f_sel != f_cur.nw) begin                 // the next word of the entry with it
                            out_valid_b <= 1'b1; out_pix4_b <= f_cur.pix[(32'(f_sel) + 1)*4*PW +: 4*PW];
                            if (f_sel + 2'd1 == f_cur.nw) fin = 1'b1; else f_sel <= f_sel + 2'd2;
                        end else if (f_sel == f_cur.nw) fin = 1'b1; else f_sel <= f_sel + 2'd1;
                    end
                end
                take = (!f_curv || fin) && f_qv;
                if (take) begin f_cur <= f_q; f_curv <= 1'b1; f_sel <= 2'd0; end
                else if (fin) begin f_curv <= 1'b0; f_sel <= 2'd0; end
                rd = (!f_qv || take) && (f_cnt != '0);
                if (rd) begin f_q <= fifo_ram[f_rp]; f_qv <= 1'b1; f_rp <= f_rp + 1'b1; end
                else if (take) f_qv <= 1'b0;
`ifndef SYNTHESIS
                if (px_pkg::sram_clash(rd && f_we && f_wp == f_rp)) f_q <= ~fifo_ram[f_rp];
`endif
                if (f_we) f_wp <= f_wp + 1'b1;
                f_cnt <= f_cnt + FCW'(f_we) - FCW'(rd);
            end
        end
    end
endmodule
