  // the picture's registers stand still; strides and bases are multiples of 64; a plane has at least a sample
  reg [2:0] cfg; reg [119:0] bs; reg [95:0] st; reg [95:0] wh; reg [1:0] pn;
  always @(posedge clk) begin cfg <= {sb128, fmt16, pk10}; bs <= base; st <= stride; wh <= {width, height}; pn <= plane_n; end
  wire still = {sb128, fmt16, pk10} == cfg && base == bs && stride == st && {width, height} == wh && plane_n == pn && en;
  wire fits = !plane_n[0] && base[5:0] == 0 && base[45:40] == 0 && base[85:80] == 0 && stride[5:0] == 0 && stride[37:32] == 0 && stride[69:64] == 0
           && width[15:0] != 0 && width[31:16] != 0 && width[47:32] != 0 && height[15:0] != 0 && height[31:16] != 0 && height[47:32] != 0
           && width[15:12] == 0 && width[31:28] == 0 && width[47:44] == 0 && height[15:12] == 0 && height[31:28] == 0 && height[47:44] == 0;
  // the bus answers only bursts whose last beat it has; at most eight strips are given and not read (each gives slots back once; PF_STRIP=512)
  reg [7:0] n; wire [7:0] n_now = aresetn ? n : 8'd0; always @(posedge clk) n <= n_now + (aresetn && wvalid && wready && wlast) - (aresetn && bvalid);
  reg [7:0] q; wire [7:0] q_now = aresetn ? q : 8'd0; always @(posedge clk) q <= frame_start ? 8'd0 : q_now + (aresetn && row_final) - (aresetn && free != 0);
  // one plane or three; dec_host starts the frame before its first row is final
  reg on; always @(posedge clk) on <= aresetn && (on || frame_start);
  assign ok = (!row_final || on) && still && fits && (!bvalid || (aresetn && n_now != 0)) && (!row_final || (aresetn && q_now < 8'd8)) && (!frame_start || !pending);
  assign see_awaddr = awvalid ? awaddr : 40'd0; assign see_awlen = awvalid ? awlen : 8'd0;
  assign see_wlast = wvalid && wlast; assign see_wstrb = wvalid ? wstrb : 64'd0;
  genvar i; generate for (i = 0; i < 64; i = i + 1) begin : g_wd
    assign see_wdata[8 * i +: 8] = (wvalid && wstrb[i]) ? wdata[8 * i +: 8] : 8'd0;
  end endgenerate
  assign see_rd_plane = rd_re ? rd_plane : 2'd0; assign see_rd_x = rd_re ? rd_x : 0; assign see_rd_y = rd_re ? rd_y : 0; assign see_rd_slot = rd_re ? rd_slot : 0; assign see_rd_line = rd_re ? rd_line : 0;
