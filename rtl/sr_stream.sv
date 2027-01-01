// Super-resolution (7.16) for the streaming filter chain (docs/filter-chain.md), one plane: the horizontal 8-tap
// upscale of line segments on their way from CDEF (or from the deblocked boundary lines) to loop restoration.
// In: line segments as cdef_stream sends them: segment column by segment column (8 samples, or 4 in a horizontally
// subsampled plane), each column's lines top to bottom; in_last marks a column's last line (every column of a band
// has the same number of lines, at most 256), in_tag travels with the line (the line's number, or whatever the
// sender needs back) and must be the same for a given line in every column.
// Out: the same lines for the upscaled picture's segment columns, in the same order; n_seg_out columns.
// With use_sr = 0 the stage is wires.
//
// A sample x of the upscaled line is an 8-tap filter around srcX = -(1 << 14) + initialSubpelX + x * stepX (in 1/16384
// samples), its taps clamped to 0 .. max_x. stepX <= 1 sample, so the 8 (4) samples of an output column read at most
// 15 (11) neighbouring input samples: a window of three input columns of 8, or four of 4.
//   - arriving input columns go into six rotating column buffers;
//   - an output column is set up lane by lane (one clock a lane): its source position, the filter phase and the 8
//     clamped tap positions, relative to the window's first column;
//   - then its lines run: the window columns' line is read, each sample's 8 taps are picked and multiplied by the
//     phase's taps, summed, rounded by 7 bits and clamped to the bit depth.
// NL is the number of samples multiplied a clock (8 taps each, so 8 NL multipliers): a line of 8 (4) samples takes
// 8 / NL (4 / NL) clocks, at least one. fc_plane takes 4 for luma's picture lines, 2 for a chroma plane's (two clocks a line, K60-292) and
// 1 for the boundary lines, four of every stripe's 64, or 32 in a vertically subsampled plane.
// stepX and initialSubpelX are two divisions (a sequential divider, 64 clocks), redone at every band_start.
// Lines below the picture are filtered like the others (nothing reads them).
module sr_stream
  import px_pkg::*;
  import syn_pkg::*;
  import blk_tables_pkg::*;
