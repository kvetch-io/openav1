  // What fc_plane gives (u_sra, u_srb): the frame's figures stand and change only with a band's start. The upscaled width is the larger one,
  // at most twice the decoded one (a denominator of 9 to 16 over 8, both widths rounded); max_x is the end of the last decoded 4x4 column
  // (an even number of them in luma), and the segments are all of the plane
  wire [51:0] p = {use_sr, ssx, bit_depth, down_w, up_w, max_x, 1'b0}; reg [51:0] p1; reg [10:0] n1; reg on = 1'b0;
  wire [15:0] cw = {1'b0, max_x} + 16'd1;
  wire fig = (bit_depth == 4'd8 || bit_depth == 4'd10) && down_w >= 15'd8 && up_w > down_w && {1'b0, up_w} <= {down_w, 1'b0} + 16'd1
          && max_x[1:0] == 2'd3 && (ssx || max_x[2]) && {1'b0, max_x} >= {1'b0, down_w} - 16'd1 && {1'b0, max_x} <= {1'b0, down_w} + 16'd7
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
  assign ok = fig && (band_start || rst || !on || (p == p1 && n_seg_in == n1)) && !(band_start && (rst || busy || in_valid))
           && !(in_valid && (rst || !open || col >= n_seg_in || !last_ok));
  // a line counts when there is one, and ready when a line waits for it
  assign see_in_ready = in_valid && in_ready;
  assign see_out_line = out_valid ? out_line : 80'd0; assign see_out_tag = out_valid ? out_tag : 9'd0; assign see_out_last = out_valid && out_last;
