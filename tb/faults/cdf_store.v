  // rows that exist; no read or write-back while the store fills; a write-back announced comes in the next clock, to that row,
  // with nothing in the entries its row has no room for; the working copy chosen stands still
  function row(input [10:0] a); row = !a[10] ? a < 11'd765 : !a[9] ? a[8:0] < 9'd466 : a[8:0] < 9'd270; endfunction
  reg pre; reg [10:0] prea; reg t; always @(posedge clk) begin pre <= wb_pre; prea <= wb_pre_addr; t <= tile; end
  assign ok = row(rd_addr) && row(wb_addr) && row(wb_pre_addr) && row(def_row) && !(busy && (rd_en || wb_we || wb_pre)) && tile == t
           && (!pre || (wb_we && wb_addr == prea)) && (wb_addr[10] || wb_data[239:48] == 0) && (wb_addr[10:9] != 2'b10 || wb_data[239:16] == 0);
  // the read port counts from the first read on; the forwarded word only when it is the one that holds
  reg seen; always @(posedge clk) seen <= !rst && !init && (seen || rd_en);
  assign see_rd_hit = seen && rd_hit;
  assign see_rd_data = seen ? rd_data : 246'd0;
  assign see_rd_raw = (seen && !rd_hit) ? rd_raw : 246'd0;
  assign see_rd_alt = (seen && rd_hit) ? rd_alt : 246'd0;
