// Block-level neighbour context storage for the tile syntax decoder (see the architecture note,
// "Neighbour context storage"). Holds, for the current tile:
//   * above[col]  : per 4x4 column, the most recent block's {ymode, skip, misize, txsize, palette sizes}
//   * left[row&31]: same per 4x4 row within the superblock row
//   * seg_strip[32][col] + seg_prev[col]: segment ids of the current superblock row and of the last row of
//     the previous one (segment_id prediction needs the above-left neighbour, which 1D arrays cannot give)
//   * above/left palette colours (indexed by col&31 / row&31; only consulted inside the same 64x64)
//   * Above/LeftLevelContext + Above/LeftDcContext per plane (coefficient contexts), packed 16 per word
// Reads are one-shot requests (blk_req / tx_req) answered a few cycles later; writes are multi-cycle
// with a busy flag. Word packing: 16 4x4 units per word so any aligned block or transform block touches at
// most 2 words per row.
// Storage (v2, mappable): the four big arrays (segment strip and its kept last row, above records, above level contexts) are
// block RAMs with one write port and one registered read port; every access is sequenced (a query reads
// its words one per clock, a partial-word update is read-then-write over two clocks) and the tile-start
// clear of the level contexts is a valid bit per word. The small per-superblock arrays stay registers.
module blk_ctx
  import px_pkg::*;
  import blk_tables_pkg::*;
  import syn_pkg::*;
#(
    parameter int CAW = 6                 // log2(words of 16 columns): 6 -> 1024 columns = 4096 px
)(
    input  logic        clk,
    input  logic        rst,
    // tile parameters
    input  logic [MIW-1:0] mi_cols, mi_rows,
    input  logic [MIW-1:0] mi_col_start, mi_col_end, mi_row_start, mi_row_end,
    input  logic        ssx, ssy, mono,
    input  logic        sb128,
    input  logic        clear_above,          // tile start: coefficient contexts above := 0
    input  logic        clear_left,           // superblock row start: coefficient contexts left := 0
    input  logic        sbrow_end,            // superblock row end: seg_prev := last strip row
    input  logic        seg_en,               // the frame has segments: without, nobody reads their ids and none are written
    // ---- block neighbour query -------------------------------------------------------------------
    input  logic        blk_req,
    input  logic        blk_same,             // with blk_req: the position asked for last, whose answer stands; only the size is taken
    input  logic [MIW-1:0] blk_r, blk_c,
    input  logic [4:0]  blk_bsize,
    output logic        nb_valid,
    output logic        avail_u, avail_l, has_chroma, avail_u_chroma, avail_l_chroma,
    output logic [3:0]  a_ymode, l_ymode,
    output logic        a_skip, l_skip,
    output logic [4:0]  a_misize, l_misize,
    output logic [4:0]  a_txsz, l_txsz,
    output logic        a_is_inter, l_is_inter,
    output logic [16*24*2-1:0] a_recs, l_recs,   // 32 above records (columns MiCol&~15 ..) / left records (rows MiRow&~15 ..)
    output logic [3:0]  a_pal_y, l_pal_y, a_pal_uv, l_pal_uv,
    output logic [3:0]  seg_ul, seg_u, seg_l,     // 4'hF = -1 (unavailable)
    output logic [8*PW-1:0] a_col_y, l_col_y, a_col_u, l_col_u,
    // ---- block end write (uses the last blk_req position/size) ------------------------------------
    input  logic        blk_we,
    input  logic [3:0]  w_ymode,
    input  logic        w_skip,
    input  logic [2:0]  w_seg,
    input  logic [4:0]  w_txsz,
    input  logic        w_is_inter,
    input  logic        w_vartx,               // per-column / per-row transform sizes (InterTxSizes edges)
    input  logic [159:0] w_txsz_col, w_txsz_row,   // column j of the block: [5j +: 5]; row i: [5i +: 5]
    input  logic [3:0]  w_pal_y, w_pal_uv,
    input  logic [8*PW-1:0] w_col_y, w_col_u,
    output logic        wbusy,
    // ---- transform-block coefficient contexts --------------------------------------------------------
    input  logic        tx_req,
    input  logic [1:0]  tx_plane,
    input  logic [MIW-1:0] tx_x4, tx_y4,          // plane units
    input  logic [4:0]  tx_sz,
    input  logic [4:0]  tx_bsize,              // get_plane_residual_size(MiSize, plane)
    output logic        tx_valid,              // az_ctx, dcs_ctx hold from here to the next tx_valid
    output logic [3:0]  az_ctx,
    output logic [1:0]  dcs_ctx,
    input  logic        tx_take,               // the block asked for last is decoded now: tx_we means it. The next may be asked for
                                               // from this clock on (K60-231), one whose contexts do not depend on this one's levels
    input  logic        tx_we,                 // after coeffs(): write culLevel/dcCategory for the tx block taken last
    input  logic [5:0]  w_cul,
    input  logic [1:0]  w_dccat,
    input  logic        rbc_we                 // reset_block_context (skip blocks): zero the block's ctx entries
);
    localparam int REC_W = 24;                 // {is_inter, pal_uv[3:0], pal_y[3:0], txsz[4:0], misize[4:0], skip, ymode[3:0]}
    localparam int WORDS = 1 << CAW;

    // ------------------------------------------------------------------ storage
    // RAMs (one write, one registered read each): the segment strip [row(5)][word(CAW)] x 16 x 3b, the above
    // records per word, the above level contexts {plane, word} x 16 x {dc[1:0], lvl[5:0]}
    logic [47:0]         seg_strip [0:32*WORDS-1];
    logic                sg_we; logic [CAW+4:0] sg_waddr, sg_raddr; logic [47:0] sg_wdata, sg_rdata;
    always_ff @(posedge clk) begin
        if (sg_we) seg_strip[sg_waddr] <= sg_wdata;
        sg_rdata <= seg_strip[sg_raddr];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(sg_we && sg_waddr == sg_raddr)) sg_rdata <= ~seg_strip[sg_raddr];
