// tile_fetch.sv: the tiles' bytes from DRAM into the tile engines (K60-121, docs/tile-bytes.md). The host gives every lane of a tile
// row an address and a length; `start` takes them, and from then on this reads ahead, a 64-byte line at a time, into BUFW 8-byte
// words a lane, and hands each lane its bytes one by one. in_eos: the lane has given its last byte.
//   What is read: the 8-byte beats that hold a byte of the range, each once and in order; nothing else.
//   A length of 64 MB or more, or a range past the 40-bit address: nothing is read, the lane ends at once, err_len for a clock.
//   A read answered with an error: the lane ends with the last word before it (whole words), err_rd for a clock.
//   A start while reads of the row before are under way: their beats are thrown away. A tile that needed fewer bytes than it has
//     needs nothing special: `row_done` (the row's tiles are decoded) ends the reading ahead.
//   owed: beats may still come. With the row done and owed low this reads nothing more until the next start: the host may have its
//     buffer back. After `rst` nobody here waits for an answer any more: axi_rd_guard behind this module has the count then.
//   No byte is given in the first 8 clocks from start on: the engine clears its arithmetic decoder in the second (tile_syntax T_IDLE).
// The bus takes a burst whenever there is room for all of it, so rready is always 1.
module tile_fetch #(
    parameter int NL = 8,                                    // lanes (dec_host TE x TPE)
    parameter int BUFW = 32                                  // 8-byte words a lane: a power of two, 16 or more
) (
    input  logic                clk,
    input  logic                rst,
    input  logic                start,                       // one clock; the four below are read in the NL clocks after it
    input  logic [NL-1:0]       lane_en,                     // the lanes that have a tile
    input  logic [NL-1:0][39:0] t_addr,                      // any byte
    input  logic [NL-1:0][31:0] t_len,                       // bytes, 0 too
    input  logic                row_done,                    // one clock
    output logic                owed,
    output logic                err_len,
    output logic                err_rd,
    // the lanes
    output logic [NL*8-1:0]     in_data,
    output logic [NL-1:0]       in_valid,
    input  logic [NL-1:0]       in_ready,
    output logic [NL-1:0]       in_eos,
    // the read port: 8-byte beats, INCR bursts inside a 64-byte line, one ID
    output logic [39:0]         araddr,
    output logic [7:0]          arlen,
    output logic                arvalid,
    input  logic                arready,
    input  logic [63:0]         rdata,
    input  logic [1:0]          rresp,
    input  logic                rlast,
    input  logic                rvalid
);
    localparam int BW = $clog2(BUFW);
    localparam int LW = (NL > 1) ? $clog2(NL) : 1;
    localparam int QW = $clog2(NL * BUFW / 8);               // bursts under way: a buffer's worth of whole lines (when full, the next one waits)
    initial if (BUFW < 16 || (1 << BW) != BUFW) $fatal(1, "tile_fetch: BUFW = %0d", BUFW);

    // ---- a lane
    logic [36:0]     nxt   [NL];                             // the next beat to ask for
    logic [23:0]     left  [NL];                             // beats not asked for yet
    logic [2:0]      first_i [NL], last_i [NL];              // the tile's first byte in its first word, its last in its last
    logic [BW:0]     ap [NL], wp [NL], rp [NL];              // words asked for, written, taken out: ap >= wp >= rp
    logic [NL-1:0]   armed, dead;                            // its tile is known; an error ended it
    logic [NL-1:0]   ow_v;                                   // the word being handed out
    logic [63:0]     ow [NL];
    logic [2:0]      ow_i [NL], ow_l [NL];                   // the byte now, the word's last

    // ---- the address side: after a start the lanes one by one, then a burst every three clocks at most
    typedef enum logic [1:0] {S_IDLE, S_ARM, S_PICK, S_CALC} st_t;
    st_t             st;
    logic [LW-1:0]   k;                                      // S_ARM: the lane; S_PICK: the first to be looked at
    logic            halt;
    logic [QW:0]     n_q, stale;                             // bursts not answered to the end; the first so many are an old row's
    logic            q_full, pop;
    assign q_full = n_q[QW];
    assign owed   = (n_q != '0);

    logic [40:0]     a_end;                                  // one past the last byte
    logic            a_bad, a_none;
    logic [26:0]     a_span;                                 // bytes from the first beat's first byte on
    assign a_end  = {1'b0, t_addr[k]} + {9'd0, t_len[k]};
    assign a_bad  = (t_len[k][31:26] != 6'd0) || (a_end > 41'h100_0000_0000);
    assign a_none = !lane_en[k] || a_bad || (t_len[k] == 32'd0);
    assign a_span = {1'b0, t_len[k][25:0]} + {24'd0, t_addr[k][2:0]} + 27'd7;

    logic [NL-1:0]   want;                                   // room for a line, and beats left
    always_comb for (int l = 0; l < NL; l++)
        want[l] = armed[l] && !dead[l] && (left[l] != '0) && ((BW+1)'(ap[l] - rp[l]) <= (BW+1)'(BUFW - 8));
    logic            p_any;
    logic [LW-1:0]   p_l;
    always_comb begin
        p_any = 1'b0; p_l = k;
        for (int i = NL - 1; i >= 0; i--) begin
            automatic int j = (32'(k) + i) % NL;
            if (want[j]) begin p_any = 1'b1; p_l = LW'(j); end
        end
    end
    logic [LW-1:0]   c_l;                                    // S_CALC: the lane picked
    logic [3:0]      c_n;                                    // the beats: to the line's end or the tile's
    always_comb begin
        c_n = 4'd8 - {1'b0, nxt[c_l][2:0]};
        if (left[c_l] < 24'(c_n)) c_n = left[c_l][3:0];
    end

    // ---- the lanes of the bursts under way, oldest first
    logic [LW-1:0]   own [1 << QW];
    logic [QW-1:0]   q_w, q_r;
    logic [LW-1:0]   d_l;
    logic            d_ok, d_we;
    assign d_l  = own[q_r];
    assign d_ok = rvalid && (stale == '0) && !dead[d_l];     // a beat of this row for a lane that still wants it
    assign d_we = d_ok && !rresp[1];
    assign pop  = rvalid && rlast;

    always_ff @(posedge clk) begin
        err_len <= 1'b0; err_rd <= 1'b0;
        if (rst) begin
            st <= S_IDLE; k <= '0; halt <= 1'b0; n_q <= '0; stale <= '0; q_w <= '0; q_r <= '0; arvalid <= 1'b0; armed <= '0; dead <= '0;
            for (int l = 0; l < NL; l++) begin ap[l] <= '0; wp[l] <= '0; end
        end else begin
            if (arready) arvalid <= 1'b0;
            if (row_done) halt <= 1'b1;
            n_q <= n_q - (QW+1)'(pop);
            if (pop) q_r <= q_r + 1'b1;
            if (pop && stale != '0) stale <= stale - 1'b1;
            if (d_we) wp[d_l] <= wp[d_l] + 1'b1;
            if (d_ok && rresp[1]) begin dead[d_l] <= 1'b1; err_rd <= 1'b1; end
            if (start) begin
                st <= S_ARM; k <= '0; halt <= 1'b0; armed <= '0; dead <= '0; err_rd <= 1'b0;
                stale <= n_q - (QW+1)'(pop);
                for (int l = 0; l < NL; l++) begin ap[l] <= '0; wp[l] <= '0; end
            end else case (st)
                S_ARM: begin
                    nxt[k] <= t_addr[k][39:3]; left[k] <= a_none ? 24'd0 : a_span[26:3];
                    first_i[k] <= t_addr[k][2:0]; last_i[k] <= t_addr[k][2:0] + t_len[k][2:0] - 3'd1;
                    armed[k] <= lane_en[k]; err_len <= lane_en[k] && a_bad;
                    k <= (32'(k) == NL - 1) ? '0 : k + 1'b1;
                    if (32'(k) == NL - 1) st <= S_PICK;
                end
                S_PICK: if (p_any && !q_full && !halt && !row_done && (!arvalid || arready)) begin c_l <= p_l; st <= S_CALC; end
                S_CALC: begin
                    arvalid <= 1'b1; araddr <= {nxt[c_l], 3'd0}; arlen <= 8'(c_n) - 8'd1;
                    nxt[c_l] <= nxt[c_l] + 37'(c_n); left[c_l] <= left[c_l] - 24'(c_n); ap[c_l] <= ap[c_l] + (BW+1)'(c_n);
                    own[q_w] <= c_l; q_w <= q_w + 1'b1; n_q <= n_q + (QW+1)'(1) - (QW+1)'(pop);
                    k <= (32'(c_l) == NL - 1) ? '0 : c_l + 1'b1;
                    st <= S_PICK;
                end
                default: ;
            endcase
        end
    end

    // ---- the buffer, and a word of it a clock into the lane that has none (or gives its last byte now)
    logic            m_re, m_rv;
    logic [LW-1:0]   m_l, m_lq;
    logic [2:0]      m_i, m_e;                               // the word's first and last byte
    logic [NL-1:0]   need, first;
    logic [63:0]     m_q;
    always_comb begin
        for (int l = 0; l < NL; l++)
            need[l] = (rp[l] != wp[l]) && !(m_rv && 32'(m_lq) == l) && (!ow_v[l] || (in_ready[l] && ow_i[l] == ow_l[l]));
        m_re = |need; m_l = '0;
        for (int l = NL - 1; l >= 0; l--) if (need[l]) m_l = LW'(l);
    end
    sram_1r1w #(.DW(64), .AW(LW + BW)) u_buf (.clk, .we(d_we), .wa({d_l, wp[d_l][BW-1:0]}), .wd(rdata), .re(m_re), .ra({m_l, rp[m_l][BW-1:0]}), .rd(m_q));
    always_ff @(posedge clk) begin
        if (rst || start) begin
            m_rv <= 1'b0; ow_v <= '0; first <= '1;
            for (int l = 0; l < NL; l++) rp[l] <= '0;
        end else begin
            m_rv <= m_re; m_lq <= m_l;
            m_i <= first[m_l] ? first_i[m_l] : 3'd0;
            m_e <= (left[m_l] == '0 && rp[m_l] + 1'b1 == ap[m_l]) ? last_i[m_l] : 3'd7;
            if (m_re) begin rp[m_l] <= rp[m_l] + 1'b1; first[m_l] <= 1'b0; end
            for (int l = 0; l < NL; l++) if (ow_v[l] && in_ready[l]) begin
                ow_i[l] <= ow_i[l] + 1'b1;
                if (ow_i[l] == ow_l[l]) ow_v[l] <= 1'b0;
            end
            if (m_rv) begin ow_v[m_lq] <= 1'b1; ow[m_lq] <= m_q; ow_i[m_lq] <= m_i; ow_l[m_lq] <= m_e; end
        end
    end
    always_comb for (int l = 0; l < NL; l++) begin
        in_valid[l] = ow_v[l];
        in_data[8 * l +: 8] = ow[l][8 * ow_i[l] +: 8];
        in_eos[l] = armed[l] && !ow_v[l] && !(m_rv && 32'(m_lq) == l) && (rp[l] == wp[l]) && (dead[l] || (left[l] == '0 && wp[l] == ap[l]));
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst) begin
        if (rvalid && n_q == '0) $fatal(1, "tile_fetch: a beat nobody asked for");
        for (int l = 0; l < NL; l++) if ((BW+1)'(ap[l] - rp[l]) > (BW+1)'(BUFW)) $fatal(1, "tile_fetch: lane %0d asked for more than it has room for", l);
    end
`endif
endmodule
