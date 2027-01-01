// Reference cache (K60-281): a read-only cache of 64-byte lines between a reference fetch (ref_fetch) and its AXI read port, so that
// a memory shared with others is enough for 4K. Rows of neighbouring blocks overlap: on the 4K frames measured 50 to 60 % of the beats hit.
//
// It hides the memory's latency and keeps the order. A burst is split into lines, one look-up a clock, in the order asked. A miss takes its
// way at the look-up and asks the memory; {hit, set, way} goes into the order queue. At the queue's head a hit reads the lines' memory; a miss
// takes the next beat of the memory (one ID, answers in order), hands it on and writes it into its way. All accesses to the lines happen in
// queue order, so a line asked again while it is on its way, or a way given to another line while hits on the old one wait, needs no check:
// the write comes before the reads that want it and after the reads of the line before. It also makes the lines a single-port memory.
//
// Stale data. Memory under a line may change only between frames: a frame writes its picture into a buffer that no reference
// uses, and block copy reads rows of it only after their flush was answered. So `clear` at every frame start (and rst) forgets
// all lines, and no line is fetched that nobody asked for: it might not be written yet. tb/ref_cache_shadow.sv compares every hit with memory.
//
// A failed beat (rresp not OKAY) is handed on as it is and from then on the cache is `sick`: every line is forgotten, nothing hits until the
// next clear, and hits already in the queue (they may be on the failed line) answer SLVERR. The frame is lost by then anyway: mem_err holds.
//
// The set has two forms, since no one fold of the address was good at every distance between a picture's rows (docs/ref-cache.md). fold = 0, for the
// strides the host chooses (64 modulo 256, STRIDE_ROT): the line address as it is, so that a block's rows spread over the sets, with the bits above a
// megabyte folded in. fold = 1, for strides that are multiples of 512 bytes, where the low bits repeat after a few rows: the bits above them folded in
// as well. `clear` and rst take fold over: it must hold while lines are valid, or two lines of one tag meet in a set. In either form the tag and
// the set give the line back (its low bits come from the set by XOR, highest first), so the tag needs none of the bits below it.
module ref_cache #(
    parameter int KB = 16,
    parameter int WAYS = 4,
    parameter int QD = 6                                     // log2 of the lines between look-up and delivery; below 7: axi_rd_guard counts 127
) (
    input  logic         clk,
    input  logic         rst,
    input  logic         clear,                              // a frame starts: forget every line. Nothing is on its way then
    input  logic         fold,                               // the rows of this frame's pictures are a multiple of 512 bytes apart: taken at clear and rst
    // the reference fetch: takes every beat
    input  logic [39:0]  s_araddr,
    input  logic [7:0]   s_arlen,
    input  logic         s_arvalid,
    output logic         s_arready,
    output logic [511:0] s_rdata,
    output logic [1:0]   s_rresp,
    output logic         s_rlast,
    output logic         s_rvalid,
    // the memory: bursts of one beat
    output logic [39:0]  m_araddr,
    output logic [7:0]   m_arlen,
    output logic         m_arvalid,
    input  logic         m_arready,
    input  logic [511:0] m_rdata,
    input  logic [1:0]   m_rresp,
    input  logic         m_rvalid,
    output logic         m_rready
);
    localparam int SB = $clog2(KB * 16 / WAYS);              // log2 of the sets
    localparam int LW = 34;                                  // a line's address
    localparam int TW = LW - SB, WB = $clog2(WAYS);
    initial if (KB * 16 != WAYS << SB || WAYS != 1 << WB || WAYS < 2 || SB > 14 || QD > 6) $error("ref_cache: KB %0d, WAYS %0d, QD %0d", KB, WAYS, QD);
    typedef logic [LW-1:0] line_t;
    logic fold_q;
    always_ff @(posedge clk) if (rst || clear) fold_q <= fold;
    function automatic logic [SB-1:0] set_of(input line_t l, input logic f);
        return l[SB-1:0] ^ (f ? SB'(l >> 5) ^ SB'(l >> (2 * SB)) ^ SB'(l >> (3 * SB)) ^ SB'(l >> (4 * SB)) : SB'(l >> 14) ^ SB'(l >> (14 + SB)) ^ SB'(l >> (14 + 2 * SB)));
    endfunction

    // ---------------------------------------------------------------- bursts into lines
    logic        b_v, go0, stop;                             // stop: the order queue or the queue of misses is nearly full
    line_t       b_line;
    logic [7:0]  b_left;
    assign go0 = b_v && !stop;
    assign s_arready = !b_v || (go0 && b_left == 8'd0);
    always_ff @(posedge clk) begin
        if (rst) b_v <= 1'b0; else if (s_arready) b_v <= s_arvalid;
        if (s_arready) begin b_line <= s_araddr[39:6]; b_left <= s_arlen; end
        else if (go0) begin b_line <= b_line + 1'b1; b_left <= b_left - 8'd1; end
    end

    // ---------------------------------------------------------------- 0: read the set's tags
    logic               v1, last1;
    line_t              l1;
    logic [SB-1:0]      s0, s1;
    logic               tw_en;                               // the write of the miss before
    logic [SB-1:0]      tw_set;
    logic [WAYS*TW-1:0] tw_d, t_q, t1, byp_d;
    logic               byp;
    (* ram_style = "distributed" *) logic [WAYS*TW-1:0] tmem [1 << SB];
    assign s0 = set_of(b_line, fold_q);
    always_ff @(posedge clk) begin
        if (tw_en) tmem[tw_set] <= tw_d;
        if (go0) begin
            t_q <= tmem[s0]; byp <= tw_en && tw_set == s0; byp_d <= tw_d;
`ifndef SYNTHESIS
            if (px_pkg::sram_clash(tw_en && tw_set == s0)) t_q <= ~tmem[s0];
`endif
            l1 <= b_line; s1 <= s0; last1 <= b_left == 8'd0;
        end
        v1 <= !rst && go0;
    end

    // ---------------------------------------------------------------- 1: compare, choose the way
    // t1 with the two writes the read has not seen: the one in this clock (tw_*) and the one in the read's own clock (byp)
    logic [(1<<SB)-1:0][WAYS-1:0] val;
    logic [(1<<SB)-1:0][WAYS-2:0] plru;                      // a tree a set: node n's bit is n - 1, it names the half to replace next
    logic [WAYS-1:0] hv, vv;
    logic            hit, sick, bad;
    logic [WB-1:0]   hw, vw, uw;                             // the way hit, the way to replace, the one of the two that is used
    logic [WAYS-2:0] pt, pn;
    assign t1 = (tw_en && tw_set == s1) ? tw_d : byp ? byp_d : t_q;
    assign vv = val[s1];
    assign pt = plru[s1];
    always_comb begin
        for (int w = 0; w < WAYS; w++) hv[w] = vv[w] && t1[w*TW +: TW] == l1[LW-1:SB];
        hit = |hv;
        hw = '0;
        for (int w = 0; w < WAYS; w++) if (hv[w]) hw = hw | WB'(w);
    end
    always_comb begin
        automatic int n = 1;
        for (int b = 0; b < WB; b++) n = 2 * n + int'(pt[n-1]);
        vw = WB'(n - WAYS);
        for (int w = WAYS - 1; w >= 0; w--) if (!vv[w]) vw = WB'(w);      // an empty way first
    end
    assign uw = hit ? hw : vw;
    always_comb begin
        automatic int n = int'(uw) + WAYS;
        pn = pt;
        for (int b = 0; b < WB; b++) begin pn[(n >> 1) - 1] = !n[0]; n = n >> 1; end
    end

    // ---------------------------------------------------------------- 2: a miss writes its tag and asks the memory
    logic          v2, h2, last2;
    logic [WB-1:0] w2;
    logic [SB-1:0] s2;
    line_t         l2;
    always_ff @(posedge clk) begin
        v2 <= !rst && v1; h2 <= hit; last2 <= last1; w2 <= uw; s2 <= s1; l2 <= l1;
        tw_en <= !rst && v1 && !hit; tw_set <= s1; tw_d <= t1; tw_d[32'(vw)*TW +: TW] <= l1[LW-1:SB];
        if (rst || clear || bad || sick) val <= '0; else if (v1 && !hit) val[s1][vw] <= 1'b1;
        if (rst) plru <= '0; else if (v1) plru[s1] <= pn;
    end
    line_t      mq [8];                                      // misses the memory has not taken
    logic [3:0] mw, mr, mn;
    assign mn = mw - mr;
    always_ff @(posedge clk) begin
        if (rst) begin mw <= '0; mr <= '0; end
        else begin
            if (v2 && !h2) mw <= mw + 1'b1;
            if (m_arvalid && m_arready) mr <= mr + 1'b1;
        end
        if (v2 && !h2) mq[mw[2:0]] <= l2;
    end
    assign m_arvalid = mn != '0;
    assign m_araddr = {mq[mr[2:0]], 6'd0};
    assign m_arlen = 8'd0;

    // ---------------------------------------------------------------- the order queue, its head in a register
    typedef struct packed {logic hit, last; logic [SB+WB-1:0] a;} ent_t;
    ent_t        oq [1 << QD];
    ent_t        hd;
    logic        hd_v, pop;
    logic [QD:0] ow, orr, on;
    assign on = ow - orr;
    always_ff @(posedge clk) begin
        if (rst) begin ow <= '0; orr <= '0; hd_v <= 1'b0; stop <= 1'b0; end
        else begin
            if (v2) ow <= ow + 1'b1;
            if (!hd_v || pop) begin hd_v <= on != '0; if (on != '0) orr <= orr + 1'b1; end
            // up to three look-ups that are in neither count yet still come: 59 + 3 and 4 + 3 fit
            stop <= on > (QD+1)'((1 << QD) - 6) || mn > 4'd3;
        end
        if (v2) oq[ow[QD-1:0]] <= '{hit: h2, last: last2, a: {s2, w2}};
        if (!hd_v || pop) hd <= oq[orr[QD-1:0]];
    end

    // ---------------------------------------------------------------- delivery: one access to the lines a clock
    logic [511:0] dmem [1 << (SB + WB)];
    logic [511:0] d_q, p_q;
    logic         d_hit;
    assign m_rready = hd_v && !hd.hit;
    assign pop = hd_v && (hd.hit || m_rvalid);
    assign bad = m_rready && m_rvalid && m_rresp != 2'b00;
    always_ff @(posedge clk) begin
        if (pop) begin if (hd.hit) d_q <= dmem[hd.a]; else dmem[hd.a] <= m_rdata; end
        if (m_rready && m_rvalid) p_q <= m_rdata;
        d_hit <= hd.hit; s_rlast <= hd.last;
        s_rresp <= !hd.hit ? m_rresp : sick ? 2'b10 : 2'b00;
        s_rvalid <= !rst && pop;
        if (rst || clear) sick <= 1'b0; else if (bad) sick <= 1'b1;
    end
    assign s_rdata = d_hit ? d_q : p_q;

`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst) begin
        if (clear && (b_v || v1 || v2 || on != '0 || hd_v)) $fatal(1, "ref_cache: a frame starts with reads on their way");
        if (v2 && on[QD]) $fatal(1, "ref_cache: the order queue is full");
        if (v2 && !h2 && mn[3]) $fatal(1, "ref_cache: the queue of misses is full");
        if (v1 && $countones(hv) > 1) $fatal(1, "ref_cache: a line in two ways");
        if (m_rvalid && on == '0 && !hd_v && !v2 && mn == '0) $fatal(1, "ref_cache: a beat nobody asked for");
    end
`endif
endmodule
