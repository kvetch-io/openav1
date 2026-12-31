// Self-guided loop restoration (spec 7.17.3) at rate, for one plane of lr_stream: lines of N samples in, filtered lines out
// (docs/sgr-rate.md). A row is the a2 / b2 values of N + 2 box positions, x - 1 .. x + N, around one line.
// In: line after line of a segment column, N + 6 samples each (x - 3 .. x + N + 2). The window keeps the last six.
//   in_row = 1: with this line the row two lines above it is complete (at least four lines came before it since the column's
//   or the stripe's start); in_par is that row's parity in the plane. The next line may come row_t clocks later, a line after
//   one without in_row in the next clock.
// Rows, C1 columns a clock for radius 1 (pass 1), C0 for radius 2 (pass 0), each with its own lanes:
//   radius 1: the columns 1 .. N + 4 of the window's lines 1 .. 3; position k is the sum of the columns k + 1 .. k + 3;
//   radius 2: on odd rows only, since an even row has no weight in pass 0. So it has two rows' time, and reads the lines
//     one place further down once the next line has come in (late). Columns 0 .. N + 5; position k: columns k .. k + 4.
//   A column read in clock c (radius 2: out of registers filled a clock before): column sums in c + 1, box sums in c + 2,
//   a2 / b2 (lr_sgr_ab) in c + 6, in the ring in c + 7 (LAT).
// The rings hold the last four rows of radius 1 and the last two (odd) rows of radius 2.
// Out: the line three above the newest one needs the rows above, of and below it. lr_stream says so (fire, a clock after the
//   line is in the window) and lr_sgr_f starts DF clocks after the line came in, when the last position of its first
//   beat is there; the positions of the later beats come in time. The line's source samples and its place wait in a queue (FD).
// set and xqd hold from a stripe's first line until busy falls.
module lr_sgr_eng
  import px_pkg::*;
  import lr_pkg::*;
