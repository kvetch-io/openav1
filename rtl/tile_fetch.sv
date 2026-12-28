// tile_fetch.sv: the tiles' bytes from DRAM into the tile engines (K60-121, docs/tile-bytes.md). The host writes every lane of a tile
// row an address and a length; `start` takes them, and from then on this reads ahead, a 64-byte line at a time, into BUFW 8-byte
// words a lane, and hands each lane its bytes one by one. in_eos: the lane has given its last byte.
//   The registers (w_word 0: address 31:0, 1: address 39:32, 2: length) are the counters themselves: a start uses them up, and what
//     the host wrote cannot be read back. Each row needs all three of each of its lanes anew. A write while a row runs is not
//     taken; a lane without its three writes since the last start gets no bytes. Either is err_reg for a clock.
//   What is read: the 8-byte beats that hold a byte of the range, each once and in order; nothing else.
//   A length of 64 MB or more, or a range past the 40-bit address: nothing is read, the lane ends at once, err_reg for a clock.
//   A read answered with an error: the lane ends with the last word before it (whole words), err_rd for a clock.
//   row_done (the row's tiles are decoded) ends all of it: no more bytes, no more reads, the registers may be written. Reads under
//     way at that moment are thrown away when they come, after the next start too.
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
    input  logic                w_en,                        // a register write of the host
    input  logic [((NL > 1) ? $clog2(NL) : 1)-1:0] w_lane,
    input  logic [1:0]          w_word,
    input  logic [31:0]         w_data,
    input  logic                start,                       // one clock
    input  logic [NL-1:0]       lane_en,                     // the lanes that have a tile: read in the NL clocks after start
    input  logic                row_done,                    // one clock
    input  logic                win_on,                      // the address window (dec_host's registers): a tile with its first or last byte
    input  logic [27:0]         win_lo,                      // outside the 4 KB pages win_lo .. win_hi is refused; steady while reg_ok is 0
    input  logic [27:0]         win_hi,
    output logic                reg_ok,                      // no row runs: registers may be written
    output logic                owed,
    output logic                err_reg,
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
    logic [36:0]     nxt   [NL];                             // the next beat to ask for; before the start address 39:3
    logic [2:0]      first_i [NL];                           // the tile's first byte in its first word: address 2:0
    logic [26:0]     cnt   [NL];                             // {beats not asked for yet, the tile's last byte in its last word}; before
                                                             // the start {64 MB or more, length 25:0}
    logic [2:0]      got   [NL];                             // the registers written since the last start
    logic [BW:0]     ap [NL], wp [NL], rp [NL];              // words asked for, written, taken out: ap >= wp >= rp
    logic [NL-1:0]   armed, dead;                            // its tile is known; an error ended it
    logic [NL-1:0]   ow_v;                                   // the word being handed out
    logic [63:0]     ow [NL];
    logic [2:0]      ow_i [NL], ow_l [NL];                   // the byte now, the word's last

    // ---- the address side: after a start the lanes one by one, then a burst every three clocks at most
    typedef enum logic [1:0] {S_IDLE, S_ARM, S_PICK, S_CALC} st_t;
    st_t             st;
    logic [LW-1:0]   k;                                      // S_ARM: the lane; S_PICK: the first to be looked at
    logic            w_ok;                                   // no row runs
    assign w_ok = (st == S_IDLE) && !start;
    assign reg_ok = w_ok;
    logic            clr;                                    // the lanes are emptied
    assign clr = start || row_done;
    logic [QW:0]     n_q, stale;                             // bursts not answered to the end; the first so many are a finished row's
    logic            q_full, pop;
    assign q_full = n_q[QW];
    assign owed   = (n_q != '0);

    logic [40:0]     a_end;                                  // one past the last byte
    logic            a_bad, a_none, a_out;
    logic [26:0]     a_span;                                 // bytes from the first beat's first byte on
    assign a_end  = {1'b0, nxt[k], first_i[k]} + {15'd0, cnt[k][25:0]};
    assign a_out  = win_on && (cnt[k][25:0] != 26'd0) && ((nxt[k][36:9] < win_lo) || (a_end > {29'(win_hi) + 29'd1, 12'd0}));   // whole pages: the beats' other bytes are inside too
    assign a_bad  = (got[k] != 3'b111) || cnt[k][26] || (a_end > 41'h100_0000_0000) || a_out;
    assign a_none = !lane_en[k] || a_bad || (cnt[k][25:0] == 26'd0);
    assign a_span = {1'b0, cnt[k][25:0]} + {24'd0, first_i[k]} + 27'd7;

    logic [NL-1:0]   want;                                   // room for a line, and beats left
    always_comb for (int l = 0; l < NL; l++)
        want[l] = armed[l] && !dead[l] && (cnt[l][26:3] != '0) && ((BW+1)'(ap[l] - rp[l]) <= (BW+1)'(BUFW - 8));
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
        if (cnt[c_l][26:3] < 24'(c_n)) c_n = cnt[c_l][6:3];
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
        err_reg <= 1'b0; err_rd <= 1'b0;
        if (rst) begin
            st <= S_IDLE; k <= '0; n_q <= '0; stale <= '0; q_w <= '0; q_r <= '0; arvalid <= 1'b0; armed <= '0; dead <= '0;
            for (int l = 0; l < NL; l++) begin ap[l] <= '0; wp[l] <= '0; got[l] <= '0; end
        end else begin
            if (arready) arvalid <= 1'b0;
            if (w_en && w_ok) begin
                case (w_word)
                    2'd0:    begin nxt[w_lane][28:0] <= w_data[31:3]; first_i[w_lane] <= w_data[2:0]; got[w_lane][0] <= 1'b1; end
                    2'd1:    begin nxt[w_lane][36:29] <= w_data[7:0]; got[w_lane][1] <= 1'b1; end
                    2'd2:    begin cnt[w_lane] <= {|w_data[31:26], w_data[25:0]}; got[w_lane][2] <= 1'b1; end
                    default: ;
                endcase
            end
            if (w_en && !w_ok) err_reg <= 1'b1;
            n_q <= n_q - (QW+1)'(pop);
            if (pop) q_r <= q_r + 1'b1;
            if (pop && stale != '0) stale <= stale - 1'b1;
            if (d_we) wp[d_l] <= wp[d_l] + 1'b1;
            if (d_ok && rresp[1]) begin dead[d_l] <= 1'b1; err_rd <= 1'b1; end
            if (clr) begin
                st <= start ? S_ARM : S_IDLE; k <= '0; armed <= '0; dead <= '0; err_rd <= 1'b0;
                stale <= n_q - (QW+1)'(pop);
                for (int l = 0; l < NL; l++) begin ap[l] <= '0; wp[l] <= '0; end
                if (!start || st != S_IDLE) for (int l = 0; l < NL; l++) got[l] <= '0;
            end else case (st)
                S_ARM: begin
                    cnt[k] <= {a_none ? 24'd0 : a_span[26:3], first_i[k] + cnt[k][2:0] - 3'd1}; got[k] <= '0;
                    armed[k] <= lane_en[k]; if (lane_en[k] && a_bad) err_reg <= 1'b1;
                    k <= (32'(k) == NL - 1) ? '0 : k + 1'b1;
                    if (32'(k) == NL - 1) st <= S_PICK;
                end
                S_PICK: if (p_any && !q_full && (!arvalid || arready)) begin c_l <= p_l; st <= S_CALC; end
                S_CALC: begin
                    arvalid <= 1'b1; araddr <= {nxt[c_l], 3'd0}; arlen <= 8'(c_n) - 8'd1;
                    nxt[c_l] <= nxt[c_l] + 37'(c_n); cnt[c_l][26:3] <= cnt[c_l][26:3] - 24'(c_n); ap[c_l] <= ap[c_l] + (BW+1)'(c_n);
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
        if (rst || clr) begin
            m_rv <= 1'b0; ow_v <= '0; first <= '1;
            for (int l = 0; l < NL; l++) rp[l] <= '0;
        end else begin
            m_rv <= m_re; m_lq <= m_l;
            m_i <= first[m_l] ? first_i[m_l] : 3'd0;
            m_e <= (cnt[m_l][26:3] == '0 && (BW+1)'(rp[m_l] + 1'b1) == ap[m_l]) ? cnt[m_l][2:0] : 3'd7;   // the tile's last word ends early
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
        in_eos[l] = armed[l] && !ow_v[l] && !(m_rv && 32'(m_lq) == l) && (rp[l] == wp[l]) && (dead[l] || (cnt[l][26:3] == '0 && wp[l] == ap[l]));
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst) begin
        if (rvalid && n_q == '0) $fatal(1, "tile_fetch: a beat nobody asked for");
        for (int l = 0; l < NL; l++) if ((BW+1)'(ap[l] - rp[l]) > (BW+1)'(BUFW)) $fatal(1, "tile_fetch: lane %0d asked for more than it has room for", l);
    end
`endif
endmodule
