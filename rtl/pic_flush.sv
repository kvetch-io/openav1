// The finished picture on its way to DRAM (K60-263, docs/picture-flush.md): a released superblock row's lines, plane after plane,
// read from the final-picture memory eight samples a clock and written as 64-byte beats. Until 2026-12-26 one state machine in
// dec_host did it all, and the next line's first read waited for this line's last beat: 7 clocks lost a line. Four parts now, with
// a queue between each two:
//
//   walker   one entry a line: to the reader the plane, line, first pair, pairs and the samples of the last pair; to the sender
//            the line's address, its beats and whether it is the row's last
//   reader   a pair of 4-sample groups a clock; the next line's first in the clock after this line's last
//   packer   pairs into beats: 64 8-bit samples, 32 16-bit ones, or 51 packed 10-bit ones (docs/packed-ref.md section 4)
//   sender   bursts of up to 64 beats that do not cross 4 KB, OUTN of them unanswered at most. A burst's address goes on offer when
//            GROUP of its beats (or all) are in the beat buffer, and its beats follow on W whether the address has been taken or not: a slave may
//            wait for the data before it takes the address (until 2026-12-31 the beats waited for it, and such a slave stood still for good)
//
// STRIP = 0, a build with a memory for the whole picture: a token (row_final) is a superblock row, all its lines.
//
// STRIP = N, a build with the slot ring (rtl/pic_ring.sv, K60-266): a token is a strip, N luma columns of a band with all their planes, from
// left to right; the last one takes what is left of the band. A band is what one pass of the filter chain writes: from 19 lines (15 of chroma)
// above its superblock row to 19 (15) above that row's end; the first from line 0, the last to the picture's end.
//   slots    the flush counts the ring's slots along with rtl/pic_slots.sv: 128 columns of a band have one, in a last band of more than 128
//            lines two (there a strip has half as many columns, so that it still fits the ring). It names slot and line with every read, and
//            says how many slots a strip has read for the last time (`free`)
//   beats    a beat is never cut: a strip of plane p ends behind its last beat that lies whole in the strip's samples. 8- and 16-bit beats
//            end with the strip. A packed beat holds 51 samples, no divisor of N: up to 50 samples at a strip's right edge are left to the
//            next strip, which then begins inside a pair; the packer drops the samples of that pair already written. The slots these samples lie
//            in are freed with that next strip. So every byte is written once, and a strip reads nothing right of its edge
//   done     stays a count of superblock rows of the PICTURE in DRAM: row r is whole when band r + 1 is, the last one when its own band is.
//            So the first band answers none, the last one two, in two clocks
//   flat     a frame with block copy: the bands are the superblock rows themselves, each strip's lines too, and each band answers one
//
// Soft reset (quit, AV1-21): nothing offered on AW or W is withdrawn or changed; a burst whose address is on the channel gets all its
// beats, those not offered yet with no byte enabled; no new address; the rows queued or in hand are dropped without `done`; busy
// stays up until the last answer. One clock of quit is enough. The plane registers may change at once: a beat carries its strobes.
`default_nettype none
module pic_flush
  import px_pkg::*;
#(
    parameter int FBX  = 12,                                 // log2 of the picture memory's width / height in samples
    parameter int FBY  = 12,
    parameter int SB128 = 0,
    parameter int PK10 = 0,
    parameter int RLAT = 2,                                  // clocks from a read taken to its samples
    parameter int PFA  = 2,                                  // log2 of the pairs held between reader and packer: RLAT + 2 lose nothing
    parameter int BUFN = 4,                                  // beats held between packer and sender
    parameter int GROUP = 1,                                 // beats of a burst (or all of it) in the buffer before its address leaves
    parameter int OUTA = 4,                                  // log2 of the bursts unanswered at most
    parameter int STRIP = 0,                                 // luma columns of a strip, 128, 256 or 512; 0: whole superblock rows
    parameter int NS   = 11                                  // slots of the ring
) (
    input  wire logic              clk,
    input  wire logic              aresetn,
    input  wire logic              quit,                     // the soft reset
    input  wire logic              frame_start,              // the cursors go to the planes' bases; err, beats and rows are cleared
    input  wire logic              row_final,                // one more superblock row is final (STRIP: one more strip)
    // the picture: stable while busy, unless quit was given
    input  wire logic              en,
    input  wire logic              sb128,
    input  wire logic              flat,                     // STRIP: a band is its superblock row, no lines above it (a block-copy frame)
    input  wire logic              fmt16,                    // 16-bit samples
    input  wire logic              pk10,                     // packed 10-bit samples (with fmt16, in a PK10 build)
    input  wire logic [1:0]        plane_n,                  // planes less one
    input  wire logic [3*40-1:0]   base,
    input  wire logic [3*32-1:0]   stride,
    input  wire logic [3*16-1:0]   width,
    input  wire logic [3*16-1:0]   height,
    // status
    output logic                   busy,                     // a row in hand, or answers owed
    output logic                   pending,                  // busy, or a row queued
    output logic                   done,                     // one clock: a row is in DRAM
    output logic                   strip_done,               // STRIP, one clock: a strip is (with `done` when it is a row's last in a `flat` picture)
    output logic                   err,                      // a write was answered with an error since the frame start
    output logic [31:0]            beats,
    output logic [7:0]             rows,
    // the final-picture memory: the groups at rd_x and rd_x + 4 (rd_x a multiple of 8) of one line, taken with rd_rdy
    output logic                   rd_re,
    input  wire logic              rd_rdy,
    output logic [1:0]             rd_plane,
    output logic [FBX-1:0]         rd_x,
    output logic [FBY-1:0]         rd_y,
    output logic [3:0]             rd_slot,                  // STRIP: where that is in the ring, the slot and the line in it
    output logic [6:0]             rd_line,
    output logic [2:0]             free,                     // STRIP: that many slots have been read for the last time
    input  wire logic [8*PW-1:0]   rd_data,                  // RLAT clocks later: {group at rd_x + 4, group at rd_x}, PW bits a sample
    // AXI4 write master, 64 bytes a beat
    output logic                   awvalid,
    input  wire logic              awready,
    output logic [39:0]            awaddr,
    output logic [7:0]             awlen,
    output logic                   wvalid,
    input  wire logic              wready,
    output logic [511:0]           wdata,
    output logic [63:0]            wstrb,
    output logic                   wlast,
    input  wire logic              bvalid,
    output logic                   bready,
    input  wire logic              berr
);
    localparam int OUTN = 1 << OUTA;
    localparam int PFN  = 1 << PFA;
    localparam int BCW  = $clog2(BUFN + 1);
    localparam int BIW  = (BUFN > 1) ? $clog2(BUFN) : 1;
    generate if (GROUP < 1 || GROUP > 64 || GROUP > BUFN) begin : g_bad $error("pic_flush: GROUP beats must fit the buffer"); end
             if (STRIP != 0 && STRIP != 128 && STRIP != 256 && STRIP != 512) begin : g_bads $error("pic_flush: STRIP is 0, 128, 256 or 512"); end endgenerate
`ifndef SYNTHESIS
    int fault;                                               // +pf_fault=n: errors planted for the tests (tb/test_pic_flush.py)
    initial if (!$value$plusargs("pf_fault=%d", fault)) fault = 0;
    int cd_fault;                                            // +cd_fault=n: the same for the slots (4 and 5 are here, 1 and 2 in rtl/pic_slots.sv)
    initial if (!$value$plusargs("cd_fault=%d", cd_fault)) cd_fault = 0;
