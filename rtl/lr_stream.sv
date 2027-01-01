// Loop restoration stage of the streaming filter chain (docs/filter-chain.md) for one plane, one superblock row (band)
// at a time. Wiener units at a line a clock; self-guided units at a few clocks a line (below); super-resolution is not
// handled.
//
// In: the CDEF stage's output as cdef_stream sends it: line segments of 8 samples (4 in a horizontally subsampled
// plane), segment column by segment column, each column's lines top to bottom. A band brings the lines from 16 above
// its first line (12 in a vertically subsampled plane; from line 0 in the first band) to 17 (13) above its end (to the
// last coded line in the last band).
// A line's horizontal pass reads three samples either side, so segment column C is filtered when column C + 1 has
// arrived: four column buffers rotate (three in the window, one filling). The column's lines go top to bottom
// through lr_wiener_h, one a clock; the last six intermediate lines sit in a shift register and lr_wiener_v gives the
// line three above the newest. The source rule (7.17.6) in this flow:
//   - picture borders: samples left of column 0 and right of the plane's last sample repeat the border sample; the
//     plane's first line is pushed three more times before itself, its last line three more times after itself;
//   - stripes (64 luma lines, offset 8): before a stripe's first line S the deblocked lines S - 2, S - 2, S - 1 are
//     pushed (the shift register starts afresh there), after its last line E the deblocked lines E + 1, E + 2, E + 2
//     (clamped to the plane). The four deblocked lines around a boundary come from a line store (bl_* port: boundary
//     k is the first line of stripe k) and are copied into the column buffer when the column has arrived;
//   - the unit (type, coefficients) is read from mi_store's records at every stripe start: a unit row border is a
//     stripe border, and a segment lies in one unit column;
//   - lines and samples of the coded area outside the plane leave as they came.
// Between bands the stage keeps, per column, the six newest intermediate lines and the three newest source lines
// (the lines not yet sent): a band's output runs from three lines above its first input line to three above its last.
// This relies on the picture's geometry: a band's input never ends on a stripe's last line or within three lines
// after a stripe's first (CDEF's band ends 8 lines before a stripe boundary, 4 in a subsampled plane).
// Self-guided units: the same pushes, but the line's 14 samples go to lr_sgr_eng instead of the horizontal pass. The first
// four lines after a stripe's start only fill its window and go in one a clock; every later one completes a row of a2 / b2 and
// takes sg_t clocks (SG1 and SG0 set it: docs/sgr-rate.md). At a stripe's or a column's end the next unit's parameters wait
// until the last line is in the line filter. Between bands the six newest lines are carried instead of the Wiener
// intermediates and pushed again at the column's start to rebuild the rows.
// Out: line segments as they came in: first 4x4 column, line counted from the band's first line (negative above it).
// Rate: one line a clock inside a column; a stripe boundary costs eight more (two unit reads, six extra lines), a
// column one idle clock, and the arrival side six clocks a column and boundary for the copy. Self-guided units:
// tb/test_lr_rate.py measures them.
// The band's parameters are held from band_start to band_done.
module lr_stream
  import px_pkg::*;
  import syn_pkg::*;
  import lr_pkg::*;
