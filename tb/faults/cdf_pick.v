  // group 3 alone of a row that is not wide, and nothing in the entries it has no room for; the output counts two clocks after a request
  reg w, e, s; always @(posedge clk) begin e <= en; s <= e; w <= addr[10] && addr[9]; end
  assign ok = (!en || (addr[10] && addr[9]) || grp == 2'd3) && (!e || w || row[239:48] == 0);
  assign see_q = s ? q : 64'd0;
