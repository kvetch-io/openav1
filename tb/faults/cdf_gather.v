  // the groups of a row in order, 0 to 3 of a wide one, 3 alone of another; the row counts in the clock it is written
  reg [1:0] n; reg [10:0] a; wire wide = addr[10] && addr[9];
  always @(posedge clk) if (rst) n <= 0; else if (we) begin n <= wide ? grp + 2'd1 : 2'd0; a <= addr; end
  assign ok = !we || (wide ? grp == n && (grp == 0 || addr == a) : grp == 2'd3 && n == 0);
  // (cdf_rows keeps 54 bits of a short row: the entries it has no room for are not looked at)
  assign see_row = !row_we ? 246'd0 : wide ? row : {row[245:240], 192'd0, row[47:0]};
