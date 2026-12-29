// The final picture's ring (fb2, K60-265; by strips since K60-266): NS slots for 128 columns of a band each, written by the filter chain, read by
// the picture flush. Single-port memories at clk, no arbiter and no queue: nothing in here ever waits.
//
//   slot       128 x 128 luma samples and 64 x 64 of each chroma plane (4:2:0 or no colour: a window build has nothing else). Bands of 64-line
//              superblocks use up to 83 of the lines. Which unit of the picture has which slot: rtl/pic_slots.sv
//   memories   a slot has its own for each plane; two banks, the even and the odd groups of four samples (x / 4); a word is one group:
//              2 x 2,048 words of luma, 2 x 512 of each chroma plane
//   write      each plane's line segment as the chain sends it, in the same clock as the others': two groups of luma at an even
//              column (both banks), one group of a chroma plane (one bank)
//   read       eight samples a clock, the groups at rd_x and rd_x + 4, rd_x a multiple of 8: one of each bank. On rd_data two clocks
//              later, for that one clock. The flush names the slot and the line in it itself (rtl/pic_flush.sv)
//   lines      a band sends the lines from 19 (chroma 15) above its first one to 19 (15) above its end, the first band from its first, the last
//              one to its end. Line 0 of a slot is the first of them
//
// WHY ONE PORT IS ENOUGH. The memories of a plane's slot share one address, so a slot must not be read and written in one clock. It never is:
// the flush reads a slot only when every plane has written the strip it belongs to, and it is written again only when the flush has read it for
// the last time. rtl/pic_slots.sv keeps both rules and checks them, tb/formal/strip_slots.py proves them, and the check here stops the
// simulation if a slot is asked for both all the same (the write would win, the read be lost).
//
// Latency: a segment is in its memory three clocks after the chain sent it; the flush needs longer from a strip given to its first read.
module pic_ring
  import px_pkg::*;
