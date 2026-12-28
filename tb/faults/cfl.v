  // What recon_top gives (its section "cfl" and the state R_CFL_L): a CfL block is at most 32x32 luma samples (7.11.5, 5.11.22), so its chroma
  // transform block is 4 to 32 a side, no longer than four times its width; vertical subsampling only with horizontal
  wire dims = log2w >= 3'd2 && log2w <= 3'd5 && log2h >= 3'd2 && log2h <= 3'd5 && log2w <= log2h + 3'd2 && log2h <= log2w + 3'd2
            && (!sub_y || sub_x) && !(sub_x && log2w == 3'd5) && !(sub_y && log2h == 3'd5);
  // the available luma columns: an even number with subsampling, at least one chroma column, at most the region
  wire [6:0] lw = 7'd1 << (log2w + {2'd0, sub_x});
  wire avail = luma_avail_w != 7'd0 && luma_avail_w <= lw && !(sub_x && luma_avail_w[0]);
  wire place = (lw >= 7'd16) ? luma_off == 2'd0 : (lw == 7'd8) ? !luma_off[0] : 1'b1;
  wire place_c = (log2w >= 3'd4) ? run_off == 2'd0 : (log2w == 3'd3) ? !run_off[0] : 1'b1;
  // samples and the DC are within the bit depth, alpha within -16 .. 16
  wire narrow = bit_depth == 4'd8; wire [15:0] big; genvar i;
  generate for (i = 0; i < 16; i = i + 1) begin : g_b assign big[i] = |luma_data16[10 * i + 8 +: 2]; end endgenerate
  wire values = (narrow || bit_depth == 4'd10) && !(narrow && (|big || |dc[9:8])) && $signed(alpha) >= -6'sd16 && $signed(alpha) <= 6'sd16;
  // a run is one of the region's; the load's parameters stand still from its first run to the start, a second clock after the last run
  wire run = {luma_run, 4'd0} < lw && luma_row < (6'd1 << log2h) && (!luma_second || sub_y);
  wire [19:0] p = {log2w, log2h, sub_x, sub_y, luma_off, luma_avail_w, 3'd0}; reg [19:0] p1; reg act, we1, was;
  always @(posedge clk) begin
    p1 <= p; we1 <= luma_we; was <= start && !rst;
    act <= !rst && !start && (luma_we || act);
  end
  assign ok = dims && avail && place && place_c && values && (!luma_we || run) && (!act || p == p1)
            && !((busy || was) && (start || luma_we)) && !(start && (luma_we || we1 || !act));
  assign see_out_x = out_valid ? out_x : 5'd0; assign see_out_y = out_valid ? out_y : 5'd0; assign see_out_be16 = out_valid ? out_be16 : 16'd0;
  generate for (i = 0; i < 16; i = i + 1) begin : g_o assign see_out_pix16[10 * i +: 10] = (out_valid && out_be16[i]) ? out_pix16[10 * i +: 10] : 10'd0; end endgenerate
