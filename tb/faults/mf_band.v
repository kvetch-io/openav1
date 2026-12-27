  // refToDst stands still over a frame; an entry is not read while it is still in the write register; a stored vector is within REFMVS_LIMIT
  reg [55:0] d; always @(posedge clk) d <= dst_dist;
  reg w; reg [12:0] wa; always @(posedge clk) begin w <= we; wa <= {w_y8[3:0], w_x8[8:0]}; end       // MFL2R = 4, MFL2C = 9, as in test_mf_band
  assign ok = dst_dist == d && !(rd_en && w && wa == {rd_y8[3:0], rd_x8[8:0]}) && w_ent[30:18] != 13'h1000 && w_ent[17:5] != 13'h1000;
  reg [2:0] e; always @(posedge clk) e <= {e[1:0], rd_en};  // an answer three clocks after its read; the vector only when valid
  assign see_rd_valid = e[2] && rd_valid;
  assign see_rd_row = (e[2] && rd_valid) ? rd_row : 16'd0;
  assign see_rd_col = (e[2] && rd_valid) ? rd_col : 16'd0;
