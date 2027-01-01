// Motion field projection engine (spec 7.9 motion_field_estimation; docs/frame-state.md stage B, the last block):
// at a frame start the card fills the motion-field band itself from the reference slots' saved MV words
// (rtl/frame_state_w.sv's sideband, one {ref, mv} per 8x8 unit) instead of the host writing every entry.
// The host supplies what the spec derives from the order hints alone: which sources project and in which order
// (LAST, BWDREF, ALTREF2, ALTREF, LAST2 with the refStamp rule), each source's dstSign and refToCur, its refOffset for
// each saved reference 1..7. The engine does 7.9.2 per cell:
//   posValid: refOffset > 0 and |refToCur|, |refOffset| <= MAX_FRAME_DISTANCE (31);
//   projMv = mv_projection(mv, refToCur * dstSign, refOffset); (PosY8, PosX8) by block_position (rows stay in the
//   64-pixel band, columns within 8 units); there the band gets {mv, refOffset}. The spec's next step, MotionFieldMvs[dst] =
//   mv_projection(mv, refToDst, refOffset) for dst = 1..7, is done by the band when a block reads (rtl/mf_band.sv, K60-253).
// mv_projection(mv, num, den): round2signed(mv * clip3(-31, 31, num) * Div_Mult[min(31, den)], 14) clipped to +-16383.
// Cells go in raster order per source, sources in the host's order, so a later write wins at a shared target, as the
// model does.
//
// Band by band (docs/motion-field-band.md): block_position never moves a cell out of the 8-row band of its source row
// (MAX_OFFSET_HEIGHT = 0), so band k of the field (rows 8k .. 8k+7) depends on rows 8k .. 8k+7 of the sources alone.
// After mf_start the engine takes the bands in ascending order, each when band_go allows it (the band store keeps a
// few bands; the decoder says when the slot of the next one is free): the band's rows are cleared (every entry
// invalid), then its eight lines of every source are read and projected. bands_done counts the finished bands (the engine
// is idle again after the last). Each source keeps the address of its next line between bands.
//
// Throughput (2026-11-03): the clear writes one position a cycle (w8 cycles a row; the
// first band's starts with mf_start, which the loader group raises together with the segment-map / CDF loader, so it
// overlaps that loader's reads: src_go says when the read channel is free); the reads run up to OUT bursts ahead into a beat FIFO
// whose room is reserved at issue (rready never drops); the cells flow through a pipeline at one cell a cycle: the
// source's constants and posValid (S1), K = clip(num) * Div_Mult[den] (S2), the two products mv * K (S3), round2signed and the
// clip (S4), block_position (S5), the write (S6).
// The first version took 11 cycles a cell and 7 x w8 x h8 cycles for the clear: 1080p ran past 460k cycles a frame.
module mf_project
  import syn_pkg::*;
