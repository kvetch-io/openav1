// The final picture's ring (fb2, K60-265): WIN superblock rows of the full width, written by the filter chain, read by the picture
// flush. Single-port memories at clk, no arbiter and no queue: nothing ever waits.
//
//   memories   a plane has its own; two banks, the even and the odd groups of four samples (x / 4); a word is one group. A slot, the
//              place of one superblock row, is whole memories: up to 4,096 words each, 144 of them for a 4K ring of 128-line rows
//   write      each plane's line segment as the chain sends it, in the same clock as the others': two groups of luma at an even
//              column (both banks), one group of a 4:2:0 chroma plane (one bank)
//   read       eight samples a clock, the groups at rd_x and rd_x + 4, rd_x a multiple of 8: one of each bank. On rd_data two clocks
//              later, for that one clock
//
// WHY ONE PORT IS ENOUGH. The memories of a plane's slot share one address, so a slot must not be read and written in one clock. It never is:
//   (1) a row is released to the flush only when no band writes it any more
//   (2) a band starts only when the rows whose slots it writes have left (dec_top's hold_fc)
//   (3) the flush reads only rows released and not yet reported flushed
// So with f rows flushed and r released, reads are of rows f .. r - 1 and writes of rows r .. f + WIN - 1: two different rows less than
// WIN apart, never one slot. dec_top checks the three rules in every simulation, tb/formal/ring_rules.py proves (1) and (2) of its
// counters, and the check here stops the simulation if a slot is asked for both all the same (the write would win, the read be lost).
//
// Latency: a segment is in its memory three clocks after the chain sent it, a read asked for after `busy` fell finds it.
module pic_ring
  import px_pkg::*;
