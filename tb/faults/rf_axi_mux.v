  // the bus answers only what it took (axi_rd_guard throws away what was asked for before a reset)
  reg [7:0] n; always @(posedge clk) n <= rst ? 8'd0 : n + (m_arvalid && m_arready) - (m_rvalid && m_rlast);
  assign ok = !m_rvalid || (!rst && n != 0);
  assign see_m_araddr = m_arvalid ? m_araddr : 40'd0;
  assign see_m_arlen = m_arvalid ? m_arlen : 8'd0;
