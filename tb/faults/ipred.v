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
  // the port: one write a clock (edge_we4 = ep2_grp), inside the sides of the block being loaded (edge_log2w / edge_log2h, lt.txsz);
  // set 1 only for blocks up to 16x16 (ld_small)
  wire [6:0] ebw = 7'd1 << edge_log2w, ebh = 7'd1 << edge_log2h;
  wire edims = edge_log2w >= 3'd2 && edge_log2w <= 3'd6 && edge_log2h >= 3'd2 && edge_log2h <= 3'd6 && edge_log2w <= edge_log2h + 3'd2 && edge_log2h <= edge_log2w + 3'd2;
  wire [7:0] ewh = {1'b0, ebw} + {1'b0, ebh};
  wire port = edims && !(edge_we && edge_we4) && !(edge_we && edge_side == 2'd3) && !(edge_we && !edge_side[1] && edge_idx >= ewh)
           && !(edge_we4 && (edge_idx >= ewh || edge_idx[1:0] != 2'd0)) && !(edge_set && (edge_log2w > 3'd4 || edge_log2h > 3'd4));
  // K60-274: a block's parameters come with its start (ps[p_run]) and stand to the clock after it, the start register; the size on the edge
  // port stands to the clock after a write (lt). The next block's edges may be written before this one starts, into the other set, and into
  // this one's own set from the fifth clock after rd_end on (s_busy, L_SETUP, the two-cycle read). A set is written before its block
  // starts, not in the clock of the start or after it; one block at a time. All of a set is written with one size, that of the block that
  // starts on it. Each side is written in order from index 0 (the loader's ek) and whole: its own length, and the other side's on top only
  // for the angles that read there (need_ar, need_bl). The DC sums have no reset, they start again at index 0
  wire [44:0] p = {log2w, log2h, mode, dc_only, use_filter_intra, filter_intra_mode, angle_delta, run_off, bit_depth, have_left, have_above,
                   filter_type, edge_filter_en, above_px, left_px, start_set}; reg [44:0] p1;
  wire wr = edge_we || edge_we4; reg s1, wr1, pset, dc, run; reg [5:0] e1; reg [1:0] full, used; reg [8:0] na0, na1, nl0, nl1;     // na, nl: the next index of each side, a set
   reg [2:0] cnt; reg [5:0] z0, z1;
  wire [5:0] ez = {edge_log2w, edge_log2h}, sz = start_set ? z1 : z0;
  wire wa = edge_we4 || (edge_we && edge_side == 2'd0), wl = edge_we && edge_side == 2'd1;
  wire [8:0] na = !full[edge_set] ? 9'd0 : edge_set ? na1 : na0, nl = !full[edge_set] ? 9'd0 : edge_set ? nl1 : nl0;     // before this write
  wire [8:0] na_n = na + (edge_we4 ? 9'd4 : {8'd0, wa}), nl_n = nl + {8'd0, wl};
  wire ar = !use_filter_intra && (mode == 4'd3 || mode == 4'd8 || (mode == 4'd1 && angle_delta < 0)), bl = !use_filter_intra && (mode == 4'd7 || (mode == 4'd2 && angle_delta > 0));
  wire whole = (start_set ? na1 : na0) == {2'b0, bw} + (ar ? {2'b0, bh} : 9'd0) && (start_set ? nl1 : nl0) == {2'b0, bh} + (bl ? {2'b0, bw} : 9'd0);
  always @(posedge clk) begin
    p1 <= p; e1 <= {edge_log2w, edge_log2h}; s1 <= start && !rst; wr1 <= wr && !rst;
    run <= !rst && (start || (run && !done));
    if (rst) begin full <= 2'b00; used <= 2'b00; cnt <= 3'd0; end
    else begin
      if (wr) begin
        full[edge_set] <= 1'b1;
        if (edge_set) begin z1 <= ez; na1 <= na_n; nl1 <= nl_n; end else begin z0 <= ez; na0 <= na_n; nl0 <= nl_n; end
      end
      if (start) begin full[start_set] <= 1'b0; used[start_set] <= 1'b1; end
      cnt <= rd_end ? 3'd4 : cnt != 3'd0 ? cnt - 3'd1 : 3'd0;
      if (cnt == 3'd1) used[pset] <= 1'b0;
    end
    if (start) begin pset <= start_set; dc <= mode == 4'd0 && !use_filter_intra; end
  end
  assign ok = dims && modes && avail && place && values && port && (!s1 || p == p1) && (!wr1 || e1 == {edge_log2w, edge_log2h})
            && !(start && (run || !full[start_set] || (start_set && (log2w > 3'd4 || log2h > 3'd4)) || (wr && edge_set == start_set)))
            && !(wr && used[edge_set]) && !(wr && full[edge_set] && ez != (edge_set ? z1 : z0))
            && !(wa && {1'b0, edge_idx} != na) && !(wl && {1'b0, edge_idx} != nl) && !(start && ({log2w, log2h} != sz || !whole));
  assign see_out_x = out_valid ? out_x : 6'd0; assign see_out_y = out_valid ? out_y : 6'd0; assign see_out_be16 = out_valid ? out_be16 : 16'd0;
  assign see_dc_out = (done && dc) ? dc_out : 10'd0;
  generate for (i = 0; i < 16; i = i + 1) begin : g_o assign see_out_pix16[10 * i +: 10] = (out_valid && out_be16[i]) ? out_pix16[10 * i +: 10] : 10'd0; end endgenerate
