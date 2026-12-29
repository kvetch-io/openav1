// openav1 — AV1 arithmetic (symbol) decoder core.
//
// Implements the spec's symbol decoder (AV1 spec section 8.2: init_symbol,
// read_symbol, read_bool via read_symbol, CDF adaptation). Two stages: the cycle a
// request is accepted finds the symbol (range multiply, compare chain) and registers
// it with the two range boundaries; the next cycle renormalises the range / value,
// consumes the stream bits and adapts the CDF. The symbol is on resp_sym one cycle
// after the request, the adapted row (resp_cdf / resp_cnt / resp_rng, with
// resp_wb_valid) two cycles after. No request is accepted during the second stage,
// which costs nothing against the symbol sequencer's own two-cycle rhythm (the next
// request's address depends on this symbol) and halves the timing path of the loop.
// An equiprobable bool (a literal's bit) has no row and no multiplication: half the
// range. It is found, renormalised and its bits taken in the cycle it is accepted, and
// the next request may follow in the next one (K60-286); its resp_rng / resp_wb_valid
// come with resp_valid.
//
// Conventions (chosen to match dav1d, which is spec-equivalent and is our golden trace):
//   * CDFs are stored INVERTED: icdf[i] = 32768 - cdf[i].  The spec itself notes that
//     implementations may prefer this; it removes a subtraction from the hot loop.
//   * req_n is N-1 (the number of symbols minus one), 1..15.
//   * The bit window holds the stream bits INVERTED, so the spec's
//     SymbolValue = (2^15-1) ^ data  is simply the raw window contents, and the
//     zero padding past the end of the tile appears as ones.
//
// CDF storage lives OUTSIDE this module: the requester supplies the CDF row with the
// request and receives the adapted row back with the response. This keeps the core
// small and lets the same block serve an FPGA (CDFs in BRAM) or a tiny chip (CDFs fed
// from off-chip).
//
// TPE = 2 (an engine that takes two tiles in turn, docs/eight-columns.md): the state of the tile that is not being
// decoded (range, value, bit window, end of its bytes) waits in a second set of registers. A pulse of `swap`, given
// between two symbols, exchanges the two sets; with `init` in the same clock the state is saved and a new tile starts.
module msac #(
    parameter int TPE = 1                 // tiles whose state is kept (1 or 2)
) (
    input  logic         clk,
    input  logic         rst,

    // ---- tile byte stream (inverted internally) ----
    input  logic [7:0]   in_data,
    input  logic         in_valid,
    output logic         in_ready,
    input  logic         in_eos,       // hold high once the tile's bytes are exhausted

    // ---- control ----
    input  logic         init,         // pulse: start decoding a new tile
    input  logic         swap,         // pulse (TPE = 2): the other tile's state in, this one's kept
    input  logic         cdf_update_en,// !disable_cdf_update

    // ---- symbol request ----
    input  logic         req_valid,
    output logic         req_ready,
    input  logic [1:0]   req_kind,     // 0 = adaptive symbol, 1 = bool with fixed prob (icdf[0]), 2 = equiprobable bool
    input  logic         req_lit,      // an equiprobable bool, in place of req_valid with req_kind 2: for a requester that decides late. A wire of its own,
                                       // so that a late decision does not run through the range multiply and the compare chain (never with req_valid)
    input  logic [3:0]   req_n,        // N-1
    input  logic [239:0] req_cdf,      // 15 x 16-bit inverted CDF entries, entry k at [16k +: 16]
    input  logic [5:0]   req_cnt,      // adaptation counter (0..32)

    // ---- response: the symbol one cycle after the request is accepted, the adapted row two cycles after ----
    output logic         resp_valid,
    output logic [3:0]   resp_sym,
    output logic         resp_wb_valid,
    output logic [15:0]  resp_rng,     // SymbolRange after renormalisation (matches dav1d's s->rng)
    output logic [239:0] resp_cdf,
    output logic [5:0]   resp_cnt,
    output logic         past_end      // pulse: the tile took a 15th bit of padding, more than a stream may need (spec 8.2.4: SymbolMaxBits >= -14)
);
    localparam int EC_PROB_SHIFT = 6;
    localparam int EC_MIN_PROB   = 4;

    typedef enum logic [1:0] { S_IDLE, S_INIT, S_READY } state_t;
    state_t state;

    // Decoder state
    logic [15:0] rng;          // SymbolRange, 32768..65535 between symbols
    logic [15:0] val;          // SymbolValue (inverted-data domain), always < rng
    logic [31:0] win;          // inverted stream bits, MSB first; bits beyond wcnt are 1 (padding)
    logic [5:0]  wcnt;         // number of real (unconsumed) stream bits in win
    logic        eos;          // sticky: no more bytes for this tile

    // ------------------------------------------------------------------
    // Byte refill (happens before consumption within the same cycle)
    // ------------------------------------------------------------------
    // (not in the clock of a swap: the byte offered is already the other tile's, the window still this one's)
    assign in_ready = (state != S_IDLE) && !eos && (wcnt <= 6'd24) && !((TPE > 1) && swap);

    logic [31:0] win_r;        // window after refill
    logic [5:0]  wcnt_r;
    always_comb begin
        win_r  = win;
        wcnt_r = wcnt;
        if (in_valid && in_ready) begin
            win_r[31 - wcnt -: 8] = ~in_data;
            wcnt_r = wcnt + 6'd8;
        end
    end

    // ------------------------------------------------------------------
    // Request decode (combinational on registered state + request inputs)
    // ------------------------------------------------------------------
    logic [3:0]  n_eff;                // N-1 actually used
    logic [15:0] icdf [15];
    logic [5:0]  cnt_eff;
    logic        do_update;

    always_comb begin
        for (int k = 0; k < 15; k++) icdf[k] = req_cdf[16*k +: 16];
        n_eff     = req_n;
        cnt_eff   = req_cnt;
        do_update = cdf_update_en;
        if (req_kind == 2'd1) begin n_eff = 4'd1; do_update = 1'b0; end       // fixed-probability bool, f = icdf[0]
    end

    // cur[k] for every candidate symbol, spec:
    //   cur = ((SymbolRange >> 8) * (f >> EC_PROB_SHIFT)) >> (7 - EC_PROB_SHIFT) + EC_MIN_PROB * (N - symbol - 1)
    // with f = icdf[k] (already inverted).  For k >= n_eff, cur = 0 so the search always terminates.
    logic [7:0]  r8;
    logic [15:0] cur  [16];
    logic [16:0] prod [16];
    int          n_int;
    always_comb begin
        r8    = rng[15:8];
        n_int = {28'd0, n_eff};
        for (int k = 0; k < 16; k++) begin
            prod[k] = (k < 15) ? 17'(r8) * 17'(icdf[k < 15 ? k : 0] >> EC_PROB_SHIFT) : 17'd0;
            cur[k]  = (k < n_int) ? 16'(prod[k] >> (7 - EC_PROB_SHIFT)) + 16'(EC_MIN_PROB * (n_int - k))
                                  : 16'd0;
        end
    end

    // symbol = first k with SymbolValue >= cur[k]  (spec loop: continue while SymbolValue < cur)
    logic [3:0]  sym;
    always_comb begin
        sym = 4'd15;
        for (int k = 15; k >= 0; k--) if (!(val < cur[k])) sym = 4'(k);
    end

    // ---- stage 1 -> stage 2 registers: the symbol, every candidate boundary (the two the symbol needs are
    // picked in stage 2, off the compare chain), the row and its adaptation inputs
    logic        s1_v;
    logic [3:0]  s1_sym, s1_n;
    logic [15:0] s1_cur [16];
    logic [15:0] s1_icdf [15];
    logic [5:0]  s1_cnt;
    logic        s1_upd;
    int          s1_n_int;
    assign s1_n_int = {28'd0, s1_n};
    logic [15:0] s1_cur_sym, s1_cur_prev;
    always_comb begin
        s1_cur_sym  = s1_cur[s1_sym];
        s1_cur_prev = (s1_sym == 4'd0) ? rng : s1_cur[s1_sym - 4'd1];    // rng: still the pre-symbol range during stage 2
    end

    // The equiprobable bool, in one stage: with f = 16384 the formula of cur[0] is ((SymbolRange >> 8) << 7) + EC_MIN_PROB.
    logic [15:0] lb_cur;
    logic [16:0] lb_d;
    logic        lb_bit;                        // 1: SymbolValue < lb_cur
    always_comb begin
        lb_cur = {1'b0, rng[15:8], 7'(EC_MIN_PROB)};
        lb_d   = {1'b0, val} - {1'b0, lb_cur};
        lb_bit = lb_d[16];
    end

    // Renormalise (stage 2, or the equiprobable bool in the clock of its request; s1_v says which, they never meet):
    // bits = 15 - FloorLog2(newRange) = leading zeros of the 16-bit range.
    logic [15:0] rng_new, val_new;
    logic [4:0]  bits;
    always_comb begin
        rng_new = s1_v ? s1_cur_prev - s1_cur_sym : lb_bit ? lb_cur : rng - lb_cur;
        val_new = s1_v ? val - s1_cur_sym         : lb_bit ? val    : lb_d[15:0];
        bits = 5'd0;
        for (int b = 0; b < 16; b++) if (rng_new[b]) bits = 5'(15 - b);   // last assignment = highest set bit
    end

    // Window bookkeeping after consuming bits: consumed positions refill with 1s (= zero padding, inverted).
    // Two consumers: init_symbol takes exactly 15 bits, read_symbol takes `bits`.
    logic [31:0] win_after15, win_afterb;
    logic [5:0]  wcnt_after15, wcnt_afterb;
    logic [15:0] newbits;                       // the `bits` stream bits appended to SymbolValue
    always_comb begin
        win_after15  = (win_r << 15) | 32'h0000_7FFF;
        wcnt_after15 = (wcnt_r < 6'd15) ? 6'd0 : wcnt_r - 6'd15;
        win_afterb   = (win_r << bits) | ~(32'hFFFF_FFFF << bits);
        wcnt_afterb  = (wcnt_r < 6'(bits)) ? 6'd0 : wcnt_r - 6'(bits);
        newbits      = (bits == 5'd0) ? 16'd0 : 16'(win_r >> (6'd32 - 6'(bits)));
    end

    // CDF adaptation (stage 2; spec 8.2.6, in inverted form):
    //   rate = 3 + (cnt > 15) + (cnt > 31) + Min(FloorLog2(N), 2)  ==  4 + (cnt >> 4) + (N-1 > 2)
    logic [3:0]  rate;
    logic [15:0] icdf_upd [15];
    logic [5:0]  cnt_upd;
    always_comb begin
        rate = 4'd4 + 4'(s1_cnt >> 4) + 4'(s1_n > 4'd2);
        for (int i = 0; i < 15; i++) begin
            if (!s1_upd || i >= s1_n_int)            icdf_upd[i] = s1_icdf[i];
            else if (i < {28'd0, s1_sym})            icdf_upd[i] = s1_icdf[i] + ((16'd32768 - s1_icdf[i]) >> rate);
            else                                     icdf_upd[i] = s1_icdf[i] - (s1_icdf[i] >> rate);
        end
        cnt_upd = s1_upd ? (s1_cnt + 6'((s1_cnt < 6'd32) ? 1 : 0)) : s1_cnt;
    end

    // ------------------------------------------------------------------
    // Handshake
    // ------------------------------------------------------------------
    // A symbol may consume up to 15 bits; require them present unless the tile is exhausted. No request while
    // the previous symbol's second stage runs (it updates the range / value the next one starts from).
    assign req_ready = (state == S_READY) && !s1_v && (wcnt >= 6'd15 || eos);
    wire   accept    = req_valid && req_ready && (req_kind != 2'd2);                // a symbol for the two stages
    wire   lb_acc    = req_ready && (req_lit || (req_valid && req_kind == 2'd2));   // an equiprobable bool: done with this clock
    wire   init_go   = (state == S_INIT) && (wcnt_r >= 6'd15 || eos || in_eos);

    // The waiting tile's state (TPE = 2). A tile waits only between superblock rows, so its `state` is S_READY.
    logic [15:0] rng_w, val_w;
    logic [31:0] win_w;
    logic [5:0]  wcnt_w;
    logic        eos_w;
    if (TPE > 1) begin : g_wait
        always_ff @(posedge clk) if (swap) begin rng_w <= rng; val_w <= val; win_w <= win; wcnt_w <= wcnt; eos_w <= eos; end
    end else begin : g_nowait
        assign rng_w = '0; assign val_w = '0; assign win_w = '0; assign wcnt_w = '0; assign eos_w = 1'b0;
    end

    // ------------------------------------------------------------------
    // Padding: the bits taken beyond the tile's last one, counted up to 15, a clock behind the shift (out of its path)
    // ------------------------------------------------------------------
    logic        p_v;
    logic [4:0]  p_b;                           // the bits taken, and those there were
    logic [5:0]  p_w;
    logic [3:0]  pad, pad_nx, pad_w;            // pad_w: the waiting tile's
    logic [4:0]  p_s;
    always_comb begin
        p_s    = (p_v && 6'(p_b) > p_w) ? 5'(6'(p_b) - p_w) : 5'd0;
        pad_nx = (6'(pad) + 6'(p_s) > 6'd14) ? 4'd15 : 4'(6'(pad) + 6'(p_s));
    end
    if (TPE > 1) begin : g_padw
        always_ff @(posedge clk) if (rst) pad_w <= '0; else if (swap) pad_w <= pad_nx;
    end else begin : g_nopadw
        assign pad_w = '0;
    end
    always_ff @(posedge clk) begin
        p_v <= !rst && !init && ((state == S_INIT) ? init_go : s1_v || lb_acc);
        p_b <= (state == S_INIT) ? 5'd15 : bits; p_w <= wcnt_r;
        pad <= (rst || init) ? 4'd0 : ((TPE > 1) && swap) ? pad_w : pad_nx;
        past_end <= !rst && (pad != 4'd15) && (pad_nx == 4'd15);
    end

    // ------------------------------------------------------------------
    // State update
    // ------------------------------------------------------------------
    always_ff @(posedge clk) begin
        resp_valid <= 1'b0;
        resp_wb_valid <= 1'b0;
        s1_v <= 1'b0;
        if (rst) begin
            state <= S_IDLE;
            eos   <= 1'b0;
            wcnt  <= 6'd0;
            win   <= 32'hFFFF_FFFF;
            rng   <= 16'h8000;
            val   <= 16'd0;
        end else if (init) begin
            state <= S_INIT;
            eos   <= 1'b0;
            wcnt  <= 6'd0;
            win   <= 32'hFFFF_FFFF;
            rng   <= 16'h8000;
            val   <= 16'd0;
        end else if ((TPE > 1) && swap) begin
            state <= S_READY;
            eos   <= eos_w;
            wcnt  <= wcnt_w;
            win   <= win_w;
            rng   <= rng_w;
            val   <= val_w;
        end else begin
            if (in_eos && state != S_IDLE) eos <= 1'b1;
            win  <= win_r;
            wcnt <= wcnt_r;
            case (state)
                S_INIT: if (init_go) begin
                    // init_symbol: SymbolValue = (2^15-1) ^ first 15 bits  ==  top 15 inverted bits
                    val   <= {1'b0, win_r[31:17]};
                    win   <= win_after15;
                    wcnt  <= wcnt_after15;
                    state <= S_READY;
                end
                S_READY: begin
                    if (accept || lb_acc) begin
                        resp_valid <= 1'b1;
                        resp_sym   <= lb_acc ? 4'(lb_bit) : sym;
                    end
                    if (accept) begin                        // stage 1: the symbol
                        s1_v <= 1'b1; s1_sym <= sym;
                        for (int k = 0; k < 16; k++) s1_cur[k]  <= cur[k];    // element-wise copies: yosys 0.55 (Tiny Tapeout/LibreLane) rejects whole unpacked-array assignment
                        for (int k = 0; k < 15; k++) s1_icdf[k] <= icdf[k];
                        s1_cnt <= cnt_eff; s1_n <= n_eff; s1_upd <= do_update;
                    end
                    if (s1_v || lb_acc) begin                // stage 2 (never with accept), or the equiprobable bool: renormalise, consume bits
                        rng   <= rng_new << bits;
                        val   <= (val_new << bits) | newbits;
                        win   <= win_afterb;
                        wcnt  <= wcnt_afterb;
                        resp_wb_valid <= 1'b1;
                        resp_rng   <= rng_new << bits;
                    end
                    if (s1_v) begin                          // stage 2: adapt
                        resp_cnt   <= cnt_upd;
                        for (int i = 0; i < 15; i++) resp_cdf[16*i +: 16] <= icdf_upd[i];
                    end
                end
                default: ;
            endcase
        end
    end

`ifndef SYNTHESIS
    // a tile that ends with bytes left keeps asking for them: one given in the clock of init (the clock after tile_syntax's
    // tile_start) is taken and lost. dec_host empties its queues at the start and gets the new bytes later (K60-231)
    always_ff @(posedge clk) if (!rst && init && in_valid && in_ready) $fatal(1, "msac %m: a byte of the new tile taken in the clock of init: lost");
    always_ff @(posedge clk) if (!rst && (TPE > 1) && swap && (s1_v || accept || lb_acc || state != S_READY)) $fatal(1, "msac %m: swap with a symbol under way or before the tile's start");
    // the clock of an equiprobable bool is its last: its range must be back in 32768 .. 65535, and the stage it borrows free
    always_ff @(posedge clk) if (!rst && req_valid && req_lit) $fatal(1, "msac %m: two requests in one clock");
    always_ff @(posedge clk) if (!rst && !init && lb_acc) begin
        if (s1_v) $fatal(1, "msac %m: an equiprobable bool taken in the second stage of the symbol before");
        if (bits > 5'd2 || !rng[15]) $fatal(1, "msac %m: an equiprobable bool renormalised by %0d bits from range %0d", bits, rng);
    end
    always_ff @(posedge clk) if (!rst && init && (accept || lb_acc || s1_v)) $fatal(1, "msac %m: a tile started with a symbol of the one before under way");
`endif
endmodule
