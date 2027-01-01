// Deblocking stage of the streaming filter chain (docs/filter-chain.md), one plane, one superblock row (band) at a
// time. Model: tb/lf_stage_model.py DeblockColStage (four block columns in the working window, eight context lines
// carried from band to band).
//
// Blocks of the band enter column by column (left to right; inside a column top to bottom), each with the strength of
// the edge on its left side (vpar) and of the edge on its top side (hpar) as rtl/lf_edge.sv gives them: {size class,
// level}, level 0 = the edge is not filtered. The limits lf_filt takes follow from the level and the frame's sharpness
// (lf_strength); they are formed in front of the register lf_filt reads. The top edge's strength is kept beside its
// block in the column buffers; the left edge's in a small buffer of its own (one column's worth).
//   pass A, as block (i, r) enters: the vertical edge on the left of column i - 1, row r. Its 14 samples a line lie in
//           columns i - 3 .. i. After the band's last column one more (empty) column runs for the last edge.
//   pass B, for column i - 3 when column i is complete: its horizontal edges top to bottom, through a sliding window
//           of four blocks (block rows r - 2 .. r + 1 for edge r). The block that leaves the window at the top is
//           final and goes out. The window starts with the column's two context blocks (the last eight lines of the
//           band above) and ends by saving the band's last two blocks as the next band's context; in the picture's
//           last band they go out instead.
// One set of four lf_filt (one a sample line of the edge unit) serves both passes (K60-216). A filtered edge takes two
// clocks in its pass: lf_filt decides in the first and gives its outputs in the second, while the unit's blocks stand
// still where they are (pass A: on the column buffers' outputs; pass B: in the window), and the outputs go into them.
// So each pass uses the filters at most every other clock: pass A has the first right, pass B decides in the clocks
// between. An edge that is not filtered (most of them: inside a transform block) takes one clock and no filter. The
// slowest band, every edge filtered, is two clocks a block; CDEF behind takes about three.
//   pass A: a_step takes the block and reads the unit's other three blocks; the next clock (v1) lf_filt decides; the
//           one after (v2) the four blocks are written. Without a filter only the new block is written, in v1's clock.
// The five column buffers (four in pass A, one in pass B) are memories with a registered read (sram_1r1w, K60-184)
// that change roles as columns advance. Pass B's window block w3 is the output of pass B's buffer.
// No block is read in the clock it is written (sram_1r1w's COLLIDE = 0, checked in simulation): pass A writes a unit
// at most two clocks after its step, and a band of a single block row runs one unit at a time.
// Out: finished blocks with their column and row; row counts from the band's first block row, the two context rows
// are rows -2 and -1 (not sent in the picture's first band). The output is valid / ready: pass B stands still while
// a block waits to be taken, and pass A then waits for pass B at the end of its column.
// A block is 16 samples of PW bits, sample (line l, column c) at bits (4 l + c) * PW.
module lf_stream
  import px_pkg::*;