`endif
    end
    logic [16*REC_W-1:0] above_rec [0:WORDS-1];
    logic                ar_we; logic [CAW-1:0] ar_waddr, ar_raddr; logic [16*REC_W-1:0] ar_wdata, ar_rdata;
    always_ff @(posedge clk) begin
        if (ar_we) above_rec[ar_waddr] <= ar_wdata;
        ar_rdata <= above_rec[ar_raddr];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(ar_we && ar_waddr == ar_raddr)) ar_rdata <= ~above_rec[ar_raddr];
`endif
    end
    logic [127:0]        a_lvl [0:3*WORDS-1];
    logic                al_we; logic [CAW+1:0] al_waddr, al_raddr; logic [127:0] al_wdata, al_rdata_m, al_rdata;
    logic [3*WORDS-1:0]  al_ok;                             // word written since the tile start (clear_above = all 0)
    logic                al_ok_q;
    always_ff @(posedge clk) begin
        if (al_we) a_lvl[al_waddr] <= al_wdata;
        al_rdata_m <= a_lvl[al_raddr];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(al_we && al_waddr == al_raddr)) al_rdata_m <= ~a_lvl[al_raddr];
`endif
        al_ok_q <= al_ok[al_raddr];
    end
    assign al_rdata = al_ok_q ? al_rdata_m : 128'd0;
    always_ff @(posedge clk) begin
        if (clear_above) al_ok <= '0;
        else if (al_we) al_ok[al_waddr] <= 1'b1;
    end
    // segment ids of the previous superblock row's last row: read in Q_RD and Q_RD1 beside the strip, written by the copy at a superblock row's
    // end, which no query overlaps (until K60-292 3,072 flip-flops)
    logic [47:0]         seg_prev [0:WORDS-1];
    logic                sp_we; logic [CAW-1:0] sp_raddr, cp_i; logic [47:0] sp_rdata;
    always_ff @(posedge clk) begin
        if (sp_we) seg_prev[cp_i] <= sg_rdata;
        sp_rdata <= seg_prev[sp_raddr];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(sp_we && cp_i == sp_raddr)) sp_rdata <= ~seg_prev[sp_raddr];
`endif
    end
    // registers: left records, palettes, left levels
    // left_rec is flops by attribute: two words of 384 bits read three ways (both words in Q_RD, the merged one in
    // W_RUN). Left to itself Vivado made distributed RAM of it, 768 RAM16X1D = 1,536 LUTs a tile engine for 768 bits
    // (card image u200-k4bx80-3a22c6e, docs/footprint.md, K60-146).
    (* ram_style = "registers" *) logic [16*REC_W-1:0] left_rec [0:1];
    // palette colour caches: one entry per 4x4 column (above) / row (left), written one entry per clock at block
    // end, read one entry per query. Four 1-D arrays so Vivado infers distributed RAM (as a 2-D array with two
    // writes per clock it built 32:1 muxes of 96 bits and 12k flip-flops, 2026-10-13).
    (* ram_style = "distributed" *) logic [8*PW-1:0] a_pal_y_m [0:31];
    (* ram_style = "distributed" *) logic [8*PW-1:0] a_pal_u_m [0:31];
    (* ram_style = "distributed" *) logic [8*PW-1:0] l_pal_y_m [0:31];
    (* ram_style = "distributed" *) logic [8*PW-1:0] l_pal_u_m [0:31];
