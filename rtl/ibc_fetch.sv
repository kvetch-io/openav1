// Block copy loader (intra block copy, 7.11.3 with refIdx = -1; K60-255, docs/no-fb0.md): the rows of a copy's source that
// are still on the chip, from reconstruction's read port into mc_filt's patch buffer. The rows that are gone from the chip
// come from DRAM through ref_fetch; ibc_here says which are which. Until 2026-12-26 a loader with ref_fetch's margins and
// clamping (fb_fetch) read four samples a clock, one after the other with its writes: some 150 clocks a plane.
// Only what the copy's filter uses: a whole-sample vector needs the unit's own w x h samples (mc_filt's trimmed run), a
// half sample (subsampled chroma, two taps) one column or row more. No clamping: a valid vector's source lies in the tile.
// The port gives the aligned run of 16 samples containing fb_x two clocks after the request. A read a clock, rows one
// behind the other; two neighbouring runs through one shifter are the 16 samples of a patch write, so a row of 16, 32,
// 64 samples that does not start at a multiple of 16 takes one read more than its writes. A narrower row whose samples lie in
// one run is one read. A request is taken as soon as the reads of the one before are out, so its rows follow without a gap.
module ibc_fetch
  import px_pkg::*;
#(
    parameter int FBX = 9,
    parameter int FBY = 9,
    parameter int NW = 2                        // width of patch_n (mc_filt)
) (
    input  logic          clk,
    input  logic          rst,
    // ---- request: patch rows [r_lo, r_hi), row 3 being the picture's line y0 (mc_filt's geometry) ----
    input  logic          req_valid,
    output logic          req_ready,
    input  logic [1:0]    req_plane,
    input  logic [15:0]   req_x0,               // the unit's position plus the vector's whole part
    input  logic [15:0]   req_y0,
    input  logic [6:0]    req_w,                // 4 .. 64
    input  logic          req_hx,               // a half sample in x: the patch starts at x0 - 3, w + 1 samples are used
    input  logic [6:0]    req_r_lo,
    input  logic [6:0]    req_r_hi,
    input  logic          req_buf,
    input  logic [1:0]    buf_busy,             // mc_filt still reads that patch buffer
    output logic          done,                 // with the request's last patch write
    // ---- reconstruction's read port: the aligned run of 16 samples at fb_x, two clocks later ----
    output logic          fb_re,
    output logic [3:0]  fb_ph,                 // the groups of four of the run that hold samples of the copy
    output logic [1:0]    fb_plane,
    output logic [FBX-1:0] fb_x,
    output logic [FBY-1:0] fb_y,
    input  logic [16*PW-1:0] fb_rdata16,
    // ---- patch writes (mc_filt): words patch_w4 .. patch_w4 + patch_n of a row ----
    output logic          patch_we,
    output logic          patch_buf,
    output logic [6:0]    patch_row,
    output logic [4:0]    patch_w4,
    output logic [NW-1:0] patch_n,
    output logic [16*PW-1:0] patch_dq
);
    typedef struct packed {logic v; logic wr; logic last; logic bf; logic two; logic [3:0] s; logic [6:0] row; logic [2:0] q; logic [1:0] n;} step_t;
    logic         act;
    logic [1:0]   q_plane;
    logic         q_buf, q_two;                 // q_two: a write takes its samples from two runs
    logic [3:0]   q_s;                          // the patch row's first sample in its run
    logic [11:0]  q_run;                        // the run it lies in (x / 16). A half-sample copy from column 0, 1 or 2 starts at -3, -2 or -1: its
                                                // first run is 0xFFF, whose samples are nothing and land in patch columns 0 .. 2. They meet taps 0 .. 2
                                                // of the filter's window, and a block copy's filter is BILINEAR (recon_top: u_i0, u_i1 = 3): only taps 3
                                                // and 4 are not 0 (mc_tables_pkg). The next run is 0xFFF + 1 = 0. The suite dec_host_ibc has such copies
    logic [5:0]   q_sw, q_ew;                   // the first and the last group of four used, counted from the first run
    logic [2:0]   q_nr, q_nq;                   // reads and writes a row, minus 1
    logic [1:0]   q_nl;                         // words of a row's last write, minus 1
    logic [15:0]  q_y;
    logic [6:0]   r, q_r_hi;
    logic [2:0]   j;
    logic         row_end, req_end;
    assign row_end = (j == q_nr);
    assign req_end = row_end && (r + 7'd1 == q_r_hi);
    assign req_ready = !act && !buf_busy[req_buf];
    assign fb_re    = act;
    always_comb for (int c = 0; c < 4; c++) fb_ph[c] = (6'({j, 2'(c)}) >= q_sw) && (6'({j, 2'(c)}) <= q_ew);
    assign fb_plane = q_plane;
    assign fb_x     = FBX'({q_run + 12'(j), 4'd0});
    assign fb_y     = FBY'(q_y);