#(
    parameter int OUT = 8                                    // bursts in flight (a power of two)
) (
    input  logic          clk,
    input  logic          rst,
    input  hdr_t          hdr,
    input  logic          mf_start,
    input  logic          src_go,              // the read channel is this engine's (dec_top's owner register; held while rd_req or rd_busy)
    output logic          rd_req,              // a cleared band waits for the read channel
    output logic          rd_busy,             // reads issued or in flight, cells still in the pipeline
    input  logic          band_go,             // the next band may be projected (its slot in the band store is free)
    output logic [MIW-5:0] bands_done,         // bands finished since mf_start (band k = rows 8k .. 8k+7)
    output logic          bands_all,           // every band of the frame is projected (since mf_start; the engines' hold ends on it)
    input  logic [2:0]    mf_nsrc,             // sources to project, 0..5, in order
    input  logic [199:0]  src_base,            // source s base at [40s +: 40]
    input  logic [79:0]   src_rowb,            // bytes per 8x8 line at [16s +: 16]
    input  logic [4:0]    src_sign,            // 1: dstSign = +1, 0: -1
    input  logic [39:0]   src_tocur,           // refToCur, signed 8 at [8s +: 8]
    input  logic [279:0]  src_off,             // refOffset of saved reference r (1..7) of source s: signed 8 at [8 (7s + r - 1) +: 8]
    output logic          mf_err,
    output logic          busy,                // a projection is under way, its waits for the channel and for room included
    // AXI4 read master
    output logic [39:0]   m_axi_araddr,
    output logic [7:0]    m_axi_arlen,
    output logic          m_axi_arvalid,
    input  logic          m_axi_arready,
    input  logic [63:0]   m_axi_rdata,
    input  logic [1:0]    m_axi_rresp,
    input  logic          m_axi_rlast,
    input  logic          m_axi_rvalid,
    output logic          m_axi_rready,
    // the band (mf_band)
    output logic          mf_we,
    output logic [MIW-2:0] mf_wy8, mf_wx8,
    output mf_ent_t       mf_went
);
    logic [MIW-2:0] w8, h8;
    assign w8 = (MIW-1)'(hdr.mi_cols >> 1);
    assign h8 = (MIW-1)'(hdr.mi_rows >> 1);

    // ---------------------------------------------------------------- the address side
    localparam int OW = $clog2(OUT);
    localparam int BD = 32;                                  // beat FIFO depth
    localparam int BW = $clog2(BD);
    typedef enum logic [3:0] {A_IDLE, A_BGO, A_CLEAR, A_WAIT, A_SRC, A_LINE, A_LEN, A_AR, A_DRAIN, A_DONE} astate_t;
    astate_t        as;
    logic [2:0]     s;                                       // the source being read
    logic [39:0]    addr;
    logic [15:0]    beats;                                   // beats left in the line
    logic [4:0]     len;
    logic [9:0]     to4k;
    assign to4k = 10'((13'd4096 - 13'(addr[11:0])) >> 3);
    logic [MIW-2:0] line, bx8;                               // the line, the x8 of the next burst's first cell
    logic [MIW-2:0] c_y, c_x;                                // the clear pass
    logic [MIW-2:0] b_y0;                                    // the first row of the band in work
    logic [MIW-1:0] b_end;                                   // one past its last row
    assign b_end = MIW'(b_y0) + MIW'(8);
    logic [39:0]    src_addr [5];                            // each source: the address of its next line
    logic [OW:0]    inflight;                                // bursts issued whose last beat has not arrived
    logic [BW:0]    resv;                                    // beats reserved in the beat FIFO
    assign m_axi_araddr = addr; assign m_axi_arlen = 8'(len - 5'd1); assign m_axi_arvalid = (as == A_AR);
    assign m_axi_rready = 1'b1;                              // room is reserved at issue
    assign busy    = (as != A_IDLE);
    assign rd_req  = (as == A_WAIT);
    assign rd_busy = (as == A_SRC) || (as == A_LINE) || (as == A_LEN) || (as == A_AR) || (as == A_DRAIN);
    logic [4:0] burst_len;
    always_comb begin
        burst_len = 5'd16;
        if (beats < 16'd16) burst_len = 5'(beats);
        if (to4k < 10'(burst_len)) burst_len = 5'(to4k);
    end
    // issued bursts, in order: what the data side needs to tag the beats
    typedef struct packed { logic [2:0] src; logic [MIW-2:0] line, x8; } desc_t;
    desc_t          dq [OUT];
    logic [OW:0]    dq_w, dq_r;
    logic           issue, retire, pop_beat;
    assign issue  = (as == A_AR) && m_axi_arready;
    assign retire = m_axi_rvalid && m_axi_rlast;
    logic           can_issue;
    assign can_issue = (inflight < (OW+1)'(OUT)) && ((resv + (BW+1)'(burst_len)) <= (BW+1)'(BD));
    logic           pipe_v;
    logic [BW:0]    bq_n;
    always_ff @(posedge clk) begin
        if (rst) begin
            as <= A_IDLE; s <= '0; addr <= '0; beats <= '0; len <= '0; line <= '0; bx8 <= '0; c_y <= '0; c_x <= '0;
            inflight <= '0; resv <= '0; dq_w <= '0; b_y0 <= '0; bands_done <= '0; bands_all <= 1'b0;
        end else begin
            inflight <= inflight + (OW+1)'(issue) - (OW+1)'(retire);
            resv <= resv + (issue ? (BW+1)'(len) : '0) - (BW+1)'(pop_beat);
            if (issue) begin dq[dq_w[OW-1:0]] <= '{src: s, line: line, x8: bx8}; dq_w <= dq_w + 1'b1; end
            case (as)
                A_IDLE: if (mf_start) begin
                    inflight <= '0; resv <= '0; dq_w <= '0; b_y0 <= '0; bands_done <= '0; bands_all <= 1'b0;
                    for (int i = 0; i < 5; i++) src_addr[i] <= src_base[40 * i +: 40];
                    as <= A_BGO;
                end
                A_BGO: begin                                 // the next band, when its slot is free; none left: done
                    c_y <= b_y0; c_x <= '0;
                    if (b_y0 >= h8) as <= A_DONE;
                    else if (band_go) as <= A_CLEAR;
                end
                A_CLEAR: begin                               // every entry of the band invalid: one position a cycle
                    if (c_x + 1 < w8) c_x <= c_x + 1;
                    else begin
                        c_x <= '0;
                        if (c_y + 1 < h8 && MIW'(c_y) + MIW'(1) < b_end) c_y <= c_y + 1;
                        else as <= A_WAIT;
                    end
                end
                A_WAIT: if (src_go) begin s <= '0; as <= A_SRC; end
                A_SRC: begin
                    if (s >= mf_nsrc) as <= A_DRAIN;
                    else begin addr <= src_addr[s]; line <= b_y0; as <= A_LINE; end
                end
                A_LINE: begin
                    beats <= src_rowb[16 * s +: 16] >> 3; bx8 <= '0;
                    if (line < h8 && MIW'(line) < b_end && src_rowb[16 * s +: 16] != 16'd0) as <= A_LEN;
                    else begin src_addr[s] <= addr; s <= s + 3'd1; as <= A_SRC; end   // (addr: the line after the band's last)
                end
                A_LEN: begin len <= burst_len; if (can_issue) as <= A_AR; end   // arlen settled a cycle before arvalid (the sideband DMA's lesson); a burst goes only with room reserved
                A_AR: if (m_axi_arready) begin
                    addr <= addr + 40'({len, 3'b000}); beats <= beats - 16'(len); bx8 <= bx8 + (MIW-1)'({len, 1'b0});
                    if (beats == 16'(len)) begin line <= line + 1; as <= A_LINE; end
                    else as <= A_LEN;
                end
                A_DRAIN: if (inflight == '0 && bq_n == '0 && !pipe_v) begin            // the band's last cells written
                    bands_done <= bands_done + 1'b1; b_y0 <= b_y0 + (MIW-1)'(8); as <= A_BGO;
                end
                A_DONE: begin bands_all <= 1'b1; as <= A_IDLE; end
                default: as <= A_IDLE;
            endcase
        end
    end

    // ---------------------------------------------------------------- the data side: beats into the FIFO
    typedef struct packed { logic [63:0] w; logic [2:0] src; logic [MIW-2:0] line, x8; } beat_t;
    // LUT RAM of flat words: one write and one read (bq_h, at bq_r) a clock, the read registered into S0. Until
    // 2026-12-01 an array of the struct, read field by field: Vivado split it per element and field (Synth 8-7186
    // with a ram_style) and built it from 2,688 flip-flops and a 32:1 read multiplexer (image u200-k4bx80-3a22c6e)
    (* ram_style = "distributed" *) logic [$bits(beat_t)-1:0] bq [BD];
    beat_t          bq_h, bq_in;                             // the head beat, the beat being written
    logic [BW:0]    bq_w, bq_r;
    logic [3:0]     bcnt;                                    // beat index within the burst
    assign bq_n = bq_w - bq_r;
    always_ff @(posedge clk) begin
        if (rst) begin bq_w <= '0; dq_r <= '0; bcnt <= '0; mf_err <= 1'b0; end
        else begin
            if (mf_start) begin bq_w <= '0; dq_r <= '0; bcnt <= '0; mf_err <= 1'b0; end
            if (m_axi_rvalid) begin
                if (m_axi_rresp[1]) mf_err <= 1'b1;
                bq_w <= bq_w + 1'b1;
                bcnt <= m_axi_rlast ? 4'd0 : bcnt + 4'd1;
                if (m_axi_rlast) dq_r <= dq_r + 1'b1;
            end
        end
    end

    always_comb bq_in = '{w: m_axi_rdata, src: dq[dq_r[OW-1:0]].src, line: dq[dq_r[OW-1:0]].line,
                          x8: dq[dq_r[OW-1:0]].x8 + (MIW-1)'({bcnt, 1'b0})};
    always_ff @(posedge clk)                                 // the beat FIFO's write, in a block of its own (no reset)
        if (!rst && m_axi_rvalid) bq[bq_w[BW-1:0]] <= bq_in;

    // ---------------------------------------------------------------- the cell pipeline, one cell a cycle
    // S0: take a cell (half a beat)
    logic           half;
    logic           v0;
    logic [31:0]    c0_w; logic [2:0] c0_src; logic [MIW-2:0] c0_y, c0_x;
    assign pop_beat = (bq_n != '0) && half;
    assign bq_h = beat_t'(bq[bq_r[BW-1:0]]
`ifndef SYNTHESIS
        ^ {$bits(beat_t){px_pkg::sram_clash(!rst && m_axi_rvalid && bq_w[BW-1:0] == bq_r[BW-1:0])}}       // inverted when it is written in this clock (K60-311)
`endif
    );
    always_ff @(posedge clk) begin
        if (rst) begin bq_r <= '0; half <= 1'b0; v0 <= 1'b0; end
        else begin
            if (mf_start) begin bq_r <= '0; half <= 1'b0; end
            v0 <= (bq_n != '0);
            if (bq_n != '0) begin
                c0_w   <= half ? bq_h.w[63:32] : bq_h.w[31:0];
                c0_src <= bq_h.src;
                c0_y   <= bq_h.line;
                c0_x   <= bq_h.x8 + (MIW-1)'(half);
                half   <= ~half;
                if (half) bq_r <= bq_r + 1'b1;
            end
        end
    end
    // S1: the source's constants, posValid
    logic           v1;
    mf_ent_t        c1_e; logic [MIW-2:0] c1_y, c1_x;      // the cell's vector and distance, as the band stores them
    logic signed [5:0]  c1_ncur; logic c1_sign;
    logic [2:0]     c0_ref; logic signed [7:0] c0_off, c0_tocur; logic c0_sign;
    assign c0_ref   = c0_w[2:0];
    logic [5:0]     c0_oi;                                   // 7 src + ref - 1 (0 for ref 0: the value is unused)
    assign c0_oi    = (c0_ref == 3'd0) ? 6'd0 : 6'(7 * 32'(c0_src) + 32'(c0_ref) - 1);
    assign c0_off   = signed'(src_off[8 * c0_oi +: 8]);
    assign c0_tocur = signed'(src_tocur[8 * c0_src +: 8]);
    assign c0_sign  = src_sign[c0_src];
    always_ff @(posedge clk) begin
        if (rst) v1 <= 1'b0;
        else v1 <= v0 && c0_ref != 3'd0 && c0_x < w8 && c0_off > 8'sd0 && c0_off <= 8'sd31 && c0_tocur <= 8'sd31 && c0_tocur >= -8'sd31;
        c1_e    <= '{row: c0_w[28:16], col: c0_w[15:3], den: 5'(c0_off)};
        c1_y    <= c0_y; c1_x <= c0_x;
        c1_ncur <= c0_sign ? 6'(c0_tocur) : -6'(c0_tocur);
        c1_sign <= c0_sign;
    end
    // S2: K = clip(num) * Div_Mult[den] toward the current frame (signed 21 bits)
    logic           v2;
    mf_ent_t        c2_e; logic [MIW-2:0] c2_y, c2_x; logic c2_sign;
    logic signed [20:0] k2;
    always_ff @(posedge clk) begin
        if (rst) v2 <= 1'b0; else v2 <= v1;
        c2_e <= c1_e; c2_y <= c1_y; c2_x <= c1_x; c2_sign <= c1_sign;
        k2 <= 21'(c1_ncur) * 21'(signed'({6'd0, mf_divm(c1_e.den)}));
    end
    // S3: the two products mv * K
    logic           v3;
    mf_ent_t        c3_e; logic [MIW-2:0] c3_y, c3_x; logic c3_sign;
    logic signed [33:0] x3_r, x3_c;
    always_ff @(posedge clk) begin
        if (rst) v3 <= 1'b0; else v3 <= v2;
        c3_e <= c2_e; c3_y <= c2_y; c3_x <= c2_x; c3_sign <= c2_sign;
        x3_r <= 34'(c2_e.row) * 34'(k2);
        x3_c <= 34'(c2_e.col) * 34'(k2);
    end
    // S4: round2signed(., 14) and the clip
    logic           v4;
    mf_ent_t        c4_e; logic [MIW-2:0] c4_y, c4_x; logic c4_sign;
    logic signed [15:0] p4_r, p4_c;
    always_ff @(posedge clk) begin
        if (rst) v4 <= 1'b0; else v4 <= v3;
        c4_e <= c3_e; c4_y <= c3_y; c4_x <= c3_x; c4_sign <= c3_sign;
        p4_r <= mf_rnd14(35'(x3_r)); p4_c <= mf_rnd14(35'(x3_c));
    end
    // S5: block_position for one axis: v8 + dstSign * offset8, within the 8-unit block (+- margin) and the frame
    function automatic logic [MIW:0] bpos(input logic [MIW-2:0] v8, input logic signed [15:0] delta, input logic sign, input logic [MIW-2:0] max8, input int maxoff8);
        logic signed [MIW:0] v, base8, off8;
        off8 = (delta >= 0) ? (MIW+1)'(delta >>> 6) : -(MIW+1)'((-delta) >>> 6);
        base8 = (MIW+1)'({v8[MIW-2:3], 3'd0});
        v = (MIW+1)'(v8) + (sign ? off8 : -off8);
        bpos = {1'b0, v[MIW-1:0]};
        if (v < 0 || v >= (MIW+1)'(max8) || v < base8 - (MIW+1)'(maxoff8) || v >= base8 + (MIW+1)'(8 + maxoff8)) bpos[MIW] = 1'b1;   // invalid
        return bpos;
    endfunction
    logic [MIW:0] by, bx;
    always_comb begin
        by = bpos(c4_y, p4_r, c4_sign, h8, 0);
        bx = bpos(c4_x, p4_c, c4_sign, w8, 8);
    end
    logic           v5;
    logic [MIW-2:0] p5_y, p5_x;
    mf_ent_t        p5_e;
    always_ff @(posedge clk) begin
        if (rst) v5 <= 1'b0; else v5 <= v4 && !by[MIW] && !bx[MIW];
        p5_y <= by[MIW-2:0]; p5_x <= bx[MIW-2:0]; p5_e <= c4_e;
    end
    assign pipe_v = v0 | v1 | v2 | v3 | v4 | v5;
    // S6: the write (the clear pass uses the same register from the address side's counters)
    always_ff @(posedge clk) begin
        mf_we <= 1'b0;
        if (rst) begin mf_wy8 <= '0; mf_wx8 <= '0; mf_went <= '0; end
        else if (as == A_CLEAR) begin mf_we <= 1'b1; mf_wy8 <= c_y; mf_wx8 <= c_x; mf_went <= '0; end
        else if (v5) begin mf_we <= 1'b1; mf_wy8 <= p5_y; mf_wx8 <= p5_x; mf_went <= p5_e; end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk)                             // five sources (K60-303)
        if (!rst && ((as == A_SRC && s < mf_nsrc && s > 3'd4) || (v0 && c0_src > 3'd4))) $fatal(1, "mf_project: source %0d of %0d", (v0 && c0_src > 3'd4) ? c0_src : s, mf_nsrc);
`endif
endmodule
