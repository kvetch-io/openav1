  // What recon_top gives (its edge loader, states L_*, and the instance u_ip). Sizes: a transform block, 4 to 64 a side, no longer than four
  // times its width (tx_w_log2 / tx_h_log2); filter-intra up to 32x32 and only with DC_PRED (5.11.24), a CfL block's DC up to 32x32 (5.11.22)
  wire [6:0] bw = 7'd1 << log2w, bh = 7'd1 << log2h;
  wire dims = log2w >= 3'd2 && log2w <= 3'd6 && log2h >= 3'd2 && log2h <= 3'd6 && log2w <= log2h + 3'd2 && log2h <= log2w + 3'd2;
  wire le32 = log2w <= 3'd5 && log2h <= 3'd5;
  wire modes = mode <= 4'd12 && angle_delta != 3'b100 && filter_intra_mode <= 3'd4 && (!use_filter_intra || (mode == 4'd0 && !dc_only && le32))
            && (!dc_only || (mode == 4'd0 && le32));
  // the samples inside the picture: whole groups of four, at least one, at most the side (above_px, left_px); the place in the run of 16
  wire avail = above_px != 7'd0 && above_px <= bw && above_px[1:0] == 2'd0 && left_px != 7'd0 && left_px <= bh && left_px[1:0] == 2'd0;
  wire place = (log2w >= 3'd4) ? run_off == 2'd0 : (log2w == 3'd3) ? !run_off[0] : 1'b1;
  // samples within the bit depth
  wire narrow = bit_depth == 4'd8; wire [3:0] big; genvar i;
  generate for (i = 0; i < 4; i = i + 1) begin : g_b assign big[i] = |edge_data4[10 * i + 8 +: 2]; end endgenerate
  wire values = (narrow || bit_depth == 4'd10) && !(narrow && (|edge_data[9:8] || |big));
  // the port: one write a clock (edge_we4 = ep2_grp), inside the block's sides; set 1 only for blocks up to 16x16 (ld_small)
  wire [7:0] wh = {1'b0, bw} + {1'b0, bh};
  wire port = !(edge_we && edge_we4) && !(edge_we && edge_side == 2'd3) && !(edge_we && !edge_side[1] && edge_idx >= wh)
           && !(edge_we4 && (edge_idx >= wh || edge_idx[1:0] != 2'd0)) && !(edge_set && (log2w > 3'd4 || log2h > 3'd4));
  // the parameters stand still from the first write to the clock after start (L_K1, the start register); the next block is loaded from the
  // third clock after the start on, into the other set, and started after done
  wire [44:0] p = {log2w, log2h, mode, dc_only, use_filter_intra, filter_intra_mode, angle_delta, run_off, bit_depth, have_left, have_above,
                   filter_type, edge_filter_en, above_px, left_px, edge_set}; reg [44:0] p1;
  wire wr = edge_we || edge_we4; reg act, s1, s2, pset, dc; reg run;
  always @(posedge clk) begin
    p1 <= p; s1 <= start && !rst; s2 <= s1 && !rst;
    act <= !rst && !start && (wr || act);
    run <= !rst && (start || (run && !done));
    if (start) begin pset <= edge_set; dc <= mode == 4'd0 && !use_filter_intra; end
  end
  assign ok = dims && modes && avail && place && values && port && (!(act || s1) || p == p1) && !((s1 || s2) && wr) && !(start && (wr || !act || run))
            && !(run && !s1 && wr && edge_set == pset);
  assign see_out_x = out_valid ? out_x : 6'd0; assign see_out_y = out_valid ? out_y : 6'd0; assign see_out_be16 = out_valid ? out_be16 : 16'd0;
  assign see_dc_out = (done && dc) ? dc_out : 10'd0;
  generate for (i = 0; i < 16; i = i + 1) begin : g_o assign see_out_pix16[10 * i +: 10] = (out_valid && out_be16[i]) ? out_pix16[10 * i +: 10] : 10'd0; end endgenerate