`ifndef SYNTHESIS
    int sh_fault; initial if (!$value$plusargs("sh_fault=%d", sh_fault)) sh_fault = 0;
`endif
    // a request's row geometry
    logic [15:0]  c_xs;                         // modulo 2^16: see q_run
    logic [4:0]   c_nw;                         // words a row
    logic [2:0]   c_nq;
    logic         c_one;                        // every sample used lies in the row's first run
    always_comb begin
        c_xs  = req_x0 - (req_hx ? 16'd3 : 16'd0);
`ifndef SYNTHESIS
        if (sh_fault == 8 && req_hx && req_x0 < 16'd3) c_xs = 16'd0;   // a planted fault: the start clamped to the picture
`endif
        c_nw  = 5'((req_w + 7'd3) >> 2) + (req_hx ? 5'd2 : 5'd0);
        c_nq  = 3'((c_nw - 5'd1) >> 2);
        c_one = (8'(c_xs[3:0]) + 8'(req_w) + (req_hx ? 8'd4 : 8'd0)) <= 8'd16;
    end
    always_ff @(posedge clk) begin
        if (rst) act <= 1'b0;
        else if (!act) begin
            act <= req_valid && req_ready;
            q_plane <= req_plane; q_buf <= req_buf;
            q_sw <= 6'((8'(c_xs[3:0]) + (req_hx ? 8'd3 : 8'd0)) >> 2); q_ew <= 6'((8'(c_xs[3:0]) + (req_hx ? 8'd3 : 8'd0) + 8'(req_w) + 8'(req_hx) - 8'd1) >> 2);
            q_s <= c_xs[3:0]; q_run <= c_xs[15:4]; q_nq <= c_nq; q_nl <= 2'(c_nw - 5'd1);
            q_two <= !c_one && (c_xs[3:0] != 4'd0);
            q_nr <= c_one ? 3'd0 : c_nq + 3'(c_xs[3:0] != 4'd0);
            q_y <= req_y0 + 16'(req_r_lo) - 16'd3; r <= req_r_lo; q_r_hi <= req_r_hi; j <= 3'd0;
        end else if (row_end) begin
            j <= 3'd0; r <= r + 7'd1; q_y <= q_y + 16'd1;
            if (req_end) act <= 1'b0;
        end else j <= j + 3'd1;
    end

    // (simulation: the samples of the row the filter uses, for the comparison of the stores in dec_top)
`ifndef SYNTHESIS
    logic [15:0] sh_x0; logic [6:0] sh_n;
    always_ff @(posedge clk) if (!act) begin sh_x0 <= req_x0; sh_n <= req_w + 7'(req_hx); end
`endif

    // the read's way through the memory, the data register, the shifter
    step_t        p0, p1, p2, p3;
    logic [16*PW-1:0] cur, prv;
    always_comb begin
        p0.v = act; p0.wr = act && (!q_two || (j != 3'd0)); p0.last = req_end; p0.bf = q_buf; p0.two = q_two; p0.s = q_s; p0.row = r;
        p0.q = q_two ? j - 3'd1 : j;
        p0.n = (p0.q == q_nq) ? q_nl : 2'd3;
    end
    always_ff @(posedge clk) begin
        p1 <= p0; p2 <= p1; p3 <= p2;
        if (rst) begin p1.v <= 1'b0; p1.wr <= 1'b0; p2.v <= 1'b0; p2.wr <= 1'b0; p3.v <= 1'b0; p3.wr <= 1'b0; end
        if (p2.v) begin cur <= fb_rdata16; prv <= cur; end
    end
    assign patch_we  = p3.wr;
    assign patch_buf = p3.bf;
    assign patch_row = p3.row;
    assign patch_w4  = {p3.q, 2'b00};
    assign patch_n   = NW'(p3.n);
    assign patch_dq  = (16*PW)'({cur, p3.two ? prv : cur} >> (9'(p3.s) * 9'(PW)));
    assign done      = p3.v && p3.last;
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst) begin
        if (req_valid && req_ready && (req_r_lo < 7'd3 || req_r_lo >= req_r_hi)) $fatal(1, "ibc_fetch: rows [%0d, %0d)", req_r_lo, req_r_hi);
        if (req_valid && req_ready && 32'(req_y0) + 32'(req_r_hi) > (1 << FBY) + 3) $fatal(1, "ibc_fetch: rows below the picture memory: y0 %0d, rows to %0d", req_y0, req_r_hi);
        if (done && !patch_we) $fatal(1, "ibc_fetch: a request's last read without a patch write");
    end
`endif
endmodule
