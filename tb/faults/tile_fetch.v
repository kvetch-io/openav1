  // the bus answers only bursts it took, with as many beats as asked for; the lanes in use and the window stand still while they are read
  reg [6:0] n; wire [6:0] n_now = rst ? 7'd0 : n; wire pop = rvalid && rlast;
  reg [7:0] len [0:127]; reg [6:0] w, r; reg [7:0] b;
  always @(posedge clk) begin
    n <= n_now + (!rst && arvalid && arready) - (!rst && pop);
    if (rst) begin w <= 0; r <= 0; b <= 0; end
    else begin
      if (arvalid && arready) begin len[w] <= arlen; w <= w + 1'b1; end
      if (rvalid) b <= rlast ? 8'd0 : b + 1'b1;
      if (pop) r <= r + 1'b1;
    end
  end
  reg [3:0] c; reg [64:0] h; wire [64:0] hn = {lane_en, win_on, win_lo, win_hi};
  always @(posedge clk) begin c <= rst ? 4'd0 : start ? 4'd8 : (c != 0) ? c - 1'b1 : 4'd0; h <= hn; end
  assign ok = (!rvalid || (!rst && n_now != 0 && rlast == (b == len[r]))) && (c == 0 || h == hn) && !(rst && start);
  // an address counts on offer, a byte with its valid
  assign see_araddr = arvalid ? araddr : 40'd0; assign see_arlen = arvalid ? arlen : 8'd0;
  genvar i; generate for (i = 0; i < 8; i = i + 1) begin : g_d
    assign see_in_data[8 * i +: 8] = in_valid[i] ? in_data[8 * i +: 8] : 8'd0;
  end endgenerate