#(
    parameter int CW = 10,                   // log2 of the most segment columns
    parameter int NL = 8                     // samples filtered a clock: 8, 4, 2 or 1
) (
    input  logic            clk,
    input  logic            rst,
    input  logic [3:0]      bit_depth,
    input  logic            use_sr,          // the frame uses super-resolution
    input  logic            ssx,             // segments of 4 samples (a horizontally subsampled plane), else 8
    input  logic [PXW-1:0]  down_w, up_w,    // the plane's width before and after the upscale
    input  logic [PXW-1:0]  max_x,           // the last decoded sample column before the upscale
    input  logic            band_start,      // pulse while idle
    input  logic [CW:0]     n_seg_in,        // input segment columns
    output logic [CW:0]     n_seg_out,
    output logic            busy,
    input  logic            in_valid,
    output logic            in_ready,
    input  logic [8*PW-1:0]     in_line,
    input  logic [8:0]      in_tag,
    input  logic            in_last,
    output logic            out_valid,
    input  logic            out_ready,
    output logic [8*PW-1:0]     out_line,
    output logic [8:0]      out_tag,
    output logic            out_last
);
    localparam int SSB = 14;                 // SUPERRES_SCALE_BITS
    logic [3:0]  segw;
    logic [1:0]  sgl;                        // log2 of the segment width
    assign segw = ssx ? 4'd4 : 4'd8;
    assign sgl = ssx ? 2'd2 : 2'd3;
    logic [CW:0] n_seg_o;
    assign n_seg_o = (CW+1)'((up_w + PXW'(segw) - PXW'(1)) >> sgl);
    assign n_seg_out = use_sr ? n_seg_o : n_seg_in;

    // ---------------------------------------------------------------- stepX, initialSubpelX (7.16), once a band
    typedef enum logic [2:0] {G_OFF, G_DIV, G_INIT1, G_INIT2, G_RDY} gst_t;
    gst_t        gst;
    logic [31:0] dv_num, dv_quo, dv_num2, dv_q2;
    logic [SSB:0] step_x;                    // at most 1 << SSB: the upscaled width is the larger one
    logic [PXW:0] dv_rem, dv_rem_sh;         // the remainder is less than up_w, one bit more when shifted
    logic [5:0]  dv_cnt;
    logic        dv_phase, dv_neg2, dv_ge;
    logic signed [31:0] g_num, sr_err;
    logic [SSB-1:0] init_subpel;
    always_comb begin
        g_num = -$signed((32'(up_w) - 32'(down_w)) << (SSB - 1)) + $signed(32'(up_w >> 1));
        dv_rem_sh = {dv_rem[PXW-1:0], dv_num[31]};
        dv_ge = dv_rem_sh >= (PXW+1)'(up_w);
    end

    // ---------------------------------------------------------------- arrival: six rotating column buffers
    // the line numbers: a line has the same one in every column (in_tag), so a band's first column alone writes them. Until BUG-115 every column
    // wrote them again, often in the very clock in which the line was read: the same number, but a compiled memory with a read and a
    // write port gives anything for a word that is being written (K60-311)
    logic [8:0]  tg [256];
    logic        tg_we;
    logic        act;
    logic [CW:0] a_col;                      // input column arriving (n_seg_in: all in)
    logic [7:0]  a_ln;
    logic [2:0]  a_slot;
    logic [8:0]  nl;                         // lines of a column (known when the band's first column is complete)
    logic [CW:0] w_lo, w_hi;                 // the window's first input column; the last one the output column needs
    logic [2:0]  w_slot;                     // w_lo's buffer
    logic        a_step, in_rdy_i;
    assign in_rdy_i = act && (a_col < n_seg_in) && (a_col < w_lo + (CW+1)'(6));
    assign a_step = use_sr && in_valid && in_rdy_i;
    assign tg_we = a_step && (a_col == '0);

    // ---------------------------------------------------------------- an output column
    typedef enum logic [2:0] {P_IDLE, P_SET, P_WAIT, P_RUN, P_DRAIN} pst_t;
    pst_t        pst;
    logic [CW:0] o_col;                      // output column (n_seg_o: all done)
    localparam int SPW = PXW + 1 + SSB;      // a source position: a signed sample column (-1 and up) and SSB fraction bits
    logic signed [SPW-1:0] s_pos;            // source position of the lane being set up
    logic [3:0]  s_l;
    // lane, tap: the tap's sample in the window, counted from w_off. The taps are clamped positions around a source
    // position that moves at most one sample a lane (stepX <= 1 << 14: the upscaled width is the larger one, 7.16), so
    // tap k of lane l is at most l + k samples right of lane 0's tap 0 and never left of it: lane l's tap k picks from
    // the l + k + 1 window samples from w_off on (only those bits of rel are read, see rmask)
    logic [3:0]  rel [8][8];
    logic [2:0]  w_off;                      // lane 0's tap 0 in the window's first column (set with lane 0)
    logic [2:0]  s_off;
    logic signed [8:0] tap [8][8];           // lane, tap: the filter phase's taps (set with the lane, held through the column)
    logic [8:0]  r_j;                        // line to read next
    // the lane's taps (combinational from s_pos)
    logic signed [PXW:0] s_px;
    logic [PXW-1:0] pos [8];
    logic [CW:0] lo_c;                       // the window's first column, from lane 0's first tap
    logic [PXW-1:0] w_x0;                    // the window's first sample column
    always_comb begin
        s_px = (PXW+1)'(s_pos >>> SSB);
        for (int k = 0; k < 8; k++) begin
            logic signed [PXW+1:0] t;
            t = (PXW+2)'(s_px) + (PXW+2)'(k) - (PXW+2)'(3);
            pos[k] = (t < 0) ? PXW'(0) : (t > $signed({2'b0, max_x})) ? max_x : PXW'(t);
        end
        lo_c = (s_l == 4'd0) ? (CW+1)'(pos[0] >> sgl) : w_lo;
        w_x0 = PXW'(lo_c) << sgl;
        s_off = (s_l != 4'd0) ? w_off : ssx ? {1'b0, pos[0][1:0]} : pos[0][2:0];
    end

    // ---------------------------------------------------------------- the line pipeline (advances when the output can take a line)
    logic        adv;
    logic        r1_v, r2_v, r3_v, r4_v;     // the buffers' data; the window; the picked samples and taps; the products
    logic        r1_l, r2_l, r3_l, r4_l;
    // a line's beats: samples NL b .. NL b + NL - 1 are multiplied in beat b, the last beat sends the line
    localparam int BW = (NL == 8) ? 1 : $clog2(8 / NL);
    logic [BW-1:0] b_last;                   // a line's last beat
    logic [BW-1:0] r_b, r1_b, r2_b, r3_b, r4_b;
    assign b_last = BW'((segw - 4'd1) / 4'(NL));
    logic [8:0]  r1_t, r2_t, r3_t, r4_t;
    logic [8*PW-1:0] q [6];
    logic [PW-1:0] wf [24];                    // the window: three columns of 8, or four of 4
    logic [PW-1:0] win [16];                   // its samples from w_off on
    logic [PW-1:0] smp [NL][8];
    logic signed [PW+8:0] prod [NL][8];      // Upscale_Filter's taps sum to 216 at most in absolute value
    logic [8*PW-1:0] o_line;
    logic        o_v, o_l;
    logic [8:0]  o_t;
    assign adv = use_sr && (!o_v || out_ready);   // a frame without super-resolution: nothing here moves, nothing is read (K60-273)
    // the window's columns: the buffers from w_slot on (named signals: no arithmetic inside an array index)
    logic [2:0]  ws [4];
    logic [8*PW-1:0] wq [4];
    always_comb begin
        ws[0] = w_slot;
        ws[1] = (w_slot == 3'd5) ? 3'd0 : w_slot + 3'd1;
        ws[2] = (w_slot >= 3'd4) ? w_slot - 3'd4 : w_slot + 3'd2;
        ws[3] = (w_slot >= 3'd3) ? w_slot - 3'd3 : w_slot + 3'd3;
        for (int i = 0; i < 4; i++) wq[i] = q[ws[i]];
        // every window sample is assigned exactly once (as two loops whose targets overlapped by the segment width,
        // Vivado built the window differently from the simulation for 8-sample segments: netlist replay, 2026-11-15)
        for (int j = 0; j < 24; j++)
            wf[j] = ssx ? ((j < 16) ? wq[j / 4][PW * (j % 4) +: PW] : PW'(0)) : wq[j / 8][PW * (j % 8) +: PW];
    end
    // the bits of rel that lane l's tap k can use: its value is at most l + k
    function automatic logic [3:0] rmask(input int s);
        rmask = (s >= 8) ? 4'd15 : (s >= 4) ? 4'd7 : (s >= 2) ? 4'd3 : (s >= 1) ? 4'd1 : 4'd0;
    endfunction
    logic [3:0]  rx [8][8];
    always_comb
        for (int l = 0; l < 8; l++)
            for (int k = 0; k < 8; k++) rx[l][k] = rel[l][k] & rmask(l + k);
    // the lanes of the beat at the pick and at the products
    logic [3:0]  rxb [NL][8];
    logic signed [8:0] tapb [NL][8];
    always_comb
        for (int l = 0; l < NL; l++)
            for (int k = 0; k < 8; k++) begin
                rxb[l][k] = rx[l][k]; tapb[l][k] = tap[l][k];
                for (int b = 1; b < 8 / NL; b++) begin
                    if (r2_b == BW'(b)) rxb[l][k] = rx[b * NL + l][k];
                    if (r3_b == BW'(b)) tapb[l][k] = tap[b * NL + l][k];
                end
            end
    logic        rd;                         // a beat of a line is read this clock
    assign rd = (pst == P_RUN) && adv;
    function automatic logic [2:0] slot_add(input logic [2:0] b, input logic [2:0] k);
        logic [3:0] t;
        t = 4'(b) + 4'(k);
        slot_add = (t >= 4'd6) ? 3'(t - 4'd6) : 3'(t);
    endfunction
    logic [PW-1:0] pix_max;
    assign pix_max = PW'((13'd1 << bit_depth) - 13'd1);

    // the six column buffers, each a memory of its own with one write and one registered read (written as one array
    // indexed by the slot, synthesis built them from 147,456 flip-flops a stage: Synth 8-4767, seen as 964,000
    // registers in the first card build with the chain, 2026-11-14)
    generate for (genvar b = 0; b < 6; b++) begin : g_cb
        (* ram_style = "block" *) logic [8*PW-1:0] mem [256];
        logic [8*PW-1:0] rq;                   // (a register of its own: written as q[b] <= mem[..], yosys did not take it into the memory and read in every clock)
        assign q[b] = rq;
        always_ff @(posedge clk) begin
            if (a_step && a_slot == 3'(b)) mem[a_ln] <= in_line;
            if (rd) rq <= mem[r_j[7:0]];
`ifndef SYNTHESIS
            else if (adv) rq <= ~rq;           // a beat without a line: wrong in every bit, r1_v is 0
            if (px_pkg::sram_clash(rd && a_step && a_slot == 3'(b) && a_ln == r_j[7:0])) rq <= ~mem[r_j[7:0]];
`endif
        end
    end endgenerate
    always_ff @(posedge clk) begin
        // arrival (the lines themselves go into the column buffers below)
        if (tg_we) tg[a_ln] <= in_tag;
        // the pipeline
        if (adv) begin
            r1_v <= rd; r1_b <= r_b; r1_l <= (r_j + 9'd1 == nl); r1_t <= tg[r_j[7:0]];
`ifndef SYNTHESIS
            if (px_pkg::sram_clash(tg_we && a_ln == r_j[7:0])) r1_t <= ~tg[r_j[7:0]];
`endif
            // the window from lane 0's tap 0 on (w_off + j <= 22)
            for (int j = 0; j < 16; j++)
                for (int o = 0; o < 8; o++)
                    if (w_off == 3'(o)) win[j] <= wf[j + o];
            r2_v <= r1_v; r2_b <= r1_b; r2_l <= r1_l; r2_t <= r1_t;
            for (int l = 0; l < NL; l++)
                for (int k = 0; k < 8; k++) smp[l][k] <= win[rxb[l][k]];
            r3_v <= r2_v; r3_b <= r2_b; r3_l <= r2_l; r3_t <= r2_t;
            for (int l = 0; l < NL; l++)
                for (int k = 0; k < 8; k++) prod[l][k] <= (PW+9)'(signed'({1'b0, smp[l][k]})) * (PW+9)'(tapb[l][k]);
            r4_v <= r3_v; r4_b <= r3_b; r4_l <= r3_l; r4_t <= r3_t;
            for (int l = 0; l < NL; l++) begin
                logic signed [PW+8:0] acc; logic signed [PW+1:0] v; logic [PW-1:0] o;
                acc = '0;
                for (int k = 0; k < 8; k++) acc = acc + prod[l][k];
                v = (PW+2)'((acc + (PW+9)'(64)) >>> 7);               // Round2(sum, FILTER_BITS)
                o = (v < 0) ? PW'(0) : (v > signed'({2'b0, pix_max})) ? pix_max : PW'(v);
                // the line's upper half is 0 in a plane of 4-sample segments; the other beats' samples stay
                for (int b = 0; b < 8 / NL; b++) begin
                    if (ssx && b * NL + l >= 4) o_line[PW * (b * NL + l) +: PW] <= '0;
                    else if (r4_b == BW'(b)) o_line[PW * (b * NL + l) +: PW] <= o;
                end
            end
            o_v <= r4_v && (r4_b == b_last); o_l <= r4_l; o_t <= r4_t;
        end
        if (rst) begin r1_v <= 1'b0; r2_v <= 1'b0; r3_v <= 1'b0; r4_v <= 1'b0; o_v <= 1'b0; end
    end

    // ---------------------------------------------------------------- sequencing
    always_ff @(posedge clk) begin
        if (rst) begin
            gst <= G_OFF; act <= 1'b0; pst <= P_IDLE; a_col <= '0; a_ln <= '0; a_slot <= '0; nl <= '0; w_lo <= '0; w_hi <= '0; w_slot <= '0;
            o_col <= '0; r_j <= '0; r_b <= '0; s_l <= '0;
        end else begin
            if (band_start && use_sr) begin
                act <= 1'b1; a_col <= '0; a_ln <= '0; a_slot <= 3'd0; w_lo <= '0; w_slot <= 3'd0; o_col <= '0; pst <= P_IDLE; nl <= '0;
                dv_num <= (32'(down_w) << SSB) + 32'(up_w >> 1);
                dv_num2 <= (g_num < 0) ? 32'(-g_num) : 32'(g_num); dv_neg2 <= (g_num < 0);
                dv_rem <= '0; dv_quo <= '0; dv_cnt <= 6'd0; dv_phase <= 1'b0;
                gst <= G_DIV;
            end else begin
                // ---- the two divisions, then the first source position
                case (gst)
                    G_DIV: begin
                        dv_rem <= dv_ge ? dv_rem_sh - (PXW+1)'(up_w) : dv_rem_sh;
                        dv_num <= {dv_num[30:0], 1'b0};
                        dv_quo <= {dv_quo[30:0], dv_ge};
                        if (dv_cnt != 6'd31) dv_cnt <= dv_cnt + 6'd1;
                        else begin
                            dv_cnt <= 6'd0; dv_rem <= '0; dv_quo <= '0;
                            if (!dv_phase) begin step_x <= {dv_quo[SSB-1:0], dv_ge}; dv_num <= dv_num2; dv_phase <= 1'b1; end
                            else begin dv_q2 <= {dv_quo[30:0], dv_ge}; gst <= G_INIT1; end
                        end
                    end
                    G_INIT1: begin sr_err <= $signed(32'(up_w) * 32'(step_x)) - $signed(32'(down_w) << SSB); gst <= G_INIT2; end
                    G_INIT2: begin
                        init_subpel <= SSB'((dv_neg2 ? -$signed(dv_q2) : $signed(dv_q2)) + 32'sd128
                                            - ((sr_err < 0) ? -$signed(32'(-sr_err) >> 1) : $signed(32'(sr_err) >> 1)));
                        gst <= G_RDY;
                    end
                    default: ;
                endcase
                // ---- arrival
                if (a_step) begin
                    if (in_last) begin
                        nl <= 9'(a_ln) + 9'd1; a_ln <= '0; a_col <= a_col + 1'b1; a_slot <= slot_add(a_slot, 3'd1);
                    end else a_ln <= a_ln + 8'd1;
                end
                // ---- output columns
                case (pst)
                    P_IDLE: if (act && gst == G_RDY && o_col < n_seg_o) begin
                                if (o_col == '0) s_pos <= -(SPW'(1) <<< SSB) + SPW'(init_subpel);
                                s_l <= 4'd0; pst <= P_SET;
                            end else if (act && gst == G_RDY && o_col >= n_seg_o && a_col >= n_seg_in) act <= 1'b0;
                    P_SET: begin                                 // one lane a clock; s_pos runs on into the next column
                        for (int k = 0; k < 8; k++) rel[s_l[2:0]][k] <= 4'(5'(pos[k] - w_x0) - 5'(s_off));
                        if (s_l == 4'd0) w_off <= s_off;
                        for (int k = 0; k < 8; k++) tap[s_l[2:0]][k] <= upscale_filter(s_pos[SSB-1 -: 6], 3'(k));
                        if (s_l == 4'd0) begin w_slot <= slot_add(w_slot, 3'(lo_c - w_lo)); w_lo <= lo_c; end
                        s_pos <= s_pos + SPW'(step_x);
                        s_l <= s_l + 4'd1;
                        if (s_l == segw - 4'd1) begin w_hi <= (CW+1)'(pos[7] >> sgl); pst <= P_WAIT; end
                    end
                    P_WAIT: if ((a_col > w_hi) || (a_col >= n_seg_in)) begin r_j <= 9'd0; r_b <= '0; pst <= P_RUN; end
                    P_RUN: if (adv) begin
                               if (r_b != b_last) r_b <= r_b + BW'(1);
                               else begin
                                   r_b <= '0; r_j <= r_j + 9'd1;
                                   if (r_j + 9'd1 == nl) pst <= P_DRAIN;
                               end
                           end
                    P_DRAIN: if (!r1_v && !r2_v && !r3_v && !r4_v) begin o_col <= o_col + 1'b1; pst <= P_IDLE; end   // the lanes' settings are free again
                    default: pst <= P_IDLE;
                endcase
            end
        end
    end
`ifndef SYNTHESIS
    initial if (NL != 8 && NL != 4 && NL != 2 && NL != 1) $fatal(1, "sr_stream: NL must be 8, 4, 2 or 1");
    // the bound rel relies on
    always_ff @(posedge clk)
        if (!rst && !(band_start && use_sr) && pst == P_SET)
            for (int k = 0; k < 8; k++)
                if (5'(pos[k] - w_x0) - 5'(s_off) > 5'(s_l) + 5'(k))
                    $fatal(1, "sr_stream: lane %0d tap %0d is %0d samples from lane 0's tap 0 (stepX %0d)", s_l, k, 5'(pos[k] - w_x0) - 5'(s_off), step_x);
    // the line numbers stand for every column
    always_ff @(posedge clk)
        if (!rst && a_step && a_col != '0 && in_tag != tg[a_ln]) $fatal(1, "sr_stream: line %0d has the tag %0d in column %0d and %0d in the first", a_ln, in_tag, a_col, tg[a_ln]);
    // no word is used that was written in the clock of its read. The buffer of the column that arrives is read with the others and may be hit: it is not
    // one of the window's (w_lo .. w_hi, which stand still while lines are on their way)
    logic [5:0]  hit_q;
    always_ff @(posedge clk) begin
        if (!rst && rd && tg_we && a_ln == r_j[7:0]) $fatal(1, "sr_stream: the tag of line %0d is read and written in one clock", a_ln);
        if (rd) for (int b = 0; b < 6; b++) hit_q[b] <= a_step && a_slot == 3'(b) && a_ln == r_j[7:0];
        if (!rst && adv && r1_v) for (int i = 0; i < 4; i++)
            if (w_lo + (CW+1)'(i) <= w_hi && hit_q[ws[i]]) $fatal(1, "sr_stream: column %0d is used from a word that was written while it was read", w_lo + (CW+1)'(i));
    end
`endif
    // busy from a band's first line to its last output: a band may bring no line at all (the boundary lines of a band
    // without a boundary row), and then the stage is idle
    assign busy = use_sr && ((act && (a_col != '0 || a_ln != '0)) || o_v || r1_v || r2_v || r3_v || r4_v);
    assign in_ready  = use_sr ? in_rdy_i : out_ready;
    assign out_valid = use_sr ? o_v : in_valid;
    assign out_line  = use_sr ? o_line : in_line;
    assign out_tag   = use_sr ? o_t : in_tag;
    assign out_last  = use_sr ? o_l : in_last;
endmodule
