// What stands in dec_host's place under tb/test_openav1_ip.py: tb/runner.py puts this behind dec_host's own parameters and ports, taken from
// rtl/dec_host.sv, so the two cannot drift apart. The bench drives the five address channels and the beats through t_*. Before the first edge of
// clk with aresetn low every output is 1, the worst that "undefined" can be. The register port works like dec_host's: an address and a word
// are taken each by itself, one access at a time, and `idle` falls for some clocks at each.
    /* verilator lint_off UNDRIVEN */
    /* verilator lint_off UNUSEDSIGNAL */
    logic         t_busy;                                    // something runs
    logic [1:0]   t_awv, t_wv, t_wl;                         // [0] m_axi, [1] m_rf_axi
    logic [1:0][39:0] t_awa;
    logic [1:0][7:0]  t_awl, t_id;                           // t_id: what the beat carries in its data
    logic [2:0]   t_arv;                                     // luma references, chroma references, state
    logic [2:0][39:0] t_ara;
    logic         t_irq;
    /* verilator lint_on UNDRIVEN */
    logic         junk;
    initial junk = 1'b1;
    always @(posedge clk) if (!aresetn) junk <= 1'b0;
    logic [1:0]  x2; logic [2:0] x3;
    assign x2 = {2{junk}}; assign x3 = {3{junk}};
    assign {m_rf_axi_awvalid, m_axi_awvalid} = t_awv | x2;
    assign {m_rf_axi_wvalid, m_axi_wvalid}   = t_wv | x2;
    assign {m_axi_arvalid, m_rf2_axi_arvalid, m_rf_axi_arvalid} = t_arv | x3;
    assign m_axi_awaddr = t_awa[0]; assign m_rf_axi_awaddr = t_awa[1]; assign m_axi_awlen = t_awl[0]; assign m_rf_axi_awlen = t_awl[1];
    assign m_rf_axi_araddr = t_ara[0]; assign m_rf2_axi_araddr = t_ara[1]; assign m_axi_araddr = t_ara[2];
    assign m_axi_wdata = {8{t_id[0]}}; assign m_rf_axi_wdata = {64{t_id[1]}}; assign m_axi_wlast = t_wl[0]; assign m_rf_axi_wlast = t_wl[1];
    assign m_axi_wstrb = 8'hA7; assign m_rf_axi_wstrb = 64'hFFFF_0000_1234_8001;
    assign m_axi_awsize = 3'd3; assign m_axi_arsize = 3'd3; assign m_rf_axi_awsize = 3'd6; assign m_rf_axi_arsize = 3'd6; assign m_rf2_axi_arsize = 3'd6;
    assign m_axi_awburst = 2'b01; assign m_axi_arburst = 2'b01; assign m_rf_axi_awburst = 2'b01; assign m_rf_axi_arburst = 2'b01; assign m_rf2_axi_arburst = 2'b01;
    assign m_axi_awcache = '0; assign m_axi_arcache = '0; assign m_rf_axi_awcache = '0; assign m_rf_axi_arcache = '0; assign m_rf2_axi_arcache = '0;
    assign m_axi_awprot = AXI_PROT; assign m_axi_arprot = AXI_PROT; assign m_rf_axi_awprot = AXI_PROT; assign m_rf_axi_arprot = AXI_PROT; assign m_rf2_axi_arprot = AXI_PROT;
    assign m_axi_arlen = '0; assign m_rf_axi_arlen = '0; assign m_rf2_axi_arlen = '0;
    assign m_axi_bready = 1'b1; assign m_axi_rready = 1'b1; assign m_rf_axi_rready = 1'b1; assign m_rf_axi_bready = 1'b1; assign m_rf2_axi_rready = 1'b1;
    assign irq = t_irq | junk;

    logic [31:0] regs [1024];
    logic        aw_v, w_v, ar_v, bv, rv, idle_q;
    logic [9:0]  wa, ra; logic [31:0] wd, rd; logic [3:0] ws;
    int          writes, reads;                              // accesses done here
    assign s_axi_awready = junk | !aw_v; assign s_axi_wready = junk | !w_v; assign s_axi_arready = junk | (!ar_v && !rv);
    assign s_axi_bvalid = junk | bv; assign s_axi_rvalid = junk | rv; assign s_axi_bresp = '0; assign s_axi_rresp = '0; assign s_axi_rdata = rd;
    assign idle = junk | idle_q;
    always_ff @(posedge clk)
        if (!aresetn) begin aw_v <= 1'b0; w_v <= 1'b0; ar_v <= 1'b0; bv <= 1'b0; rv <= 1'b0; idle_q <= 1'b0; writes <= 0; reads <= 0; end
        else begin
            if (s_axi_awvalid && s_axi_awready) begin aw_v <= 1'b1; wa <= s_axi_awaddr[11:2]; end
            if (s_axi_wvalid && s_axi_wready) begin w_v <= 1'b1; wd <= s_axi_wdata; ws <= s_axi_wstrb; end
            if (aw_v && w_v && !bv) begin
                for (int b = 0; b < 4; b++) if (ws[b]) regs[wa][8*b +: 8] <= wd[8*b +: 8];
                aw_v <= 1'b0; w_v <= 1'b0; bv <= 1'b1; writes <= writes + 1;
            end
            if (bv && s_axi_bready) bv <= 1'b0;
            if (s_axi_arvalid && s_axi_arready) begin ar_v <= 1'b1; ra <= s_axi_araddr[11:2]; end
            if (ar_v) begin ar_v <= 1'b0; rv <= 1'b1; rd <= regs[ra]; reads <= reads + 1; end
            if (rv && s_axi_rready) rv <= 1'b0;
            idle_q <= !(t_busy || aw_v || w_v || ar_v || bv || rv || t_awv != '0 || t_wv != '0 || t_arv != '0);
        end
endmodule
