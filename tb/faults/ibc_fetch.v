  // a request as recon_top makes one: a width of 4 .. 64, rows from 3 on, not an empty range
  // the rows lie in the picture, 4096 lines at most
  assign ok = 17'(req_y0) + 17'(req_r_hi) <= 17'd4099 && (req_w == 7'd4 || req_w == 7'd8 || req_w == 7'd16 || req_w == 7'd32 || req_w == 7'd64)
           && req_r_lo >= 7'd3 && req_r_lo < req_r_hi && req_r_hi <= 7'd68;
  // a read's and a write's fields count only with it
  assign see_fb_plane = fb_re ? fb_plane : 2'd0; assign see_fb_x = fb_re ? fb_x : 0; assign see_fb_y = fb_re ? fb_y : 0;
  assign see_patch_buf = patch_we && patch_buf; assign see_patch_row = patch_we ? patch_row : 7'd0;
  assign see_patch_w4 = patch_we ? patch_w4 : 5'd0; assign see_patch_n = patch_we ? patch_n : 0;
  genvar i; generate for (i = 0; i < 16; i = i + 1) begin : g_dq
    assign see_patch_dq[10 * i +: 10] = (patch_we && i / 4 <= patch_n) ? patch_dq[10 * i +: 10] : 10'd0;
  end endgenerate