#(
    parameter int FBX = 12,                                  // log2 of the picture's width in samples
    parameter int CW = FBX - 2,
    parameter int NS = 11,                                   // slots
    parameter int STRIP = 512
) (
    input  logic                    clk,
    input  logic                    rst,
    input  logic                    start,                   // a frame starts: every slot is free
    // the picture and the band: rtl/pic_slots.sv
    input  logic                    mono,
    input  logic [5:0]              n_unit,
    input  logic                    use_sr,
    input  logic [4:0]              sr_denom,
    input  logic                    band_go, band_end, band_twos,
    input  logic                    band_first,              // the picture's first band (stable from band_go to band_end)
    input  logic [CW:0]             cd_col,
    output logic                    hold,
    output logic                    strip, closed,
    input  logic [2:0]              free,
    // the chain's segments (fc_top's outputs); in_y counts from the band's first line, negative above it
    input  logic [2:0]              in_valid,
    input  logic [2:0][8*PW-1:0]    in_line,
    input  logic [2:0][1:0]         in_n4,                   // groups in the segment: 2 in luma, 1 in chroma (checked)
    input  logic [2:0][CW-1:0]      in_col,                  // the first group's column
    input  logic signed [2:0][8:0]  in_y,
    output logic                    busy,                    // a segment has not reached its memory's request register
    // the flush
    input  logic                    rd_re,
    input  logic [1:0]              rd_plane,
    input  logic [3:0]              rd_slot,
    input  logic [6:0]              rd_line,                 // the line in the slot
    input  logic [3:0]              rd_pair,                 // eight samples of 128 (64)
    output logic [8*PW-1:0]         rd_data
);
    // ---------------------------------------------------------------- the segments, registered: slot, line in the slot, data
    logic [2:0][3:0]        in_slot;
    logic [2:0]             w_v;
    logic [2:0][3:0]        w_s0, w_s;                       // the unit's slot; the segment's
    logic [2:0][7:0]        w_l;
    logic [2:0][4:0]        w_col;                           // groups in the unit
    logic [2:0][8*PW-1:0]   w_d;
    pic_slots #(.NS(NS), .STRIP(STRIP), .CW(CW)) u_slots (.clk, .rst(rst || start), .mono, .n_unit, .use_sr, .sr_denom,
        .band_go, .band_end, .band_twos, .cd_col, .hold, .in_valid, .in_col, .in_slot, .strip, .closed, .free);
    always_ff @(posedge clk) begin
        w_v <= rst ? 3'b0 : in_valid;
        for (int p = 0; p < 3; p++) if (in_valid[p]) begin
            w_l[p] <= 8'(9'(in_y[p]) + (band_first ? 9'd0 : (p == 0) ? 9'd19 : 9'd15));
            w_s0[p] <= in_slot[p]; w_col[p] <= in_col[p][4:0]; w_d[p] <= in_line[p];
        end
    end
    assign busy = |w_v;
    always_comb for (int p = 0; p < 3; p++) begin            // lines past the slot: its neighbour's
        w_s[p] = w_s0[p];
        if ((p == 0) ? w_l[p][7] : w_l[p][6]) w_s[p] = (w_s0[p] == 4'(NS - 1)) ? 4'd0 : w_s0[p] + 4'd1;
    end

    // ---------------------------------------------------------------- the memories
    logic [3:0]             r_s1, r_s2;
    logic [1:0]             r_p1, r_p2;
    logic                   r_v1;                            // a read is in the request registers
    always_ff @(posedge clk) begin
        r_v1 <= rd_re && !rst;
        if (rd_re) begin r_p1 <= rd_plane; r_s1 <= rd_slot; end
        if (r_v1) begin r_p2 <= r_p1; r_s2 <= r_s1; end
    end
    logic [8*PW-1:0]        s_q [3][NS];
`ifndef SYNTHESIS
    logic                   s_clash [3][NS];                 // the slot is asked for a write and a read
`endif
    for (genvar p = 0; p < 3; p++) begin : g_p
        localparam int XB = (p == 0) ? 4 : 3;                // pairs of groups in a line
        localparam int LB = (p == 0) ? 7 : 6;
        localparam int AW = XB + LB;                         // a bank's words in the slot: 1 << AW
        for (genvar s = 0; s < NS; s++) begin : g_s
            // the slot's request register: one command for its two memories
            logic                wr, rd, c_we;
            logic [1:0]          c_en;
            logic [AW-1:0]       c_a;
            logic [((p == 0) ? 8 : 4)*PW-1:0] c_d;
            assign wr = w_v[p] && (w_s[p] == 4'(s));
            assign rd = rd_re && (rd_plane == 2'(p)) && (rd_slot == 4'(s));
`ifndef SYNTHESIS
            assign s_clash[p][s] = wr && rd && !rst;
`endif
            always_ff @(posedge clk) begin
                c_we <= wr;
                c_en[0] <= !rst && ((wr && (p == 0 || !w_col[p][0])) || (rd && !wr));
                c_en[1] <= !rst && ((wr && (p == 0 ||  w_col[p][0])) || (rd && !wr));
                if (wr || rd) c_a <= wr ? {w_l[p][LB-1:0], w_col[p][XB:1]} : {rd_line[LB-1:0], rd_pair[XB-1:0]};
                if (wr) c_d <= w_d[p][$bits(c_d)-1:0];
            end
            sram_1rw #(.DW(4*PW), .AW(AW)) u_even (.clk, .en(c_en[0]), .we(c_we), .a(c_a), .d(c_d[0 +: 4*PW]), .q(s_q[p][s][0 +: 4*PW]));
            sram_1rw #(.DW(4*PW), .AW(AW)) u_odd  (.clk, .en(c_en[1]), .we(c_we), .a(c_a), .d(c_d[$bits(c_d)-1 -: 4*PW]), .q(s_q[p][s][4*PW +: 4*PW]));
        end
    end
    logic [8*PW-1:0]        q;
    always_comb begin
        q = '0;
        for (int p = 0; p < 3; p++) for (int s = 0; s < NS; s++) if (r_p2 == 2'(p) && r_s2 == 4'(s)) q |= s_q[p][s];
    end
`ifdef SYNTHESIS
    assign rd_data = q;
    logic unused; assign unused = ^in_n4;
`else
    // a clock without a read's words shows noise, and so does a read that met a write in its slot (with +ring_clash_go, which lets the
    // simulation go on there, the written word is lost too)
    logic [31:0] noise; logic r_v2, bad1, bad2; bit clash_go;
    initial clash_go = $test$plusargs("ring_clash_go");
    always_ff @(posedge clk) begin
        noise <= $urandom; r_v2 <= r_v1 && !rst; bad1 <= 1'b0; bad2 <= bad1;
        for (int p = 0; p < 3; p++) for (int s = 0; s < NS; s++) if (s_clash[p][s]) begin
            bad1 <= 1'b1;
            if (!clash_go) $fatal(1, "pic_ring: plane %0d, slot %0d read (line %0d) and written (line %0d) in one clock: one port is not enough", p, s, rd_line, w_l[p]);
        end
        if (!rst) for (int p = 0; p < 3; p++) if (in_valid[p]) begin
            if (in_n4[p] != ((p == 0) ? 2'd2 : 2'd1)) $fatal(1, "pic_ring: a segment of %0d groups in plane %0d", in_n4[p], p);
            if (p == 0 && in_col[p][0]) $fatal(1, "pic_ring: a luma segment at the odd column %0d", in_col[p]);
        end
        if (!rst) for (int p = 0; p < 3; p++) if (w_v[p] && 32'(w_l[p]) >= ((u_slots.twos ? 256 : 128) >> int'(p != 0)))
            $fatal(1, "pic_ring: plane %0d writes line %0d of a unit", p, w_l[p]);
        if (!rst && rd_re && 32'(rd_slot) >= NS) $fatal(1, "pic_ring: a read of slot %0d", rd_slot);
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
