// Deblocking sample filter (spec 7.14.6) for one line of samples across an edge, combinational: the masks, the narrow
// filter and the 6 / 8 / 14-tap wide filters. The streaming deblock stage (docs/filter-chain.md) instantiates four of these side by side per pass, one per
// sample line of a 4x4 edge unit.
//   pix    : p6 .. p0, q0 .. q6 (pix[0] = p6, pix[6] = p0, pix[7] = q0, pix[13] = q6), PW bits each
//   out    : the filtered samples at positions k = -6 .. 5 (out[0] = position -6 = p5, out[6] = q0), valid where mod
//   mod    : position k is changed by the filter (a position not flagged keeps its sample)
//   PIPE   : 1 = two stages: the decision (masks, filter choice, the first half of the
//            narrow filter) is registered with the samples, the outputs follow a clock later (ce advances the stage);
//            0 = combinational (clk and ce unused).
//   LUMA   : 0 = a chroma-only build: `chroma` is taken as 1, which leaves the narrow and the 6-tap filter and lets
//            synthesis drop the 8- and 14-tap ones (the deblock stage's chroma planes).
module lf_filt
  import px_pkg::*;
#(
    parameter int PIPE = 0,
    parameter int LUMA = 1
) (
    input  logic            clk,
    input  logic            ce,
    input  logic [3:0]      bit_depth,
    input  logic            chroma,        // plane != 0: the wide filter is the 6-tap one
    input  logic [4:0]      filter_size,   // 4, 8 or 16 (7.14.3)
    input  logic [7:0]      limit,         // 7.14.4 (limit <= 63, blimit <= 193, thresh <= 3)
    input  logic [7:0]      blimit,
    input  logic [7:0]      thresh,
    input  logic [14*PW-1:0] pix,
    output logic [12*PW-1:0] out,
    output logic [11:0]     mod
);
    logic [3:0]  bd8;
    assign bd8 = {2'b00, bit_depth[1], 1'b0};           // bit_depth - 8, of 8 or 10
    logic        chroma_c;                              // the plane kind the filter is built for
    assign chroma_c = (LUMA != 0) ? chroma : 1'b1;
    logic [4:0]  fsize_c;                               // a chroma edge is at most 8 wide (7.14.3)
    assign fsize_c = (LUMA != 0) ? filter_size : ((filter_size > 5'd8) ? 5'd8 : filter_size);
    logic [PW-1:0] p [0:6];                               // decision stage: the input samples
    logic [PW-1:0] q [0:6];
    always_comb for (int j = 0; j < 7; j++) begin p[j] = pix[(6 - j) * PW +: PW]; q[j] = pix[(7 + j) * PW +: PW]; end
    logic [14*PW-1:0] pix_s;                            // output stage: the samples the outputs are formed from
    logic [PW-1:0] ps [0:6];
    logic [PW-1:0] qs [0:6];
    always_comb for (int j = 0; j < 7; j++) begin ps[j] = pix_s[(6 - j) * PW +: PW]; qs[j] = pix_s[(7 + j) * PW +: PW]; end
    function automatic logic [PW-1:0] adiff(input logic [PW-1:0] a, input logic [PW-1:0] b);
        adiff = (a > b) ? a - b : b - a;
    endfunction
    // |a - b| > t without forming |a - b| (no comparator and second subtractor for the absolute value): the signed
    // difference against -t and t. Every mask test but blimit's uses it (K60-146 run 18; adiff stays for blimit's sum)
    function automatic logic far(input logic [PW-1:0] a, input logic [PW-1:0] b, input logic [PW-1:0] t);
        logic signed [PW:0] d, ts;
        d = signed'({1'b0, a}) - signed'({1'b0, b});
        ts = signed'({1'b0, t});
        far = (d > ts) || (d < -ts);
    endfunction
    // |a - b| > t for t a power of two (the flatness tests, t = 1 << (bit_depth - 8), never 0): |a - b| <= t when the
    // signed difference has all its bits from log2(t) up equal to its sign (-t .. t - 1) or is t
    function automatic logic far2(input logic [PW-1:0] a, input logic [PW-1:0] b, input logic [PW-1:0] t);
        logic signed [PW:0] d; logic [PW:0] x, hm;
        d = signed'({1'b0, a}) - signed'({1'b0, b});
        x = d ^ {(PW+1){d[PW]}};
        hm = ~((PW+1)'(t) - (PW+1)'(1));
        far2 = !(((x & hm) == '0) || (d == signed'({1'b0, t})));
    endfunction
    logic [4:0]  filter_len;
    logic        hev, filter_mask, flat, flat2;
    logic [PW-1:0] thresh_bd, limit_bd, blimit_bd, one_bd;     // blimit <= 2 (63 + 2) + 63 = 193 (7.14.4), so 772 at 10 bits
    always_comb begin
        filter_len = (fsize_c == 5'd4) ? 5'd4 : chroma_c ? 5'd6 : (fsize_c == 5'd8) ? 5'd8 : 5'd16;
        thresh_bd = PW'(thresh) << bd8; limit_bd = PW'(limit) << bd8; blimit_bd = PW'(blimit) << bd8; one_bd = PW'(1) << bd8;
        hev = far(p[1], p[0], thresh_bd) || far(q[1], q[0], thresh_bd);
        begin
            logic m;
            m = far(p[1], p[0], limit_bd) || far(q[1], q[0], limit_bd) ||
                (((PW+2)'({adiff(p[0], q[0]), 1'b0}) + (PW+2)'(adiff(p[1], q[1]) >> 1)) > (PW+2)'(blimit_bd));
            if (filter_len >= 5'd6) m = m || far(p[2], p[1], limit_bd) || far(q[2], q[1], limit_bd);
            if (filter_len >= 5'd8) m = m || far(p[3], p[2], limit_bd) || far(q[3], q[2], limit_bd);
            filter_mask = !m;
        end
        begin
            logic m;
            m = far2(p[1], p[0], one_bd) || far2(q[1], q[0], one_bd) ||
                far2(p[2], p[0], one_bd) || far2(q[2], q[0], one_bd);
            if (filter_len >= 5'd8) m = m || far2(p[3], p[0], one_bd) || far2(q[3], q[0], one_bd);
            flat = (fsize_c >= 5'd8) && !m;
        end
        begin
            logic m;
            m = far2(p[6], p[0], one_bd) || far2(q[6], q[0], one_bd) ||
                far2(p[5], p[0], one_bd) || far2(q[5], q[0], one_bd) ||
                far2(p[4], p[0], one_bd) || far2(q[4], q[0], one_bd);
            flat2 = (fsize_c >= 5'd16) && !m;
        end
    end
    // narrow filter (7.14.6.3): samples less the offset and everything clamped are PW bits signed (one more here, for the
    // offset itself); what is clamped is at most 2^(PW-1) + 3 (2^PW - 1) in size, PW + 3 bits signed
    logic signed [PW:0] ps1, ps0, qs0, qs1, filt, filter1, filter2, filt_r;
    logic [PW-1:0] nq0, np0, nq1, np1;
    logic signed [PW:0] off_s, lo_s, hi_s;
    function automatic logic signed [PW:0] c4(input logic signed [PW+2:0] v, input logic signed [PW:0] lo, input logic signed [PW:0] hi);
        c4 = (v < (PW+3)'(lo)) ? lo : (v > (PW+3)'(hi)) ? hi : (PW+1)'(v);
    endfunction
    logic signed [PW:0] dp1, dp0, dq0, dq1, filt_a, filt_a_s;
    logic        hev_s;
    always_comb begin
        off_s = (PW+1)'(8'd128) << bd8;
        lo_s = -((PW+1)'(1) <<< (bit_depth - 4'd1));
        hi_s = ((PW+1)'(1) <<< (bit_depth - 4'd1)) - (PW+1)'(1);
    end
    always_comb begin                                   // decision stage: the hev-gated difference and the 3 * (q0 - p0) clamp chain
        dp1 = signed'({1'b0, p[1]}) - off_s; dp0 = signed'({1'b0, p[0]}) - off_s; dq0 = signed'({1'b0, q[0]}) - off_s; dq1 = signed'({1'b0, q[1]}) - off_s;
        filt_a = hev ? c4((PW+3)'(dp1) - (PW+3)'(dq1), lo_s, hi_s) : '0;
        filt_a = c4((PW+3)'(filt_a) + (PW+3)'(3) * ((PW+3)'(dq0) - (PW+3)'(dp0)), lo_s, hi_s);
    end
    always_comb begin                                   // output stage
        ps1 = signed'({1'b0, ps[1]}) - off_s; ps0 = signed'({1'b0, ps[0]}) - off_s; qs0 = signed'({1'b0, qs[0]}) - off_s; qs1 = signed'({1'b0, qs[1]}) - off_s;
        filt = filt_a_s;
        filter1 = c4((PW+3)'(filt) + (PW+3)'(4), lo_s, hi_s) >>> 3;
        filter2 = c4((PW+3)'(filt) + (PW+3)'(3), lo_s, hi_s) >>> 3;
        nq0 = PW'(c4((PW+3)'(qs0) - (PW+3)'(filter1), lo_s, hi_s) + off_s);
        np0 = PW'(c4((PW+3)'(ps0) + (PW+3)'(filter2), lo_s, hi_s) + off_s);
        filt_r = (filter1 + (PW+1)'(1)) >>> 1;                                   // Round2(filter1, 1)
        nq1 = PW'(c4((PW+3)'(qs1) - (PW+3)'(filt_r), lo_s, hi_s) + off_s);
        np1 = PW'(c4((PW+3)'(ps1) + (PW+3)'(filt_r), lo_s, hi_s) + off_s);
    end
    // wide filters (7.14.6.4): F[i] = Round2(sum_j pix[clip3(-(n+1), n, i+j)] * tap(j), log2Size), i in -n..n-1
    function automatic logic [PW-1:0] wide_val(input int i, input int n, input int n2, input int log2sz);
        logic [PW+3:0] t;                                   // the taps sum to 16 at most
        int pidx;
        t = '0;
        for (int j = -6; j <= 6; j++) begin
            if (j >= -n && j <= n) begin
                pidx = i + j;
                if (pidx < -(n + 1)) pidx = -(n + 1);
                if (pidx > n) pidx = n;
                t = t + (((j < 0 ? -j : j) <= n2) ? (PW+4)'({pix_s[(7 + pidx) * PW +: PW], 1'b0}) : (PW+4)'(pix_s[(7 + pidx) * PW +: PW]));
            end
        end
        wide_val = PW'((t + ((PW+4)'(1) << (log2sz - 1))) >> log2sz);
    endfunction
    logic [PW-1:0] w16 [0:11];                            // luma 16: n=6, n2=1, log2 4: i = -6..5
    logic [PW-1:0] w8  [0:5];                             // luma 8 : n=3, n2=0, log2 3: i = -3..2
    logic [PW-1:0] w6  [0:3];                             // chroma : n=2, n2=1, log2 3: i = -2..1
    always_comb begin
        for (int i = -6; i <= 5; i++) w16[i + 6] = wide_val(i, 6, 1, 4);
        for (int i = -3; i <= 2; i++) w8[i + 3] = wide_val(i, 3, 0, 3);
        for (int i = -2; i <= 1; i++) w6[i + 2] = wide_val(i, 2, 1, 3);
    end
    typedef enum logic [1:0] {F_NONE, F_NARROW, F_WIDE8, F_WIDE16} fmode_t;
    fmode_t fmode, fmode_s;
    logic   chroma_s;
    always_comb begin
        if (!filter_mask) fmode = F_NONE;
        else if (fsize_c == 5'd4 || !flat) fmode = F_NARROW;
        else if (fsize_c == 5'd8 || !flat2) fmode = F_WIDE8;
        else fmode = F_WIDE16;
    end
    generate if (PIPE != 0) begin : g_pipe
        always_ff @(posedge clk) if (ce) begin
            pix_s <= pix; fmode_s <= fmode; hev_s <= hev; filt_a_s <= filt_a; chroma_s <= chroma_c;
        end
    end else begin : g_comb
        assign pix_s = pix; assign fmode_s = fmode; assign hev_s = hev; assign filt_a_s = filt_a; assign chroma_s = chroma_c;
        logic unused_clk;
        assign unused_clk = clk ^ ce;
    end endgenerate
    always_comb begin
        for (int k = -6; k <= 5; k++) begin
            logic [PW-1:0] o; logic v;
            o = pix_s[(7 + k) * PW +: PW]; v = 1'b0;
            case (fmode_s)
                F_NARROW: begin
                    if (k == 0)  begin o = nq0; v = 1'b1; end
                    if (k == -1) begin o = np0; v = 1'b1; end
                    if (k == 1)  begin o = nq1; v = !hev_s; end
                    if (k == -2) begin o = np1; v = !hev_s; end
                end
                F_WIDE8: begin
                    if (LUMA != 0 && !chroma_s && k >= -3 && k <= 2) begin o = w8[k + 3]; v = 1'b1; end
                    if (chroma_s && k >= -2 && k <= 1)  begin o = w6[k + 2]; v = 1'b1; end
                end
                F_WIDE16: if (LUMA != 0) begin o = w16[k + 6]; v = 1'b1; end   // never chosen in a chroma-only build
                default: ;
            endcase
            out[(k + 6) * PW +: PW] = v ? o : pix_s[(7 + k) * PW +: PW];
            mod[k + 6] = v;
        end
    end
endmodule
