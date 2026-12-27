  // the bus answers only what it took: beats end a burst that is owed, and no more than 127 are
  reg [7:0] n; wire [7:0] n_now = aresetn ? n : 8'd0;
  always @(posedge clk) n <= n_now + (aresetn && m_arvalid && m_arready) - (aresetn && m_rvalid && m_rlast);
  // the engines: an offer stands until it is taken or they are reset (the clock after quit); in reset they offer nothing
  reg quit_q, ev; reg [47:0] eq; always @(posedge clk) begin quit_q <= quit && aresetn; ev <= aresetn && !quit && e_arvalid && !e_arready; eq <= {e_arlen, e_araddr}; end
  assign ok = (!m_rvalid || (aresetn && n_now != 0)) && n_now < 8'd100 && (!quit_q || !e_arvalid) && (!ev || (e_arvalid && eq == {e_arlen, e_araddr}));
  // an address and its length count only on offer
  assign see_m_araddr = m_arvalid ? m_araddr : 40'd0;
  assign see_m_arlen = m_arvalid ? m_arlen : 8'd0;
