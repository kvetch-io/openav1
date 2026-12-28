  // 7.14.3 / 7.14.4: the filter's size (a chroma edge is at most 8 wide), limit, blimit and thresh; 8 or 10 bits, the same all along, and no
  // sample above them
  reg [3:0] bd; always @(posedge clk) bd <= bit_depth;
  wire [13:0] high; genvar i; generate for (i = 0; i < 14; i = i + 1) begin : g_h assign high[i] = |pix[10 * i + 8 +: 2]; end endgenerate
  assign ok = bd == bit_depth && (bit_depth == 4'd8 || bit_depth == 4'd10) && (filter_size == 5'd4 || filter_size == 5'd8 || (filter_size == 5'd16 && !chroma))
           && limit != 0 && limit <= 8'd63 && blimit <= 8'd193 && thresh <= 8'd3 && (bit_depth == 4'd10 || high == 14'd0);
  // the outputs count once a line has been taken
  reg on = 1'b0; always @(posedge clk) on <= on || ce;
  assign see_out = on ? out : 0; assign see_mod = on ? mod : 0;
