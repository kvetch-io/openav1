  // state: act a_ln gst dv_cnt dv_num dv_quo sr_err a_col o_col w_lo w_hi pst s_pos s_l r_b r_j r1_v r2_v r3_v r4_v r1_b r2_b r3_b r4_b r1_l r2_l r3_l r4_l r1_t r2_t r3_t r4_t o_v o_l o_t
  // What fc_plane gives (u_sra, u_srb): the frame's figures stand and change only with a band's start. The upscaled width is the larger one,
  // at most twice the decoded one (a denominator of 9 to 16 over 8, both widths rounded); max_x is the end of the last decoded 4x4 column
  // (an even number of them in luma), and the segments are all of the plane
  wire [51:0] p = {use_sr, ssx, bit_depth, down_w, up_w, max_x, 1'b0}; reg [51:0] p1; reg [10:0] n1; reg on = 1'b0;
  wire [15:0] cw = {1'b0, max_x} + 16'd1;
  wire fig = (bit_depth == 4'd8 || bit_depth == 4'd10) && down_w >= 15'd8 && up_w > down_w && {1'b0, up_w} <= {down_w, 1'b0} + 16'd1
          && max_x[1:0] == 2'd3 && (ssx || max_x[2]) && {1'b0, max_x} >= {1'b0, down_w} - 16'd1 && {1'b0, max_x} <= {1'b0, down_w} + 16'd7
          && {1'b0, down_w, 3'd0} + {4'd0, down_w} <= {1'b0, up_w, 3'd0} + 19'd16       // the denominator is 9 at least
          && up_w <= (ssx ? 15'd2048 : 15'd4096)       // pictures up to 4,096 samples (lr_bstore)
          && {5'd0, n_seg_in} == (ssx ? cw >> 2 : cw >> 3);
  // a band starts when the stage is idle and brings its lines after that: every column as many as the first
  reg open = 1'b0, first; reg [8:0] ln, nl; reg [10:0] col;
  wire take = in_valid && in_ready && use_sr;
  wire last_ok = first ? (ln != 9'd255 || in_last) : in_last == (ln + 9'd1 == nl);
  always @(posedge clk) begin
    p1 <= p; n1 <= n_seg_in; on <= !rst;
    if (rst) open <= 1'b0; else if (band_start) begin open <= 1'b1; first <= 1'b1; ln <= 9'd0; col <= 11'd0; end
    else if (take) begin
      ln <= in_last ? 9'd0 : ln + 9'd1;
      if (in_last) begin col <= col + 11'd1; first <= 1'b0; if (first) nl <= ln + 9'd1; end
    end
  end
  // busy as the last band had it: the new one's use_sr must not hide it
  wire held = (u_act && (u_a_col != 0 || u_a_ln != 0)) || u_r1_v || u_r2_v || u_r3_v || u_r4_v || u_o_v;
  assign ok = fig && (band_start || rst || !on || (p == p1 && n_seg_in == n1)) && !(band_start && (rst || busy || (p1[51] && held) || in_valid))
           && !(in_valid && (rst || !open || col >= n_seg_in || !last_ok));
  // 4 is luma's build, 2 a chroma plane's. The bench gives both segment sizes to both
  assign used = (P_NL != 4 || !ssx) && (P_NL != 2 || ssx);
  // a line counts when there is one, and ready when a line waits for it
  assign see_in_ready = in_valid && in_ready;
  assign see_out_line = out_valid ? out_line : 80'd0; assign see_out_tag = out_valid ? out_tag : 9'd0; assign see_out_last = out_valid && out_last;
  // What holds in every state. A band without super-resolution leaves the stage as it was, and nothing reads it until the next start
  wire run = use_sr && !band_start && !rst;
  wire cols = u_a_col <= 11'd512 && u_o_col <= 11'd512 && u_w_lo <= 11'd511 && u_w_hi <= 11'd511;
  wire seq = u_pst <= 3'd4 && u_gst <= 3'd4 && (u_gst != 3'd1 || u_dv_cnt <= 6'd31) && (u_pst == 3'd0 || (u_act && u_gst == 3'd4)) && (u_pst == 3'd3 || u_r_b == 0) && ((u_pst < 3'd3 && u_o_col == 0) || u_a_col != 0)
          && (!run || ((u_pst == 3'd0 || u_o_col < n_seg_out) && (u_o_col == 0 || u_o_col >= n_seg_out || (u_act && u_gst == 3'd4))));
  // luma's build: a line is two beats, the second right behind the first, and the last beat of a column is a second one
  wire pair = !(P_NL == 4) || (!(u_pst == 3'd3 && u_r_b == 1 && !(u_r1_v && u_r1_b == 0)) && !(u_r1_v && u_r1_b == 1 && !(u_r2_v && u_r2_b == 0)) && !(u_r2_v && u_r2_b == 1 && !(u_r3_v && u_r3_b == 0))
          && !(u_r3_v && u_r3_b == 1 && !(u_r4_v && u_r4_b == 0))
          && !(u_pst == 3'd4 && (u_r1_v ? u_r1_b == 0 : u_r2_v ? u_r2_b == 0 : u_r3_v && u_r3_b == 0)));
  assign inv = cols && seq && pair && (p1[51] || !held) && (on || (!u_act && u_gst == 3'd0 && u_pst == 3'd0 && u_o_col == 0 && !held));
  // When a register is not read
  assign free_dv_cnt = u_gst != 3'd1; assign free_dv_num = u_gst != 3'd1; assign free_sr_err = u_gst != 3'd3;
  assign free_s_l = u_pst != 3'd1; assign free_r_j = u_pst != 3'd3;
  assign free_s_pos = u_pst == 3'd0 && (!run || u_o_col == 0 || u_o_col >= n_seg_out);
  assign free_r1_l = !u_r1_v; assign free_r2_l = !u_r2_v; assign free_r3_l = !u_r3_v; assign free_r4_l = !u_r4_v; assign free_o_l = !u_o_v;
  assign free_r1_t = !u_r1_v; assign free_r2_t = !u_r2_v; assign free_r3_t = !u_r3_v; assign free_r4_t = !u_r4_v; assign free_o_t = !u_o_v;