`ifndef SYNTHESIS
    logic pal_hit_a, pal_hit_l;                // the palettes read are written in this clock
`endif
    logic [2:0][1:0][127:0] l_lvl;              // (packed: 768 flip-flops. As an array of words it passed for a memory of 4 x 256 on the chip, read three times a clock: K60-273)

    // ------------------------------------------------------------------ helpers
    function automatic logic is_inside(input logic [MIW-1:0] r, input logic [MIW-1:0] c,
                                    input logic [MIW-1:0] cs, input logic [MIW-1:0] ce, input logic [MIW-1:0] rs, input logic [MIW-1:0] re);
        // r, c may be "negative" (wrapped) -> compare as signed 12-bit
        is_inside = ($signed({1'b0, c}) >= $signed({1'b0, cs})) && (c < ce) && ($signed({1'b0, r}) >= $signed({1'b0, rs})) && (r < re);
    endfunction

    // ------------------------------------------------------------------ block query (registered pipeline)
    logic [MIW-1:0] q_r, q_c;
    logic [4:0]  q_bs;
    logic [5:0]  q_bw4, q_bh4;
    logic [4:0]  sbm;                          // row mask inside the superblock (15 or 31)
    assign sbm = sb128 ? 5'd31 : 5'd15;
    logic [MIW-1:0] rm1, cm1;
    assign rm1 = q_r - MIW'(1);
    assign cm1 = q_c - MIW'(1);

    typedef enum logic [2:0] {Q_IDLE, Q_WAIT, Q_RD, Q_RD1, Q_RD2, Q_RD3} q_t;
    q_t qst;
    logic q_top;                               // the block sits on the superblock's top row: row r-1 is in seg_prev
    assign q_top = ((q_r[4:0] & sbm) == 5'd0);
    logic w_idle, w_ends;                      // no block-end write in flight; it is in its last clock (both formed below)
    logic [16*REC_W-1:0] a_word, l_word, a_word1, l_word1;
    logic [47:0] seg_w_u, seg_w_ul, seg_w_l;
    logic [8*PW-1:0] ap_y, ap_u, lp_y, lp_u;
    always_ff @(posedge clk) begin
        nb_valid <= 1'b0;
        if (rst) qst <= Q_IDLE;
        else case (qst)
            Q_IDLE: if (blk_req) begin
                // a query must see the previous block's (multi-cycle) context write: wait for it
                q_r <= blk_r; q_c <= blk_c; q_bs <= blk_bsize;
                q_bw4 <= num4x4w(blk_bsize); q_bh4 <= num4x4h(blk_bsize);
                if (!blk_same) qst <= w_idle ? Q_RD : Q_WAIT;
            end
            Q_WAIT: if (w_idle || w_ends) qst <= Q_RD;      // the write's last clock: the reads follow it
            // RAM reads one word per clock (addresses in the port mux below), landing the clock after:
            //   Q_RD: strip(u) or seg_prev(u), above(c)     Q_RD1: strip(ul) or seg_prev(ul), above(c+1)     Q_RD2: strip(l)     Q_RD3: last lands
            // The answer is given as soon as the records of the block's own row and column are there (K60-211): with
            // nb_valid come the availability, both records, the palettes, the left words and seg_u; a_recs' second word
            // and seg_ul follow one clock later and seg_l two. Their readers come later than that: blk_syntax reads the
            // segment ids in S_SEG_B at the earliest (S_SEG_A waits in S_SEG_A0) and the second word in the transform-size walk.
            Q_RD: begin
                l_word  <= left_rec[q_r[4]];
                l_word1 <= left_rec[~q_r[4]];
                ap_y <= a_pal_y_m[q_c[4:0]]; ap_u <= a_pal_u_m[q_c[4:0]];
                lp_y <= l_pal_y_m[q_r[4:0]]; lp_u <= l_pal_u_m[q_r[4:0]];
`ifndef SYNTHESIS
                if (pal_hit_a) begin ap_y <= ~a_pal_y_m[q_c[4:0]]; ap_u <= ~a_pal_u_m[q_c[4:0]]; end
                if (pal_hit_l) begin lp_y <= ~l_pal_y_m[q_r[4:0]]; lp_u <= ~l_pal_u_m[q_r[4:0]]; end
`endif
                qst <= Q_RD1;
            end
            Q_RD1: begin seg_w_u <= q_top ? sp_rdata : sg_rdata; a_word <= ar_rdata; nb_valid <= 1'b1; qst <= Q_RD2; end
            Q_RD2: begin seg_w_ul <= q_top ? sp_rdata : sg_rdata; a_word1 <= ar_rdata; qst <= Q_RD3; end
            Q_RD3: begin seg_w_l <= sg_rdata; qst <= Q_IDLE; end
            default: qst <= Q_IDLE;
        endcase
    end

`ifndef SYNTHESIS
    // the answer comes before the query's last reads: the next query must not come before they are done
    always_ff @(posedge clk) if (!rst && blk_req && blk_same && (blk_r != q_r || blk_c != q_c)) $fatal(1, "blk_ctx: not the position asked for last");
    always_ff @(posedge clk) if (!rst && blk_req && qst != Q_IDLE) $fatal(1, "blk_ctx: a query while the one before is in state %0d", qst);
    // the copy into seg_prev and a query's two reads of it exclude each other: a query waits for the copy (w_idle), the copy for the query
    always_ff @(posedge clk) if (!rst && sp_we && (qst == Q_RD || qst == Q_RD1)) $fatal(1, "blk_ctx: seg_prev is written during a query's reads");
`endif
    // availability (spec is_inside on the tile bounds)
    // au, al: registered in Q_RD, so they are there with nb_valid and no context starts at the position's comparisons (K60-41)
    logic au_c, al_c, au, al, hc, auc, alc;
    always_ff @(posedge clk) if (qst == Q_RD) begin au <= au_c; al <= al_c; end
    always_comb begin
        au_c = is_inside(rm1, q_c, mi_col_start, mi_col_end, mi_row_start, mi_row_end);
        al_c = is_inside(q_r, cm1, mi_col_start, mi_col_end, mi_row_start, mi_row_end);
        if (q_bh4 == 6'd1 && ssy && q_r[0] == 1'b0) hc = 1'b0;
        else if (q_bw4 == 6'd1 && ssx && q_c[0] == 1'b0) hc = 1'b0;
        else hc = !mono;
        auc = au_c; alc = al_c;
        if (hc) begin
            if (ssy && q_bh4 == 6'd1) auc = is_inside(q_r - MIW'(2), q_c, mi_col_start, mi_col_end, mi_row_start, mi_row_end);
            if (ssx && q_bw4 == 6'd1) alc = is_inside(q_r, q_c - MIW'(2), mi_col_start, mi_col_end, mi_row_start, mi_row_end);
        end else begin
            auc = 1'b0; alc = 1'b0;
        end
    end
    assign avail_u = au; assign avail_l = al; assign has_chroma = hc;
    assign avail_u_chroma = auc; assign avail_l_chroma = alc;

    // unpack records
    logic [REC_W-1:0] a_rec, l_rec;
    assign a_rec = a_word[REC_W*q_c[3:0] +: REC_W];
    assign l_rec = l_word[REC_W*q_r[3:0] +: REC_W];
    assign a_ymode = a_rec[3:0];   assign l_ymode = l_rec[3:0];
    assign a_skip = a_rec[4];      assign l_skip = l_rec[4];
    assign a_misize = a_rec[9:5];  assign l_misize = l_rec[9:5];
    assign a_txsz = a_rec[14:10];  assign l_txsz = l_rec[14:10];
    assign a_pal_y = a_rec[18:15]; assign l_pal_y = l_rec[18:15];
    assign a_pal_uv = a_rec[22:19]; assign l_pal_uv = l_rec[22:19];
    assign a_is_inter = a_rec[23]; assign l_is_inter = l_rec[23];
    assign a_recs = {a_word1, a_word};
    assign l_recs = {l_word1, l_word};
    assign seg_u  = au ? {1'b0, seg_w_u[3*q_c[3:0] +: 3]} : 4'hF;
    assign seg_l  = al ? {1'b0, seg_w_l[3*cm1[3:0] +: 3]} : 4'hF;
    assign seg_ul = (au && al) ? {1'b0, seg_w_ul[3*cm1[3:0] +: 3]} : 4'hF;
    assign a_col_y = ap_y; assign a_col_u = ap_u; assign l_col_y = lp_y; assign l_col_u = lp_u;

    // ------------------------------------------------------------------ block end write FSM
    // Three stores and the palette caches are written side by side (K60-211; one after the other until then, 2 bh4 + 3
    // clocks and bw4 + bh4 more with a palette, which the next block's query waited for):
    //   segment strip   a word a clock, bh4 rows of 1 or 2 words: word (si, sj) is read, merged and written the clock after
    //                   while the next one is read (never the same word)
    //   above records   1 or 2 words, the same way
    //   left records    registers: 1 or 2 clocks
    //   palettes        only if any: a column and a row a clock
    typedef enum logic [1:0] {W_IDLE, W_RUN, W_SBROW, W_SBROW_W} w_t;
    w_t wst;
    logic        sg1_v, sg2_v, sj, s2j;         // strip: a word to read; the word read before, to write
    logic [5:0]  si, s2i;
    logic        ar1_v, ar2_v, aj, a2j;         // above records, likewise
    logic        lr_v, lj;                      // left records
    logic        pl_v;                          // palettes
    logic [5:0]  pi;
    logic        w_last;                        // nothing is left to do after this clock
    logic [REC_W-1:0] wrec;
    logic        wvartx;
    logic [159:0] wtx_col, wtx_row;
    logic [2:0]  wseg;
    logic [8*PW-1:0] wcol_y, wcol_u;
    logic sbrow_go, sbrow_pend;                // the strip's last row is to be kept; asked for while a block write was in flight
    assign sbrow_go = sbrow_end && seg_en;
    logic rst_busy;                            // the reset engine is at work, or about to
    // with the reset engine (K60-231): a tile may end one clock before its last above word is written, and the next one's
    // clear_above came in the very clock of that write, if it was started at once
    assign wbusy = (wst != W_IDLE) || blk_we || sbrow_go || sbrow_pend || rst_busy;
    assign w_idle = (wst == W_IDLE) && !blk_we && !sbrow_go && !sbrow_pend;

    // A block's entries in a 16-entry word. The block is aligned to its size, a power of two, so with m = its entries in the
    // word less one, entry k belongs to it when k and c0 agree above m, and is the block's entry k & m: no adder, no
    // compare of sizes (K60-41: these merges were the module's longest path). Checked in simulation below.
    function automatic logic [3:0] len_mask(input logic [5:1] n);     // min(n, 16) - 1, for n = 1, 2, 4, .. 32
        len_mask = {|n[5:4], |n[5:3], |n[5:2], |n[5:1]};
    endfunction
    function automatic logic [47:0] merge_seg(input logic [47:0] old, input logic [3:0] c0, input logic [3:0] m, input logic [2:0] v);
        // set entries c0 .. c0+m to v
        merge_seg = old;
        for (int k = 0; k < 16; k++)
            if (((4'(k) ^ c0) & ~m) == 4'd0) merge_seg[3*k +: 3] = v;
    endfunction
    function automatic logic [16*REC_W-1:0] merge_rec(input logic [16*REC_W-1:0] old, input logic [3:0] c0, input logic [3:0] m, input logic [REC_W-1:0] v,
                                                      input logic vartx, input logic [159:0] txs, input logic hi);
        // entries c0 .. c0+m := v; with vartx the tx size of entry k comes from txs[(hi ? 16 : 0) + k - c0]
        merge_rec = old;
        for (int k = 0; k < 16; k++)
            if (((4'(k) ^ c0) & ~m) == 4'd0) begin
                merge_rec[REC_W*k +: REC_W] = v;
                if (vartx) merge_rec[REC_W*k + 10 +: 5] = txs[5 * int'({hi, 4'(k) & m}) +: 5];
            end
    endfunction

    // per-word geometry: a block is aligned to its size; for width 32 it covers two whole words
    logic [MIW-1:0] wr_r, wr_c;
    logic [5:0]  wr_bw4, wr_bh4;
    logic [3:0] m_cols_word, m_rows_word;
    assign m_cols_word = len_mask(wr_bw4[5:1]);
    assign m_rows_word = len_mask(wr_bh4[5:1]);
    logic wide, tall;                           // two words of columns / rows
    assign wide = wr_bw4 > 6'd16; assign tall = wr_bh4 > 6'd16;
    logic [MIW-1:0] s2row;
    logic [4:0]  s1row, pcol4, prow4;            // rows / columns within 32
    assign s1row = wr_r[4:0] + 5'(si); assign s2row = wr_r + MIW'(s2i);
    assign pcol4 = wr_c[4:0] + 5'(pi); assign prow4 = wr_r[4:0] + 5'(pi);
    assign w_last = !sg1_v && !ar1_v && !(lr_v && tall && !lj) && !(pl_v && (pi + 6'd1 < wr_bw4 || pi + 6'd1 < wr_bh4));
    assign w_ends = (wst == W_RUN) && w_last && !sbrow_go && !sbrow_pend;
    // palette blocks are <= 64 px: bw4, bh4 <= 16
    always_ff @(posedge clk) if (pl_v && pi < wr_bw4) begin a_pal_y_m[pcol4] <= wcol_y; a_pal_u_m[pcol4] <= wcol_u; end
    always_ff @(posedge clk) if (pl_v && pi < wr_bh4) begin l_pal_y_m[prow4] <= wcol_y; l_pal_u_m[prow4] <= wcol_u; end
`ifndef SYNTHESIS
    assign pal_hit_a = px_pkg::sram_clash(pl_v && pi < wr_bw4 && pcol4 == q_c[4:0]);
    assign pal_hit_l = px_pkg::sram_clash(pl_v && pi < wr_bh4 && prow4 == q_r[4:0]);
`endif

    always_ff @(posedge clk) begin
        if (rst) begin
            wst <= W_IDLE; sbrow_pend <= 1'b0;
            sg1_v <= 1'b0; sg2_v <= 1'b0; ar1_v <= 1'b0; ar2_v <= 1'b0; lr_v <= 1'b0; pl_v <= 1'b0;
        end else case (wst)
            W_IDLE: begin
                if (sbrow_go) sbrow_pend <= 1'b1;
                if (blk_we) begin
                    // latch everything the multi-cycle write needs: the block FSM moves on to the next block
                    // (and clears its palette state) while this write is still in flight
                    wrec <= {w_is_inter, w_pal_uv, w_pal_y, w_txsz, q_bs, w_skip, w_ymode};
                    wvartx <= w_vartx; wtx_col <= w_txsz_col; wtx_row <= w_txsz_row;
                    wcol_y <= w_col_y; wcol_u <= w_col_u;
                    wr_r <= q_r; wr_c <= q_c; wr_bw4 <= q_bw4; wr_bh4 <= q_bh4; wseg <= w_seg;
                    sg1_v <= seg_en; si <= 6'd0; sj <= 1'b0;
                    ar1_v <= 1'b1; aj <= 1'b0;
                    lr_v <= 1'b1; lj <= 1'b0;
                    pl_v <= (w_pal_y != 4'd0) || (w_pal_uv != 4'd0); pi <= 6'd0;
                    wst <= W_RUN;
                end else if ((sbrow_go || sbrow_pend) && (qst == Q_IDLE || qst == Q_WAIT)) begin
                    sbrow_pend <= 1'b0;                    // (a query's reads share the strip RAM port: let them finish)
                    cp_i <= '0; wst <= W_SBROW;
                end
            end
            W_RUN: begin
                if (sbrow_go) sbrow_pend <= 1'b1;
                sg2_v <= sg1_v; s2i <= si; s2j <= sj;
                if (sg1_v) begin
                    if (wide && !sj) sj <= 1'b1;
                    else begin sj <= 1'b0; si <= si + 6'd1; if (si + 6'd1 >= wr_bh4) sg1_v <= 1'b0; end
                end
                ar2_v <= ar1_v; a2j <= aj;
                if (ar1_v) begin if (wide && !aj) aj <= 1'b1; else ar1_v <= 1'b0; end
                if (lr_v) begin
                    left_rec[wr_r[4] ^ lj] <= merge_rec(left_rec[wr_r[4] ^ lj], lj ? 4'd0 : wr_r[3:0], m_rows_word, wrec, wvartx, wtx_row, lj);
                    if (tall && !lj) lj <= 1'b1; else lr_v <= 1'b0;
                end
                if (pl_v) begin
                    pi <= pi + 6'd1;
                    if (!(pi + 6'd1 < wr_bw4 || pi + 6'd1 < wr_bh4)) pl_v <= 1'b0;
                end
                if (w_last) wst <= W_IDLE;
            end
            W_SBROW: begin                                 // seg_prev := last row of the superblock row: read word cp_i,
                wst <= W_SBROW_W;                          // it lands next clock and is written (sp_we)
            end
            W_SBROW_W: begin
                if (cp_i == CAW'(WORDS - 1)) wst <= W_IDLE; else wst <= W_SBROW;
                cp_i <= cp_i + 1'b1;
            end
            default: wst <= W_IDLE;
        endcase
    end

    assign sp_we = (wst == W_SBROW_W);
    assign sp_raddr = (qst == Q_RD) ? q_c[CAW+3:4] : cm1[CAW+3:4];
    // ---- segment strip and above record RAM ports: the write FSM owns them while busy, queries otherwise
    always_comb begin
        sg_we = 1'b0; sg_waddr = {s2row[4:0] & sbm, wr_c[CAW+3:4] + CAW'(s2j)}; sg_wdata = merge_seg(sg_rdata, s2j ? 4'd0 : wr_c[3:0], m_cols_word, wseg);
        ar_we = 1'b0; ar_waddr = wr_c[CAW+3:4] + CAW'(a2j); ar_wdata = merge_rec(ar_rdata, a2j ? 4'd0 : wr_c[3:0], m_cols_word, wrec, wvartx, wtx_col, a2j);
        sg_raddr = {s1row & sbm, wr_c[CAW+3:4] + CAW'(sj)}; ar_raddr = wr_c[CAW+3:4] + CAW'(aj);
        case (wst)
            W_RUN: begin sg_we = sg2_v && (s2row < mi_rows); ar_we = ar2_v; end
            W_SBROW, W_SBROW_W: sg_raddr = {sbm, cp_i};
            default: ;
        endcase
        case (qst)
            Q_RD:  begin sg_raddr = {rm1[4:0] & sbm, q_c[CAW+3:4]};  ar_raddr = q_c[CAW+3:4]; end
            Q_RD1: begin sg_raddr = {rm1[4:0] & sbm, cm1[CAW+3:4]};  ar_raddr = q_c[CAW+3:4] + CAW'(1); end
            Q_RD2: sg_raddr = {q_r[4:0] & sbm, cm1[CAW+3:4]};
            default: ;
        endcase
    end

    // ------------------------------------------------------------------ coefficient contexts
    // all_zero_ctx / dc_sign_ctx over the transform block's above (w4 entries) and left (h4 entries) ranges;
    // ranges are aligned so each lies within one 16-entry word.
    logic [1:0]  t_plane;
    logic [MIW-1:0] t_x4, t_y4;
    logic [5:0]  t_w4, t_h4;
    logic [4:0]  t_sz, t_bs;
    // the block being decoded (tx_take), whose levels tx_we writes: t_* may be the next one's by then
    logic [1:0]  u_plane;
    logic [CAW+3:0] u_x4;
    logic [4:0]  u_y4;
    logic [5:0]  u_w4, u_h4;
    logic        lw_go, lw_v;                  // level write: its above word is read (lw_go), merged and written the clock after (lw_v)
    logic [127:0] t_lw;
    typedef enum logic [2:0] {T_IDLE, T_RD, T_RD2, T_OUT} t_t;
    t_t tst;
    logic t_pend, t_we_pend, rbc_pend;
    logic [MIW-1:0] max_x4, max_y4;
    assign max_x4 = (t_plane != 2'd0 && ssx) ? (mi_cols >> 1) : mi_cols;
    assign max_y4 = (t_plane != 2'd0 && ssy) ? (mi_rows >> 1) : mi_rows;

    // The context aggregates (max level, nonzero, dc-sign sum over the block's above and left entries) are
    // computed from the above word as it lands from the RAM (al_rdata, T_RD2) and the already-read left word,
    // and registered; T_OUT derives the contexts from the registers. (Computed in T_OUT from a registered copy of the above word, the
    // 16-entry max trees plus the context compare chain were tile_syntax's worst path, 44 LUT levels.)
    logic       top_nz, left_nzl, top_gt3, left_gt3;   // the largest level of a side: not zero, above 3 (all the contexts ask)
    logic       above_nz, left_nz;
    logic [7:0] bw, bh;
    logic [6:0] tw, th;
    logic       top_nz_r, left_nzl_r, top_gt3_r, left_gt3_r;
    logic       above_nz_r, left_nz_r;
    // Which entries of the above and left words belong to the block: the range masks depend only on the request,
    // so they are formed in T_RD, the cycle before the above word lands.
    logic [15:0] a_msk_c, l_msk_c, a_msk, l_msk;
    always_comb for (int k = 0; k < 16; k++) begin
        a_msk_c[k] = (k >= int'(t_x4[3:0])) && (k < int'(t_x4[3:0]) + int'(t_w4)) && ((t_x4 & ~MIW'(15)) + MIW'(k) < max_x4);
        l_msk_c[k] = (k >= int'(t_y4[3:0])) && (k < int'(t_y4[3:0]) + int'(t_h4)) && ((t_y4 & ~MIW'(15)) + MIW'(k) < max_y4);
    end
    // The largest level of a side is only compared with 0 and 3, so two ORs over the masked entries say it (K60-41; a tree
    // of 6-bit maxima before that, a 16-deep compare chain before that).
    logic [95:0] a_lv, l_lv;                    // the entries' levels, zero outside the block
    logic [15:0] a_nzb, l_nzb, a_plus, a_minus, l_plus, l_minus;
    logic [5:0]  dcs_p, dcs_m, dcs_p_r, dcs_m_r; // the block's entries with a dc sign: codes 2 (+1) and 1 (-1); the context is their sum's sign
    always_comb begin
        for (int k = 0; k < 16; k++) begin
            logic [7:0] ae, le;
            ae = al_rdata[8*k +: 8]; le = t_lw[8*k +: 8];
            a_lv[6*k +: 6] = a_msk[k] ? ae[5:0] : 6'd0;   l_lv[6*k +: 6] = l_msk[k] ? le[5:0] : 6'd0;
            a_nzb[k]   = a_msk[k] && (ae != 8'd0);         l_nzb[k]   = l_msk[k] && (le != 8'd0);
            a_plus[k]  = a_msk[k] && (ae[7:6] == 2'd2);    l_plus[k]  = l_msk[k] && (le[7:6] == 2'd2);
            a_minus[k] = a_msk[k] && (ae[7:6] == 2'd1);    l_minus[k] = l_msk[k] && (le[7:6] == 2'd1);
        end
        top_nz = |a_lv; left_nzl = |l_lv; top_gt3 = 1'b0; left_gt3 = 1'b0;
        for (int k = 0; k < 16; k++) begin
            top_gt3 = top_gt3 || (a_lv[6*k + 2 +: 4] != 4'd0); left_gt3 = left_gt3 || (l_lv[6*k + 2 +: 4] != 4'd0);
        end
        above_nz = |a_nzb; left_nz = |l_nzb;
        dcs_p = 6'($countones({a_plus, l_plus})); dcs_m = 6'($countones({a_minus, l_minus}));
        bw = blk_w(t_bs); bh = blk_h(t_bs); tw = tx_width(t_sz); th = tx_height(t_sz);
    end
    logic [3:0] az_now;
    always_comb begin
        if (t_plane == 2'd0) begin
            if (bw == 8'(tw) && bh == 8'(th)) az_now = 4'd0;
            else if (!top_nz_r && !left_nzl_r) az_now = 4'd1;
            else if (!top_nz_r || !left_nzl_r) az_now = (top_gt3_r || left_gt3_r) ? 4'd3 : 4'd2;
            else if (!top_gt3_r && !left_gt3_r) az_now = 4'd4;
            else if (!top_gt3_r || !left_gt3_r) az_now = 4'd5;
            else az_now = 4'd6;
        end else begin
            az_now = 4'd7 + 4'(above_nz_r) + 4'(left_nz_r) + ((16'(bw) * 16'(bh) > 16'(tw) * 16'(th)) ? 4'd3 : 4'd0);
        end
    end

    // write helpers for the level words
    function automatic logic [127:0] merge_lvl(input logic [127:0] old, input logic [3:0] c0, input logic [5:0] n, input logic [7:0] v);
        merge_lvl = old;
        for (int k = 0; k < 16; k++)
            if (k >= int'(c0) && k < int'(c0) + int'(n)) merge_lvl[8*k +: 8] = v;
    endfunction

    // reset_block_context: zero the block's above columns / left rows in every plane (multi-cycle)
    typedef enum logic [2:0] {R_IDLE, R_A, R_A_W, R_L} r_t;
    r_t rstt;
    logic [1:0] rp;
    logic       rj;
    logic [MIW-1:0] rc0, rr0;             // plane-unit start col/row
    logic [5:0]  rn_c, rn_r;           // plane-unit counts
    logic [MIW-1:0] rb_r, rb_c;
    logic [5:0]  rb_bw4, rb_bh4;
    logic        rb_hc;
    always_comb begin
        rc0 = (rp != 0 && ssx) ? (rb_c >> 1) : rb_c;
        rr0 = (rp != 0 && ssy) ? (rb_r >> 1) : rb_r;
        rn_c = (rp != 0 && ssx) ? 6'(((rb_c + MIW'(rb_bw4)) >> 1) - (rb_c >> 1)) : rb_bw4;
        rn_r = (rp != 0 && ssy) ? 6'(((rb_r + MIW'(rb_bh4)) >> 1) - (rb_r >> 1)) : rb_bh4;
    end
    assign rst_busy = (rstt != R_IDLE) || rbc_pend || rbc_we;
    assign lw_go = (tx_we || t_we_pend) && rstt == R_IDLE && !rbc_we;     // the reset engine owns the level RAM: write afterwards
    logic [7:0] t_wd;                          // {dc category, cul level} being written (lw_v)
    // ---- above level context RAM port: the reset engine, the level write, the context read
    always_comb begin
        al_we = 1'b0; al_waddr = {u_plane, u_x4[CAW+3:4]};
        al_raddr = lw_go ? {u_plane, u_x4[CAW+3:4]} : {t_plane, t_x4[CAW+3:4]};
        al_wdata = merge_lvl(al_rdata, u_x4[3:0], 6'(u_w4), t_wd);
        case (rstt)
            R_A:   al_raddr = {rp, rc0[CAW+3:4] + CAW'(rj)};
            R_A_W: begin al_we = 1'b1; al_waddr = {rp, rc0[CAW+3:4] + CAW'(rj)};
                         al_wdata = merge_lvl(al_rdata, rj ? 4'd0 : rc0[3:0], rn_c > 6'd16 ? 6'd16 : rn_c, 8'd0); end
            default: if (lw_v) al_we = 1'b1;
        endcase
    end

    always_ff @(posedge clk) begin
        tx_valid <= 1'b0;
        if (rst) begin
            tst <= T_IDLE; lw_v <= 1'b0; rstt <= R_IDLE; t_pend <= 1'b0; t_we_pend <= 1'b0; rbc_pend <= 1'b0;
        end else begin
            case (tst)
                T_IDLE: if (tx_req || t_pend) begin
                    if (tx_req) begin
                        t_plane <= tx_plane; t_x4 <= tx_x4; t_y4 <= tx_y4; t_sz <= tx_sz; t_bs <= tx_bsize;
                        t_w4 <= 6'(tx_width(tx_sz) >> 2); t_h4 <= 6'(tx_height(tx_sz) >> 2);
                    end
                    if (rstt == R_IDLE && !rbc_we && !t_we_pend) begin t_pend <= 1'b0; tst <= T_RD; end
                    else t_pend <= 1'b1;
                end
                T_RD: begin                                // above word read this clock, lands in T_RD2
                    t_lw <= l_lvl[t_plane][t_y4[4]];
                    a_msk <= a_msk_c; l_msk <= l_msk_c;
                    tst <= T_RD2;
                end
                T_RD2: begin
                    tst <= T_OUT;
                    top_nz_r <= top_nz; left_nzl_r <= left_nzl; top_gt3_r <= top_gt3; left_gt3_r <= left_gt3; above_nz_r <= above_nz; left_nz_r <= left_nz;
                    dcs_p_r <= dcs_p; dcs_m_r <= dcs_m;
                end
                T_OUT: begin
                    az_ctx <= az_now;
                    dcs_ctx <= (dcs_p_r < dcs_m_r) ? 2'd1 : (dcs_p_r > dcs_m_r) ? 2'd2 : 2'd0;
                    tx_valid <= 1'b1;
                    tst <= T_IDLE;
                end
                default: tst <= T_IDLE;
            endcase
            // the block taken, and its levels' write: the left word at once, the above word read in this clock. The next
            // request may come in the clock of lw_v (K60-41): its read follows the write
            if (tx_take) begin u_plane <= t_plane; u_x4 <= t_x4[CAW+3:0]; u_y4 <= t_y4[4:0]; u_w4 <= t_w4; u_h4 <= t_h4; end
            if (tx_we) begin
                l_lvl[u_plane][u_y4[4]] <= merge_lvl(l_lvl[u_plane][u_y4[4]], u_y4[3:0], 6'(u_h4), {w_dccat, w_cul});
                t_wd <= {w_dccat, w_cul};
            end
            lw_v <= lw_go; t_we_pend <= (tx_we || t_we_pend) && !lw_go;
            // reset_block_context
            case (rstt)
                R_IDLE: begin
                    if (rbc_we) begin rb_r <= q_r; rb_c <= q_c; rb_bw4 <= q_bw4; rb_bh4 <= q_bh4; rb_hc <= hc; end
                    if ((rbc_we || rbc_pend) && !tx_we && !t_we_pend && !lw_v) begin rbc_pend <= 1'b0; rp <= 2'd0; rj <= 1'b0; rstt <= R_A; end
                    else if (rbc_we) rbc_pend <= 1'b1;     // a level write is using the RAM: start afterwards
                end
                R_A: rstt <= R_A_W;                        // above: columns rc0 .. rc0+rn_c-1 (aligned; up to 2 words):
                R_A_W: begin                               // word read in R_A, zeroed entries written here
                    if (rn_c > 6'd16 && !rj) begin rj <= 1'b1; rstt <= R_A; end
                    else begin rj <= 1'b0; rstt <= R_L; end
                end
                R_L: begin
                    l_lvl[rp][rr0[4] ^ rj] <= merge_lvl(l_lvl[rp][rr0[4] ^ rj], rj ? 4'd0 : rr0[3:0], rn_r > 6'd16 ? 6'd16 : rn_r, 8'd0);
                    if (rn_r > 6'd16 && !rj) rj <= 1'b1;
                    else begin
                        rj <= 1'b0;
                        if (rp == 2'd2 || (rp == 2'd0 && !rb_hc)) rstt <= R_IDLE;
                        else begin rp <= rp + 2'd1; rstt <= R_A; end
                    end
                end
                default: rstt <= R_IDLE;
            endcase
            // last, so that it wins over the words written above: a superblock row that ends with a skipped block is cleared
            // while that block's reset still writes (BUG-78)
            if (clear_left)  for (int p = 0; p < 3; p++) begin l_lvl[p][0] <= '0; l_lvl[p][1] <= '0; end
        end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst) begin      // a_lvl holds three planes (K60-303)
        if (al_we && 32'(al_waddr) >= 3 * WORDS) $fatal(1, "blk_ctx: a_lvl is written at %0d, past its end", al_waddr);
        if ((rstt == R_A || lw_go || tst == T_RD) && 32'(al_raddr) >= 3 * WORDS) $fatal(1, "blk_ctx: a_lvl is read at %0d, past its end", al_raddr);
    end
    logic ck_clr;                              // a clear leaves nothing behind (BUG-78)
    always_ff @(posedge clk) begin
        ck_clr <= clear_left && !rst;
        if (ck_clr) for (int p = 0; p < 3; p++) if ({l_lvl[p][1], l_lvl[p][0]} != '0) $fatal(1, "blk_ctx: plane %0d has left levels after their clear", p);
    end
    // what the requests rest on: none is made that nobody would see, and the reset engine is through with a skipped block
    // before the next block's coefficients (a level write never waits for it with a request behind)
    always_ff @(posedge clk) if (!rst) begin
        if (tx_req && (tst != T_IDLE || t_pend || tx_we)) $fatal(1, "blk_ctx: a context request in state %0d", tst);
        if (lw_go && tst == T_RD) $fatal(1, "blk_ctx: two reads of the level contexts in a clock");
        if (lw_v && rstt != R_IDLE) $fatal(1, "blk_ctx: a level write with the reset engine at work");
        if (tx_take && (tst != T_IDLE || t_pend)) $fatal(1, "blk_ctx: a transform block taken before its contexts are there");
        if (tx_we && t_we_pend) $fatal(1, "blk_ctx: a level write in state %0d", tst);
        if (blk_we && (wst != W_IDLE || sbrow_pend || qst != Q_IDLE)) $fatal(1, "blk_ctx: a block's write in state %0d, query %0d", wst, qst);
        if (blk_we && ((q_r[5:0] & (q_bh4 - 6'd1)) != 6'd0 || (q_c[5:0] & (q_bw4 - 6'd1)) != 6'd0))
            $fatal(1, "blk_ctx: a %0d x %0d block (4x4 units) at %0d, %0d is not aligned to its size", q_bw4, q_bh4, q_r, q_c);
        if (rbc_we && (rstt != R_IDLE || rbc_pend)) $fatal(1, "blk_ctx: a skipped block's reset while the one before is in state %0d", rstt);
    end
`endif
endmodule