#(
    parameter int LUMA = 1,                  // 0: a chroma plane's build: its Wiener filters have no outermost tap
    parameter int CW = 10,                   // log2 of the most 4x4 columns of the (luma) plane
    parameter int SUB = 0,                   // 1: the plane is always subsampled (ssx = 1): the carried lines are those of 4-sample segments
    // the self-guided engine's columns a clock, radius 1 and 2 (docs/sgr-rate.md): 3 and 2 give 4 clocks a row of 8 samples,
    // 2 and 1 give 5 a row of 4 samples (7 of 8)
    parameter int SG1 = (LUMA != 0) ? 3 : 2,
    parameter int SG0 = (LUMA != 0) ? 2 : 1
) (
    input  logic            clk,
    input  logic            rst,
    input  logic [3:0]      bit_depth,
    input  logic            en,              // the plane has restoration units (FrameRestorationType is not NONE)
    input  logic [1:0]      plane,
    input  logic            ssx, ssy,        // the plane's subsampling (0 for luma)
    input  logic [MIW+1:0]  pl_w, pl_h,      // the plane in samples (PlaneEndX + 1, PlaneEndY + 1)
    input  logic [3:0]      u_log2,          // log2 of the unit size in the plane's samples (5 .. 8)
    input  logic [SBW-1:0]  u_rows, u_cols,  // units in the plane
    input  logic            band_start,      // pulse while idle
    input  logic [MIW-1:0]  row0,            // the band's first 4x4 row in the plane
    input  logic [MIW-1:0]  pic_rows,        // the plane's coded 4x4 rows
    input  logic [5:0]      n_blk,           // the plane's 4x4 rows in the band
    input  logic [CW:0]     n_col,           // the plane's coded 4x4 columns
    input  logic            first_band,
    input  logic            last_band,
    output logic            busy,
    output logic            band_done,
    input  logic            in_valid,
    output logic            in_ready,
    input  logic [8*PW-1:0]     in_line,
    input  logic signed [8:0] in_y,          // the line, counted from the band's first line
    // unit records (mi_store), one clock after the address
    output logic [1:0]      lrr_plane,
    output logic            lrr_re,                // the record is used in the next clock
    output logic [SBW-1:0]  lrr_row, lrr_col,
    input  lr_unit_t        lrr_rec,
    // deblocked lines around stripe boundary bl_k (the first line B of stripe bl_k): lines B - 2, B - 1, B, B + 1 of
    // the segment at 4x4 column bl_col, line i at bits i * 8 PW, one clock after the address
    output logic            bl_re,           // read: its answer is used in the next clock
    output logic [SBW:0]    bl_k,
    output logic [CW-1:0]   bl_col,
    input  logic [32*PW-1:0]    bl_rd,
    output logic            out_valid,
    output logic [8*PW-1:0]     out_line,        // out_n4 groups of four samples from bit 0
    output logic [1:0]      out_n4,
    output logic [CW-1:0]   out_col,         // the segment's first 4x4 column
    output logic signed [8:0] out_y
);
    localparam int YW = MIW + 2;
    localparam logic [7:0] BL0 = 8'd240;     // column buffer entries of the boundary lines: BL0 + 4 * (boundary in the band) + line

    // ---------------------------------------------------------------- the band's geometry
    logic [1:0]    n4;
    logic [3:0]    segw;                     // samples in a segment
    logic [YW-1:0] so, smask, y0, ya, yb, hcod;
    logic [2:0]    lsh;
    logic [4:0]    sh;
    logic [CW:0]   n_seg, c_w;               // segment columns; the one with the plane's last sample
    logic [2:0]    lw;                       // that sample's lane
    logic [SBW:0]  kf;                       // the first stripe boundary below the band's first input line
    logic [YW-1:0] xe;
    logic [7:0]    nl;                       // lines a column brings
    always_comb begin
        n4 = ssx ? 2'd1 : 2'd2;
        segw = ssx ? 4'd4 : 4'd8;
        so = ssy ? YW'(4) : YW'(8);
        lsh = ssy ? 3'd5 : 3'd6;
        smask = ssy ? YW'(31) : YW'(63);
        sh = ssy ? 5'd12 : 5'd16;
        y0 = {row0, 2'b00};
        hcod = {pic_rows, 2'b00};
        // (a block-copy frame has every band first and last: it begins and ends at its own lines, docs/column-chain.md section 11)
        ya = first_band ? y0 : y0 - YW'(sh);
        yb = y0 + YW'({n_blk, 2'b00}) - (last_band ? YW'(0) : YW'(sh));
        nl = 8'(yb - ya);
        n_seg = ssx ? n_col : (CW+1)'((n_col + (CW+1)'(1)) >> 1);
        xe = pl_w - YW'(1);
        c_w = ssx ? (CW+1)'(xe >> 2) : (CW+1)'(xe >> 3);
        lw = ssx ? {1'b0, xe[1:0]} : xe[2:0];
        kf = (SBW+1)'((ya + so) >> lsh) + (SBW+1)'(1);
    end

    // ---------------------------------------------------------------- column buffers
    logic [3:0]  cb_we;
    logic [7:0]  cb_wa, cb_ra;
    logic [8*PW-1:0] cb_wd;
    logic [8*PW-1:0] cb_q [4];
    generate for (genvar b = 0; b < 4; b++) begin : g_cb
        (* ram_style = "block" *) logic [8*PW-1:0] mem [256];
        always_ff @(posedge clk) begin
            if (cb_we[b]) mem[cb_wa] <= cb_wd;
            cb_q[b] <= mem[cb_ra];
`ifndef SYNTHESIS
            if (px_pkg::sram_clash(cb_we[b] && cb_wa == cb_ra)) cb_q[b] <= ~mem[cb_ra];
`endif
        end
    end endgenerate

    // ---------------------------------------------------------------- arrival
    typedef enum logic [1:0] {A_LINE, A_BRD, A_BWR, A_CHK} ast_t;
    ast_t          ast;
    logic          act;
    logic [CW:0]   a_col;                    // segment column arriving = columns complete
    logic [7:0]    a_cnt;
    logic [SBW:0]  a_k;                      // boundary being copied
    logic [1:0]    a_i;
    logic [CW:0]   g_col;                    // segment column being filtered = columns filtered
    logic [YW-1:0] a_s;                      // the boundary's line
    logic          a_has;                    // the band's lines reach it and it is inside the plane
    logic          a_step;
    logic [8:0]    a_addr;
    always_comb begin
        a_s = YW'(YW'(a_k) << lsh) - so;
        a_has = (a_s < yb) && (a_s < pl_h);
        // column c takes the buffer of column c - 4, free when column c - 3 has been filtered
        in_ready = act && (ast == A_LINE) && (a_col < n_seg) && (a_col < (CW+1)'(4) || a_col - g_col <= (CW+1)'(2));
        a_step = in_valid && in_ready;
        a_addr = 9'(in_y) + (first_band ? 9'd0 : 9'(sh));
        cb_we = '0; cb_wa = a_addr[7:0]; cb_wd = in_line;
        if (a_step) cb_we[a_col[1:0]] = 1'b1;
        if (ast == A_BWR) begin
            cb_we[a_col[1:0]] = 1'b1;
            cb_wa = BL0 + {4'd0, 2'(a_k - kf), a_i};
            cb_wd = bl_rd[a_i * 8*PW +: 8*PW];
        end
        bl_re = (ast == A_BRD) || (ast == A_BWR && a_i != 2'd3);     // each of A_BWR's four clocks takes a line of the answer
        bl_k = a_k;
        bl_col = ssx ? a_col[CW-1:0] : CW'(a_col << 1);
    end
    always_ff @(posedge clk) begin
        if (rst) begin act <= 1'b0; ast <= A_LINE; a_col <= '0; a_cnt <= '0; a_k <= '0; a_i <= '0; end
        else if (band_start) begin act <= 1'b1; ast <= A_LINE; a_col <= '0; a_cnt <= '0; a_k <= kf; end
        else begin
            if (band_done) act <= 1'b0;
            case (ast)
                A_LINE: if (a_step) begin
                    if (a_cnt == nl - 8'd1) begin
                        a_cnt <= '0;
                        if (a_has) ast <= A_BRD; else a_col <= a_col + (CW+1)'(1);
                    end else a_cnt <= a_cnt + 8'd1;
                end
                A_BRD: begin ast <= A_BWR; a_i <= 2'd0; end
                A_BWR: begin
                    a_i <= a_i + 2'd1;
                    if (a_i == 2'd3) begin a_k <= a_k + (SBW+1)'(1); ast <= A_CHK; end
                end
                A_CHK: if (a_has) ast <= A_BRD;
                       else begin a_col <= a_col + (CW+1)'(1); a_k <= kf; ast <= A_LINE; end
            endcase
        end
    end

    // ---------------------------------------------------------------- one segment column, line by line
    typedef enum logic [3:0] {G_IDLE, G_UNIT, G_UNIT2, G_RPL, G_REP0, G_TOP, G_BPRE, G_LINE, G_REP, G_BOT, G_BPOST, G_DRAIN} gst_t;
    gst_t          gst, g_after, g_post, g_disp;
    logic          g_sgr;                    // the stripe's unit is self-guided
    logic [3:0]    g_set;
    logic [15:0]   g_xqd;
    logic [2:0]    g_rc;                     // carried line pushed again
    logic          sg_busy;                  // a self-guided line has not started in the line filter yet: the unit's parameters hold
    logic [3:0]    sg_t, sg_w;               // clocks from a line that completes a row to the next line; those left
    logic [2:0]    g_np;                     // self-guided lines pushed since the stripe's or the column's start, up to 4
    logic          g_stop;                   // nothing is pushed in this clock
    logic [YW-1:0] g_y, g_y1;                // the next line of the band to push
    logic [1:0]    g_cnt;
    logic [3:0]    g_dr;
    logic          g_new;                    // nothing of the column pushed yet
    logic          g_wien;
    logic [20:0]   g_hc, g_vc;
    logic          g_start, g_end, g_lastl, g_haspost;
    logic [SBW:0]  g_k;
    logic [1:0]    j_top, j_bot;
    logic [YW-1:0] u_r, u_c;
    always_comb begin
        g_y1 = g_y + YW'(1);
        g_start = ((g_y + so) & smask) == '0;                 // a stripe's first line (never line 0)
        g_end = ((g_y1 + so) & smask) == '0;                  // a stripe's last line
        g_k = (SBW+1)'((g_y + so) >> lsh);
        j_top = 2'(g_k - kf);
        j_bot = 2'(g_k + (SBW+1)'(1) - kf);
        g_lastl = g_y1 == yb;
        // what follows line g_y: the plane's last line is repeated, a stripe's last line is followed by the deblocked
        // lines below, the last line of the coded area below the plane pushes the lines before it out
        g_haspost = 1'b1;
        if (g_y1 == pl_h) g_post = G_REP;
        else if (g_y1 < pl_h && g_end) g_post = G_BOT;
        else if (last_band && g_lastl) g_post = G_BPOST;
        else begin g_post = G_LINE; g_haspost = 1'b0; end
        // and then: the column's end, a new stripe (or the lines below the plane), or the next line
        if (g_lastl) g_after = G_IDLE;
        else if (g_y1 == pl_h || (g_y1 < pl_h && g_end)) g_after = G_UNIT;
        else g_after = G_LINE;
        // before line g_y: the plane's first line three times, the lines below the plane apart, a stripe's top lines
        g_disp = (first_band && g_y == ya) ? G_REP0 : (g_y == pl_h) ? G_BPRE : (g_y < pl_h && g_start) ? G_TOP : G_LINE;
        u_r = (g_y + so) >> u_log2;
        u_c = (ssx ? YW'(g_col) << 2 : YW'(g_col) << 3) >> u_log2;
        lrr_plane = plane;
        lrr_re = (gst == G_UNIT) || (gst == G_UNIT2);      // (G_UNIT2 waits for the engine and looks at the record in its last clock)
        lrr_row = (u_r >= YW'(u_rows)) ? u_rows - SBW'(1) : SBW'(u_r);
        lrr_col = (u_c >= YW'(u_cols)) ? u_cols - SBW'(1) : SBW'(u_c);
    end

    // a push: one source line of the column into the horizontal pass
    typedef struct packed {
        logic          v;
        logic          seed;                 // the shift register starts afresh with this line
        logic          load;                 // the column's first line of a band: the carried lines come first
        logic          first;                // the column's first push
        logic          save;                 // the column's last line of a band: carry the lines
        logic          wien;
        logic          sgr;                  // the line goes to the self-guided engine
        logic          rpl;                  // a carried line pushed again (self-guided): rebuilds the rows only
        logic          row;                  // self-guided: the fifth line since the start or a later one, so it completes the row two above it
        logic          par;                  // the line's parity in the plane, and that row's
        logic [20:0]   vc;
        logic [3:0]    nv;                   // the segment's samples inside the plane
        logic [CW-1:0] col;
    } tag_t;
    tag_t          is, p1, p2, p3, p4;
    logic [7:0]    is_a;
    logic          is_endc;
    always_comb begin
        is = '0; is_a = 8'(g_y - ya);
        case (gst)
            G_RPL:   begin is.v = 1'b1; is.rpl = 1'b1; is.par = g_rc[0]; end
            G_REP0:  begin is.v = 1'b1; is_a = 8'd0; is.seed = g_cnt == 2'd0; is.par = !g_cnt[0]; end
            G_TOP:   begin is.v = 1'b1; is_a = BL0 + {4'd0, j_top, (g_cnt == 2'd2) ? 2'd1 : 2'd0}; is.seed = g_cnt == 2'd0; is.par = !g_cnt[0]; end
            G_BPRE:  begin is.v = 1'b1; is.seed = g_cnt == 2'd0; end
            G_LINE:  begin is.v = 1'b1; is.par = g_y[0]; end
            G_REP:   begin is.v = 1'b1; is.par = !(g_y[0] ^ g_cnt[0]); end
            G_BOT:   begin is.v = 1'b1; is_a = BL0 + {4'd0, j_bot, (g_cnt == 2'd0 || g_y + YW'(2) >= pl_h) ? 2'd2 : 2'd3}; is.par = !(g_y[0] ^ g_cnt[0]); end
            G_BPOST: is.v = 1'b1;
            default: ;
        endcase
        g_stop = sg_w != 4'd0;   // the column waits for the engine
        if (g_stop) begin is.v = 1'b0; is.seed = 1'b0; is.rpl = 1'b0; end
        is_endc = is.v && g_lastl && ((gst == G_LINE && !g_haspost) || ((gst == G_REP || gst == G_BOT || gst == G_BPOST) && g_cnt == 2'd2));
        is.first = is.v && g_new && !is.rpl;
        is.load = is.v && g_new && !is.rpl && !first_band;
        is.save = is_endc && !last_band;
        is.wien = g_wien;
        is.sgr = g_sgr;
        is.row = g_sgr && g_np == 3'd4;
        is.vc = g_vc;
        is.nv = (g_col == c_w) ? 4'({1'b0, lw}) + 4'd1 : segw;
        is.col = g_col[CW-1:0];
        cb_ra = is_a;
    end
    always_ff @(posedge clk) begin
        band_done <= 1'b0;
        if (rst || band_start) begin gst <= G_IDLE; g_col <= '0; g_new <= 1'b0; g_cnt <= '0; g_dr <= '0; g_np <= '0; sg_w <= '0; end
        else if (g_stop) begin
            // no line is pushed; the lines already past this point still come out
            if (sg_w != 4'd0) sg_w <= sg_w - 4'd1;
        end else begin
            if (is.v && !is.rpl) g_new <= 1'b0;
            if (is.v && is.sgr) begin
                if (is.row) sg_w <= sg_t - 4'd1; else g_np <= g_np + 3'd1;
            end
            case (gst)
                G_IDLE: if (act && g_col < n_seg) begin
                            if (a_col > g_col + (CW+1)'(1) || a_col == n_seg) begin g_y <= ya; g_new <= 1'b1; gst <= G_UNIT; end
                        end else if (act && !band_done && !sg_busy) begin gst <= G_DRAIN; g_dr <= 4'd0; end
                G_UNIT: gst <= G_UNIT2;                                           // the unit's address is out
                G_UNIT2: if (!sg_busy) begin                                      // the unit before has no line left that needs its parameters
                    g_wien <= en && (g_y < pl_h) && (lrr_rec.lr_type == 2'd1);
                    g_sgr <= en && (g_y < pl_h) && (lrr_rec.lr_type == 2'd2);
                    g_vc <= lrr_rec.wiener[0 +: 21]; g_hc <= lrr_rec.wiener[21 +: 21];
                    g_set <= lrr_rec.sgr_set; g_xqd <= lrr_rec.xqd;
                    g_cnt <= 2'd0; g_rc <= 3'd0; g_np <= 3'd0;
                    // a self-guided column that continues from the band above: its six carried lines first
                    gst <= (g_new && !first_band && en && (g_y < pl_h) && (lrr_rec.lr_type == 2'd2)) ? G_RPL : g_disp;
                end
                G_RPL: begin
                    g_rc <= g_rc + 3'd1;
                    if (g_rc == 3'd5) gst <= g_disp;
                end
                G_REP0, G_TOP, G_BPRE: begin
                    g_cnt <= g_cnt + 2'd1;
                    if (g_cnt == 2'd2) gst <= G_LINE;
                end
                G_LINE: begin
                    g_cnt <= 2'd0;
                    if (g_haspost) gst <= g_post;
                    else begin
                        g_y <= g_y1; gst <= g_after;
                        if (g_lastl) g_col <= g_col + (CW+1)'(1);
                    end
                end
                G_REP, G_BOT, G_BPOST: begin
                    g_cnt <= g_cnt + 2'd1;
                    if (g_cnt == 2'd2) begin
                        g_y <= g_y1; gst <= g_after;
                        if (g_lastl) g_col <= g_col + (CW+1)'(1);
                    end
                end
                G_DRAIN: begin                                                    // the last lines leave
                    g_dr <= g_dr + 4'd1;
                    if (g_dr == 4'd8) begin band_done <= 1'b1; gst <= G_IDLE; end
                end
                default: gst <= G_IDLE;
            endcase
        end
    end
    assign busy = act;

    // ---------------------------------------------------------------- the line's samples with the picture's side borders
    localparam int SRW = 6 * 128, RSW = 3 * 8*PW;
    // a carried line: 14 samples of a self-guided column (10 of a 4-sample segment: 3 on each side), 8 (4) intermediate
    // values of a Wiener column, 8 (4) source samples
    localparam int CPW = (SUB != 0) ? 10*PW : 14*PW, CIW = (SUB != 0) ? 64 : 128, CRW = (SUB != 0) ? 4*PW : 8*PW;
    localparam int CYP = 6 * CPW, CYW = CYP + 3 * CRW;
    logic [CYW-1:0]     cy_q;                // the column's carried lines, read at the column's start
    logic [SRW-1:0]     cy_sr;               // cy_q's Wiener lines and source lines at their registers' places
    logic [RSW-1:0]     cy_rs;
    always_comb begin
        for (int j = 0; j < 6; j++) cy_sr[j * 128 +: 128] = 128'(cy_q[j * CIW +: CIW]);
        for (int j = 0; j < 3; j++) cy_rs[j * 8*PW +: 8*PW] = (8*PW)'(cy_q[CYP + j * CRW +: CRW]);
    end
    logic [20:0]  p1_hc, p2_hc;
    logic [1:0]   p1_slot;
    logic [2:0]   p1_rc;
    logic         p1_c0, p1_last, p1_nxl;
    logic [8*PW-1:0]  w_l, w_m, w_r;
    logic [1:0]   sl_l, sl_r;
    logic [3:0]   nvr;
    logic [14*PW-1:0] px_c, px2;
    logic [8*PW-1:0]  raw2, raw3, raw4;
    function automatic logic [PW-1:0] smp(input logic [8*PW-1:0] s, input logic [2:0] i);
        smp = s[i * PW +: PW];
    endfunction
    always_comb begin
        sl_l = p1_slot - 2'd1; sl_r = p1_slot + 2'd1;      // the neighbour columns' buffers (two bits: the four buffers go round)
        w_m = cb_q[p1_slot]; w_l = cb_q[sl_l]; w_r = cb_q[sl_r];
        nvr = p1_nxl ? 4'({1'b0, lw}) + 4'd1 : segw;
        for (int i = 0; i < 14; i++) begin
            logic [3:0] xr, rr;
            xr = 4'(i - 3); rr = 4'(i - 3) - segw;
            if (i < 3) px_c[i * PW +: PW] = p1_c0 ? w_m[PW-1:0] : ssx ? w_l[(1 + i) * PW +: PW] : w_l[(5 + i) * PW +: PW];   // the left column's last three samples
            else if (xr < segw) px_c[i * PW +: PW] = smp(w_m, (xr >= p1.nv) ? 3'(p1.nv - 4'd1) : 3'(xr));
            else if (p1_last) px_c[i * PW +: PW] = smp(w_m, 3'(p1.nv - 4'd1));
            else px_c[i * PW +: PW] = smp(w_r, (rr >= nvr) ? 3'(nvr - 4'd1) : 3'(rr));
        end
    end
    always_ff @(posedge clk) begin
        p1 <= is; p1_hc <= g_hc; p1_slot <= g_col[1:0]; p1_rc <= g_rc;
        p1_c0 <= g_col == '0; p1_last <= g_col == c_w; p1_nxl <= g_col + (CW+1)'(1) == c_w;
        p2 <= p1; p2_hc <= p1_hc; px2 <= p1.rpl ? (14*PW)'(cy_q[32'(3'd5 - p1_rc) * CPW +: CPW]) : px_c; raw2 <= w_m;
        p3 <= p2; raw3 <= raw2;
        p4 <= p3; raw4 <= raw3;
        if (rst) begin p1.v <= 1'b0; p2.v <= 1'b0; p3.v <= 1'b0; p4.v <= 1'b0; end
    end

    // ---------------------------------------------------------------- horizontal pass, the last lines, vertical pass
    logic [127:0] h_out;
    lr_wiener_h #(.LUMA(LUMA), .N(8)) u_h (.clk, .rst, .v_in(p2.v && !p2.sgr), .bd(bit_depth), .coef(p2_hc), .px(px2), .v_out(), .out(h_out));

    // ---------------------------------------------------------------- self-guided: the engine
    localparam int SGN = (SUB != 0) ? 4 : 8, SGPW = (SGN + 6) * PW;
    logic [5:0][(SGN+6)*PW-1:0] wl;          // the last six lines (0 the newest), SGN + 6 samples each
    logic               fire_s;              // the line in p4 makes the engine give one out
    logic               f_v;
    logic [SGN*PW-1:0]  f_out, f_raw;
    typedef struct packed {
        logic [CW-1:0] col;
        logic [YW-1:0] y;
    } stag_t;
    stag_t              f_in, f_tag;
    logic               sg_eng;
    assign sg_busy = sg_eng || (p1.v && p1.sgr) || (p2.v && p2.sgr) || (p3.v && p3.sgr) || (p4.v && p4.sgr);
    lr_sgr_eng #(.N(SGN), .C1(SG1), .C0(SG0), .L(2), .TW($bits(stag_t))) u_sg (.clk, .rst, .bd(bit_depth), .half(SUB == 0 && ssx), .row_t(sg_t),
        .set(g_set), .xqd(g_xqd), .in_v(p2.v && p2.sgr), .in_row(p2.row), .in_par(p2.par), .in_px(SGPW'(px2)), .win(wl),
        .fire(fire_s), .fire_odd(!p4.par), .fire_raw(f_raw), .fire_nv(p4.nv), .fire_tag(f_in), .busy(sg_eng), .out_v(f_v), .out(f_out), .out_tag(f_tag));

    // ---------------------------------------------------------------- the last lines, vertical pass
    // carried between bands, per column: the six newest intermediate lines (16 bits hold them at every bit depth; a
    // self-guided column: its six newest lines of 14 samples) and the three newest source lines. A plane has at most
    // 1 << (CW - 1) segment columns: a segment is two 4x4 columns, or one of a plane half as wide (ssx), and CW is log2
    // of the most 4x4 columns of the (luma) plane (fc_top, dec_top FCW = FBX - 2; the upscaled picture of
    // super-resolution fits the same frame memory)
    (* ram_style = "block" *) logic [CYW-1:0] cy_mem [1 << (CW - 1)];
    logic [CYW-1:0]     cy_wd;
    tag_t               ev;                  // the line that enters the count
    logic               ev_v;
    logic               cy_we;
    logic [SRW-1:0]     sr, sr_n;            // line j (0 the newest) at bits j * 128
    logic               sr_ld;               // the next line starts a column: its carried lines go into sr a clock ahead
    logic [RSW-1:0]     rs, rs_b, rs_n;
    logic [7*128-1:0]   hv;
    logic [2:0]         fill, fill_b, fill_n;
    logic               fire;
    logic [YW-1:0]      oy, oy_b;            // the line the vertical pass gives next
    always_comb begin
        ev = p4;
        ev_v = p4.v && !p4.rpl;
        rs_b = ev.load ? cy_rs : rs;
        sr_n = {sr[SRW-129:0], h_out};
        rs_n = {rs_b[RSW-8*PW-1:0], raw4};
        // the carried lines go into sr a clock before the column's first line is there (K60-241): the line in p4 is then the
        // column before's last, which reads sr in this clock and whose own sr_n nobody would see. So lr_wiener_v reads
        // registers, never the memory. (sr is the horizontal pass's alone: a self-guided column carries wl.)
        sr_ld = p3.load && !p3.sgr;
        for (int r = 0; r < 6; r++) hv[r * 128 +: 128] = sr[(5 - r) * 128 +: 128];
        hv[6 * 128 +: 128] = h_out;
        fill_b = ev.load ? 3'd6 : fill;
        fill_n = ev.seed ? 3'd1 : (fill_b == 3'd7) ? 3'd7 : fill_b + 3'd1;
        fire = ev_v && !ev.sgr && (fill_n == 3'd7);
        fire_s = ev_v && ev.sgr && (fill_n == 3'd7);
        oy_b = ev.first ? (first_band ? ya : ya - YW'(3)) : oy;
        cy_we = ev_v && ev.save;
        cy_wd = '0;
        for (int j = 0; j < 3; j++) cy_wd[CYP + j * CRW +: CRW] = rs_n[j * 8*PW +: CRW];
        for (int j = 0; j < 6; j++)
            if (ev.sgr) cy_wd[j * CPW +: CPW] = wl[j][CPW-1:0];
            else cy_wd[j * CIW +: CIW] = sr_n[j * 128 +: CIW];
    end
    always_ff @(posedge clk) begin
        if (cy_we) cy_mem[ev.col[CW-2:0]] <= cy_wd;
        if (gst == G_UNIT && g_new) cy_q <= cy_mem[g_col[CW-2:0]];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(gst == G_UNIT && g_new && cy_we && ev.col[CW-2:0] == g_col[CW-2:0])) cy_q <= ~cy_mem[g_col[CW-2:0]];
`endif
        if (sr_ld) sr <= cy_sr; else if (ev_v && !ev.sgr) sr <= sr_n;
        if (ev_v) begin rs <= rs_n; fill <= fill_n; oy <= oy_b + YW'(fire || fire_s); end
        if (rst) fill <= 3'd0;
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (SUB != 0 && !rst && band_start && !ssx) $fatal(1, "lr_stream: a plane of 8-sample segments, built for 4");
    always_ff @(posedge clk)
        if (!rst && band_start && n_seg > (CW+1)'(1 << (CW - 1)))
            $fatal(1, "lr_stream: %0d segment columns, the carried lines hold %0d", n_seg, 1 << (CW - 1));
    always_ff @(posedge clk)
        if (!rst && sr_ld && p4.v && p4.col == p3.col) $fatal(1, "lr_stream: a column's carried lines come after its first line");
`endif
`ifndef SYNTHESIS
    // the horizontal pass filters a unit without restoration too, with whatever its record holds, and out_line below takes the source samples instead.
    // So that such lines never get into a Wiener unit's vertical pass: a line of a column that neither starts afresh (seed) nor continues the band
    // above (load) has its predecessor's kind and coefficients, and one that continues has those the column was left with (K60-293)
    logic [21:0] ck_u, ck_u3, ck_u4, ck_m [1 << (CW - 1)];
    always_ff @(posedge clk) begin
        ck_u3 <= {p2.wien, p2_hc}; ck_u4 <= ck_u3;
        if (!rst && p2.v && p2.wien && !(lr_wiener_pkg::coef_ok(p2_hc) && (LUMA != 0 || p2_hc[6:0] == 7'd0))) $fatal(1, "lr_stream: the horizontal filter's coefficients %h outside read_lr_unit's ranges", p2_hc);
        if (!rst && fire && ev.wien && !(lr_wiener_pkg::coef_ok(ev.vc) && (LUMA != 0 || ev.vc[6:0] == 7'd0))) $fatal(1, "lr_stream: the vertical filter's coefficients %h outside read_lr_unit's ranges", ev.vc);
        if (ev_v && !ev.sgr) begin
            if (!rst && ev.wien && !ev.seed && ck_u4 != (ev.load ? ck_m[ev.col[CW-2:0]] : ck_u))
                $fatal(1, "lr_stream: a Wiener unit's line follows one filtered with other coefficients");
            ck_u <= ck_u4;
        end
        if (cy_we) ck_m[ev.col[CW-2:0]] <= ck_u4;
    end
`endif
    typedef struct packed {
        logic          wien;
        logic [3:0]    nv;
        logic [CW-1:0] col;
        logic [YW-1:0] y;
        logic [8*PW-1:0]   raw;
    } otag_t;
    logic            v_v;
    logic [8*PW-1:0]     v_out;
    lr_wiener_v #(.LUMA(LUMA), .N(8)) u_v (.clk, .rst, .v_in(fire), .bd(bit_depth), .coef(p4.vc), .hv, .v_out(v_v), .out(v_out));
    // self-guided: the line three above the newest goes into the engine's queue with its place and its source samples
    assign f_in = '{col: ev.col, y: oy_b};
    assign f_raw = rs_b[2 * 8*PW +: SGN*PW];

    // ---------------------------------------------------------------- out: the filtered samples inside the plane of a Wiener unit, else the source
    otag_t q5, q6;
    logic [8*PW-1:0] f_l;
    assign f_l = (8*PW)'(f_out);
    always_ff @(posedge clk) begin
        q5 <= '{wien: ev.wien, nv: ev.nv, col: ev.col, y: oy_b, raw: rs_b[2 * 8*PW +: 8*PW]};
        q6 <= q5;
    end
    always_comb begin
        out_valid = v_v || f_v;
        for (int l = 0; l < 8; l++)
            out_line[l * PW +: PW] = !(q6.wien && 4'(l) < q6.nv) ? q6.raw[l * PW +: PW] : v_out[l * PW +: PW];
        // a self-guided unit's line leaves before any line of the next unit: those start when it is in the line filter
        if (f_v) out_line = f_l;
        out_n4 = n4;
        out_col = ssx ? (f_v ? f_tag.col : q6.col) : CW'((f_v ? f_tag.col : q6.col) << 1);
        out_y = 9'((f_v ? f_tag.y : q6.y) - y0);
    end
`ifndef SYNTHESIS
    int n_sl, n_sc;
    always_ff @(posedge clk) if (!rst) begin
        if (v_v && f_v) $fatal(1, "lr_stream: a Wiener and a self-guided line leave in the same clock");
        // [lr]: what the plane's self-guided units cost in a picture (K60-32)
        if (band_start && first_band) begin n_sl <= 0; n_sc <= 0; end
        else begin
            n_sl <= n_sl + 32'(fire_s);
            if (g_sgr && act && (sg_busy || !(gst inside {G_IDLE, G_UNIT, G_UNIT2, G_DRAIN}))) n_sc <= n_sc + 1;
        end
        if (band_done && last_band && n_sl > 1000) $display("[lr] t=%0t plane %0d: %0d self-guided segment lines in %0d clocks", $time, plane, n_sl, n_sc);
        if (f_v && !act) $fatal(1, "lr_stream: a self-guided line leaves after the band's end");
    end
`endif
endmodule