#(
    parameter int FBX = 12,                                  // log2 of the picture's width / height in samples
    parameter int FBY = 12,
    parameter int CW = FBX - 2,
    parameter int WIN = 3,                                   // superblock rows in the ring; 0: the whole picture
    parameter int SB128 = 1                                  // 1: slots of 128 lines (rows of 64 use half of one), 0: of 64
) (
    input  logic                    clk,
    input  logic                    rst,
    input  logic                    sb128,                   // the stream's superblock size
    // the chain's segments (fc_top's outputs); y0: the band's first line in each plane, in_y counts from it
    input  logic [2:0][FBY-1:0]     y0,
    input  logic [2:0]              in_valid,
    input  logic [2:0][8*PW-1:0]    in_line,
    input  logic [2:0][1:0]         in_n4,                   // groups in the segment: 2 in luma, 1 in chroma (checked)
    input  logic [2:0][CW-1:0]      in_col,                  // the first group's column
    input  logic signed [2:0][8:0]  in_y,
    output logic                    busy,                    // a segment has not reached its memory's request register
    // the flush
    input  logic                    rd_re,
    input  logic [1:0]              rd_plane,
    input  logic [FBX-1:0]          rd_x,
    input  logic [FBY-1:0]          rd_y,
    output logic [8*PW-1:0]         rd_data
);
    localparam int LL  = (SB128 != 0) ? 7 : 6;               // log2 of a slot's luma lines
    localparam int NS  = (WIN > 0) ? WIN : (1 << (FBY - LL));
    localparam int SLW = (NS > 1) ? $clog2(NS) : 1;
    localparam int PXW8 = FBX - 3;                           // a luma line's pairs of groups
    localparam int NROW = 1 << (FBY - 6);                    // superblock rows of 64 lines a y can address

    logic big;
    assign big = (SB128 != 0) && sb128;
    // the slot of a superblock row, as a table (a modulo by 3 is a divider to synthesis)
    function automatic logic [SLW-1:0] slot_of(input logic [FBY-7:0] row);
        slot_of = '0;
        for (int r = 0; r < NROW; r++) if (row == (FBY-6)'(r)) slot_of = SLW'(r % NS);
    endfunction
    // y in luma's scale (chroma's doubled) -> superblock row
    function automatic logic [SLW-1:0] y_slot(input logic chroma, input logic [FBY-1:0] y, input logic b);
        logic [FBY-1:0] yl;
        yl = chroma ? {y[FBY-2:0], 1'b0} : y;
        return slot_of(b ? (FBY-6)'(yl >> 7) : yl[FBY-1:6]);
    endfunction
    // the line in the slot; a row of 64 lines leaves the slot's upper half alone
    function automatic logic [6:0] y_line(input logic chroma, input logic [6:0] y, input logic b);
        return chroma ? {1'b0, b & y[5], y[4:0]} : {b & y[6], y[5:0]};
    endfunction

    // ---------------------------------------------------------------- the segments, registered: picture line and data
    logic [2:0]             w_v;
    logic [2:0][FBY-1:0]    w_y;
    logic [2:0][CW-1:0]     w_col;
    logic [2:0][8*PW-1:0]   w_d;
    always_ff @(posedge clk) begin
        w_v <= rst ? 3'b0 : in_valid;
        for (int p = 0; p < 3; p++) if (in_valid[p]) begin
            w_y[p] <= y0[p] + FBY'($signed(in_y[p]));        // a slice of a packed array is unsigned: the sign is restored here
            w_col[p] <= in_col[p]; w_d[p] <= in_line[p];
        end
    end
    assign busy = |w_v;

    // ---------------------------------------------------------------- a plane's slots
    logic [2:0][SLW-1:0]    w_s;
    logic [2:0][6:0]        w_l;
    logic [SLW-1:0]         r_s, r_s1, r_s2;
    logic [6:0]             r_l;
    logic [1:0]             r_p1, r_p2;
    logic                   r_v1;                            // a read is in the request registers
    always_comb begin
        for (int p = 0; p < 3; p++) begin w_s[p] = y_slot(p != 0, w_y[p], big); w_l[p] = y_line(p != 0, w_y[p][6:0], big); end
        r_s = y_slot(rd_plane != 2'd0, rd_y, big); r_l = y_line(rd_plane != 2'd0, rd_y[6:0], big);
    end
    always_ff @(posedge clk) begin
        r_v1 <= rd_re && !rst;
        if (rd_re) begin r_p1 <= rd_plane; r_s1 <= r_s; end
        if (r_v1) begin r_p2 <= r_p1; r_s2 <= r_s1; end
    end
    logic [8*PW-1:0]        s_q [3][NS];
`ifndef SYNTHESIS
    logic                   s_clash [3][NS];                 // the slot is asked for a write and a read
`endif
    for (genvar p = 0; p < 3; p++) begin : g_p
        localparam int XB = (p == 0) ? PXW8 : PXW8 - 1;      // pairs of groups in a line
        localparam int LB = (p == 0) ? LL : LL - 1;
        localparam int AW = XB + LB;                         // a bank's words in the slot: 1 << AW
        localparam int MA = (AW < 12) ? AW : 12;             // of them in one memory
        localparam int NM = 1 << (AW - MA);
        for (genvar s = 0; s < NS; s++) begin : g_s
            // the slot's request register: one command for all its memories
            logic                wr, rd, c_we;
            logic [1:0]          c_en;
            logic [AW-1:0]       c_a;
            logic [((p == 0) ? 8 : 4)*PW-1:0] c_d;
            assign wr = w_v[p] && (w_s[p] == SLW'(s));
            assign rd = rd_re && (rd_plane == 2'(p)) && (r_s == SLW'(s));
`ifndef SYNTHESIS
            assign s_clash[p][s] = wr && rd && !rst;
`endif
            always_ff @(posedge clk) begin
                c_we <= wr;
                c_en[0] <= !rst && ((wr && (p == 0 || !w_col[p][0])) || (rd && !wr));
                c_en[1] <= !rst && ((wr && (p == 0 ||  w_col[p][0])) || (rd && !wr));
                if (wr || rd) c_a <= wr ? {w_l[p][LB-1:0], w_col[p][XB:1]} : {r_l[LB-1:0], rd_x[XB+2:3]};
                if (wr) c_d <= w_d[p][$bits(c_d)-1:0];
            end
            logic [2*4*PW-1:0]   m_q [NM];
            for (genvar m = 0; m < NM; m++) begin : g_m
                logic hit;
                if (NM > 1) begin : g_hit assign hit = (c_a[AW-1:MA] == (AW-MA)'(m)); end else begin : g_one assign hit = 1'b1; end
                sram_1rw #(.DW(4*PW), .AW(MA)) u_even (.clk, .en(c_en[0] && hit), .we(c_we), .a(c_a[MA-1:0]), .d(c_d[0 +: 4*PW]), .q(m_q[m][0 +: 4*PW]));
                sram_1rw #(.DW(4*PW), .AW(MA)) u_odd  (.clk, .en(c_en[1] && hit), .we(c_we), .a(c_a[MA-1:0]), .d(c_d[$bits(c_d)-1 -: 4*PW]), .q(m_q[m][4*PW +: 4*PW]));
            end
            if (NM > 1) begin : g_sel
                logic [AW-MA-1:0] sel;                       // the memory read last
                always_ff @(posedge clk) if (c_en[0] && !c_we) sel <= c_a[AW-1:MA];
                assign s_q[p][s] = m_q[sel];
            end else begin : g_q
                assign s_q[p][s] = m_q[0];
            end
        end
    end
    logic [8*PW-1:0]        q;
    always_comb begin
        q = '0;
        for (int p = 0; p < 3; p++) for (int s = 0; s < NS; s++) if (r_p2 == 2'(p) && r_s2 == SLW'(s)) q |= s_q[p][s];
    end
`ifdef SYNTHESIS
    assign rd_data = q;
    logic unused; assign unused = ^{in_n4, rd_x[2:0]};
`else
    // a clock without a read's words shows noise, and so does a read that met a write in its slot (with +ring_clash_go, which lets the
    // simulation go on there, the written word is lost too)
    logic [31:0] noise; logic r_v2, bad1, bad2; bit clash_go;
    initial clash_go = $test$plusargs("ring_clash_go");
    always_ff @(posedge clk) begin
        noise <= $urandom; r_v2 <= r_v1 && !rst; bad1 <= 1'b0; bad2 <= bad1;
        for (int p = 0; p < 3; p++) for (int s = 0; s < NS; s++) if (s_clash[p][s]) begin
            bad1 <= 1'b1;
            if (!clash_go) $fatal(1, "pic_ring: plane %0d, slot %0d read (line %0d) and written (line %0d) in one clock: one port is not enough", p, s, rd_y, w_y[p]);
        end
        if (!rst) for (int p = 0; p < 3; p++) if (in_valid[p]) begin
            if (in_n4[p] != ((p == 0) ? 2'd2 : 2'd1)) $fatal(1, "pic_ring: a segment of %0d groups in plane %0d", in_n4[p], p);
            if (p == 0 && in_col[p][0]) $fatal(1, "pic_ring: a luma segment at the odd column %0d", in_col[p]);
        end
        if (!rst && rd_re && rd_x[2:0] != 3'd0) $fatal(1, "pic_ring: a read at x %0d", rd_x);
    end
    // [ring]: how often the one port was close to not being enough
    longint n_rd, n_wr, n_both, n_plane;
    initial begin n_rd = 0; n_wr = 0; n_both = 0; n_plane = 0; end
    always @(posedge clk) if (!rst) begin
        n_rd <= n_rd + 64'(rd_re); n_wr <= n_wr + 64'(|w_v); n_both <= n_both + 64'(rd_re && (|w_v)); n_plane <= n_plane + 64'(rd_re && w_v[rd_plane]);
    end
    final $display("[ring] clocks with a read %0d, a write %0d, both %0d, both in one plane %0d", n_rd, n_wr, n_both, n_plane);
    assign rd_data = (r_v2 && !bad2) ? q : (8*PW)'({3{noise}});
`endif
endmodule
