  // refToDst stands still over a frame; an entry is not read while it is still in the write register; a stored vector is within REFMVS_LIMIT
  reg [55:0] d; always @(posedge clk) d <= dst_dist;
  assign ok = dst_dist == d;
  reg [2:0] e; always @(posedge clk) e <= {e[1:0], rd_en};  // an answer three clocks after its read; the vector only when valid
  assign see_rd_valid = e[2] && rd_valid;
  assign see_rd_row = (e[2] && rd_valid) ? rd_row : 16'd0;
  assign see_rd_col = (e[2] && rd_valid) ? rd_col : 16'd0;
