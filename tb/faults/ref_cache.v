  // lines asked for and not delivered, single beats the memory owes: it answers only what it took
  reg [16:0] n; reg [7:0] w; wire [16:0] n_now = rst ? 17'd0 : n; wire [7:0] w_now = rst ? 8'd0 : w;
  always @(posedge clk) begin
    n <= n_now + (!rst && s_arvalid && s_arready ? s_arlen + 17'd1 : 17'd0) - (!rst && s_rvalid);
    w <= w_now + (!rst && m_arvalid && m_arready) - (!rst && m_rvalid && m_rready);
  end
  // an offer stands until it is taken, a beat too; a frame starts with nothing on its way
  reg rq, av, rv; reg [47:0] aq; reg [513:0] dq;
  always @(posedge clk) begin rq <= rst; av <= !rst && s_arvalid && !s_arready; aq <= {s_arlen, s_araddr}; rv <= !rst && m_rvalid && !m_rready; dq <= {m_rresp, m_rdata}; end
  assign ok = (!m_rvalid || (!rst && w_now != 0)) && s_araddr[5:0] == 0 && n_now < 17'd1000 && (!clear || (n_now == 0 && !s_arvalid)) && (!rst || !s_arvalid)
           && (!av || (s_arvalid && aq == {s_arlen, s_araddr})) && (!rv || (m_rvalid && dq == {m_rresp, m_rdata}));
  // an address counts on offer, a beat when it is there
  assign see_m_araddr = m_arvalid ? m_araddr : 40'd0;
  assign see_s_rdata = s_rvalid ? s_rdata : 512'd0;
  assign see_s_rresp = s_rvalid ? s_rresp : 2'd0;
  assign see_s_rlast = s_rvalid && s_rlast;