#(
    parameter int N = 8,                     // samples of a segment line
    parameter int C1 = 3,                    // columns a clock, radius 1
    parameter int C0 = 2,                    // columns a clock, radius 2
    parameter int L = 2,                     // samples a clock of the line filter
    parameter int TW = 24                    // a line's tag
) (
    input  logic                    clk,
    input  logic                    rst,
    input  logic [3:0]              bd,
    input  logic                    half,    // the segment has four samples, in a build for eight
    output logic [3:0]              row_t,   // clocks from a line with in_row to the next line
    input  logic [3:0]              set,
    input  logic [15:0]             xqd,
    input  logic                    in_v,
    input  logic                    in_row,
    input  logic                    in_par,
    input  logic [(N+6)*PW-1:0]     in_px,
    output logic [5:0][(N+6)*PW-1:0] win,    // the last six lines (0 the newest)
    input  logic                    fire,    // in the second clock of a line in the window: the line three above it goes out
    input  logic                    fire_odd,// that line's parity
    input  logic [N*PW-1:0]         fire_raw,// its source samples; those from fire_nv on leave as they are
    input  logic [3:0]              fire_nv,
    input  logic [TW-1:0]           fire_tag,
    output logic                    busy,    // a line has not started in the line filter yet: set and xqd must hold, and nothing else may come out
    output logic                    out_v,
    output logic [N*PW-1:0]         out,
    output logic [TW-1:0]           out_tag
);
    // ---------------------------------------------------------------- the schedule, from the parameters
    function automatic int cdiv(input int a, input int b); cdiv = (a + b - 1) / b; endfunction
    function automatic int max2(input int a, input int b); max2 = (a > b) ? a : b; endfunction
    function automatic int row_clocks(input int n);          // radius 1's columns, half of radius 2's, the line filter's beats
        row_clocks = max2(max2(cdiv(n + 4, C1), cdiv(cdiv(n + 6, C0), 2)), cdiv(n, L));
    endfunction
    localparam int LAT = 7;
    function automatic int start_delay();                    // beat b reads the positions b L .. b L + L + 1
        start_delay = 0;
        for (int b = 0; b < N / L; b++) begin
            start_delay = max2(start_delay, (b * L + L + 3) / C1 + LAT - b);
            start_delay = max2(start_delay, (b * L + L + 5) / C0 + LAT - b);
        end
    endfunction
    localparam int T = row_clocks(N), TH = row_clocks(4);
    localparam int N1 = cdiv(N + 4, C1), N1H = cdiv(8, C1);  // clocks of a row's columns, radius 1
    localparam int N0 = cdiv(N + 6, C0), N0H = cdiv(10, C0); // radius 2
    localparam int DF = start_delay();
    localparam int FD = cdiv(DF - 1, (N == 8) ? TH : T);     // lines that wait at the same time
    localparam int FAW = (FD > 1) ? $clog2(FD) : 1;
    assign row_t = half ? 4'(TH) : 4'(T);

    // ---------------------------------------------------------------- the window and the walks over its columns
    logic        run1, run0, late;
    logic [3:0]  i1, i0;
    logic        end1, end0;
    logic [1:0]  ci1;                        // the ring's row that the newest line completes, radius 1
    logic        ci0;                        // the newest odd row, radius 2
    logic        late_n;
    logic [3:0]  i0_n;
    assign late_n = in_v ? !(in_row && in_par) : late;
    assign i0_n = (in_v && in_row && in_par) ? 4'd0 : i0 + 4'd1;
    assign end1 = i1 == (half ? 4'(N1H - 1) : 4'(N1 - 1));
    assign end0 = i0 == (half ? 4'(N0H - 1) : 4'(N0 - 1));
    always_ff @(posedge clk) begin
        if (in_v) begin
            win <= {win[4:0], in_px};
        end
        late <= late_n;
        run1 <= (in_v && in_row) || (run1 && !end1);
        run0 <= (in_v && in_row && in_par) || (run0 && !end0);
        i1 <= (in_v && in_row) ? 4'd0 : i1 + 4'd1;
        i0 <= i0_n;
        if (in_v && in_row) begin ci1 <= ci1 + 2'd1; if (in_par) ci0 <= !ci0; end
        if (rst) begin run1 <= 1'b0; run0 <= 1'b0; ci1 <= 2'd3; ci0 <= 1'b1; end
    end

    // ---------------------------------------------------------------- column sums and box sums, oldest column first
    logic [22:0] n1a [C1], n0a [C0];         // the sums of squares and samples of the columns read in this clock
    logic [12:0] n1b [C1], n0b [C0];
    // Radius 2's columns of clock i0 come from registers, chosen a clock before from the window's next state: the choice and the
    // five squares in one clock were the slowest path of the filter chain (K60-32). No line comes in while late is up and the walk
    // still runs (checked below), so late needs no look at in_v.
    logic [PW-1:0] c0 [C0][5];
    always_ff @(posedge clk)
        for (int l = 0; l < C0; l++) for (int r = 0; r < 5; r++) begin
            c0[l][r] <= '0;
            for (int i = 0; i < N0; i++) if (i0_n == 4'(i) && i * C0 + l < N + 6)
                c0[l][r] <= (in_v && !late_n && i == 0) ? ((r == 0) ? in_px[l * PW +: PW] : win[(r + 5) % 6][l * PW +: PW])      // the line that comes in starts the walk
                          : late ? win[r + 1][(i * C0 + l) * PW +: PW] : win[r][(i * C0 + l) * PW +: PW];
        end
    logic [22:0] k1a [C1 + 2], k0a [C0 + 4];
    logic [12:0] k1b [C1 + 2], k0b [C0 + 4];
    logic [24:0] x1a [C1], x0a [C0];
    logic [14:0] x1b [C1], x0b [C0];
    always_comb begin
        for (int l = 0; l < C1; l++) begin
            n1a[l] = '0; n1b[l] = '0;
            for (int r = 0; r < 3; r++) begin
                logic [9:0] c;
                c = '0;
                for (int i = 0; i < N1; i++) if (i1 == 4'(i) && 1 + i * C1 + l < N + 6) c = win[1 + r][(1 + i * C1 + l) * PW +: PW];
                n1a[l] = n1a[l] + 23'(20'(c) * 20'(c)); n1b[l] = n1b[l] + 13'(c);
            end
        end
        for (int l = 0; l < C0; l++) begin
            n0a[l] = '0; n0b[l] = '0;
            for (int r = 0; r < 5; r++) begin
                n0a[l] = n0a[l] + 23'(20'(c0[l][r]) * 20'(c0[l][r])); n0b[l] = n0b[l] + 13'(c0[l][r]);
            end
        end
    end
    always_ff @(posedge clk) begin
        for (int l = 0; l < 2; l++) begin k1a[l] <= k1a[l + C1]; k1b[l] <= k1b[l + C1]; end
        for (int l = 0; l < C1; l++) begin k1a[l + 2] <= n1a[l]; k1b[l + 2] <= n1b[l]; end
        for (int l = 0; l < 4; l++) begin k0a[l] <= k0a[l + C0]; k0b[l] <= k0b[l + C0]; end
        for (int l = 0; l < C0; l++) begin k0a[l + 4] <= n0a[l]; k0b[l + 4] <= n0b[l]; end
        for (int l = 0; l < C1; l++) begin
            x1a[l] <= 25'(k1a[l]) + 25'(k1a[l + 1]) + 25'(k1a[l + 2]);
            x1b[l] <= 15'(k1b[l]) + 15'(k1b[l + 1]) + 15'(k1b[l + 2]);
        end
        for (int l = 0; l < C0; l++) begin
            x0a[l] <= 25'(k0a[l]) + 25'(k0a[l + 1]) + 25'(k0a[l + 2]) + 25'(k0a[l + 3]) + 25'(k0a[l + 4]);
            x0b[l] <= 15'(k0b[l]) + 15'(k0b[l + 1]) + 15'(k0b[l + 2]) + 15'(k0b[l + 3]) + 15'(k0b[l + 4]);
        end
    end

    // ---------------------------------------------------------------- a2 / b2, into the rings
    // lane l gives position i C1 + l - 2 of radius 1 in the walk's clock i, i C0 + l - 4 of radius 2
    logic [5:0]  rv1, rv0;                   // the walks, a clock later each: [1] at the box sums, [5] at a2 / b2
    logic [3:0]  w1, w0;                     // the walk's clock again, at a2 / b2
    logic [1:0]  wi1;                        // the ring's row being written
    logic        wi0;
    logic [26:0] ab1 [C1], ab0 [C0];
    logic [26:0] ring1 [4][N + 2], ring0 [2][N + 2];
    logic        we1, we0;                   // w1's and w0's last clock
    assign we1 = w1 == (half ? 4'(N1H - 1) : 4'(N1 - 1));
    assign we0 = w0 == (half ? 4'(N0H - 1) : 4'(N0 - 1));
    always_ff @(posedge clk) begin
        rv1 <= {rv1[4:0], run1}; rv0 <= {rv0[4:0], run0};
        w1 <= (rv1[5] && !we1) ? w1 + 4'd1 : 4'd0;
        w0 <= (rv0[5] && !we0) ? w0 + 4'd1 : 4'd0;
        if (rv1[5] && we1) wi1 <= wi1 + 2'd1;
        if (rv0[5] && we0) wi0 <= !wi0;
        for (int p = 0; p < N + 2; p++) begin
            if (rv1[5] && w1 == 4'((p + 2) / C1)) ring1[wi1][p] <= ab1[(p + 2) % C1];
            if (rv0[5] && w0 == 4'((p + 4) / C0)) ring0[wi0][p] <= ab0[(p + 4) % C0];
        end
        if (rst) begin rv1 <= '0; rv0 <= '0; w1 <= '0; w0 <= '0; wi1 <= '0; wi0 <= 1'b0; end
    end
    logic [C1-1:0] lv1;                      // the lane's position is one of the row's (used by lr_sgr_ab's checks only)
    logic [C0-1:0] lv0;
    logic [3:0]    j1, j0, b1, b0;           // the walks' clocks a clock later, at the box sums
    always_ff @(posedge clk) begin j1 <= i1; b1 <= j1; j0 <= i0; b0 <= j0; end
    always_comb begin
        for (int l = 0; l < C1; l++) lv1[l] = rv1[1] && 32'(b1) * C1 + l >= 2 && 32'(b1) * C1 + l - 2 < (half ? 6 : N + 2);
        for (int l = 0; l < C0; l++) lv0[l] = rv0[1] && 32'(b0) * C0 + l >= 4 && 32'(b0) * C0 + l - 4 < (half ? 6 : N + 2);
    end
    generate
        for (genvar l = 0; l < C1; l++) begin : g_r1
            lr_sgr_ab u_ab (.clk, .rst, .v_in(lv1[l]), .bd, .r1(1'b1), .s(sgr_s(set, 1'b1)), .box_a(x1a[l]), .box_b(x1b[l]),
                            .v_out(), .a2(ab1[l][26:18]), .b2(ab1[l][17:0]));
        end
        for (genvar l = 0; l < C0; l++) begin : g_r2
            lr_sgr_ab u_ab (.clk, .rst, .v_in(lv0[l]), .bd, .r1(1'b0), .s(sgr_s(set, 1'b0)), .box_a(x0a[l]), .box_b(x0b[l]),
                            .v_out(), .a2(ab0[l][26:18]), .b2(ab0[l][17:0]));
        end
    endgenerate

    // ---------------------------------------------------------------- the lines that wait for their rows, and the line filter
    typedef struct packed {
        logic [N*PW-1:0] raw;
        logic [3:0]      nv;
        logic [TW-1:0]   tag;
        logic            odd;
        logic [1:0]      r1;                 // the ring's row below the line, radius 1
        logic            r0;                 // the newest odd row: the line's own (odd) or the one below it (even)
    } line_t;
    line_t           q [FD];
    line_t           hd, cur, now;           // the oldest that waits; the one in the line filter; the one whose rows are read
    logic [FAW-1:0]  qw, qr;
    logic [DF-2:0]   go_sr;
    logic            go;                     // lr_sgr_f starts: the rows are read from this clock on
    logic            en0, en1;
    logic signed [7:0] fw0, fw1;
    logic [15:0]     sp;
    logic [TW-1:0]   tag1, tag2;
    assign sp = sgr_params(set);
    assign go = go_sr[DF-2];
    // A line leaves N / L + 3 clocks after go. The next unit is read in the first clock without busy, and its first line may
    // leave seven clocks after that one (a Wiener line behind carried lines): never in the same clock.
    assign busy = fire || (|go_sr[DF-3:0]) || (N / L + 3 >= 7 && go);
    assign hd = q[qr];
    assign now = go ? hd : cur;
    always_ff @(posedge clk) begin
        go_sr <= {go_sr[DF-3:0], fire};
        if (fire) begin
            q[qw] <= '{raw: fire_raw, nv: fire_nv, tag: fire_tag, odd: fire_odd, r1: ci1, r0: ci0};
            qw <= (qw == FAW'(FD - 1)) ? '0 : qw + FAW'(1);
        end
        if (go) begin
            cur <= hd; qr <= (qr == FAW'(FD - 1)) ? '0 : qr + FAW'(1);
            en0 <= sp[15:14] != 2'd0; en1 <= sp[6:5] != 2'd0; fw0 <= xqd[7:0]; fw1 <= xqd[15:8];
        end
        tag1 <= cur.tag; tag2 <= tag1; out_tag <= tag2;
        if (rst) begin go_sr <= '0; qw <= '0; qr <= '0; end
    end
    logic [(N+2)*27-1:0] r0m, r0p, r1m, r1c, r1p;
    always_comb for (int p = 0; p < N + 2; p++) begin
        r0p[p * 27 +: 27] = ring0[now.r0][p]; r0m[p * 27 +: 27] = ring0[!now.r0][p];
        r1p[p * 27 +: 27] = ring1[now.r1][p]; r1c[p * 27 +: 27] = ring1[{now.r1 - 2'd1}][p]; r1m[p * 27 +: 27] = ring1[{now.r1 - 2'd2}][p];
    end
    lr_sgr_f #(.N(N), .L(L)) u_f (.clk, .rst, .v_in(go), .bd, .half, .odd(now.odd), .en0, .en1, .w0(fw0), .w1(fw1),
                                  .ab0_m(r0m), .ab0_p(r0p), .ab1_m(r1m), .ab1_c(r1c), .ab1_p(r1p),
                                  .pix(cur.raw), .nv(cur.nv), .last(), .v_out(out_v), .out);
`ifndef SYNTHESIS
    // The schedule's hazards: every position is read from the row it belongs to, that is after it was written and before the
    // ring comes round; the window does not move under a walk; no more lines wait than the queue holds
    int  n_row, n_odd, wr_row, wr_odd, n_wait;               // rows begun and rows written, since reset
    int  at1 [4][N + 2], at0 [2][N + 2];                     // which row a place of the rings holds
    int  q1 [FD], q0 [FD], c1n, c0n, e1, e0, rb;
    logic rd;
    always_comb begin e1 = go ? q1[qr] : c1n; e0 = go ? q0[qr] : c0n; rd = go || rb != 0; end
    always_ff @(posedge clk) begin
        if (rst) begin
            n_row <= 0; n_odd <= 0; wr_row <= 1; wr_odd <= 1; n_wait <= 0; rb <= 0;
            for (int p = 0; p < N + 2; p++) begin for (int r = 0; r < 4; r++) at1[r][p] <= -1; for (int r = 0; r < 2; r++) at0[r][p] <= -1; end
        end else begin
            if (in_v && in_row) begin n_row <= n_row + 1; if (in_par) n_odd <= n_odd + 1; end
            if (rv1[5] && we1) wr_row <= wr_row + 1;
            if (rv0[5] && we0) wr_odd <= wr_odd + 1;
            for (int p = 0; p < N + 2; p++) begin
                if (rv1[5] && w1 == 4'((p + 2) / C1)) at1[wi1][p] <= wr_row;
                if (rv0[5] && w0 == 4'((p + 4) / C0)) at0[wi0][p] <= wr_odd;
            end
            for (int l = 0; l < C0; l++) for (int r = 0; r < 5; r++) for (int i = 0; i < N0; i++)
                if (run0 && i0 == 4'(i) && i * C0 + l < N + 6 && c0[l][r] != win[r + 32'(late)][(i * C0 + l) * PW +: PW])
                    $fatal(1, "lr_sgr_eng: radius 2, clock %0d, lane %0d, line %0d: the register does not hold the window's sample", i, l, r);
            if (in_v && run1 && !end1) $fatal(1, "lr_sgr_eng: the window moves under a row of radius 1");
            if (in_v && run0 && !end0 && (late || in_row && in_par)) $fatal(1, "lr_sgr_eng: the window moves under a row of radius 2");
            n_wait <= n_wait + 32'(fire) - 32'(go);
            if (fire && !go && n_wait == FD) $fatal(1, "lr_sgr_eng: %0d lines wait, the queue holds %0d", n_wait + 1, FD);
            if (fire) begin q1[qw] <= n_row; q0[qw] <= n_odd; end
            if (go) begin c1n <= q1[qr]; c0n <= q0[qr]; end
            if (go && rb != 0) $fatal(1, "lr_sgr_eng: a line starts while the rows of the one before are read");
            rb <= (go || rb != 0) ? ((rb == (half ? 4 : N) / L - 1) ? 0 : rb + 1) : 0;
            if (rd) for (int p = rb * L; p < rb * L + L + 2; p++) begin
                for (int k = 0; k < 3; k++) if (at1[{now.r1 - 2'(k)}][p] != e1 - k)
                    $fatal(1, "lr_sgr_eng: radius 1, position %0d: row %0d wanted, the ring holds %0d", p, e1 - k, at1[{now.r1 - 2'(k)}][p]);
                if (at0[now.r0][p] != e0 || (!now.odd && at0[!now.r0][p] != e0 - 1))
                    $fatal(1, "lr_sgr_eng: radius 2, position %0d: odd row %0d wanted, the ring holds %0d and %0d", p, e0, at0[now.r0][p], at0[!now.r0][p]);
            end
        end
    end
    initial if ((N != 8 && N != 4) || T < 2 || (N == 8 && TH < 2)) $fatal(1, "lr_sgr_eng: N %0d, %0d clocks a row", N, T);
`endif
endmodule
