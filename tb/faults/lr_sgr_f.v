  // the bit depth and the segment's width belong to the plane: they stand still
  reg [3:0] b; reg h; always @(posedge clk) begin b <= bd; h <= half; end
  // a line starts at the earliest in the last beat of the one before
  reg act; always @(posedge clk) act <= !rst && (v_in || (act && !last));
  // the weights as read_lr_unit gives them: w0 -96 .. 31, w1 -32 .. 95, w0 = 0 without radius 2; without radius 1 w1 is 128 - w0, clamped
  wire signed [9:0] rest = 10'sd128 - $signed(w0);
  wire wok = $signed(w0) >= -8'sd96 && $signed(w0) <= 8'sd31 && $signed(w1) >= -8'sd32 && $signed(w1) <= 8'sd95 && (en0 || w0 == 8'd0) && (en0 || en1)
          && (en1 || $signed(w1) == (rest > 10'sd95 ? 10'sd95 : rest));
  // a2 1 .. 256 and b2 as lr_sgr_ab makes them from samples of the bit depth: at most (256 - a2) times the largest sample at
  // radius 1 (one_by_x 455 * 9 = 4095 of 4096), a sample step more at radius 2 (164 * 25 = 4100)
  wire [10:0] mx = bd == 4'd8 ? 11'd255 : 11'd1023;
  function [0:0] abok(input [26:0] x, input [10:0] m);
    abok = x[26:18] != 9'd0 && x[26:18] <= 9'd256 && {2'd0, x[17:0]} <= (20'd256 - {11'd0, x[26:18]}) * {9'd0, m};
  endfunction
  reg aok; integer k;
  always @* begin
    aok = 1'b1;
    for (k = 0; k < 10; k = k + 1) aok = aok && abok(ab0_m[k*27 +: 27], mx + 11'd1) && abok(ab0_p[k*27 +: 27], mx + 11'd1)
        && abok(ab1_m[k*27 +: 27], mx) && abok(ab1_c[k*27 +: 27], mx) && abok(ab1_p[k*27 +: 27], mx);
    for (k = 0; k < 8; k = k + 1) aok = aok && {1'b0, pix[k*10 +: 10]} <= mx;
  end
  assign ok = aok && wok && (bd == 4'd8 || bd == 4'd10) && bd == b && half == h && !(rst && v_in) && !(v_in && act && !last) && nv <= 4'd8;
  // the line counts with its valid; of half a line the lower four samples
  assign see_out = v_out ? (half ? {40'd0, out[39:0]} : out) : 80'd0;
