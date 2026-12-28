  // luma's segments have two groups; both chroma planes' have two or, subsampled, one, the same for a whole picture
  reg [5:0] n4; always @(posedge clk) n4 <= in_n4;
  // a segment of two groups starts at an even column (lr_stream's out_col)
  assign ok = in_n4 == n4 && !(n4[1] && in_col[0]) && !(n4[3] && in_col[10]) && !(n4[5] && in_col[20]) && n4[1:0] == 2'd2 && ^n4[3:2] && n4[5:4] == n4[3:2];
  // a port's plane, place and samples count only with its write enable
  assign see_wplane = wplane & {{2{we[1]}}, {2{we[0]}}};
  assign see_wx = wx & {{11{we[1]}}, {11{we[0]}}};
  assign see_wy = wy & {{11{we[1]}}, {11{we[0]}}};
  assign see_wdata = wdata & {{40{we[1]}}, {40{we[0]}}};
