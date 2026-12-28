  // the bit depth belongs to the picture: 8 or 10, and it stands still long before the first position
  reg [3:0] b; always @(posedge clk) b <= bd;
  // box sums of n samples 0 .. mx: the sum is at most n * mx, and no square is more than mx times its sample
  wire [9:0] mx = (bd == 4'd8) ? 10'd255 : 10'd1023;
  // s is one of the parameter sets' values for the radius (lr_pkg::sgr_s)
  wire so = r1 ? (s == 12'd863 || s == 12'd925 || s == 12'd996 || s == 12'd1079 || s == 12'd1177 || s == 12'd1295 || s == 12'd1438 || s == 12'd1618 || s == 12'd2158 || s == 12'd2589 || s == 12'd3236) : (s == 12'd22 || s == 12'd25 || s == 12'd30 || s == 12'd37 || s == 12'd47 || s == 12'd56 || s == 12'd58 || s == 12'd70 || s == 12'd80 || s == 12'd93 || s == 12'd112 || s == 12'd140);
  assign ok = (!v_in || so) && (bd == 4'd8 || bd == 4'd10) && bd == b && !(rst && v_in) && box_b <= (r1 ? 15'd9 : 15'd25) * mx && box_a <= box_b * mx;
  assign see_a2 = v_out ? a2 : 9'd0; assign see_b2 = v_out ? b2 : 18'd0;