`endif

    logic stop, quit_q, idle;                                // giving up: now, since an earlier clock
    assign stop = quit || quit_q;

    // ================================================================ walker
    localparam int QN = (STRIP != 0) ? 15 : 8;               // a strip has a slot at least, so no more than the ring has
    logic [3:0]     fq_w, fq_r;                              // rows (strips) released and not begun, QN at most; they leave in order
    logic           fq_empty;
    assign fq_empty = (fq_w == fq_r);
    logic [39:0]    fl_addr [3];                             // the next row's (band's) first address and line, a plane (no multiply)
    logic [15:0]    fl_y [3];
    typedef enum logic [2:0] {W_IDLE, W_PLANE, W_CUT, W_LINE, W_END} wstate_t;
    wstate_t        ws;
    logic [1:0]     wp;
    logic [39:0]    w_addr;
    logic [15:0]    w_y, w_y1, w_beats;
    logic [12:0]    w_pairs;
    logic [3:0]     w_nv;                                    // samples of a line's last pair: 1 .. 8
    localparam int RN = (STRIP != 0) ? 7 : 2;
    logic [2:0]     rows_out;                                // rows (strips) begun and not yet in DRAM: RN at most
    logic           w_take;
    assign w_take = (ws == W_IDLE) && en && !fq_empty && 32'(rows_out) < RN;
    logic [15:0]    p_w, p_h, p_y, p_lines, p_bytes;
    logic [31:0]    p_stride;
    assign p_w = width[16 * wp +: 16]; assign p_h = height[16 * wp +: 16]; assign p_stride = stride[32 * wp +: 32]; assign p_y = fl_y[wp];
    // the band in hand: the picture's first, its last, one whose units have two slots
    logic           bl_first, bl_last, bl_two;
    logic [15:0]    sb_l, bl_top;                            // lines of a superblock; the picture's line the next band's superblock row begins at
    assign sb_l = (SB128 != 0 && sb128) ? 16'd128 : 16'd64;
    assign bl_top = (fl_y[0] == '0 || flat) ? fl_y[0] : fl_y[0] + 16'd19;
    always_comb begin
        p_lines = (wp == 2'd0) ? sb_l : {1'b0, sb_l[15:1]};
        if (STRIP != 0 && bl_first && !flat) p_lines = p_lines - ((wp == 2'd0) ? 16'd19 : 16'd15);
        if (STRIP != 0 && bl_last) p_lines = p_h;            // to its end
    end
    assign p_bytes = fmt16 ? {p_w[14:0], 1'b0} : p_w;
    logic           pk;
    assign pk = (PK10 != 0) && pk10 && fmt16;
    // strips. Edges are counted in halves of a strip (HS columns): `bl_two` takes one half at a time, else a strip has both (STRIP = 128: it is whole)
    localparam int SU = (STRIP >= 128) ? STRIP / 128 : 1;    // units (128 columns) of a strip
    localparam int HS = (SU > 1) ? STRIP / 2 : 128;
    localparam int KW = (STRIP != 0 && (HS >> FBX) == 0) ? $clog2((1 << FBX) / HS) + 1 : 1;         // edges of the widest picture, and one
    logic [KW-1:0]  w_k, w_k1;                               // the strip in hand begins at this edge; the next one's
    logic [5:0]     w_ur;                                    // units of the band from this strip on
    logic [2:0]     su_w, su_n;                              // units of a strip; of this one
    logic           k_last;                                  // it is the band's last
    logic [3:0]     w_s0, w_s;                               // slot of the strip's first unit; of the unit its first pair is in
    logic [7:0]     w_ln;                                    // the line, counted from the band's first
    logic           w_carry;                                 // it begins with samples the strip before has left
    logic [2:0]     w_free;                                  // slots read for the last time with this strip
    logic [15:0]    k_b0, k_b1, k_x0, k_x1;                  // its first beat and the next strip's; its first sample, the sample past its end
    logic [15:0]    w_b0;                                    // beats of the line left of the strip
    logic [FBX-4:0] w_x;                                     // its first pair
    logic [2:0]     w_skip;                                  // samples of the first pair that the strip before has written
    function automatic logic [3:0] slot_add(input logic [3:0] s, input logic [3:0] n);
        logic [4:0] t;
        t = {1'b0, s} + 5'(n);
        return (t >= 5'(NS)) ? 4'(t - 5'(NS)) : 4'(t);
    endfunction
    // whole beats left of edge k, and the samples in them: luma, chroma; a beat of 51, 32 or 64 samples. Every entry divides two constants. A function
    // that picks the divisor by a signal is the same to a simulator and to yosys, but Vivado builds the dividers (batch 38's image: 101 carries, -15 ns)
    logic [15:0] cut_b [2][3][1 << KW], cut_x [2][3][1 << KW];
    for (genvar c = 0; c < 2; c++) begin : g_cut_c
        for (genvar f = 0; f < 3; f++) begin : g_cut_f
            for (genvar i = 0; i < (1 << KW); i++) begin : g_cut_k
                localparam int X = i * ((c != 0) ? HS / 2 : HS), A = (f == 0) ? 51 : (f == 1) ? 32 : 64;
                localparam logic [15:0] B = 16'(X / A), S = 16'(X / A * A);
                assign cut_b[c][f][i] = B;
                assign cut_x[c][f][i] = S;
            end
        end
    end
    // samples = 0: whole beats left of edge k; 1: the samples in them
    function automatic logic [15:0] cut(input logic samples, input logic [KW-1:0] k, input logic chroma, input logic f16, input logic p10);
        logic [1:0] f;
        f = p10 ? 2'd0 : f16 ? 2'd1 : 2'd2;
        cut = samples ? cut_x[chroma][f][k] : cut_b[chroma][f][k];
    endfunction
    assign su_w = (bl_two && SU > 1) ? 3'(SU / 2) : 3'(SU);
    assign w_k1 = w_k + ((bl_two || SU == 1) ? KW'(1) : KW'(2));
    assign k_last = (STRIP == 0) || w_ur <= 6'(su_w);
    assign su_n = k_last ? 3'(w_ur) : su_w;
    assign w_carry = pk && w_k != '0;
    always_ff @(posedge clk) if (STRIP != 0 && ws == W_PLANE) begin          // read in W_CUT and W_LINE: a clock behind w_k and wp
        k_b0 <= cut(1'b0, w_k, wp != 2'd0, fmt16, pk); k_b1 <= cut(1'b0, w_k1, wp != 2'd0, fmt16, pk);
        k_x0 <= cut(1'b1, w_k, wp != 2'd0, fmt16, pk); k_x1 <= k_last ? p_w : cut(1'b1, w_k1, wp != 2'd0, fmt16, pk);
`ifndef SYNTHESIS
        if (fault == 1 && w_k != '0 && pk) begin                               // the last beat left of an edge is sent by both strips
            k_b0 <= cut(1'b0, w_k, wp != 2'd0, fmt16, pk) - 16'd1; k_x0 <= cut(1'b1, w_k, wp != 2'd0, fmt16, pk) - 16'd51;
        end
        if (fault == 2 && pk) begin                                            // the beat that crosses the edge goes with the left strip
            if (w_k != '0) begin k_b0 <= cut(1'b0, w_k, wp != 2'd0, fmt16, pk) + 16'd1; k_x0 <= cut(1'b1, w_k, wp != 2'd0, fmt16, pk) + 16'd51; end
            k_b1 <= cut(1'b0, w_k1, wp != 2'd0, fmt16, pk) + 16'd1; if (!k_last) k_x1 <= cut(1'b1, w_k1, wp != 2'd0, fmt16, pk) + 16'd51;
        end
`endif
    end
    logic [1:0]     w_dn;                                    // superblock rows of the picture in DRAM when this strip is
    always_comb begin
        w_dn = (STRIP == 0 || (flat && k_last)) ? 2'd1 : !k_last ? 2'd0 : (bl_first ? 2'd0 : 2'd1) + (bl_last ? 2'd1 : 2'd0);
`ifndef SYNTHESIS
        if (fault == 3 && !k_last) w_dn = 2'd1;              // a row counted with its first strip
`endif
    end
    logic           lq_full, aq_full, w_push, w_last;
    assign w_last = (w_y + 16'd1 >= w_y1);
    logic           w_up;                                    // the line is in the unit's second slot
    logic           w_keep;                                  // its last unit's samples are not all read: packed, the next strip begins there
    assign w_up = (STRIP != 0) && ((wp == 2'd0) ? w_ln[7] : w_ln[6])
`ifndef SYNTHESIS
        && cd_fault != 5                                     // 5: the second slot of a high band's units is forgotten
`endif
        ;
    assign w_keep = pk && !k_last
`ifndef SYNTHESIS
        && cd_fault != 4                                     // 4: the slot of the samples left over is given back at once
`endif
        ;
    assign w_push = (ws == W_LINE) && !lq_full && !aq_full;
    // to the reader: 2 lines; to the sender: 4 (a line is with the sender until its last address has left)
    typedef struct packed {logic [1:0] plane; logic [FBY-1:0] y; logic [FBX-4:0] x; logic [12:0] pairs; logic [3:0] nv; logic [2:0] skip;
                           logic [3:0] slot; logic [6:0] line; logic two; logic [2:0] free;} rline_t;
    typedef struct packed {logic [39:0] addr; logic [15:0] beats; logic last; logic [1:0] dn;} sline_t;
    rline_t         lq [2];
    sline_t         aq [4];
    logic [1:0]     lq_w, lq_r;
    logic [2:0]     aq_w, aq_r;
    logic           lq_pop, aq_pop, row_in;                  // row_in: the answer to a row's (strip's) last burst
    assign lq_full = (lq_w ^ lq_r) == 2'b10;
    assign aq_full = (aq_w ^ aq_r) == 3'b100;
    logic           tok_in;                                  // a released row without a line of its own (the picture ended above it)

    always_ff @(posedge clk) begin
        if (!aresetn) begin
            fq_w <= '0; fq_r <= '0; ws <= W_IDLE; wp <= '0; w_addr <= '0; w_y <= '0; w_y1 <= '0; w_beats <= '0; w_pairs <= '0; w_nv <= '0;
            w_k <= '0; w_b0 <= '0; w_x <= '0; w_skip <= '0; w_ur <= '0; w_s0 <= '0; w_s <= '0; w_ln <= '0; w_free <= '0; bl_first <= 1'b0; bl_last <= 1'b0; bl_two <= 1'b0;
            lq_w <= '0; aq_w <= '0; rows_out <= '0;
            for (int p = 0; p < 3; p++) begin fl_addr[p] <= '0; fl_y[p] <= '0; end
        end else begin
            if (row_final) fq_w <= fq_w + 4'd1;
            case (ws)
                W_IDLE: if (w_take) begin
                    fq_r <= fq_r + 4'd1; wp <= 2'd0; ws <= W_PLANE;
                    if (STRIP != 0 && w_k == '0) begin       // a new band
                        w_ur <= 6'((17'(width[15:0]) + 17'd127) >> 7);
                        bl_first <= (fl_y[0] == '0); bl_last <= (bl_top + sb_l >= height[15:0]);
                        // more than 128 lines of luma or 64 of chroma: superblocks of 128, more than 96 lines of them and the 19 above
                        bl_two <= (SB128 != 0) && sb128 && !flat && fl_y[0] != '0 && (bl_top + sb_l >= height[15:0]) && (height[15:0] - bl_top > 16'd96);
                    end
                end
                W_PLANE: begin                               // a plane's lines of this row, whole
                    w_addr <= fl_addr[wp]; w_y <= p_y; w_ln <= '0;
                    w_y1 <= (17'(p_y) + 17'(p_lines) < 17'(p_h)) ? p_y + p_lines : p_h;
                    // packed: ceil(W / 51) = floor((W + 50) x 41,121 / 2^21), exact below 2^16 (ref_fetch's divide)
                    w_beats <= pk ? 16'(((32'(p_w) + 32'd50) * 32'd41121) >> 21) : 16'((17'(p_bytes) + 17'd63) >> 6);
                    w_pairs <= 13'((17'(p_w) + 17'd7) >> 3);
                    w_nv <= {1'b0, p_w[2:0] - 3'd1} + 4'd1;
                    if (p_y < p_h) ws <= (STRIP != 0) ? W_CUT : W_LINE;
                    else if (wp != plane_n) wp <= wp + 2'd1;
                    else ws <= W_END;                        // (STRIP: never, a band has lines of every plane)
                end
                W_CUT: begin                                 // the strip's part of a line
                    w_b0 <= k_b0; w_beats <= (k_last ? w_beats : k_b1) - k_b0;
                    w_x <= k_x0[FBX-1:3]; w_skip <= k_x0[2:0];
                    w_pairs <= 13'((17'(k_x1) + 17'd7) >> 3) - k_x0[15:3];
                    w_nv <= {1'b0, k_x1[2:0] - 3'd1} + 4'd1;
                    w_s <= !w_carry ? w_s0 : slot_add(w_s0, bl_two ? 4'(NS - 2) : 4'(NS - 1));
                    w_free <= (su_n + 3'(w_carry) - 3'(w_keep)) << bl_two;
                    ws <= W_LINE;
                end
                W_LINE: if (w_push) begin
                    lq[lq_w[0]] <= '{plane: wp, y: FBY'(w_y), x: w_x, pairs: w_pairs, nv: w_nv, skip: w_skip,
                                       slot: w_up ? slot_add(w_s, 4'd1) : w_s, line: (wp == 2'd0) ? w_ln[6:0] : {1'b0, w_ln[5:0]}, two: bl_two, free: (w_last && wp == plane_n) ? w_free : 3'd0};
                    aq[aq_w[1:0]] <= '{addr: w_addr + 40'({w_b0, 6'd0}), beats: w_beats, last: w_last && wp == plane_n, dn: w_dn};
                    lq_w <= lq_w + 2'd1; aq_w <= aq_w + 3'd1;
                    w_addr <= w_addr + 40'(p_stride); w_y <= w_y + 16'd1; w_ln <= w_ln + 8'd1;
                    if (w_last) begin
                        if (k_last) begin fl_addr[wp] <= w_addr + 40'(p_stride); fl_y[wp] <= w_y1; end
                        if (wp != plane_n) begin wp <= wp + 2'd1; ws <= W_PLANE; end
                        else begin
                            ws <= W_IDLE;
                            if (STRIP != 0) begin w_k <= k_last ? '0 : w_k1; w_ur <= w_ur - 6'(su_n); w_s0 <= slot_add(w_s0, 4'(su_n) << bl_two); end
                        end
                    end
                end
                W_END: if (!aq_full) begin
                    aq[aq_w[1:0]] <= '{addr: '0, beats: '0, last: 1'b1, dn: 2'd1}; aq_w <= aq_w + 3'd1; ws <= W_IDLE;
                end
                default: ws <= W_IDLE;
            endcase
            rows_out <= rows_out + 3'(w_take) - 3'(row_in || tok_in);
            if (frame_start) for (int p = 0; p < 3; p++) begin fl_addr[p] <= base[40 * p +: 40]; fl_y[p] <= '0; end
            if (stop || frame_start) begin w_k <= '0; w_s0 <= '0; end
            if (stop) begin ws <= W_IDLE; lq_w <= '0; aq_w <= '0; rows_out <= '0; fq_r <= fq_r; end
            if (quit) begin fq_w <= '0; fq_r <= '0; end
        end
    end

    // ================================================================ reader
    logic           r_act, r_take;
    rline_t         rl;                                      // the line being read: x and pairs count along
    logic           r_first;                                 // its first pair
    logic [RLAT-1:0] t_v, t_last;                            // the reads on their way
    logic [3:0]     t_nv [RLAT];
    logic [2:0]     t_skip [RLAT];
    logic [PFA:0]   pf_w, pf_r, pf_cnt, fly;
    assign pf_cnt = pf_w - pf_r;
    always_comb begin fly = '0; for (int i = 0; i < RLAT; i++) fly += (PFA+1)'(t_v[i]); end
    assign rd_re = r_act && !stop && (32'(pf_cnt) + 32'(fly) < PFN);   // room for every pair on its way and this one
    assign r_take = rd_re && rd_rdy;
    assign rd_plane = rl.plane; assign rd_y = rl.y; assign rd_x = {rl.x, 3'd0};
    assign rd_slot = rl.slot; assign rd_line = rl.line;
    logic           r_edge;                                  // the last pair of its unit
    assign r_edge = (rl.x[2:0] == 3'd7) && (rl.plane != 2'd0 || rl.x[3]);
    assign lq_pop = (lq_w != lq_r) && (!r_act || (r_take && rl.pairs == 13'd1));
    always_ff @(posedge clk) begin
        if (!aresetn || stop) begin r_act <= 1'b0; lq_r <= '0; end
        else begin
            if (r_take) begin r_first <= 1'b0; rl.x <= rl.x + 1'b1; rl.pairs <= rl.pairs - 13'd1; if (STRIP != 0 && r_edge) rl.slot <= slot_add(rl.slot, rl.two ? 4'd2 : 4'd1); if (rl.pairs == 13'd1) r_act <= 1'b0; end
            if (lq_pop) begin rl <= lq[lq_r[0]]; lq_r <= lq_r + 2'd1; r_act <= 1'b1; r_first <= 1'b1; end
        end
        free <= (aresetn && r_take && rl.pairs == 13'd1) ? rl.free : 3'd0;
        t_v[0] <= r_take && aresetn; t_last[0] <= (rl.pairs == 13'd1); t_nv[0] <= rl.nv; t_skip[0] <= r_first ? rl.skip : 3'd0;
        for (int i = 1; i < RLAT; i++) begin t_v[i] <= t_v[i-1] && aresetn; t_last[i] <= t_last[i-1]; t_nv[i] <= t_nv[i-1]; t_skip[i] <= t_skip[i-1]; end
    end

    // ================================================================ packer
    logic [8*PW+7:0] pf [PFN];                                // {samples to drop, last pair of its line, its samples if so, the pair}
    logic [8*PW+7:0] hd;
    logic [2:0]     h_skip;                                  // samples of the pair already written: packed, a strip's first pair only (asm_n is 0)
    logic [5:0]     h_at;                                    // the pair's place, counted from seven samples before ext's first; those seven are dropped
    logic [3:0]     h_n;                                     // samples it brings
    logic           h_last;
    logic [3:0]     h_nv;
    logic [8*PW-1:0] h_p;                                    // the pair: sample s at PW s
    assign hd = pf[pf_r[PFA-1:0]]; assign h_last = hd[8*PW+4]; assign h_nv = h_last ? hd[8*PW +: 4] : 4'd8; assign h_p = hd[8*PW-1:0];
    logic [511:0]   asm, asm_in, bt;                         // the beat being gathered; with the head pair in place; the finished one
    logic [5:0]     asm_n;                                   // samples in it (packed), or pairs
    logic [69:0]    tl;                                      // packed: up to 7 samples past a line's last full beat, a beat of their own
    logic           tl_v;
    logic [79:0]    pair10;
    logic [589:0]   ext;                                     // packed: the samples held and the pair's behind them, up to 58
    logic           full, p_take, b_push, b_pop, b_room;
    logic [6:0]     bt_n;                                    // bytes of the beat
    logic [BCW-1:0] bq_n;                                    // beats in the sender's buffer
    assign h_skip = (PK10 != 0 && STRIP != 0
`ifndef SYNTHESIS
        && fault != 4                                        // 4: a strip's first samples are written again
`endif
        ) ? hd[8*PW+5 +: 3] : 3'd0;
    assign h_at = (h_skip != 3'd0) ? {3'd0, ~h_skip} : asm_n + 6'd7; assign h_n = h_nv - {1'b0, h_skip};
    always_comb begin
        for (int s = 0; s < 8; s++)
            pair10[10 * s +: 10] = (4'(s) >= h_nv) ? 10'd0 : 10'(h_p[PW * s +: PW]);
        ext = 590'(asm[509:0]) | 590'((660'(pair10) << (10 * 32'(h_at))) >> 70);
        asm_in = asm;
        if (pk) asm_in = {2'b00, ext[509:0]};
        else if (fmt16) for (int s = 0; s < 8; s++) asm_in[128 * asm_n[1:0] + 16 * s +: 16] = 16'(h_p[PW * s +: PW]);
        else            for (int s = 0; s < 8; s++) asm_in[64 * asm_n[2:0] + 8 * s +: 8] = h_p[PW * s +: 8];
        full = h_last || (pk ? asm_n >= 6'd43 : asm_n == (fmt16 ? 6'd3 : 6'd7));
        bt = tl_v ? 512'(tl) : asm_in;
        bt_n = (pk || tl_v) ? 7'd64 : fmt16 ? {1'b0, asm_n[1:0], 4'd0} + 7'({h_nv, 1'b0}) : {1'b0, asm_n[2:0], 3'd0} + 7'(h_nv);
    end
    assign b_room = (32'(bq_n) < BUFN) || b_pop;
    assign p_take = (pf_cnt != '0) && !(full && (tl_v || !b_room));
    assign b_push = b_room && (tl_v || (p_take && full));
    always_ff @(posedge clk) begin
        if (!aresetn || stop) begin pf_w <= '0; pf_r <= '0; asm <= '0; asm_n <= '0; tl_v <= 1'b0; end
        else begin
            if (t_v[RLAT-1]) begin pf[pf_w[PFA-1:0]] <= {t_skip[RLAT-1], t_last[RLAT-1], t_nv[RLAT-1], rd_data}; pf_w <= pf_w + 1'b1; end
            if (tl_v && b_room) tl_v <= 1'b0;
            if (p_take) begin
                pf_r <= pf_r + 1'b1;
                if (!full) begin asm <= asm_in; asm_n <= asm_n + (pk ? 6'(h_n) : 6'd1); end
                else begin
                    asm <= '0; asm_n <= '0;
                    if (pk && !h_last) begin asm <= 512'(ext[589:510]); asm_n <= asm_n - 6'd43; end
                    if (pk && h_last && 32'(asm_n) + 32'(h_n) > 51) begin tl <= ext[579:510]; tl_v <= 1'b1; end
                end
            end
        end
    end

    // ================================================================ sender
    logic [518:0]   bq [BUFN];                               // {bytes, beat}
    logic [BIW-1:0] bq_w, bq_r;
    logic           s_act, aw_go, aw_last, aw_hs;
    logic [1:0]     aw_dn, dn_r, dn_n;                       // done pulses owed; with this clock's answer
    sline_t         sl;                                      // the line whose addresses go out: addr and beats count along
    logic [6:0]     s_len, s_need;                           // the next burst: up to its 4 KB page's end
    logic [7:0]     owed;                                    // beats of the bursts asked for that are still in the buffer or behind it
    logic [6:0]     nq [4];                                  // lengths (less one) of the bursts put on AW, taken or not, their beats still to be sent
    logic [2:0]     nq_w, nq_r;
    logic           w_act, w_go, w_next;
    logic [6:0]     w_left;                                  // beats after this one
    logic           b_last [OUTN];                           // a burst unanswered is its row's (strip's) last
    logic [1:0]     b_dn [OUTN];                             // and with it so many rows of the picture are in DRAM
    logic [OUTA:0]  b_w, b_r, b_out;
    assign b_out = b_w - b_r;
    assign bready = (b_out != '0);
    assign row_in = bvalid && bready && b_last[b_r[OUTA-1:0]] && !stop;
    assign dn_n = dn_r + (row_in ? b_dn[b_r[OUTA-1:0]] : tok_in ? 2'd1 : 2'd0);
    assign s_len = (32'(sl.beats) < 32'd64 - 32'(sl.addr[11:6])) ? 7'(sl.beats) : 7'd64 - 7'(sl.addr[11:6]);
    assign s_need = (32'(s_len) < GROUP) ? s_len : 7'(GROUP);
    assign aw_hs = awvalid && awready;
    assign aw_go = s_act && !stop && sl.beats != '0 && (!awvalid || awready) && (32'(bq_n) >= 32'(owed) + 32'(s_need))
                   && (32'(b_out) + 32'(awvalid) < OUTN) && (32'({nq_w - nq_r}) < 4);
    assign tok_in = s_act && !stop && sl.beats == '0 && !awvalid && b_out == '0;
    assign aq_pop = (aq_w != aq_r) && !stop && (!s_act || tok_in || (aw_go && sl.beats == 16'(s_len)));
    assign w_go   = w_act && (!wvalid || wready) && (stop || bq_n != '0);
    assign b_pop  = w_go && !stop;
    assign w_next = (nq_w != nq_r) && (!w_act || (w_go && w_left == '0));
    assign idle   = !awvalid && !wvalid && !w_act && nq_w == nq_r && b_out == '0 && t_v == '0;
    assign busy = (rows_out != '0) || dn_r != '0 || quit_q;
    assign pending = busy || !fq_empty;
    always_ff @(posedge clk) begin
        done <= 1'b0; strip_done <= aresetn && (STRIP != 0) && row_in;
`ifndef SYNTHESIS
        if (fault == 5) strip_done <= aresetn && (STRIP != 0) && aw_hs && aw_last;      // 5: a strip in DRAM when its last address is taken
`endif
        if (!aresetn) begin
            quit_q <= 1'b0; s_act <= 1'b0; aq_r <= '0; awvalid <= 1'b0; awaddr <= '0; awlen <= '0; aw_last <= 1'b0; owed <= '0;
            nq_w <= '0; nq_r <= '0; w_act <= 1'b0; w_left <= '0; wvalid <= 1'b0; wdata <= '0; wstrb <= '0; wlast <= 1'b0;
            b_w <= '0; b_r <= '0; bq_w <= '0; bq_r <= '0; bq_n <= '0; err <= 1'b0; beats <= '0; rows <= '0; dn_r <= '0; aw_dn <= '0;
        end else begin
            quit_q <= stop && !idle;
            // ---- the beat buffer
            if (b_push) begin bq[bq_w] <= {bt_n, bt}; bq_w <= (32'(bq_w) == BUFN - 1) ? '0 : bq_w + 1'b1; end
            if (b_pop) bq_r <= (32'(bq_r) == BUFN - 1) ? '0 : bq_r + 1'b1;
            bq_n <= bq_n + BCW'(b_push) - BCW'(b_pop);
            // ---- addresses
            if (aw_hs) awvalid <= 1'b0;
            if (aw_go) begin
                awvalid <= 1'b1; awaddr <= sl.addr; awlen <= 8'(s_len - 7'd1); aw_last <= sl.last && sl.beats == 16'(s_len); aw_dn <= sl.dn;
                sl.addr <= sl.addr + {27'd0, s_len, 6'd0}; sl.beats <= sl.beats - 16'(s_len);
                if (sl.beats == 16'(s_len)) s_act <= 1'b0;
                nq[nq_w[1:0]] <= s_len - 7'd1; nq_w <= nq_w + 3'd1;
            end
            if (tok_in) s_act <= 1'b0;
            if (aq_pop) begin sl <= aq[aq_r[1:0]]; aq_r <= aq_r + 3'd1; s_act <= 1'b1; end
            owed <= owed + (aw_go ? 8'(s_len) : 8'd0) - 8'(b_pop);
            if (aw_hs) begin b_last[b_w[OUTA-1:0]] <= aw_last; b_dn[b_w[OUTA-1:0]] <= aw_dn; b_w <= b_w + 1'b1; end
            // ---- beats
            if (wvalid && wready) begin wvalid <= 1'b0; beats <= beats + 32'd1; end
            if (w_go) begin
                wvalid <= 1'b1; wlast <= (w_left == '0); w_left <= w_left - 7'd1;
                wdata <= bq[bq_r][511:0]; wstrb <= stop ? '0 : 64'((65'd1 << bq[bq_r][518:512]) - 65'd1);
                if (w_left == '0) w_act <= 1'b0;
            end
            if (w_next) begin w_act <= 1'b1; w_left <= nq[nq_r[1:0]]; nq_r <= nq_r + 3'd1; end
            // ---- answers
            if (frame_start) begin err <= 1'b0; beats <= '0; rows <= '0; end
            if (bvalid && bready) begin
                b_r <= b_r + 1'b1;
                if (berr && !stop) err <= 1'b1;
            end
            if (dn_n != '0 && !stop) begin done <= 1'b1; rows <= rows + 8'd1; dn_r <= dn_n - 2'd1; end
            if (stop) begin dn_r <= '0; s_act <= 1'b0; aq_r <= '0; owed <= '0; bq_w <= '0; bq_r <= '0; bq_n <= '0; end
        end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (aresetn && !stop && ws == W_LINE && STRIP != 0 && (w_beats == '0 || w_beats[15] || w_pairs == '0 || w_pairs[12]))
        $fatal(1, "pic_flush: strip %0d of plane %0d has %0d beats and %0d pairs", w_k, wp, $signed(w_beats), $signed(w_pairs));
    logic started;                                           // a frame has started since the reset
    always_ff @(posedge clk) started <= aresetn && (started || frame_start);
    always_ff @(posedge clk) if (aresetn) begin
        if (!frame_start && row_final && !started) $fatal(1, "pic_flush: a row is final before the frame has started");
        if (row_final && en && plane_n[0]) $fatal(1, "pic_flush: %0d planes: a picture has one or three", 32'(plane_n) + 1);
        if (row_final && 32'({fq_w - fq_r}) == QN) $fatal(1, "pic_flush: a released row found the queue full and is lost");
        if (STRIP != 0 && ws == W_END) $fatal(1, "pic_flush: a band without a line of plane %0d", wp);
        if (row_in && rows_out == '0) $fatal(1, "pic_flush: a row done that was never begun");
        if (!stop && ((t_v[RLAT-1] && 32'(pf_cnt) == PFN && !p_take) || (b_push && 32'(bq_n) == BUFN && !b_pop))) $fatal(1, "pic_flush: a queue ran over");
        if (!stop && ws == W_IDLE && rows_out == '0 && (bq_n != '0 || pf_cnt != '0 || tl_v || asm_n != '0 || r_act || s_act || owed != '0))
            $fatal(1, "pic_flush: something left over after the last row");
    end
`endif
endmodule
`default_nettype wire
