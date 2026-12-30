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
    // Narrow filter (7.14.6.3). The specification takes the offset 128 << (bit_depth - 8) from every sample, clamps to a signed bit_depth-bit range and
    // adds it again: in a difference of samples it cancels, and a sample plus or minus a filter value clamped with it is the plain sum
    // clamped to 0 .. 2^bit_depth - 1 (K60-292). So both clamps are tests of the bits above.
    logic        b10;                                   // 10 bits a sample, else 8
    assign b10 = bit_depth[1];
    function automatic logic signed [PW-1:0] cs(input logic signed [PW+2:0] v, input logic ten);      // to bit_depth bits, signed
        logic over;
        over = ten ? (v[PW+2:PW-1] != {4{v[PW+2]}}) : (v[PW+2:PW-3] != {6{v[PW+2]}});
        cs = !over ? PW'(v) : ten ? {v[PW+2], {(PW-1){!v[PW+2]}}} : {{3{v[PW+2]}}, {(PW-3){!v[PW+2]}}};
    endfunction
    function automatic logic [PW-1:0] cu(input logic signed [PW+1:0] v, input logic ten);             // to bit_depth bits, unsigned
        cu = v[PW+1] ? '0 : (v[PW] || (!ten && v[PW-1:PW-2] != 2'd0)) ? {{2{ten}}, {(PW-2){1'b1}}} : v[PW-1:0];
    endfunction
    logic signed [PW-1:0] filt_a, filt_a_s;             // the hev-gated difference and 3 (q0 - p0), clamped
    logic signed [PW-1:0] filter1, filter2, filt_r;     // after the shift by 3: -2^(bit_depth - 4) .. 2^(bit_depth - 4) - 1
    logic [PW-1:0] nq0, np0, nq1, np1;
    logic        hev_s;
    always_comb begin                                   // decision stage
        logic signed [PW:0] d0;
        d0 = signed'({1'b0, q[0]}) - signed'({1'b0, p[0]});
        filt_a = hev ? cs((PW+3)'(signed'({1'b0, p[1]}) - signed'({1'b0, q[1]})), b10) : '0;
        filt_a = cs((PW+3)'(filt_a) + ((PW+3)'(d0) <<< 1) + (PW+3)'(d0), b10);
    end
    always_comb begin                                   // output stage
        filter1 = cs((PW+3)'(filt_a_s) + (PW+3)'(4), b10) >>> 3;
        filter2 = cs((PW+3)'(filt_a_s) + (PW+3)'(3), b10) >>> 3;
        filt_r = (filter1 + PW'(1)) >>> 1;                                       // Round2(filter1, 1)
        nq0 = cu(signed'({2'b00, qs[0]}) - (PW+2)'(filter1), b10);
        np0 = cu(signed'({2'b00, ps[0]}) + (PW+2)'(filter2), b10);
        nq1 = cu(signed'({2'b00, qs[1]}) - (PW+2)'(filt_r), b10);
        np1 = cu(signed'({2'b00, ps[1]}) + (PW+2)'(filt_r), b10);
    end
    // Wide filters (7.14.6.4): F[i] = Round2(sum_j pix[clip3(-(n+1), n, i+j)] * tap(j), log2Size), i in -n..n-1. The windows of one filter lie a sample
    // apart: their sums are put together from shared ones (K60-292). x[k]: p6 .. p0 are x[0 .. 6], q0 .. q6 x[7 .. 13].
    logic [PW-1:0] w16 [0:11];                            // luma 16: n=6, tap 2 for |j| <= 1, log2 4: i = -6..5
    logic [PW-1:0] w8  [0:5];                             // luma 8 : n=3, tap 2 for j = 0, log2 3: i = -3..2
    logic [PW-1:0] w6  [0:3];                             // chroma : n=2, tap 2 for |j| <= 1, log2 3: i = -2..1
    always_comb begin
        logic [PW+3:0] x [14], up, dn, lo, hi, mid;   // a sum has at most 16 samples
        for (int k = 0; k < 14; k++) x[k] = (PW+4)'(pix_s[k * PW +: PW]);
        // 14 taps, the sample at x[c]: the 13 around it, those outside the 14 replaced by the end one, and x[c-1] + x[c] + x[c+1]
        lo = (x[1] + x[2]) + (x[3] + x[4]) + (x[5] + x[6]);
        hi = (x[7] + x[8]) + (x[9] + x[10]) + (x[11] + x[12]);
        up = '0; dn = '0;                                 // the first c of x[7 ..], the last c of x[.. 6]
        for (int c = 1; c <= 6; c++) begin
            up = up + x[6 + c]; dn = dn + x[7 - c];
            w16[c - 1]  = PW'((lo + up + (PW+4)'(3'(7 - c) * x[0]) + (x[c - 1] + x[c] + x[c + 1]) + (PW+4)'(8)) >> 4);
            w16[12 - c] = PW'((hi + dn + (PW+4)'(3'(7 - c) * x[13]) + (x[14 - c] + x[13 - c] + x[12 - c]) + (PW+4)'(8)) >> 4);
        end
        // 8 taps: the seven around x[c], c = 4 .. 9, between x[3] and x[10], and x[c]
        lo = x[4] + x[5] + x[6]; hi = x[7] + x[8] + x[9]; mid = lo + hi + (PW+4)'(4);
        w8[0] = PW'((lo + x[7] + (x[3] << 1) + x[3] + x[4] + (PW+4)'(4)) >> 3);
        w8[1] = PW'((lo + (x[7] + x[8]) + (x[3] << 1) + x[5] + (PW+4)'(4)) >> 3);
        w8[2] = PW'((mid + x[3] + x[6]) >> 3);
        w8[3] = PW'((mid + x[10] + x[7]) >> 3);
        w8[4] = PW'((hi + (x[6] + x[5]) + (x[10] << 1) + x[8] + (PW+4)'(4)) >> 3);
        w8[5] = PW'((hi + x[6] + (x[10] << 1) + x[10] + x[9] + (PW+4)'(4)) >> 3);
        // 6 taps: 1 2 2 2 1 around x[c], c = 5 .. 8, between x[4] and x[9]
        mid = x[6] + x[7];
        w6[0] = PW'((((x[4] + x[5] + x[6]) << 1) + x[4] + x[7] + (PW+4)'(4)) >> 3);
        w6[1] = PW'((((mid + x[5]) << 1) + x[4] + x[8] + (PW+4)'(4)) >> 3);
        w6[2] = PW'((((mid + x[8]) << 1) + x[5] + x[9] + (PW+4)'(4)) >> 3);
        w6[3] = PW'((((x[7] + x[8] + x[9]) << 1) + x[9] + x[6] + (PW+4)'(4)) >> 3);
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
