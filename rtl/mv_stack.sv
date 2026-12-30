// find_mv_stack (7.10.2) for one block: single or compound reference, inter or intra (block copy) frame.
// Builds RefStackMv / WeightStack with the spec's processes in the spec's order: global motion vectors (7.10.2.1),
// the scans of row -1, col -1 and the top-right point (candidates with the neighbour's reference(s) matching,
// GLOBALMV neighbours substituted by the global vector), the nearest bookkeeping (REF_CAT_LEVEL), the temporal
// candidates from the motion field band (7.10.2.5 / .6), the top-left point, rows -3 / -5, cols -3 / -5, the two
// sorts (7.10.2.11), the extra search when fewer than two candidates were found (7.10.2.12: sign-bias-flipped
// neighbours; compound combinations of same-reference and different-reference neighbours), the contexts
// (NewMvContext / RefMvContext / ZeroMvContext / DrlCtxStack) and the clamping (7.10.2.14). PredMv for intra block
// copy (assign_mv's stack[0] | stack[1] | fallback) is delivered as before.
// Neighbour data comes from mv_mem (mv_ent_t) and the motion field from mf_band, both read ahead (K60-209): the
// addresses of the scans' first positions go out one a clock without waiting for the answers; the temporal positions
// likewise, one a clock and list. Which entries the scans read follows from the block's place and size alone, so
// that reading begins with the block (`pre`), while its skip, is_inter and reference symbols are decoded, into a store
// of eight (K60-231). `start` comes with the references: the mode contexts are formed from the whole store at once, and
// the stack takes an entry a clock, in the spec's order.
// docs/mv-stack-clocks.md has the measurement and the timing. tb/tile_model.find_mv_stack is the reference.
module mv_stack
  import syn_pkg::*;
  import blk_tables_pkg::*;
