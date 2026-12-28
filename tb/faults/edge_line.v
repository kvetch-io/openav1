  // as recon_top and frame_mem_w drive it (K60-247: watched in the decoder's suites): the chroma lane writes chroma only; port b writes
  // the group after port a's, in a clock port a writes; planes are 0 .. 2; one plane class a clock and column phase, as the RTL's own check has it
  assign ok = wplane != 2'd3 && wplane_b != 2'd3 && wplane_c != 2'd3 && wplane16 != 2'd3 && rplane != 2'd3 && (!(we_c || we_d) || wplane_c != 2'd0)
           && (!we_b || (we && wplane_b == wplane && wy_b == wy && wx[1:0] == 2'd0 && wx_b == wx + 4))
           && (!we_d || (we_c && wx_c[1:0] == 2'd0 && wx_d == wx_c + 4)) && !((we_c || we_d) && ((we && wplane != 2'd0) || (we16 && wplane16 != 2'd0)))
           && !(we16 && we && (wplane16 != 2'd0) == (wplane != 2'd0));
  // the data counts only with sel
  assign see_rdata = sel ? rdata : 0; assign see_rdata4 = sel ? rdata4 : 0;
