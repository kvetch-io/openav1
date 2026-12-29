  // recon_top starts it only when it is idle (B_MC_WSET -> B_MC_WSET_W until done) and holds the record, the header and the list's number until done
  wire [432:0] in = {mode, ls_a00, ls_a01, ls_a11, ls_bx0, ls_bx1, ls_by0, ls_by1, mv_row, mv_col, mid_x, mid_y, gm_p[143:0]};
  reg [432:0] in1; always @(posedge clk) in1 <= in;
  // gm_params[2] of the header is 65536 +- 8192 (5.9.25: decode_signed_subexp within 2^12, times 2); the bench goes over all 24 bits
  wire gm2 = gm_p[71:48] >= 24'd57344 && gm_p[71:48] <= 24'd73728;
  assign ok = !(start && busy) && (!busy || in == in1) && (!(start && mode) || gm2);
  // the parameters and the shear are read in the clock of done, and used only when valid
  wire used = done && valid; assign see_valid = used; assign see_p = used ? p : 144'd0;
  assign see_alpha = used ? alpha : 10'd0; assign see_beta = used ? beta : 10'd0; assign see_gamma = used ? gamma : 10'd0; assign see_delta = used ? delta : 10'd0;