(
    input  logic        clk,
    input  logic        rst,
    input  hdr_t        hdr,
    input  ihdr_t       ihdr,
    input  logic        idle,                 // no block: the read-ahead stops and its store is emptied
    input  logic        pre,                  // read ahead for the block at r, c of size bs, which hold from here to done; mv_mem's port is this module's
    input  logic        start,                // its references are there: a clock after pre at the earliest
    input  logic [MIW-1:0] r, c,                 // MiRow, MiCol
    input  logic [4:0]  bs,                   // MiSize
    input  logic [3:0]  ref0, ref1,           // RefFrame[0..1]: 0 INTRA_FRAME, 1 .. 7 LAST .. ALTREF, 15 NONE
    input  logic        is_comp,              // RefFrame[1] > INTRA_FRAME
    output logic        busy,
    output logic        done,                 // 1-cycle pulse; every output valid from then until the next start
    output logic        ctx_ok,               // 1-cycle pulse, before done or with it: new_mv_ctx, ref_mv_ctx valid from then (K60-41; zero_mv_ctx: zero_ok)
    output logic signed [17:0] pred_row, pred_col,          // intra block copy: assign_mv's PredMv
    output logic [3:0]  n_found,              // NumMvFound
    output logic signed [17:0] st0_row [4], st0_col [4],    // RefStackMv[0..3][0] (clamped)
    output logic signed [17:0] st1_row [4], st1_col [4],    // RefStackMv[0..3][1]
    output logic signed [17:0] gmv_row [2], gmv_col [2],    // GlobalMvs
    output logic [2:0]  new_mv_ctx, ref_mv_ctx,
    output logic        zero_mv_ctx,
    output logic        zero_ok,              // zero_mv_ctx is final (from then until the next start)
    output logic [1:0]  drl_ctx [3],          // DrlCtxStack[0..2]
    // mv_mem read port (entry and its written-this-frame bit valid the cycle after the address)
    output logic        rd,                   // this clock's read is used (ent_a takes its answer)
    output logic [MIW-1:0] rd_row, rd_col,
    input  mv_ent_t     rd_ent,
    input  logic        rd_written,
    // motion field band read port
    output logic        mf_re,               // a read; its answer is taken MF_LAT clocks later
    output logic [2:0]  mf_ref,
    output logic [MIW-2:0] mf_y8, mf_x8,
    input  logic        mf_valid,
    input  logic signed [15:0] mf_row, mf_col
);
    localparam int REF_CAT_LEVEL = 640;
    localparam int MF_LAT = 3;                // mf_band: the entry, K, the products (rtl/mf_band.sv)
    // The block's references, compound flag and the header bits the candidate logic reads, registered at start
    // (timing, K60-163): rf0 / rf1 of blk_syntax (fan-out 175) and the frame header's gm_type / allow_hp_mv went
    // through sp_cl / use_g / lower_prec and the 8-way stack compare into the CE of weight / st_row0 / st_col0 /
    // st_row1 / st_col1, 20 to 24 levels, -0.171 ns in u200-k4b590-2fdcb8e. blk_syntax sets rf0 / rf1 / is_comp
    // before S_MVS and holds them until done (S_MVS_W), and the header does not change inside a tile, so every state
    // after M_IDLE sees the same values; M_IDLE itself reads none of them.
    logic [3:0] ref0_q, ref1_q;
    logic comp;                               // compound block (never in the intra-only build)
    logic gbig0_q, gbig1_q;                   // GmType[RefFrame[0 / 1]] > TRANSLATION
    logic hp_q, fint_q;                       // allow_high_precision_mv, force_integer_mv
    localparam int MV_BORDER = 128;
    localparam int INTRABC_DELAY_PIXELS = 256;
    localparam logic [1:0] TRANSLATION = 2'd1;

    // ---------------------------------------------------------------- block geometry
    logic [5:0] bw4, bh4;
    assign bw4 = num4x4w(bs);
    assign bh4 = num4x4h(bs);
    logic [MIW-1:0] mi_rows, mi_cols;
    assign mi_rows = hdr.mi_rows;
    assign mi_cols = hdr.mi_cols;

    function automatic logic is_inside(input logic signed [MIS-1:0] rr, input logic signed [MIS-1:0] cc);
        is_inside = (cc >= MIS'(signed'({2'b0, hdr.mi_col_start}))) && (cc < MIS'(signed'({2'b0, hdr.mi_col_end}))) &&
                    (rr >= MIS'(signed'({2'b0, hdr.mi_row_start}))) && (rr < MIS'(signed'({2'b0, hdr.mi_row_end})));
    endfunction

    // ---------------------------------------------------------------- header lookups by reference frame (1 .. 7)
    function automatic logic [1:0] gmt(input logic [3:0] rf);            // GmType[rf] (IDENTITY for INTRA / NONE)
        gmt = (rf >= 4'd1 && rf <= 4'd7) ? ihdr.gm_type[2 * (rf - 4'd1) +: 2] : 2'd0;
    endfunction
    function automatic logic sbias(input logic [3:0] rf);                // RefFrameSignBias[rf]
        sbias = (rf >= 4'd1 && rf <= 4'd7) ? ihdr.ref_sign_bias[3'(rf - 4'd1)] : 1'b0;
    endfunction
    // gm_params[rf][j] for rf 1 .. 7, 0 otherwise: seven constant slices and a select by rf (until 2026-12-01 one
    // part-select at a variable offset 144 (rf - 1) + 24 j, which Vivado built as a shifter over the 1,008 bits)
    function automatic logic signed [23:0] gmp(input logic [3:0] rf, input int j);
        gmp = 24'sd0;
        for (int i = 1; i <= 7; i++) if (rf == 4'(i)) gmp = signed'(ihdr.gm_params[24 * (6 * (i - 1) + j) +: 24]);
    endfunction

    function automatic logic signed [30:0] gm_half(input logic signed [23:0] v); gm_half = 31'(signed'(v[14:1])); endfunction

    // lower_mv_precision (7.10.2.10)
    function automatic logic signed [17:0] lower_prec(input logic signed [17:0] v);
        logic [17:0] a, a_int;
        if (hp_q) lower_prec = v;
        else if (fint_q) begin
            a = (v < 0) ? 18'(-v) : 18'(v);
            a_int = (a + 18'd3) >> 3;
            lower_prec = (v > 0) ? 18'(signed'(a_int << 3)) : -18'(signed'(a_int << 3));
        end else if (v[0]) lower_prec = (v > 0) ? v - 18'sd1 : v + 18'sd1;
        else lower_prec = v;
    endfunction
    // round2signed on the global motion sums
    function automatic logic signed [43:0] r2s(input logic signed [43:0] v, input int n);
        logic signed [43:0] a;
        a = (v < 0) ? -v : v;
        a = (a + (44'sd1 <<< (n - 1))) >>> n;
        r2s = (v < 0) ? -a : a;
    endfunction

    // ---------------------------------------------------------------- the stack
    logic signed [17:0] st_row0 [8], st_col0 [8], st_row1 [8], st_col1 [8];
    logic [15:0] weight [8];
    logic [3:0]  n_nearest;
    logic signed [17:0] g_row [2], g_col [2];        // GlobalMvs
    logic        zero_ctx;
    logic        near_done;                          // the nearest scans are in (M_NEAR has been)
    logic [1:0]  drl [3];
    logic [2:0]  nctx, rctx;
    always_comb begin
        for (int k = 0; k < 4; k++) begin st0_row[k] = st_row0[k]; st0_col[k] = st_col0[k]; st1_row[k] = st_row1[k]; st1_col[k] = st_col1[k]; end
        for (int k = 0; k < 2; k++) begin gmv_row[k] = g_row[k]; gmv_col[k] = g_col[k]; end
        for (int k = 0; k < 3; k++) drl_ctx[k] = drl[k];
        new_mv_ctx = nctx; ref_mv_ctx = rctx; zero_mv_ctx = zero_ctx;
    end

    // ---------------------------------------------------------------- control
    typedef enum logic [3:0] {P_ROW1, P_COL1, P_TR, P_TPL, P_TL, P_ROW3, P_COL3, P_ROW5, P_COL5, P_END} phase_t;
    typedef enum logic [5:0] {M_IDLE, M_SCAN, M_NEAR, M_TPL,
                              M_SORT, M_EXTRA, M_EX_ISSUE, M_EX_WAIT, M_EX_WAIT2, M_EX_P0, M_EX_P1, M_EX_COMB, M_FILL,
                              M_CLAMP, M_SEL} st_t;
    st_t st;
    // The global motion vectors have their own four clocks a list (the second list two behind the first), beside the scans' first reads (K60-41): a candidate is
    // replaced by one only with a GmType above TRANSLATION (gbig0_q / gbig1_q), so without that the scan does not wait.
    logic [3:0]  gv, gl;                      // stage k at work: parameters / products / sums / rounded; for which list
    logic [1:0]  g_typ_d;                     // the sums' GmType
    logic signed [43:0] g_xc, g_yc;           // the sums (a TRANSLATION's parameters)
    logic gbig_now, gbig_q;                   // a list's candidates may be replaced: the scan waits for the vectors
    // The entries' way into the stack: mv_mem's data is registered (ent_a, timing rung 2b, 2026-11-10: it leaves its
    // UltraRAM cascade 3.7 ns after the clock), pushed into the store if it is a candidate for some reference, and popped
    // into ent_q, its MVs lowered on the way (K60-41). M_EX_WAIT2 captures the extra search's entries in ent_a.
    mv_ent_t     ent_a;
    logic        wr_a, qa;                    // ent_a's written bit; it is a scanned entry
    typedef struct packed {
        logic        nearest;                 // of the nearest scans (row -1, col -1, top right)
        logic        left;                    // of a column scan
        logic [5:0]  len;                     // half its weight
        logic        big, globalmv_fam, newmv_fam;    // big: 8x8 at least
        logic [3:0]  ref0, ref1;
        logic signed [15:0] mv_row, mv_col, mv1_row, mv1_col;
    } cand_t;
    localparam int NQ = 8;
    cand_t       fq [NQ];
    logic [NQ-1:0] fq_v;
    logic [2:0]  fq_wp, fq_rp;
    logic [3:0]  fq_n;                        // entries in the store
    cand_t       push_d, ent_q, fq_head;
    logic        push, pop, use_q, qv;        // qv: ent_q waits to be used; use_q: it is, in this clock
    logic signed [17:0] lp_r0, lp_c0, lp_r1, lp_c1;      // ent_q's two MVs through lower_prec
    logic [3:0]  near_n;                      // nearest entries in the store and ent_q
    logic        near_open, all_open;         // the reader may still bring a nearest entry / any entry
    logic        near_more, more;             // one is left after this clock's
    // A scan's geometry follows from its phase and the block alone (after the odd-position adjustment; away: |delta| > 1;
    // skip: the block has no such scan). Two readers: the scan of the entry that arrived (ph_a) and the scan being read (sg_ph).
    typedef struct packed {
        logic is_row, is_point, away, step16, skip;
        logic signed [MIS-1:0] d_row, d_col;
        logic [5:0] end4;
    } scan_t;
    function automatic scan_t scan_of(input phase_t p);
        logic [MIW-1:0] rem, e;
        scan_of = '0; rem = '0; e = '0;
        case (p)
            P_ROW1, P_ROW3, P_ROW5: begin
                scan_of.is_row = 1'b1;
                rem = mi_cols - c;                               // end4 = Min(Min(bw4, MiCols - MiCol), 16), compared at full width
                e = (MIW'(bw4) < rem) ? MIW'(bw4) : rem;
                scan_of.end4 = (e > MIW'(16)) ? 6'd16 : 6'(e);
                scan_of.step16 = (bw4 >= 6'd16);
                if (p != P_ROW1) begin
                    scan_of.away = 1'b1;
                    scan_of.d_row = ((p == P_ROW3) ? -MIS'(3) : -MIS'(5)) + MIS'(signed'({12'b0, r[0]}));
                    scan_of.d_col = MIS'(1) - MIS'(signed'({12'b0, c[0]}));
                end else scan_of.d_row = -MIS'(1);
                scan_of.skip = (p == P_ROW5) && (bh4 == 6'd1);  // rows -5 only for bh4 > 1
            end
            P_COL1, P_COL3, P_COL5: begin
                rem = mi_rows - r;
                e = (MIW'(bh4) < rem) ? MIW'(bh4) : rem;
                scan_of.end4 = (e > MIW'(16)) ? 6'd16 : 6'(e);
                scan_of.step16 = (bh4 >= 6'd16);
                if (p != P_COL1) begin
                    scan_of.away = 1'b1;
                    scan_of.d_row = MIS'(1) - MIS'(signed'({12'b0, r[0]}));
                    scan_of.d_col = ((p == P_COL3) ? -MIS'(3) : -MIS'(5)) + MIS'(signed'({12'b0, c[0]}));
                end else scan_of.d_col = -MIS'(1);
                scan_of.skip = (p == P_COL5) && (bw4 == 6'd1);
            end
            P_TR: begin
                scan_of.is_point = 1'b1; scan_of.d_row = -MIS'(1); scan_of.d_col = MIS'(signed'({7'b0, bw4}));
                scan_of.skip = ((bw4 > bh4 ? bw4 : bh4) > 6'd16);  // no top-right scan for big blocks
            end
            P_TL: begin scan_of.is_point = 1'b1; scan_of.d_row = -MIS'(1); scan_of.d_col = -MIS'(1); end
            default: scan_of.skip = 1'b1;
        endcase
    endfunction
    function automatic logic signed [MIS-1:0] scan_r(input scan_t s, input logic [5:0] k);
        scan_r = MIS'(signed'({2'b0, r})) + s.d_row + ((s.is_row || s.is_point) ? MIS'(0) : MIS'(signed'({7'b0, k})));
    endfunction
    function automatic logic signed [MIS-1:0] scan_c(input scan_t s, input logic [5:0] k);
        scan_c = MIS'(signed'({2'b0, c})) + s.d_col + (s.is_row ? MIS'(signed'({7'b0, k})) : MIS'(0));
    endfunction
    /* verilator lint_off UNUSEDSIGNAL */     // its entry is here: the offsets it was read at are not looked at again
    scan_t       cs;                      // the scan of the entry in ent_a
    /* verilator lint_on UNUSEDSIGNAL */
    scan_t       gs;                      // the scan being read
    // The reader (K60-209, K60-231). A slot is one position of one scan: ROW1, COL1, TR, TL, ROW3, COL3, ROW5, COL5, each
    // scan's first position, one address a clock from pre on. A slot the block does not have, or outside the tile, is
    // passed in a clock without a read (sg_real). v1 / v2 / qa follow a slot through mv_mem's two clocks into ent_a, with its
    // scan and offset (ph_* / i_*). A scan that goes on past the position that arrived (i_a + cand_len < end4) drops the
    // slots behind it, and the reader starts again at that scan's next position. No slot goes out without room for it.
    logic        sg_v, sg_go, sg_issue, sg_real, sg_room;   // a slot is due (sg_go: or it is pre's); it is read this clock
    phase_t      sg_ph, sg_ph_now, ph_1, ph_2, ph_a;
    logic [5:0]  sg_i, sg_i_now, i_1, i_2, i_a;
    logic        v1, v2;                      // slot in mv_mem, at its output
    logic signed [MIS-1:0] sg_r, sg_c;
    logic        a_cont;                      // ent_a's scan goes on
    // the mode contexts: what the entries used so far have found, and with those still in the store
    logic        fna, fnl, fa, fl, fnew;      // a match in the nearest scans above / left, in all scans above / left, a NEWMV one in the nearest
    logic        xna, xnl, xa, xl, xnew;
    logic        ctx_done;
    // Temporal read-ahead: the positions go out one a clock (and list) once at most three nearest entries are left to use
    // (tg_go), which puts the first candidate's add behind M_NEAR and the global vectors; xw (in the band; [MF_LAT]: its answer) / x3
    // (tc_*: add) follow each read. tg_done: every position has gone out (or the frame has no motion field).
    logic        tg_go, tg_on, tg_v, tg_l, tg_done;   // tg_on: they have begun; tg_l: the second list's read of the position (compound)
    logic [MF_LAT:1] xw_v, xw_l, xw_zero;
    logic        x3_v, x3_zero, h_v0;   // *_zero: the (0, 0) position; h_v0: list 0 was valid
    logic        tpl_fin;                     // no temporal candidate is still to be projected
    logic        z0;                          // the (0, 0) position goes out (or is outside the tile)
    logic [MF_LAT+1:1] zw;                    // ... on that way: zero_ctx is final after the last
    logic [5:0]  cand_len;
    logic [15:0] cand_w;
    logic [7:0]  hit;                         // stack match (idx < n_found)
    // candidate of the current step (spatial: from ent_q; temporal: tc*; extra: ex*)
    logic signed [17:0] cand_r0, cand_c0, cand_r1, cand_c1;
    logic        sp_ok;                       // spatial: the neighbour is a candidate
    logic        sp_cl;                       // single: which of the neighbour's lists matches
    // sorting
    logic [6:0]  s_inv;                       // entries k, k + 1 are of one part (nearest, the rest) and in the wrong order
    logic [6:0]  s_swap;                      // the pairs exchanged in this clock: no two share an entry
    // global motion
    logic [1:0]  g_typ;
    logic signed [23:0] gp [6];
    logic signed [16:0] g_x, g_y;
    logic signed [43:0] g_p1, g_p2, g_p3, g_p4;
    // temporal
    logic [5:0]  t_dr, t_maxr, t_maxc, t_stepr, t_stepc;
    logic signed [6:0] t_dc;
    logic [1:0]  t_ext;                       // 0 grid, 1 .. 3 extension positions
    logic signed [MIS-1:0] t_row, t_col;
    logic signed [17:0] tc_r0, tc_c0, tc_r1, tc_c1;
    // extra search
    logic        ex_pass;
    logic signed [17:0] e_mv0r, e_mv0c, e_mv1r, e_mv1c;      // ent_a's MVs, sign-extended
    logic [5:0]  ex_idx, ex_num;
    logic signed [MIS-1:0] ex_row, ex_col;
    logic [1:0]  id_cnt [2], diff_cnt [2];
    logic signed [17:0] id_r [2][2], id_c [2][2], diff_r [2][2], diff_c [2][2];
    logic [3:0]  ex_ref;
    logic signed [17:0] ex_mr, ex_mc;         // the neighbour's MV of the list being processed
    logic signed [17:0] ex_r0, ex_c0;         // single: the (sign-flipped) candidate

    logic        use_g;                  // spatial single-reference candidate: GLOBALMV substitution
    assign e_mv0r = 18'(signed'(ent_a.mv_row));  assign e_mv0c = 18'(signed'(ent_a.mv_col));
    assign e_mv1r = 18'(signed'(ent_a.mv1_row)); assign e_mv1c = 18'(signed'(ent_a.mv1_col));
    function automatic logic ref_match(input logic [3:0] r0, input logic [3:0] r1);          // a candidate for the block's reference(s)
        ref_match = comp ? (r0 == ref0_q && r1 == ref1_q) : (r0 == ref0_q || r1 == ref0_q);
    endfunction

    always_comb begin
        // extra search: the neighbour's reference / MV of the list being processed, sign-flipped for a single reference
        ex_ref = (st == M_EX_P1) ? ent_a.ref1 : ent_a.ref0;
        ex_mr  = (st == M_EX_P1) ? e_mv1r : e_mv0r;
        ex_mc  = (st == M_EX_P1) ? e_mv1c : e_mv0c;
        if (sbias(ex_ref) != sbias(ref0_q)) begin ex_r0 = -ex_mr; ex_c0 = -ex_mc; end else begin ex_r0 = ex_mr; ex_c0 = ex_mc; end
        // temporal read address
        mf_ref = 3'((tg_l ? ref1_q : ref0_q) - 4'd1);
        mf_y8  = (MIW-1)'(t_row >>> 1);
        mf_x8  = (MIW-1)'(t_col >>> 1);
        gbig_now = (gmt(ref0) > TRANSLATION) || (is_comp && gmt(ref1) > TRANSLATION);
        // the entry that arrived
        cs = scan_of(ph_a);
        if (cs.is_point) cand_len = 6'd0;
        else if (cs.is_row) cand_len = (bw4 < num4x4w(ent_a.bsize)) ? bw4 : num4x4w(ent_a.bsize);
        else cand_len = (bh4 < num4x4h(ent_a.bsize)) ? bh4 : num4x4h(ent_a.bsize);
        if (!cs.is_point && cs.away && cand_len < 6'd2) cand_len = 6'd2;
        if (!cs.is_point && cs.step16 && cand_len < 6'd4) cand_len = 6'd4;
        a_cont = qa && !cs.is_point && (i_a + cand_len < cs.end4);
        push = qa && wr_a && ent_a.is_inter;
        push_d.nearest = (ph_a <= P_TR); push_d.left = !cs.is_row && !cs.is_point;
        push_d.len = cs.is_point ? 6'd2 : cand_len;
        push_d.big = (blk_w(ent_a.bsize) >= 8'd8) && (blk_h(ent_a.bsize) >= 8'd8);
        push_d.globalmv_fam = ent_a.globalmv_fam; push_d.newmv_fam = ent_a.newmv_fam;
        push_d.ref0 = ent_a.ref0; push_d.ref1 = ent_a.ref1;
        push_d.mv_row = ent_a.mv_row; push_d.mv_col = ent_a.mv_col; push_d.mv1_row = ent_a.mv1_row; push_d.mv1_col = ent_a.mv1_col;
        // the slot going out
        sg_ph_now = pre ? P_ROW1 : sg_ph; sg_i_now = pre ? 6'd0 : sg_i;
        gs = scan_of(sg_ph_now);
        sg_r = scan_r(gs, sg_i_now); sg_c = scan_c(gs, sg_i_now);
        sg_real = !gs.skip && is_inside(sg_r, sg_c);
        sg_room = fq_n + 4'(v1) + 4'(v2) + 4'(qa) < 4'(NQ);
        sg_go = pre || (sg_v && !a_cont && (sg_room || !sg_real));
        sg_issue = sg_go && sg_real;
        fq_head = fq[fq_rp];
        near_open = (sg_v && sg_ph <= P_TR) || (v1 && ph_1 <= P_TR) || (v2 && ph_2 <= P_TR) || (qa && ph_a <= P_TR);
        all_open = sg_v || v1 || v2 || qa;
        // the entry in ent_q is used: not before the global vectors that may replace it
        use_q = (st == M_SCAN) && qv && (!gbig_q || gv == 4'd0);
        pop = (fq_n != 4'd0) && (use_q || !qv) && !idle;
        near_more = near_open || (near_n > 4'(use_q && ent_q.nearest));
        more = all_open || (fq_n != 4'd0) || (qv && !use_q);
        tpl_fin = tg_done && xw_v == '0;
        tg_go = (st != M_IDLE) && !tg_on && !near_open && (near_n + 4'(!qv) <= 4'd3) && (!gbig_q || gv == 4'd0) && !(comp && gv[0] && !gl[0]);
        // the mode contexts' five questions
        xna = fna; xnl = fnl; xa = fa; xl = fl; xnew = fnew;
        for (int k = 0; k <= NQ; k++) begin
            /* verilator lint_off UNUSEDSIGNAL */     // the contexts read an entry's references and kind, not its motion
            logic m; cand_t e;
            /* verilator lint_on UNUSEDSIGNAL */
            e = (k == NQ) ? ent_q : fq[k % NQ];
            m = ((k == NQ) ? qv : fq_v[k % NQ]) && ref_match(e.ref0, e.ref1);
            xna |= m && e.nearest && !e.left; xnl |= m && e.nearest && e.left;
            xa |= m && !e.left; xl |= m && e.left; xnew |= m && e.nearest && e.newmv_fam;
        end
        // the sort's pairs: the even ones that are in the wrong order, or else the odd ones
        for (int k = 0; k < 7; k++)
            s_inv[k] = (weight[k] < weight[k + 1]) && (4'(k) + 4'd1 < n_found) && (4'(k) + 4'd1 != n_nearest);
        s_swap = ((s_inv & 7'b1010101) != 7'd0) ? (s_inv & 7'b1010101) : (s_inv & 7'b0101010);
        rd = sg_issue || st == M_EX_ISSUE;
        // mv_mem address: the extra search holds its own
        if (st == M_EX_ISSUE || st == M_EX_WAIT || st == M_EX_WAIT2 || st == M_EX_P0 || st == M_EX_P1) begin
            rd_row = MIW'(ex_row); rd_col = MIW'(ex_col);
        end else begin rd_row = MIW'(sg_r); rd_col = MIW'(sg_c); end
        cand_w = 16'(ent_q.len) * 16'd2;
        // spatial candidate (add_ref_mv_candidate 7.10.2.7 -> search_stack 7.10.2.8 / compound_search_stack 7.10.2.9)
        sp_cl = (ent_q.ref0 != ref0_q);
        sp_ok = ref_match(ent_q.ref0, ent_q.ref1);
        use_g = ent_q.globalmv_fam && gbig0_q && ent_q.big;
        // (GlobalMvs are of lowered precision already, and lowering twice changes nothing)
        if (!comp) begin
            cand_r0 = use_g ? g_row[0] : sp_cl ? lp_r1 : lp_r0;
            cand_c0 = use_g ? g_col[0] : sp_cl ? lp_c1 : lp_c0;
            cand_r1 = 18'sd0; cand_c1 = 18'sd0;
        end else begin
            cand_r0 = (ent_q.globalmv_fam && gbig0_q) ? g_row[0] : lp_r0;
            cand_c0 = (ent_q.globalmv_fam && gbig0_q) ? g_col[0] : lp_c0;
            cand_r1 = (ent_q.globalmv_fam && gbig1_q) ? g_row[1] : lp_r1;
            cand_c1 = (ent_q.globalmv_fam && gbig1_q) ? g_col[1] : lp_c1;
        end
        // temporal / extra candidates replace the spatial one
        if (x3_v) begin cand_r0 = tc_r0; cand_c0 = tc_c0; cand_r1 = tc_r1; cand_c1 = tc_c1; end
        if (st == M_EX_P0 || st == M_EX_P1) begin cand_r0 = ex_r0; cand_c0 = ex_c0; cand_r1 = 18'sd0; cand_c1 = 18'sd0; end
        for (int k = 0; k < 8; k++)
            hit[k] = (4'(k) < n_found) && (st_row0[k] == cand_r0) && (st_col0[k] == cand_c0) &&
                     (!comp || st == M_EX_P0 || st == M_EX_P1 || ((st_row1[k] == cand_r1) && (st_col1[k] == cand_c1)));
    end

    // clamp_mv_row / clamp_mv_col (border = MV_BORDER + bh * 8 / bw * 8)
    logic signed [19:0] top_lo, top_hi, left_lo, left_hi;
    always_comb begin
        logic signed [19:0] border_r, border_c;
        border_r = 20'(MV_BORDER) + 20'(signed'({14'b0, bh4})) * 20'sd32;       // bh * 8 = bh4 * 4 * 8
        border_c = 20'(MV_BORDER) + 20'(signed'({14'b0, bw4})) * 20'sd32;
        top_lo  = -(20'(signed'({{(20 - MIW){1'b0}}, r})) * 20'sd32) - border_r;             // mbToTopEdge - border
        top_hi  = (20'(signed'({{(20 - MIW){1'b0}}, mi_rows})) - 20'(signed'({14'b0, bh4})) - 20'(signed'({{(20 - MIW){1'b0}}, r}))) * 20'sd32 + border_r;
        left_lo = -(20'(signed'({{(20 - MIW){1'b0}}, c})) * 20'sd32) - border_c;
        left_hi = (20'(signed'({{(20 - MIW){1'b0}}, mi_cols})) - 20'(signed'({14'b0, bw4})) - 20'(signed'({{(20 - MIW){1'b0}}, c}))) * 20'sd32 + border_c;
    end
    function automatic logic signed [17:0] clamp18(input logic signed [17:0] v, input logic signed [19:0] lo, input logic signed [19:0] hi);
        logic signed [19:0] x;
        x = 20'(v);
        if (x < lo) x = lo;
        else if (x > hi) x = hi;
        clamp18 = 18'(x);
    endfunction
    function automatic logic big_diff(input logic signed [17:0] a, input logic signed [17:0] b);   // |a - b| >= 16
        logic signed [18:0] d;
        d = 19'(a) - 19'(b);
        big_diff = (d >= 19'sd16) || (d <= -19'sd16);
    endfunction

    // fallback vector (assign_mv for intra block copy when both stack entries are zero)
    logic [5:0] sb_size4;
    assign sb_size4 = hdr.sb128 ? 6'd32 : 6'd16;
    logic top_of_tile;
    assign top_of_tile = (MIS'(signed'({2'b0, r})) - MIS'(signed'({7'b0, sb_size4}))) < MIS'(signed'({2'b0, hdr.mi_row_start}));

    // combined MVs of the compound extra search (7.10.2.12): per list, RefIdMvs, then RefDiffMvs, then the global MV
    logic signed [17:0] cmb_r [2][2], cmb_c [2][2];      // [compCount][list]
    always_comb begin
        for (int l = 0; l < 2; l++) begin
            // entry 0
            if (id_cnt[l] != 2'd0) begin cmb_r[0][l] = id_r[l][0]; cmb_c[0][l] = id_c[l][0]; end
            else if (diff_cnt[l] != 2'd0) begin cmb_r[0][l] = diff_r[l][0]; cmb_c[0][l] = diff_c[l][0]; end
            else begin cmb_r[0][l] = g_row[l]; cmb_c[0][l] = g_col[l]; end
            // entry 1
            if (id_cnt[l] == 2'd2) begin cmb_r[1][l] = id_r[l][1]; cmb_c[1][l] = id_c[l][1]; end
            else if (id_cnt[l] == 2'd1) begin
                if (diff_cnt[l] != 2'd0) begin cmb_r[1][l] = diff_r[l][0]; cmb_c[1][l] = diff_c[l][0]; end
                else begin cmb_r[1][l] = g_row[l]; cmb_c[1][l] = g_col[l]; end
            end else begin
                if (diff_cnt[l] == 2'd2) begin cmb_r[1][l] = diff_r[l][1]; cmb_c[1][l] = diff_c[l][1]; end
                else begin cmb_r[1][l] = g_row[l]; cmb_c[1][l] = g_col[l]; end
            end
        end
    end

    assign busy = (st != M_IDLE);

    // the position of a temporal sample and its validity
    logic t_pos_ok;
    logic signed [7:0] t_er, t_ec;           // extension position inside its 64x64 (row / col within the superblock)
    always_comb begin
        t_row = (MIS'(signed'({2'b0, r})) + MIS'(signed'({9'b0, t_dr}))) | MIS'(1);
        t_col = (MIS'(signed'({2'b0, c})) + MIS'(t_dc)) | MIS'(1);
        t_er = 8'(signed'({4'b0, r[3:0]})) + 8'(signed'({2'b0, t_dr}));
        t_ec = 8'(signed'({4'b0, c[3:0]})) + 8'(t_dc);
        t_pos_ok = is_inside(t_row, t_col);
        if (t_ext != 2'd0 && (t_er < 8'sd0 || t_er >= 8'sd16 || t_ec < 8'sd0 || t_ec >= 8'sd16)) t_pos_ok = 1'b0;
    end
    logic allow_ext;
    assign allow_ext = (bh4 >= 6'd2) && (bh4 < 6'd16) && (bw4 >= 6'd2) && (bw4 < 6'd16);
    assign mf_re = tg_v && t_pos_ok;
    assign z0 = tg_v && (t_ext == 2'd0) && (t_dr == 6'd0) && (t_dc == 7'sd0) && !(comp && !tg_l && t_pos_ok);

    always_ff @(posedge clk)
        if (st == M_IDLE && start) begin
            ref0_q <= ref0; ref1_q <= ref1; comp <= is_comp;
            gbig_q <= gbig_now;
            gbig0_q <= gmt(ref0) > TRANSLATION; gbig1_q <= gmt(ref1) > TRANSLATION;
            hp_q <= ihdr.allow_hp_mv; fint_q <= ihdr.force_integer_mv;
        end
`ifndef SYNTHESIS
    // the condition the registered copies rest on: the inputs hold from start to the end of the search
    always_ff @(posedge clk)
        if (!rst && st != M_IDLE &&
            (ref0 != ref0_q || ref1 != ref1_q || is_comp != comp || ihdr.allow_hp_mv != hp_q || ihdr.force_integer_mv != fint_q ||
             (gmt(ref0) > TRANSLATION) != gbig0_q || (gmt(ref1) > TRANSLATION) != gbig1_q))
            $fatal(1, "mv_stack: ref0 / ref1 / is_comp / the header changed during the search (state %0d)", st);
`endif

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            st <= M_IDLE; gv <= 4'd0; ctx_ok <= 1'b0;
            sg_v <= 1'b0; v1 <= 1'b0; v2 <= 1'b0; qa <= 1'b0; qv <= 1'b0; fq_v <= '0; fq_n <= 4'd0; near_n <= 4'd0; fq_wp <= 3'd0; fq_rp <= 3'd0;
            tg_v <= 1'b0; tg_done <= 1'b0; zw <= '0; xw_v <= '0; x3_v <= 1'b0;
        end else begin
            // ---- read-ahead of the scans: a slot's address this clock, its entry in ent_a three clocks on
            v1 <= sg_issue; v2 <= v1 && !a_cont && !pre; qa <= v2 && !a_cont && !pre;
            ph_1 <= sg_ph_now; ph_2 <= ph_1; ph_a <= ph_2;
            i_1 <= sg_i_now; i_2 <= i_1; i_a <= i_2;
            if (v2 || st == M_EX_WAIT2) begin ent_a <= rd_ent; wr_a <= rd_written; end
            if (sg_go) begin
                sg_i <= 6'd0; sg_v <= (sg_ph_now != P_COL5);
                sg_ph <= (sg_ph_now == P_TR) ? P_TL : phase_t'(sg_ph_now + 4'd1);
            end
            if (a_cont && !pre) begin sg_v <= 1'b1; sg_ph <= ph_a; sg_i <= i_a + cand_len; end
            // ---- the store
            if (push) begin fq[fq_wp] <= push_d; fq_v[fq_wp] <= 1'b1; fq_wp <= fq_wp + 3'd1; end
            if (pop) begin
                ent_q <= fq_head; fq_v[fq_rp] <= 1'b0; fq_rp <= fq_rp + 3'd1;
                lp_r0 <= lower_prec(18'(fq_head.mv_row));  lp_c0 <= lower_prec(18'(fq_head.mv_col));
                lp_r1 <= lower_prec(18'(fq_head.mv1_row)); lp_c1 <= lower_prec(18'(fq_head.mv1_col));
            end
            fq_n <= fq_n + 4'(push) - 4'(pop);
            near_n <= near_n + 4'(push && push_d.nearest) - 4'(use_q && ent_q.nearest);
            qv <= pop || (qv && !use_q);
            if (idle || pre) begin
                qa <= 1'b0; v2 <= 1'b0; qv <= 1'b0; fq_v <= '0; fq_n <= 4'd0; fq_wp <= 3'd0; fq_rp <= 3'd0; near_n <= 4'd0;
            end
            if (idle) begin sg_v <= 1'b0; v1 <= 1'b0; end
            // ---- temporal candidates (7.10.2.5 / 7.10.2.6), read ahead: positions stepping over the block, then the
            // three extension positions; a position outside (t_pos_ok) is passed in one clock without a read
            if (tg_go) begin
                tg_on <= 1'b1;
                tg_v <= !tg_done; tg_l <= 1'b0;
                t_dr <= 6'd0; t_dc <= 7'sd0; t_ext <= 2'd0;
                t_maxr <= (bh4 < 6'd16) ? bh4 : 6'd16; t_maxc <= (bw4 < 6'd16) ? bw4 : 6'd16;
                t_stepr <= (bh4 >= 6'd16) ? 6'd4 : 6'd2; t_stepc <= (bw4 >= 6'd16) ? 6'd4 : 6'd2;
            end
            if (tg_v) begin
                if (comp && !tg_l && t_pos_ok) tg_l <= 1'b1;            // the same position's second list next
                else begin
                    tg_l <= 1'b0;
                    if (t_ext == 2'd0) begin
                        if (6'(t_dc) + t_stepc < t_maxc) t_dc <= t_dc + 7'(t_stepc);
                        else if (t_dr + t_stepr < t_maxr) begin t_dc <= 7'sd0; t_dr <= t_dr + t_stepr; end
                        else if (allow_ext) begin t_ext <= 2'd1; t_dr <= bh4; t_dc <= -7'sd2; end
                        else begin tg_v <= 1'b0; tg_done <= 1'b1; end
                    end else if (t_ext == 2'd1) begin t_ext <= 2'd2; t_dr <= bh4; t_dc <= 7'(bw4); end
                    else if (t_ext == 2'd2) begin t_ext <= 2'd3; t_dr <= bh4 - 6'd2; t_dc <= 7'(bw4); end
                    else begin tg_v <= 1'b0; tg_done <= 1'b1; end
                end
            end
            xw_v <= {xw_v[MF_LAT-1:1], tg_v && t_pos_ok}; xw_l <= {xw_l[MF_LAT-1:1], tg_l}; xw_zero <= {xw_zero[MF_LAT-1:1], (t_dr == 6'd0) && (t_dc == 7'sd0)};
            zw <= {zw[MF_LAT:1], z0 && t_pos_ok};
            if (zw[MF_LAT+1] || (z0 && !t_pos_ok)) zero_ok <= 1'b1;      // outside the tile nothing is read: the context stays 0
            x3_v <= 1'b0;
            // The answer comes from the band's product register: its rounding and clip, then lower_prec, into tc_*
            if (xw_v[MF_LAT]) begin
                if (xw_zero[MF_LAT] && !xw_l[MF_LAT]) zero_ctx <= 1'b1;                 // the (0, 0) position is in the tile
                if (!xw_l[MF_LAT]) begin
                    tc_r0 <= lower_prec(18'(signed'(mf_row))); tc_c0 <= lower_prec(18'(signed'(mf_col)));
                    tc_r1 <= 18'sd0; tc_c1 <= 18'sd0;
                    h_v0 <= mf_valid;
                    if (!comp) begin x3_v <= mf_valid; x3_zero <= xw_zero[MF_LAT]; end
                end else begin
                    tc_r1 <= lower_prec(18'(signed'(mf_row))); tc_c1 <= lower_prec(18'(signed'(mf_col)));
                    x3_v <= h_v0 && mf_valid; x3_zero <= xw_zero[MF_LAT];
                end
            end
            if (x3_v) begin                                             // add (in M_TPL: after M_NEAR, before the top-left slot)
                if (x3_zero) zero_ctx <= big_diff(tc_r0, g_row[0]) || big_diff(tc_c0, g_col[0]) ||
                                         (comp && (big_diff(tc_r1, g_row[1]) || big_diff(tc_c1, g_col[1])));
                if (|hit) begin
                    for (int k = 0; k < 8; k++) if (hit[k]) weight[k] <= weight[k] + 16'd2;
                end else if (n_found < 4'd8) begin
                    st_row0[n_found[2:0]] <= tc_r0; st_col0[n_found[2:0]] <= tc_c0;
                    st_row1[n_found[2:0]] <= tc_r1; st_col1[n_found[2:0]] <= tc_c1;
                    weight[n_found[2:0]] <= 16'd2;
                    n_found <= n_found + 4'd1;
                end
            end
            // ---- NewMvContext, RefMvContext (7.10.2.14), as soon as the references and every entry are there: from what the
            // stack has taken (f*) and what waits in the store, so the mode symbols are read while the stack is built
            ctx_ok <= 1'b0;
            if (st != M_IDLE && !ctx_done && !all_open) begin
                logic [1:0] total;
                total = 2'(xa) + 2'(xl);
                ctx_done <= 1'b1; ctx_ok <= 1'b1;
                if (!xna && !xnl) begin nctx <= 3'((total < 2'd1) ? total : 2'd1); rctx <= 3'(total); end
                else if (!(xna && xnl)) begin nctx <= 3'd3 - 3'(xnew); rctx <= 3'd2 + 3'(total); end
                else begin nctx <= 3'd5 - 3'(xnew); rctx <= 3'd5; end
            end
            // ---- setup_global_mv (7.10.2.1), four stages; the second list enters when the first is in the third
            gv <= {gv[2:0], gv[1] && !gl[1] && comp}; gl <= {gl[2:0], 1'b1};
            if (gv[0]) begin
                logic [3:0] rf;
                rf = gl[0] ? ref1_q : ref0_q;
                g_typ <= (rf == 4'd0) ? 2'd0 : gmt(rf);                    // intra block copy: IDENTITY
                for (int j = 0; j < 6; j++) gp[j] <= gmp(rf, j);              // (0 outside 1 .. 7, as before)
                g_x <= 17'(signed'({2'b0, c, 2'b0})) + 17'(signed'({10'b0, blk_w(bs) >> 1})) - 17'sd1;   // MiCol * 4 + bw / 2 - 1
                g_y <= 17'(signed'({2'b0, r, 2'b0})) + 17'(signed'({10'b0, blk_h(bs) >> 1})) - 17'sd1;
            end
            if (gv[1]) begin
                // elements 2 .. 5 are 2 x a number of 14 bits, 2 and 5 around 65536 (5.9.25; reg_bus_pkg::reg_gm): products of 14 x 17 bits (K60-292,
                // until then 24 x 17). A cleared header's 0 in 2 and 5 comes out otherwise, but then the type is IDENTITY and nobody reads the sums
                g_p1 <= 44'(gm_half(gp[2]) * 31'(g_x)) <<< 1;
                g_p2 <= 44'(gm_half(gp[3]) * 31'(g_y)) <<< 1;
                g_p3 <= 44'(gm_half(gp[4]) * 31'(g_x)) <<< 1;
                g_p4 <= 44'(gm_half(gp[5]) * 31'(g_y)) <<< 1;
`ifndef SYNTHESIS
                if (!rst && g_typ != 2'd0) for (int j = 2; j < 6; j++)
                    if (24'(gm_half(gp[j])) * 24'sd2 + ((j == 2 || j == 5) ? 24'sd65536 : 24'sd0) != gp[j]) $fatal(1, "mv_stack: gm_params element %0d is %0d, not a value of 5.9.25", j, gp[j]);
`endif
            end
            if (gv[2]) begin
                g_typ_d <= g_typ;
                g_xc <= (g_typ == TRANSLATION) ? 44'(gp[1]) : g_p1 + g_p2 + 44'(gp[0]);
                g_yc <= (g_typ == TRANSLATION) ? 44'(gp[0]) : g_p3 + g_p4 + 44'(gp[1]);
            end
            if (gv[3]) begin
                logic signed [17:0] mr, mc;
                if (g_typ_d == 2'd0) begin mr = 18'sd0; mc = 18'sd0; end
                else if (g_typ_d == TRANSLATION) begin mr = 18'(g_yc >>> 13); mc = 18'(g_xc >>> 13); end
                else if (hp_q) begin mr = 18'(r2s(g_yc, 13)); mc = 18'(r2s(g_xc, 13)); end
                else begin mr = 18'(r2s(g_yc, 14) <<< 1); mc = 18'(r2s(g_xc, 14) <<< 1); end
                g_row[gl[3]] <= lower_prec(mr); g_col[gl[3]] <= lower_prec(mc);
            end
            case (st)
            M_IDLE: if (start) begin
                n_found <= 4'd0; n_nearest <= 4'd0; zero_ctx <= 1'b0;
                fna <= 1'b0; fnl <= 1'b0; fa <= 1'b0; fl <= 1'b0; fnew <= 1'b0; ctx_done <= 1'b0;
                for (int k = 0; k < 8; k++) begin
                    weight[k] <= 16'd0; st_row0[k] <= 18'sd0; st_col0[k] <= 18'sd0; st_row1[k] <= 18'sd0; st_col1[k] <= 18'sd0;
                end
                g_row[0] <= 18'sd0; g_col[0] <= 18'sd0; g_row[1] <= 18'sd0; g_col[1] <= 18'sd0;
                gv <= 4'd1; gl <= 4'd0; st <= near_more ? M_SCAN : M_NEAR;
                near_done <= 1'b0;
                // the motion field: never in an intra frame
                tg_v <= 1'b0; tg_on <= 1'b0; tg_done <= !ihdr.use_ref_frame_mvs; zero_ok <= !ihdr.use_ref_frame_mvs;
            end
            // ---- one entry of a scan, in ent_q, into the stack (add_ref_mv_candidate)
            M_SCAN: begin
                if (use_q && sp_ok) begin
                    if (ent_q.left) begin fl <= 1'b1; fnl <= fnl || ent_q.nearest; end
                    else begin fa <= 1'b1; fna <= fna || ent_q.nearest; end
                    if (ent_q.nearest && ent_q.newmv_fam) fnew <= 1'b1;
                    if (|hit) begin
                        for (int k = 0; k < 8; k++) if (hit[k]) weight[k] <= weight[k] + cand_w;
                    end else if (n_found < 4'd8) begin
                        st_row0[n_found[2:0]] <= cand_r0; st_col0[n_found[2:0]] <= cand_c0;
                        st_row1[n_found[2:0]] <= cand_r1; st_col1[n_found[2:0]] <= cand_c1;
                        weight[n_found[2:0]] <= cand_w;
                        n_found <= n_found + 4'd1;
                    end
                end
                if (!near_done) begin if (!near_more) st <= M_NEAR; end
                else if (!more) st <= M_SORT;
            end
            // ---- after the three nearest scans: numNearest, REF_CAT_LEVEL bonus
            M_NEAR: begin
                n_nearest <= n_found; near_done <= 1'b1;
                for (int k = 0; k < 8; k++) if (4'(k) < n_found) weight[k] <= weight[k] + 16'(REF_CAT_LEVEL);
                st <= !tpl_fin ? M_TPL : more ? M_SCAN : M_SORT;
            end
            // ---- the temporal candidates are being added (the pipeline above); the last add is in the clock that leaves
            M_TPL: if (tpl_fin) st <= more ? M_SCAN : M_SORT;
            // ---- sorting process (7.10.2.11) of the nearest entries and of the rest. The spec's loop exchanges neighbours that
            // are in the wrong order until none is, and equal weights keep their order; any order of such exchanges ends
            // in the same list. Here both parts at once, every other pair in a clock; the clock that finds none goes on
            // (once the global vectors are there: a block without neighbours is here before them).
            M_SORT: begin
                for (int k = 0; k < 7; k++) if (s_swap[k]) begin
                    weight[k]  <= weight[k + 1];  weight[k + 1]  <= weight[k];
                    st_row0[k] <= st_row0[k + 1]; st_row0[k + 1] <= st_row0[k];
                    st_col0[k] <= st_col0[k + 1]; st_col0[k + 1] <= st_col0[k];
                    st_row1[k] <= st_row1[k + 1]; st_row1[k + 1] <= st_row1[k];
                    st_col1[k] <= st_col1[k + 1]; st_col1[k + 1] <= st_col1[k];
                end
                if (s_inv == 7'd0 && gv == 4'd0) st <= (n_found < 4'd2) ? M_EXTRA : M_CLAMP;
            end
            // ---- extra search (7.10.2.12): row -1 then col -1 neighbours while fewer than two candidates
            M_EXTRA: begin
                logic [MIW-1:0] w4, h4, rem;
                w4 = (bw4 < 6'd16) ? MIW'(bw4) : MIW'(16); rem = mi_cols - c; if (rem < w4) w4 = rem;
                h4 = (bh4 < 6'd16) ? MIW'(bh4) : MIW'(16); rem = mi_rows - r; if (rem < h4) h4 = rem;
                ex_num <= 6'((w4 < h4) ? w4 : h4);
                ex_pass <= 1'b0; ex_idx <= 6'd0;
                for (int l = 0; l < 2; l++) begin id_cnt[l] <= 2'd0; diff_cnt[l] <= 2'd0; end
                ex_row <= MIS'(signed'({2'b0, r})) - MIS'(1); ex_col <= MIS'(signed'({2'b0, c}));
                st <= M_EX_ISSUE;
            end
            M_EX_ISSUE: begin
                if (ex_idx >= ex_num || n_found >= 4'd2 || !is_inside(ex_row, ex_col)) begin
                    if (!ex_pass) begin
                        ex_pass <= 1'b1; ex_idx <= 6'd0;
                        ex_row <= MIS'(signed'({2'b0, r})); ex_col <= MIS'(signed'({2'b0, c})) - MIS'(1);
                    end else st <= comp ? M_EX_COMB : M_FILL;
                end else st <= M_EX_WAIT;
            end
            M_EX_WAIT: st <= M_EX_WAIT2;
            M_EX_WAIT2: st <= M_EX_P0;                       // the entry into ent_a
            M_EX_P0, M_EX_P1: begin
                if (ex_ref >= 4'd1 && ex_ref <= 4'd7) begin
                    if (!comp) begin
                        if (!(|hit)) begin
                            st_row0[n_found[2:0]] <= ex_r0; st_col0[n_found[2:0]] <= ex_c0;
                            weight[n_found[2:0]] <= 16'd2;
                            n_found <= n_found + 4'd1;
                        end
                    end else begin
                        for (int l = 0; l < 2; l++) begin
                            logic [3:0] rl;
                            rl = l[0] ? ref1_q : ref0_q;
                            if (ex_ref == rl && id_cnt[l] != 2'd2) begin
                                id_r[l][id_cnt[l][0]] <= ex_mr; id_c[l][id_cnt[l][0]] <= ex_mc; id_cnt[l] <= id_cnt[l] + 2'd1;
                            end else if (ex_ref != rl && diff_cnt[l] != 2'd2) begin
                                if (sbias(ex_ref) != sbias(rl)) begin diff_r[l][diff_cnt[l][0]] <= -ex_mr; diff_c[l][diff_cnt[l][0]] <= -ex_mc; end
                                else begin diff_r[l][diff_cnt[l][0]] <= ex_mr; diff_c[l][diff_cnt[l][0]] <= ex_mc; end
                                diff_cnt[l] <= diff_cnt[l] + 2'd1;
                            end
                        end
                    end
                end
                if (st == M_EX_P0) st <= M_EX_P1;
                else begin                                  // the next neighbour
                    st <= M_EX_ISSUE;
                    if (!ex_pass) begin ex_idx <= ex_idx + num4x4w(ent_a.bsize); ex_col <= ex_col + MIS'(signed'({9'b0, num4x4w(ent_a.bsize)})); end
                    else begin ex_idx <= ex_idx + num4x4h(ent_a.bsize); ex_row <= ex_row + MIS'(signed'({9'b0, num4x4h(ent_a.bsize)})); end
                end
            end
            M_EX_COMB: begin
                if (n_found == 4'd1) begin
                    logic same;
                    same = (cmb_r[0][0] == st_row0[0]) && (cmb_c[0][0] == st_col0[0]) && (cmb_r[0][1] == st_row1[0]) && (cmb_c[0][1] == st_col1[0]);
                    st_row0[1] <= same ? cmb_r[1][0] : cmb_r[0][0]; st_col0[1] <= same ? cmb_c[1][0] : cmb_c[0][0];
                    st_row1[1] <= same ? cmb_r[1][1] : cmb_r[0][1]; st_col1[1] <= same ? cmb_c[1][1] : cmb_c[0][1];
                    weight[1] <= 16'd2; n_found <= 4'd2;
                end else begin
                    for (int k = 0; k < 2; k++) begin
                        st_row0[k] <= cmb_r[k][0]; st_col0[k] <= cmb_c[k][0]; st_row1[k] <= cmb_r[k][1]; st_col1[k] <= cmb_c[k][1];
                        weight[k] <= 16'd2;
                    end
                    n_found <= 4'd2;
                end
                st <= M_CLAMP;
            end
            // ---- single reference: the global MV fills entries NumMvFound .. 1 (NumMvFound unchanged)
            M_FILL: begin
                for (int k = 0; k < 2; k++) if (4'(k) >= n_found) begin st_row0[k] <= g_row[0]; st_col0[k] <= g_col[0]; end
                st <= M_CLAMP;
            end
            // ---- clamping: the found entries, both lists of a compound block. Only entries 0 .. 3 leave the module
            // (st0_* / st1_* above) and M_SEL reads 0 and 1; entries 4 .. 7 are not read again before M_IDLE zeroes them
            // at the next start, so their clamp (16 more clamp18 and the muxes into those registers) is left out.
            // In the same clock the contexts of drl_mode (7.10.2.14, DrlCtxStack), from the sorted weights.
            M_CLAMP: begin
                for (int k = 0; k < 3; k++) begin
                    if (4'(k) + 4'd1 < n_found) begin
                        if (weight[k] >= 16'(REF_CAT_LEVEL)) drl[k] <= (weight[k + 1] < 16'(REF_CAT_LEVEL)) ? 2'd1 : 2'd0;
                        else drl[k] <= 2'd2;
                    end else drl[k] <= 2'd0;
                end
                for (int k = 0; k < 4; k++) if (4'(k) < n_found) begin
                    st_row0[k] <= clamp18(st_row0[k], top_lo, top_hi);
                    st_col0[k] <= clamp18(st_col0[k], left_lo, left_hi);
                    if (comp) begin
                        st_row1[k] <= clamp18(st_row1[k], top_lo, top_hi);
                        st_col1[k] <= clamp18(st_col1[k], left_lo, left_hi);
                    end
                end
                if (ref0_q == 4'd0) st <= M_SEL;            // intra block copy: PredMv
                else begin done <= 1'b1; st <= M_IDLE; end
            end
            // ---- assign_mv for intra block copy: PredMv = stack[0] | stack[1] | fallback
            M_SEL: begin
                if (st_row0[0] != 18'sd0 || st_col0[0] != 18'sd0) begin pred_row <= st_row0[0]; pred_col <= st_col0[0]; end
                else if (st_row0[1] != 18'sd0 || st_col0[1] != 18'sd0) begin pred_row <= st_row0[1]; pred_col <= st_col0[1]; end
                else if (top_of_tile) begin pred_row <= 18'sd0; pred_col <= -18'(signed'((18'(sb_size4) * 18'd4 + 18'(INTRABC_DELAY_PIXELS)) * 18'd8)); end
                else begin pred_row <= -18'(signed'(18'(sb_size4) * 18'd32)); pred_col <= 18'sd0; end
                done <= 1'b1; st <= M_IDLE;
            end
            default: st <= M_IDLE;
            endcase
        end
    end
`ifndef SYNTHESIS
    // the timing the read-ahead rests on: the store never overflows, and a temporal candidate is added only between M_NEAR
    // and the first entry of the scans behind it
    logic pre_seen;
    always_ff @(posedge clk) if (rst || idle) pre_seen <= 1'b0; else if (pre) pre_seen <= 1'b1;
    always_ff @(posedge clk) if (!rst) begin
        if (push && !pop && fq_n == 4'(NQ)) $fatal(1, "mv_stack: the store overflows");
        if (start && (st != M_IDLE || !pre_seen)) $fatal(1, "mv_stack: a start in state %0d, read-ahead %0d", st, pre_seen);
        if (pre && st != M_IDLE) $fatal(1, "mv_stack: read-ahead asked for in state %0d", st);
        if (use_q && near_done == ent_q.nearest) $fatal(1, "mv_stack: an entry of the wrong scan used");
        if (gv != 4'd0 && ((use_q && gbig_q) || x3_v || (st != M_SCAN && st != M_NEAR && st != M_TPL && st != M_SORT)))
            $fatal(1, "mv_stack: a global motion vector is read in state %0d before it is there", st);
        if (x3_v && st != M_TPL) $fatal(1, "mv_stack: a temporal candidate to add in state %0d", st);
    end
    // simulation profiling, read through the hierarchy by the testbenches (K60-209; tools/mvs_calls.py): perf_st[state]
    // = clocks in the state, as blk_syntax's; perf_rd[phase] = mv_mem entries the spatial scans read, by phase (how
    // many positions a scan reads; read-ahead for blocks that turn out intra is in it); perf_len[n] = calls that took 16 n .. 16 n + 15 clocks from start to done (31: 496
    // and more)
    logic [31:0] perf_st [0:63], perf_rd [0:15], perf_len [0:31];
    logic [15:0] perf_n;
    always_ff @(posedge clk) begin
        if (rst) begin perf_st <= '{default: 32'd0}; perf_rd <= '{default: 32'd0}; perf_len <= '{default: 32'd0}; perf_n <= 16'd0; end
        else begin
            perf_st[st] <= perf_st[st] + 32'd1;
            if (qa) perf_rd[ph_a] <= perf_rd[ph_a] + 32'd1;
            if (st == M_IDLE) perf_n <= 16'd0; else perf_n <= perf_n + 16'd1;
            if (st == M_CLAMP) perf_len[(perf_n[15:4] > 12'd31) ? 5'd31 : perf_n[8:4]] <= perf_len[(perf_n[15:4] > 12'd31) ? 5'd31 : perf_n[8:4]] + 32'd1;
        end
    end
`endif
endmodule
