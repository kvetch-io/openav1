  // Written for FBX=9 FB2_SLOTS=6 FL_STRIP=128 (tb/faults/blocks.txt); rtl/pic_slots.sv is part of the netlist. The wrapper keeps its own books of
  // the slots (units, slots given and free again), to hold the inputs to what the filter chain and the flush do. One place of the ring is watched,
  // any one (plane, slot, line and pair on the read port in the reset): a read of it counts, two clocks later, once both its groups have been
  // written, until a unit takes the slot again; a clock nobody reads for counts for nothing.
  localparam NSL = 6;
  function [3:0] nxt(input [3:0] s, input two); reg [4:0] n; begin n = s + (two ? 5'd2 : 5'd1); nxt = n >= NSL ? n - NSL : n; end endfunction
  wire r = rst || start; reg [2:0] w1; always @(posedge clk) w1 <= r ? 0 : in_valid;   // the segments a clock later: when the ring writes
  // the picture's registers stand still from the start on
  reg [12:0] cfg; always @(posedge clk) cfg <= {mono, n_unit, use_sr, sr_denom};
  wire still = r || {mono, n_unit, use_sr, sr_denom} == cfg;
  wire pic = n_unit != 0 && n_unit <= 4 && (use_sr ? sr_denom > 8 && sr_denom <= 16 : sr_denom == 8);
  // the band: open from band_go to band_end; the next one starts when the strips of this one are out (`closed`), two clocks behind its end at least
  reg run, bf, two; reg [2:0] age; reg [6:0] bs, fr;                  // slots given to the bands before; slots free again
  always @(posedge clk) if (r) begin run <= 0; bf <= 0; two <= 0; age <= 0; bs <= 0; fr <= 0; end else begin
    if (band_go) begin run <= 1; bf <= band_first; two <= band_twos; end
    if (band_end) begin run <= 0; bs <= bs + (two ? 2 * n_unit : n_unit); end
    age <= band_go || band_end ? 0 : age == 7 ? 7 : age + 1; fr <= fr + free;
  end
  wire band = !(band_go && (run || band_end || age < 3 || !closed)) && !(band_end && (!run || age < 3 || in_valid != 0 || w1 != 0)) && (!run || band_first == bf);
  // the segments: each plane goes through the units one by one, its slot with it
  wire [2:0] on = mono ? 3'b001 : 3'b111; wire [2:0] c; wire [2:0] last;
  wire [11:0] sl; reg [11:0] slq; always @(posedge clk) slq <= sl;
  genvar p; generate for (p = 0; p < 3; p = p + 1) begin : g_c
    reg [5:0] u; reg [3:0] s; wire [6:0] col = in_col[7 * p +: 7]; wire [5:0] iu = p == 0 ? col[6:5] : col[5:4];
    wire signed [9:0] y = $signed(in_y[9 * p +: 9]); wire signed [9:0] l = y + (band_first ? 10'sd0 : p == 0 ? 10'sd19 : 10'sd15);
    wire st = in_valid[p] && iu != u; wire [3:0] s0 = st ? nxt(s, two) : s; wire [6:0] lead = bs + ((iu + 7'd1) << two) - fr;
    wire hi = p == 0 ? l[7] : l[6]; assign sl[4 * p +: 4] = hi ? nxt(s0, 1'b0) : s0;
    always @(posedge clk) if (r) begin u <= 0; s <= 0; end else if (band_end) begin u <= 0; if (on[p]) s <= nxt(s, two); end else if (st) begin u <= iu; s <= s0; end
    reg [6:0] lc; always @(posedge clk) if (r || band_end) lc <= 0; else if (in_valid[p]) lc <= col;      // a plane goes from left to right: an even group of chroma writes both halves
    assign last[p] = !on[p] || u == n_unit - 1;
    assign c[p] = !in_valid[p] || (run && on[p] && (iu == u || iu == u + 1) && iu < n_unit && col >= lc && lead <= NSL && (p == 0 ? !col[0] : !col[6])
                  && in_n4[2 * p +: 2] == (p == 0 ? 2 : 1) && l >= 0 && l < (p == 0 ? (two ? 10'sd256 : 10'sd128) : (two ? 10'sd128 : 10'sd64)));
  end endgenerate
  // luma's CDEF: cd_col stands, or goes on by two columns, not twice in two clocks
  reg [7:0] cd; reg mv; always @(posedge clk) begin cd <= cd_col; mv <= !r && cd_col != cd; end
  wire cdef = !cd_col[0] && (r ? cd_col == 0 : (cd_col == cd || (cd_col == cd + 2 && !mv) || (cd_col == 0 && !run)));
  // the flush gives back what it has: no more than the units every plane has left
  wire fl = free <= 4 && 7'(fr + free - bs) >= 7'd64 || fr + free == bs;
  // no slot is read and written in one clock (rtl/pic_slots.sv keeps it, tb/formal/strip_slots.py proves it)
  wire [2:0] x; generate for (p = 0; p < 3; p = p + 1) begin : g_x assign x[p] = w1[p] && rd_re && rd_plane == p && rd_slot == slq[4 * p +: 4]; end endgenerate
  wire rd = !rd_re || (rd_plane != 3 && rd_slot < NSL && (rd_plane == 0 || (!rd_line[6] && !rd_pair[3])));
  // no segment comes in the clock of a start: the chain is idle then (dec_host takes no start while a frame is busy). The ring would write it
  wire quiet = !start || rst || in_valid == 0;
  assign ok = quiet && still && pic && band && (!band_end || &last) && c == 7 && cdef && fl && x == 0 && rd;
  // the place watched
  reg [1:0] wp; reg [3:0] ws; reg [6:0] wl; reg [3:0] wx; always @(posedge clk) if (rst) begin wp <= rd_plane; ws <= rd_slot; wl <= rd_line; wx <= rd_pair; end
  wire [6:0] cw = in_col[7 * wp +: 7]; wire [8:0] yw = in_y[9 * wp +: 9] + (band_first ? 9'd0 : wp == 0 ? 9'd19 : 9'd15);
  wire vw = !r && in_valid[wp] && sl[4 * wp +: 4] == ws; wire at = vw && (wp == 0 ? yw[6:0] == wl && cw[4:1] == wx : yw[5:0] == wl[5:0] && cw[3:1] == wx[2:0]);
  reg [1:0] kn; always @(posedge clk) if (rst) kn <= 0; else if (at) begin if (wp == 0) kn <= 3; else kn[cw[0]] <= 1; end
  reg q1, q2; always @(posedge clk) begin q1 <= rd_re && !rst && kn == 3 && !(w1[wp] && slq[4 * wp +: 4] == ws) && rd_plane == wp && rd_slot == ws && (wp == 0 ? rd_line == wl && rd_pair == wx : rd_line[5:0] == wl[5:0] && rd_pair[2:0] == wx[2:0]); q2 <= q1 && !rst; end
  assign see_rd_data = q2 ? rd_data : 0;