#(
    parameter int LUMA = 1,                  // 0: a chroma-only stage (lf_filt without the 8- and 14-tap filters)
    parameter int NBMAX = 32,                // most block rows in a band (128-line superblock)
    parameter int CW = 10,                   // log2 of the most block columns (4096 / 4)
    parameter int SUB = 0                    // 1: the plane always has half of them (chroma of 4:2:0): its line store too
) (
    input  logic            clk,
    input  logic            rst,
    input  logic [3:0]      bit_depth,
    input  logic            chroma,
    input  logic [2:0]      sharpness,       // loop_filter_sharpness
    input  logic            band_start,      // pulse while idle
    input  logic [5:0]      n_blk,           // block rows in the band, 1 .. NBMAX
    input  logic [CW:0]     n_col,           // block columns, >= 1
    input  logic            first_band,
    input  logic            last_band,
    output logic            busy,
    output logic            band_done,       // pulse: every block of the band that is final has gone out
    input  logic            in_valid,
    output logic            in_ready,
    input  logic [16*PW-1:0]    in_blk,
    input  logic [7:0]      in_vpar,
    input  logic [7:0]      in_hpar,
    output logic            out_valid,
    input  logic            out_ready,       // a block is taken when out_valid && out_ready; pass B waits otherwise
    output logic [16*PW-1:0]    out_blk,
    output logic [CW-1:0]   out_col,
    output logic signed [6:0] out_row
);
    localparam int RW = $clog2(NBMAX);
    // the strength of an edge as lf_filt takes it (7.14.4): the size in samples, limit, blimit and thresh
    typedef struct packed {logic app; logic [4:0] size; logic [7:0] limit, blimit, thresh;} str_t;
    function automatic str_t lf_strength(input logic [7:0] par, input logic [2:0] sharp);
        logic [5:0] lvl, lim, top;
        lvl = par[5:0];
        lim = (sharp > 3'd4) ? lvl >> 2 : (sharp != 3'd0) ? lvl >> 1 : lvl;
        top = 6'd9 - 6'(sharp);
        if (sharp != 3'd0 && lim > top) lim = top;
        if (lim == 6'd0) lim = 6'd1;
        lf_strength = '{app: lvl != 6'd0, size: 5'd4 << par[7:6], limit: 8'(lim), blimit: ((8'(lvl) + 8'd2) << 1) + 8'(lim), thresh: 8'(lvl[5:4])};
    endfunction
    // ---------------------------------------------------------------- column buffers: a word is {top edge's strength, block}
    logic [4:0]      cb_we;
    logic [RW-1:0]   cb_wa [5], cb_ra [5];
    logic [16*PW+7:0] cb_wd [5], cb_q [5];
    logic [4:0]      cb_re;
    logic [RW-1:0]   a_row;
    logic [7:0]      vp_rd;
    logic            vb_we;
    generate for (genvar k = 0; k < 5; k++) begin : g_cb
        sram_1r1w #(.DW(16*PW + 8), .AW(RW)) u_c (.clk, .we(cb_we[k]), .wa(cb_wa[k]), .wd(cb_wd[k]), .re(cb_re[k]), .ra(cb_ra[k]), .rd(cb_q[k]));
    end endgenerate
    lf_cbuf #(.DW(8), .AW(RW)) u_v (.clk, .we(vb_we), .wa(a_row), .wd(in_vpar), .ra(a_row), .rd(vp_rd));   // left-edge strengths of the column before
    localparam int AC = CW - SUB;            // log2 of the plane's own most block columns
    logic [32*PW-1:0]    ctx_mem [1 << AC];      // per block column: the last two blocks of the band above
    logic [32*PW-1:0]    ctx_q;
    logic            ctx_we;
    logic [AC-1:0]   ctx_wa;
    logic [32*PW-1:0]    ctx_wd;
    always_ff @(posedge clk) if (ctx_we) ctx_mem[ctx_wa] <= ctx_wd;

    // ---------------------------------------------------------------- pass A: issue
    logic            a_act;
    logic [CW+2:0]   a_col;                  // column entering (n_col .. n_col + 2: empty columns that flush)
    logic [2:0]      s0, s1, s2, s3, sb;     // buffers of columns a_col, a_col - 1, a_col - 2, a_col - 3; the fifth
    logic            a_real, a_step, a_last_row, a_short, a_app, slow;
    logic            b_idle, b_pend, b_ends;                 // b_ends: pass B is done with its column at this clock's end
    logic            v1, v2;                 // pass A: a unit was taken a clock ago; its filtered edge is written now
    logic            app_1;                  // the unit's edge is filtered
    assign a_real = (a_col < (CW+3)'(n_col));
    assign a_short = (a_col > (CW+3)'(n_col));               // nothing to filter: one step
    assign a_last_row = a_short || (6'(a_row) == n_blk - 6'd1);
    assign slow = (n_blk == 6'd1);                           // the next column's unit reads the row this one writes
    logic a_go;
    assign a_go = a_act && !(a_last_row && ((!b_idle && !b_ends) || b_pend)) && !(slow && (v1 || v2)) && !(v1 && app_1);
    assign in_ready = a_go && a_real;
    assign a_step = a_go && (a_real ? in_valid : 1'b1);
    logic ex3, ex2, ex1;
    assign ex3 = (a_col >= (CW+3)'(3)); assign ex2 = (a_col >= (CW+3)'(2));
    assign ex1 = (a_col >= (CW+3)'(1)) && (a_col <= (CW+3)'(n_col));
    assign a_app = (vp_rd[5:0] != 6'd0) && ex1 && ex2;       // the edge is inside the plane and is filtered
    // The unit's block three columns back (b3: p6 .. p4 of its lines) is read and written back only where a filter can
    // reach it: the 14-tap luma filter. A chroma-only stage (LUMA = 0) neither reads nor writes it (K60-146 run 19).
    logic ex3r;
    assign ex3r = ex3 && (LUMA != 0);
    // ---------------------------------------------------------------- pass A: the unit's blocks (b3 .. b1 on the buffers' outputs until the next step)
    logic [RW-1:0]   row1;
    logic [2:0]      t3_1, t2_1, t1_1, t0_1;                              // the buffers the unit's four blocks go back to
    logic [3:0]      w_1;                                                 // which of the four exist
    logic [16*PW+7:0]    b3_1, b2_1, b1_1, b0_1, n3, n2, n1, n0;
    assign b3_1 = w_1[3] ? cb_q[t3_1] : '0;
    assign b2_1 = w_1[2] ? cb_q[t2_1] : '0;
    assign b1_1 = w_1[1] ? cb_q[t1_1] : '0;
    str_t            vp_1;
    logic [14*PW-1:0] a_pix [4];
    always_comb begin                        // the edge unit's four lines
        for (int l = 0; l < 4; l++)
            a_pix[l] = {b0_1[(4*l+2)* PW +: PW], b0_1[(4*l+1)* PW +: PW], b0_1[(4*l+0)* PW +: PW],
                        b1_1[(4*l+3)* PW +: PW], b1_1[(4*l+2)* PW +: PW], b1_1[(4*l+1)* PW +: PW], b1_1[(4*l+0)* PW +: PW],
                        b2_1[(4*l+3)* PW +: PW], b2_1[(4*l+2)* PW +: PW], b2_1[(4*l+1)* PW +: PW], b2_1[(4*l+0)* PW +: PW],
                        b3_1[(4*l+3)* PW +: PW], b3_1[(4*l+2)* PW +: PW], b3_1[(4*l+1)* PW +: PW]};
    end
    // ---------------------------------------------------------------- the filters: pass A's edge, else pass B's
    logic             a_dec;
    str_t             hp;                    // strength of edge b_r (w2's top edge), loaded with w2
    str_t             f_str;
    logic [14*PW-1:0] b_pix [4];
    logic [12*PW-1:0] f_out [4];             // the outputs of the edge decided a clock ago
    logic [11:0]      f_mod [4];
    assign a_dec = v1 && app_1;
    assign f_str = a_dec ? vp_1 : hp;
    generate for (genvar g = 0; g < 4; g++) begin : g_f
        lf_filt #(.PIPE(1), .LUMA(LUMA)) u_f (.clk, .ce(1'b1), .bit_depth, .chroma, .filter_size(f_str.size), .limit(f_str.limit), .blimit(f_str.blimit),
                                 .thresh(f_str.thresh), .pix(a_dec ? a_pix[g] : b_pix[g]), .out(f_out[g]), .mod(f_mod[g]));
    end endgenerate
    always_comb begin                        // pass A, v2: the changed samples into the four blocks
        n3 = b3_1; n2 = b2_1; n1 = b1_1; n0 = b0_1;
        for (int l = 0; l < 4; l++) begin
            if (v2) begin
                if (f_mod[l][0]) n3[(4*l+2)* PW +: PW] = f_out[l][0* PW +: PW];
                if (f_mod[l][1]) n3[(4*l+3)* PW +: PW] = f_out[l][1* PW +: PW];
                for (int c = 0; c < 4; c++) begin
                    if (f_mod[l][2+c]) n2[(4*l+c)* PW +: PW] = f_out[l][(2+c)* PW +: PW];
                    if (f_mod[l][6+c]) n1[(4*l+c)* PW +: PW] = f_out[l][(6+c)* PW +: PW];
                end
                if (f_mod[l][10]) n0[(4*l+0)* PW +: PW] = f_out[l][10* PW +: PW];
                if (f_mod[l][11]) n0[(4*l+1)* PW +: PW] = f_out[l][11* PW +: PW];
            end
        end
    end

    // ---------------------------------------------------------------- pass B
    typedef enum logic [2:0] {B_IDLE, B_P0, B_P1, B_EDGE, B_T0, B_T1} bst_t;
    bst_t            bst;
    logic [CW-1:0]   b_col;
    logic [2:0]      b_slot;
    logic [5:0]      b_r;                    // the edge in the window: rows b_r - 2 .. b_r + 1 are w0 .. w3
    logic [RW-1:0]   b_ra;                   // the block row read from the column this clock
    logic [16*PW-1:0]    w0, w1, w2, w3;
    logic            w3_v;                   // w3 is a block of the column (pass B's buffer output), not past its end
    logic            b_ap;                   // edge b_r was decided a clock ago: lf_filt's outputs are its
    logic            o_free;                 // the output register can take a block (it stays free until pass B fills it)
    logic            b_dec, b_shift;         // edge b_r is decided; the window moves on a block
    assign o_free = !out_valid || out_ready;
    assign b_dec = (bst == B_EDGE) && hp.app && !b_ap && !a_dec && o_free;
    assign b_shift = (bst == B_EDGE) && (b_ap || (!hp.app && o_free));
    assign b_ends = b_ap && (b_r == n_blk - 6'd1) && !last_band;
    assign w3 = w3_v ? cb_q[b_slot][16*PW-1:0] : '0;
    always_comb begin
        for (int c = 0; c < 4; c++)
            b_pix[c] = {w3[(4*2+c)* PW +: PW], w3[(4*1+c)* PW +: PW], w3[(4*0+c)* PW +: PW],
                        w2[(4*3+c)* PW +: PW], w2[(4*2+c)* PW +: PW], w2[(4*1+c)* PW +: PW], w2[(4*0+c)* PW +: PW],
                        w1[(4*3+c)* PW +: PW], w1[(4*2+c)* PW +: PW], w1[(4*1+c)* PW +: PW], w1[(4*0+c)* PW +: PW],
                        w0[(4*3+c)* PW +: PW], w0[(4*2+c)* PW +: PW], w0[(4*1+c)* PW +: PW]};
    end
    logic [16*PW-1:0] w0a, w1a, w2a, w3a;        // the window with edge b_r applied
    always_comb begin
        w0a = w0; w1a = w1; w2a = w2; w3a = w3;
        for (int c = 0; c < 4; c++) begin
            if (b_ap) begin
                if (f_mod[c][0]) w0a[(4*2+c)* PW +: PW] = f_out[c][0* PW +: PW];
                if (f_mod[c][1]) w0a[(4*3+c)* PW +: PW] = f_out[c][1* PW +: PW];
                for (int l = 0; l < 4; l++) begin
                    if (f_mod[c][2+l]) w1a[(4*l+c)* PW +: PW] = f_out[c][(2+l)* PW +: PW];
                    if (f_mod[c][6+l]) w2a[(4*l+c)* PW +: PW] = f_out[c][(6+l)* PW +: PW];
                end
                if (f_mod[c][10]) w3a[(4*0+c)* PW +: PW] = f_out[c][10* PW +: PW];
                if (f_mod[c][11]) w3a[(4*1+c)* PW +: PW] = f_out[c][11* PW +: PW];
            end
        end
    end
    // the fifth buffer is read by pass B (block row b_r + 2 as the window moves on from edge b_r); the others by pass A at its row, for a filtered edge
    always_comb begin
        case (bst)
            B_P1: b_ra = RW'(1);
            B_EDGE: b_ra = RW'(b_r + 6'd2);
            default: b_ra = '0;
        endcase
        for (int k = 0; k < 5; k++) begin
            if (!b_idle && b_slot == 3'(k)) begin
                cb_ra[k] = b_ra;
                cb_re[k] = bst == B_P0 || bst == B_P1 || b_shift;
            end else begin
                cb_ra[k] = a_row;
                cb_re[k] = a_step && a_app && ((ex3r && s3 == 3'(k)) || (ex2 && s2 == 3'(k)) || (ex1 && s1 == 3'(k)));
            end
        end
    end

    // ---------------------------------------------------------------- writes
    always_comb begin
        for (int k = 0; k < 5; k++) begin
            cb_we[k] = 1'b0; cb_wa[k] = row1; cb_wd[k] = n0;
            if (v2) begin
                if (w_1[3] && t3_1 == 3'(k)) begin cb_we[k] = 1'b1; cb_wd[k] = n3; end
                if (w_1[2] && t2_1 == 3'(k)) begin cb_we[k] = 1'b1; cb_wd[k] = n2; end
                if (w_1[1] && t1_1 == 3'(k)) begin cb_we[k] = 1'b1; cb_wd[k] = n1; end
            end
            if ((v2 || (v1 && !app_1)) && w_1[0] && t0_1 == 3'(k)) begin cb_we[k] = 1'b1; cb_wd[k] = n0; end
        end
        vb_we = a_step && a_real && !a_short;
    end

    // ---------------------------------------------------------------- sequencing
    logic done_pend;
    logic [CW+2:0] b_pend_col;
    logic [2:0]    b_pend_slot;
    assign b_idle = (bst == B_IDLE);
    assign busy = a_act || !b_idle || b_pend || v1 || v2 || done_pend;
    always_ff @(posedge clk) begin
        band_done <= 1'b0; ctx_we <= 1'b0;
        if (rst) begin
            out_valid <= 1'b0;
            a_act <= 1'b0; a_col <= '0; a_row <= '0; bst <= B_IDLE; done_pend <= 1'b0; b_pend <= 1'b0; v1 <= 1'b0; v2 <= 1'b0;
            s0 <= 3'd0; s1 <= 3'd1; s2 <= 3'd2; s3 <= 3'd3; sb <= 3'd4;
            b_col <= '0; b_slot <= '0; b_r <= '0; w0 <= '0; w1 <= '0; w2 <= '0; w3_v <= 1'b0; ctx_q <= '0; hp <= '0;
            b_ap <= 1'b0; app_1 <= 1'b0;
            out_blk <= '0; out_col <= '0; out_row <= '0; ctx_wa <= '0; ctx_wd <= '0;
            b_pend_col <= '0; b_pend_slot <= '0;
            row1 <= '0; w_1 <= '0; vp_1 <= '0; t3_1 <= '0; t2_1 <= '0; t1_1 <= '0; t0_1 <= '0;
        end else begin
            if (band_start && !busy) begin a_act <= 1'b1; a_col <= '0; a_row <= '0; done_pend <= 1'b1; end
            // ---- pass A: the unit's new block and strength into registers
            v1 <= a_step && !a_short; v2 <= a_dec;
            if (a_step && !a_short) begin
                row1 <= a_row; t3_1 <= s3; t2_1 <= s2; t1_1 <= s1; t0_1 <= s0;
                w_1 <= {ex3r, ex2, ex1, a_real};
                b0_1 <= a_real ? {in_hpar, in_blk} : '0;
                vp_1 <= lf_strength(vp_rd, sharpness); app_1 <= a_app;
            end
            // ---- column advance
            if (a_step) begin
                if (a_last_row) begin
                    a_row <= '0; a_col <= a_col + (CW+3)'(1);
                    s0 <= sb; s1 <= s0; s2 <= s1; s3 <= s2; sb <= s3;
                    if (a_col == (CW+3)'(n_col) + (CW+3)'(2)) a_act <= 1'b0;
                    if (a_col >= (CW+3)'(3) && (a_col - (CW+3)'(3)) < (CW+3)'(n_col)) begin
                        b_pend <= 1'b1; b_pend_col <= a_col - (CW+3)'(3); b_pend_slot <= s3;
                    end
                end else a_row <= a_row + 1'b1;
            end
            // ---- pass B
            if (out_ready) out_valid <= 1'b0;
            b_ap <= b_dec;
            case (bst)
                B_IDLE: if (b_pend && !(slow && (v1 || v2))) begin
                    b_pend <= 1'b0;
                    b_col <= CW'(b_pend_col); b_slot <= b_pend_slot; b_r <= 6'd0;
                    ctx_q <= ctx_mem[AC'(b_pend_col)];
`ifndef SYNTHESIS
                    if (px_pkg::sram_clash(ctx_we && ctx_wa == AC'(b_pend_col))) ctx_q <= ~ctx_mem[AC'(b_pend_col)];
`endif
                    bst <= B_P0;
                end
                // the column's first block is read in B_P0 and is on the buffer's output in B_P1, where w2 takes it; the
                // second is read in B_P1 and is w3
                B_P0: begin w0 <= ctx_q[16*PW-1:0]; w1 <= ctx_q[32*PW-1:16*PW]; bst <= B_P1; end
                B_P1: begin
                    w2 <= cb_q[b_slot][16*PW-1:0]; hp <= lf_strength(cb_q[b_slot][16*PW+7:16*PW], sharpness);
                    w3_v <= (n_blk >= 6'd2); bst <= B_EDGE;
                end
                B_EDGE: if (b_shift) begin
                    // edge b_r is applied or needs no filter: the top block is final, the window moves on
                    if (b_r >= 6'd2 || !first_band) begin
                        out_valid <= 1'b1; out_blk <= w0a; out_col <= b_col; out_row <= 7'(b_r) - 7'sd2;
                    end
                    w0 <= w1a; w1 <= w2a; w2 <= w3a; hp <= lf_strength(cb_q[b_slot][16*PW+7:16*PW], sharpness);
                    w3_v <= (b_r + 6'd2 < n_blk);
                    b_r <= b_r + 6'd1;
                    if (b_r == n_blk - 6'd1) begin
                        // the band's last two blocks: the next band's context, or out in the picture's last band
                        bst <= last_band ? B_T0 : B_IDLE;
                        ctx_we <= !last_band; ctx_wa <= AC'(b_col); ctx_wd <= {w2a, w1a};
                    end
                end
                B_T0: if (o_free) begin
                    if (n_blk >= 6'd2 || !first_band) begin
                        out_valid <= 1'b1; out_blk <= w0; out_col <= b_col; out_row <= 7'(n_blk) - 7'sd2;
                    end
                    bst <= B_T1;
                end
                B_T1: if (o_free) begin
                    out_valid <= 1'b1; out_blk <= w1; out_col <= b_col; out_row <= 7'(n_blk) - 7'sd1;
                    bst <= B_IDLE;
                end
                default: bst <= B_IDLE;
            endcase
            if (done_pend && !a_act && b_idle && !b_pend && !v1 && !v2 && !ctx_we && !out_valid && !(band_start && !busy)) begin done_pend <= 1'b0; band_done <= 1'b1; end
        end
    end
endmodule
