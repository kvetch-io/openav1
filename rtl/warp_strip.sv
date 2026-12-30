// The patch of a warped strip (7.11.3.5 block_warp; K60-275): where the reference region of a strip of 8 x 8s begins, how
// large it is, where the strip's first 8 x 8 lies in it, and whether a strip of 64 x 64 is sure to fit mc_filt's patch.
//
// The 8 x 8 in column i, row j of a strip has its reference samples at ix4 - 7 .. ix4 + 7, iy4 - 7 .. iy4 + 7. With the
// first one's x4 = sc_bx >> sx (16.16), the others are exactly
//     x4 + 8 i m2 + 8 j m3 2^(sy - sx),     y4 + 8 i m4 2^(sx - sy) + 8 j m5
// (a chroma column is 2^sx luma columns; the steps divide by 2^sx, so the shift's rounding does not touch them). The
// patch begins at the least ix4 - 7, iy4 - 7. m2 and m5 are positive (below), so that is the first 8 x 8 but for the
// skew of a negative m3 (its last row) or m4 (its last column).
//
// Size. A strip of n x n 8 x 8s spreads over e = 8 (n - 1) (m2 + |m3|) / 65536 columns (rows: m5 and m4), and so over
// floor(e) + 15 or floor(e) + 16 of them, by the place of the first. The patch has 72 of each: every place fits exactly when
// e < 57. The matrix (5.9.25 for a global warp, the clips of 7.11.3.8 for a local one) has |m2 - 65536|, |m3|, |m4|,
// |m5 - 65536| <= 8192, and warpValid (7.11.3.6) bounds 4 |alpha| + 7 |beta| and 4 |gamma| + 4 |delta| below 65536:
//     64 x 64: e up to 67 columns and 71 rows, 83 x 87 samples at most: not always. It fits when m2 - 65536 + |m3| <= 1170
//              and m5 - 65536 + |m4| <= 1170 (56 x 1170 = 65,520 < 65,536 <= 56 x 1171): fit;
//     32 x 32: e <= 24 (1.125 + 0.125) = 30, 46 x 46 samples at most: always. 4:2:2 chroma (m4 counts twice): 33, 49 rows.
// So a strip is 64 x 64 where fit says so for every warped list of the unit, else 32 x 32, and nothing smaller is needed.
module warp_strip (
    input  logic          clk,
    input  logic          sx, sy,              // the plane's subsampling
    input  logic signed [23:0] m [2][6],       // the affine matrix of each list (LocalWarpParams / gm_params)
    output logic [1:0]    fit,                 // per list: a strip of up to 64 x 64 of this plane fits the patch wherever it lies
    // ---- the strip: l, sw, sh from one clock before bx, by ----
    input  logic          l,                   // its list
    input  logic [6:3]    sw, sh,              // its size in 8 x 8s
    input  logic signed [38:0] bx, by,         // dstX, dstY of its first 8 x 8 (the centre through the matrix, before the shift by sx, sy)
    output logic signed [16:0] x0, y0,         // the request: the patch begins at x0 - 3, y0 - 3 (ref_fetch) ...
    output logic [6:0]    w, h,                // ... and is 4 ceil(w / 4) + 8 columns wide, h + 7 rows high
    output logic [21:0]   wx, wy,              // the first 8 x 8's place in it (mc_filt w_x, w_y)
    output logic signed [14:0] dxc, dyr,       // the steps from one 8 x 8 to the next (mc_filt w_dxc .. w_dyr)
    output logic signed [15:0] dxr,
    output logic signed [16:0] dyc
);
    logic        half;                         // 4:2:2: a chroma column is two luma columns, a row is one
    assign half = sx && !sy;
    assign dxc = 15'(m[l][2] - 24'sd65536);
    assign dyr = 15'(m[l][5] - 24'sd65536);
    assign dxr = 16'(half ? m[l][3] : (m[l][3] <<< 1));
    assign dyc = 17'(half ? (m[l][4] <<< 2) : (m[l][4] <<< 1));
    for (genvar g = 0; g < 2; g++) begin : g_fit
        logic signed [18:0] a3, a4, ec, er;
        assign a3 = 19'(m[g][3][23] ? -m[g][3] : m[g][3]);
        assign a4 = 19'(m[g][4][23] ? -m[g][4] : m[g][4]);
        assign ec = 19'(signed'(m[g][2])) - 19'sd65536 + (half ? ((a3 + 19'sd1) >>> 1) : a3);
        assign er = 19'(signed'(m[g][5])) - 19'sd65536 + (half ? (a4 <<< 1) : a4);
        assign fit[g] = (ec <= 19'sd1170) && (er <= 19'sd1170);
    end
    // the spread, in 1/65536 sample: from the first 8 x 8 to the leftmost / topmost one (<= 0), and from there to the last
    logic signed [22:0] kx, ky;
    logic [22:0] ex, ey;
    always_ff @(posedge clk) begin
        logic signed [22:0] nc, nr, xc, xr, yc, yr;
        nc = 23'(signed'({1'b0, 3'(sw - 4'd1)}));
        nr = 23'(signed'({1'b0, 3'(sh - 4'd1)}));
        xc = (nc * 23'(signed'(m[l][2]))) <<< 3;
        yr = (nr * 23'(signed'(m[l][5]))) <<< 3;
        xr = (nr * 23'(dxr)) <<< 2;
        yc = (nc * 23'(dyc)) <<< 2;
        kx <= dxr[15] ? xr : 23'sd0;
        ky <= dyc[16] ? yc : 23'sd0;
        ex <= xc + (dxr[15] ? -xr : xr);
        ey <= yr + (dyc[16] ? -yc : yc);
    end
    logic signed [38:0] x4, y4, xm, ym;
    logic [6:0]  dx, dy;                       // the last 8 x 8's column and row in the patch
    always_comb begin
        x4 = bx >>> sx; y4 = by >>> sy;
        xm = x4 + 39'(kx); ym = y4 + 39'(ky);
        x0 = 17'(xm >>> 16) - 17'sd4; y0 = 17'(ym >>> 16) - 17'sd4;
        wx = {x4[21:16] - xm[21:16], x4[15:0]}; wy = {y4[21:16] - ym[21:16], y4[15:0]};
        dx = 7'((24'(xm[15:0]) + 24'(ex)) >> 16); dy = 7'((24'(ym[15:0]) + 24'(ey)) >> 16);
        w = dx + 7'd7; h = dy + 7'd8;          // dx + 15 columns, dy + 15 rows
    end
endmodule
