// The decoder as a block for a chip: a thin top around dec_host, which stays as it is (K60-315, docs/chip-top.md).
//   reset      aresetn may fall and rise at any moment and be of any length (rtl/ip_reset.sv makes dec_host's reset of it)
//   quiet      no valid, ready, irq or idle leaves the block before its reset is over, also before the first edge of clk, nor while iso_n is 0
//   AXI        the identifiers dec_host does not have: one constant ID on every port, so all answers of a port come in order; a constant QoS
//   windows    WIN = 1: no access of any port outside the memory given to the decoder (rtl/axi_win.sv). WIN = 0: none of that logic, win_err is 0
//   test       test_mode puts aresetn straight through. Scan and self-test pins are not here: the tools that build them into the netlist add them
//              (scan_en, scan_in, scan_out, scan_test, mt_run, mt_done, mt_fail: these names must stay free)
// The registers are dec_host's at 0x000 to 0xFFF. With WIN = 1 the address has one bit more:
//   0x1000 WIN_RD_LO, 0x1004 WIN_RD_HI   RW  the first and the last 4 KB page (address bits 39:12) that may be read
//   0x1008 WIN_WR_LO, 0x100C WIN_WR_HI   RW  ... that may be written
//   0x1010 WIN_CTL   RW    bit 0 the read window is on, 1 the write window is on, 2 locked: these five take no write until aresetn
//   0x1014 WIN_ERR   R/W1C bit 0 a read, 1 a write was turned away. win_err is 1 while one of them is
// A soft reset of the decoder (CTRL bit 0) changes none of them. The first five take a write only while the decoder is idle; a write that is not
// taken is answered with SLVERR. All are off after aresetn.
// Parameters and ports have dec_host's names, so that its benches run on this top (tb/runner.py TS_IP). tb/test_openav1_ip.py compares the two lists.
module openav1_ip #(
    // dec_host's own, explained there
    parameter int FBX = 9,
    parameter int FBY = 9,
    parameter int ITX_LANES = 2,
    parameter int ITX_UNROLL = 0,
    parameter int IP_LANES = 4,
    parameter int FRAME_URAM = 1,
    parameter int FRAME_WIN = 0,
    parameter int FRAME_WIN2 = 0,
    parameter int TILE_BUFW = 32,
    parameter int SB128 = 0,
    parameter int TE = 1,
    parameter int REF_RING = 16,
    parameter int HW8 = 0,
    parameter int TPE = 1,
    parameter int FL_RDSTALL = 0,
    parameter int SB_HOLD = 16,
    parameter int REG_COPIES = 0,
    parameter int PK10 = 0,
    parameter int RCH2 = 0,
    parameter int FL_STRIP = 512,
    parameter int FB2_SLOTS = 11,
    parameter int REF_CACHE = 0,
    parameter int CQ_DEPTH = 16384,
    parameter int EVQ_DEPTH = 4096,
    parameter int BRQ_DEPTH = 1024,
    parameter int XRQ_DEPTH = 1024,
    parameter logic [2:0] AXI_PROT = 3'b010,
    parameter int NBQ = 4,
    // this top's
    parameter bit WIN = 1'b0,                                // 1: the address windows
    parameter int ID_W = 4,                                  // bits of the AXI identifiers
    parameter int AXI_ID = 0,                                // the one used
    parameter int QOS_STATE = 0,                  // AxQOS of m_axi, of the two reference reads, of the picture
    parameter int QOS_REF = 0,
    parameter int QOS_PIC = 0,
    localparam int SAW = WIN ? 13 : 12
) (
    input  logic           clk,
    input  logic           aresetn,   // any moment, any length; also before clk runs
    input  logic [SAW-1:0] s_axi_awaddr,
    input  logic           s_axi_awvalid,
    output logic           s_axi_awready,
    input  logic [31:0]    s_axi_wdata,
    input  logic [3:0]     s_axi_wstrb,
    input  logic           s_axi_wvalid,
    output logic           s_axi_wready,
    output logic [1:0]     s_axi_bresp,
    output logic           s_axi_bvalid,
    input  logic           s_axi_bready,
    input  logic [SAW-1:0] s_axi_araddr,
    input  logic           s_axi_arvalid,
    output logic           s_axi_arready,
    output logic [31:0]    s_axi_rdata,
    output logic [1:0]     s_axi_rresp,
    output logic           s_axi_rvalid,
    input  logic           s_axi_rready,
    output logic [39:0]    m_axi_awaddr,
    output logic [ID_W-1:0] m_axi_awid,
    output logic [3:0]     m_axi_awqos,
    output logic [7:0]     m_axi_awlen,
    output logic [2:0]     m_axi_awsize,
    output logic [1:0]     m_axi_awburst,
    output logic [3:0]     m_axi_awcache,
    output logic [2:0]     m_axi_awprot,
    output logic           m_axi_awvalid,
    input  logic           m_axi_awready,
    output logic [63:0]    m_axi_wdata,
    output logic [7:0]     m_axi_wstrb,
    output logic           m_axi_wlast,
    output logic           m_axi_wvalid,
    input  logic           m_axi_wready,
    input  logic [1:0]     m_axi_bresp,
    input  logic [ID_W-1:0] m_axi_bid,                     // not looked at: one ID is used
    input  logic           m_axi_bvalid,
    output logic           m_axi_bready,
    output logic [39:0]    m_axi_araddr,
    output logic [ID_W-1:0] m_axi_arid,
    output logic [3:0]     m_axi_arqos,
    output logic [7:0]     m_axi_arlen,
    output logic [2:0]     m_axi_arsize,
    output logic [1:0]     m_axi_arburst,
    output logic [3:0]     m_axi_arcache,
    output logic [2:0]     m_axi_arprot,
    output logic           m_axi_arvalid,
    input  logic           m_axi_arready,
    input  logic [63:0]    m_axi_rdata,
    input  logic [ID_W-1:0] m_axi_rid,
    input  logic [1:0]     m_axi_rresp,
    input  logic           m_axi_rlast,
    input  logic           m_axi_rvalid,
    output logic           m_axi_rready,
    output logic [39:0]    m_rf_axi_araddr,
    output logic [ID_W-1:0] m_rf_axi_arid,
    output logic [3:0]     m_rf_axi_arqos,
    output logic [7:0]     m_rf_axi_arlen,
    output logic [2:0]     m_rf_axi_arsize,
    output logic [1:0]     m_rf_axi_arburst,
    output logic [3:0]     m_rf_axi_arcache,
    output logic [2:0]     m_rf_axi_arprot,
    output logic           m_rf_axi_arvalid,
    input  logic           m_rf_axi_arready,
    input  logic [511:0]   m_rf_axi_rdata,
    input  logic [ID_W-1:0] m_rf_axi_rid,
    input  logic [1:0]     m_rf_axi_rresp,
    input  logic           m_rf_axi_rlast,
    input  logic           m_rf_axi_rvalid,
    output logic           m_rf_axi_rready,
    output logic [39:0]    m_rf_axi_awaddr,
    output logic [ID_W-1:0] m_rf_axi_awid,
    output logic [3:0]     m_rf_axi_awqos,
    output logic [7:0]     m_rf_axi_awlen,
    output logic [2:0]     m_rf_axi_awsize,
    output logic [1:0]     m_rf_axi_awburst,
    output logic [3:0]     m_rf_axi_awcache,
    output logic [2:0]     m_rf_axi_awprot,
    output logic           m_rf_axi_awvalid,
    input  logic           m_rf_axi_awready,
    output logic [511:0]   m_rf_axi_wdata,
    output logic [63:0]    m_rf_axi_wstrb,
    output logic           m_rf_axi_wlast,
    output logic           m_rf_axi_wvalid,
    input  logic           m_rf_axi_wready,
    input  logic [1:0]     m_rf_axi_bresp,
    input  logic [ID_W-1:0] m_rf_axi_bid,                     // not looked at: one ID is used
    input  logic           m_rf_axi_bvalid,
    output logic           m_rf_axi_bready,
    output logic [39:0]    m_rf2_axi_araddr,
    output logic [ID_W-1:0] m_rf2_axi_arid,
    output logic [3:0]     m_rf2_axi_arqos,
    output logic [7:0]     m_rf2_axi_arlen,
    output logic [2:0]     m_rf2_axi_arsize,
    output logic [1:0]     m_rf2_axi_arburst,
    output logic [3:0]     m_rf2_axi_arcache,
    output logic [2:0]     m_rf2_axi_arprot,
    output logic           m_rf2_axi_arvalid,
    input  logic           m_rf2_axi_arready,
    input  logic [511:0]   m_rf2_axi_rdata,
    input  logic [ID_W-1:0] m_rf2_axi_rid,
    input  logic [1:0]     m_rf2_axi_rresp,
    input  logic           m_rf2_axi_rlast,
    input  logic           m_rf2_axi_rvalid,
    output logic           m_rf2_axi_rready,
    output logic           irq,   // a level
    output logic           idle,   // nothing runs and nothing is under way on any port. 0 in reset and while iso_n is 0
    input  logic           dbg_read_en,   // as dec_host's: 0 in a product
    output logic           win_err,                          // an access was turned away (WIN_ERR), a level
    input  logic           iso_n,                            // 0: the supply of this block goes or comes, its outputs are held at 0
    input  logic           test_mode                         // 1, and steady, in every test of the factory
);
    logic h_rstn, open, pass;
    ip_reset u_reset (.clk, .aresetn_i(aresetn), .test_mode, .h_rstn, .open);
    assign pass = open && iso_n;

    // dec_host's side of what is gated or changed (h_*)
    logic         h_s_awready;
    logic         h_s_wready;
    logic         h_s_bvalid;
    logic         h_s_arready;
    logic         h_s_rvalid;
    logic         h_m_awvalid;
    logic         h_m_wvalid;
    logic         h_m_arvalid;
    logic         h_rf_arvalid;
    logic         h_rf_awvalid;
    logic         h_rf_wvalid;
    logic         h_rf2_arvalid;
    logic         h_irq;
    logic         h_idle;
    logic         h_s_awvalid;
    logic         h_s_wvalid;
    logic         h_s_arvalid;
    logic         h_s_bready;
    logic         h_s_rready;
    logic [1:0]   h_s_bresp;
    logic [1:0]   h_s_rresp;
    logic [31:0]  h_s_rdata;
    logic [39:0]  h_m_awaddr;
    logic [39:0]  h_m_araddr;
    logic [39:0]  h_rf_awaddr;
    logic [39:0]  h_rf_araddr;
    logic [39:0]  h_rf2_araddr;
    logic         h_m_awready;
    logic         h_rf_awready;
    logic         h_m_wready;
    logic         h_rf_wready;
    logic [7:0]   h_m_wstrb;
    logic [63:0]  h_rf_wstrb;

    // ---------------------------------------------------------------- the gates: what the bus sees (o_*) only while `pass` is 1
    logic o_awready, o_wready, o_bvalid, o_arready, o_rvalid, o_idle;
    logic o_m_awvalid, o_m_wvalid, o_rf_awvalid, o_rf_wvalid, o_win_err;
    ip_gate #(.W(7)) u_gate_s (.en(pass), .d({o_awready, o_wready, o_bvalid, o_arready, o_rvalid, o_idle, h_irq}),
        .q({s_axi_awready, s_axi_wready, s_axi_bvalid, s_axi_arready, s_axi_rvalid, idle, irq}));
    ip_gate #(.W(8)) u_gate_m (.en(pass), .d({o_m_awvalid, o_m_wvalid, h_m_arvalid, o_rf_awvalid, o_rf_wvalid, h_rf_arvalid, h_rf2_arvalid, o_win_err}),
        .q({m_axi_awvalid, m_axi_wvalid, m_axi_arvalid, m_rf_axi_awvalid, m_rf_axi_wvalid, m_rf_axi_arvalid, m_rf2_axi_arvalid, win_err}));
    // what comes in is held back as well: the host's access that waits at the closed gate must not be taken behind it
    logic i_awvalid, i_wvalid, i_arvalid;
    assign {i_awvalid, i_wvalid, i_arvalid} = {s_axi_awvalid, s_axi_wvalid, s_axi_arvalid} & {3{pass}};

    // ---------------------------------------------------------------- identifiers
    assign m_axi_awid = ID_W'(AXI_ID); assign m_axi_arid = ID_W'(AXI_ID); assign m_rf_axi_awid = ID_W'(AXI_ID); assign m_rf_axi_arid = ID_W'(AXI_ID); assign m_rf2_axi_arid = ID_W'(AXI_ID);
    assign m_axi_awqos = 4'(QOS_STATE); assign m_axi_arqos = 4'(QOS_STATE); assign m_rf_axi_awqos = 4'(QOS_PIC); assign m_rf_axi_arqos = 4'(QOS_REF); assign m_rf2_axi_arqos = 4'(QOS_REF);
    logic unused_id; assign unused_id = &{1'b0, m_axi_bid, m_axi_rid, m_rf_axi_bid, m_rf_axi_rid, m_rf2_axi_rid};

    // ---------------------------------------------------------------- windows
    generate if (WIN) begin : g_win
        // The register port: address bit 12 chooses. One write and one read at a time; a write's data wait until its address is taken
        logic       w_open, w_own, w_got, w_rsp, w_slv;      // a write is under way; to the windows; its data are in; answered from here; refused
        logic       r_open, r_own, r_rsp;
        logic [2:0] wa, ra;
        logic [3:0] n;                                       // clocks a window's write has waited for the decoder to be idle
        logic       we, no, w_now;
        logic [31:0] q, rd;
        logic [1:0] err;
        assign h_s_awvalid = i_awvalid && !w_open && !s_axi_awaddr[12];
        assign o_awready   = !w_open && (s_axi_awaddr[12] || h_s_awready);
        assign h_s_wvalid  = i_wvalid && w_open && !w_own && !w_got;
        // dec_host's idle falls for some clocks at each access of a register: wait for it, but not for the end of a frame
        assign w_now       = w_open && w_own && !w_got && i_wvalid;
        assign we          = w_now && (h_idle || n == '1);
        assign o_wready    = w_open && !w_got && (w_own ? h_idle || n == '1 : h_s_wready);
        assign o_bvalid    = w_open && (w_own ? w_rsp : h_s_bvalid);
        assign h_s_bready  = s_axi_bready && pass && w_open && !w_own;
        assign s_axi_bresp = w_own ? {w_slv, 1'b0} : h_s_bresp;
        assign h_s_arvalid = i_arvalid && !r_open && !s_axi_araddr[12];
        assign o_arready   = !r_open && (s_axi_araddr[12] || h_s_arready);
        assign o_rvalid    = r_open && (r_own ? r_rsp : h_s_rvalid);
        assign h_s_rready  = s_axi_rready && pass && r_open && !r_own;
        assign s_axi_rdata = r_own ? rd : h_s_rdata;
        assign s_axi_rresp = r_own ? 2'b00 : h_s_rresp;
        logic wr_ok, rd_ok, wa_ok, ra_ok;                    // a word that exists
        always_ff @(posedge clk) begin
            if (i_awvalid && o_awready) begin w_own <= s_axi_awaddr[12]; wa <= s_axi_awaddr[4:2]; wa_ok <= s_axi_awaddr[11:5] == '0; end
            if (i_arvalid && o_arready) begin r_own <= s_axi_araddr[12]; ra <= s_axi_araddr[4:2]; ra_ok <= s_axi_araddr[11:5] == '0; end
            if (we) w_slv <= !wr_ok;
            if (rd_ok) rd <= ra_ok ? q : '0;
            n <= w_now ? n + 4'd1 : '0;
            if (!h_rstn) begin w_open <= 1'b0; w_got <= 1'b0; w_rsp <= 1'b0; r_open <= 1'b0; r_rsp <= 1'b0; end
            else begin
                if (i_awvalid && o_awready) w_open <= 1'b1;
                if (i_wvalid && o_wready) w_got <= 1'b1;
                if (we) w_rsp <= 1'b1;
                if (o_bvalid && s_axi_bready && pass) begin w_open <= 1'b0; w_got <= 1'b0; w_rsp <= 1'b0; end
                if (i_arvalid && o_arready) r_open <= 1'b1;
                if (rd_ok) r_rsp <= 1'b1;
                if (o_rvalid && s_axi_rready && pass) begin r_open <= 1'b0; r_rsp <= 1'b0; end
            end
        end
        assign wr_ok = !no && wa_ok;
        assign rd_ok = r_open && r_own && !r_rsp && !we;     // the registers have one address: a write goes first
        logic [1:0] kill;
        axi_win u_win (.clk, .rstn(h_rstn), .idle(h_idle), .we(we && wa_ok), .a(we ? wa : ra), .be(s_axi_wstrb), .d(s_axi_wdata), .no, .q, .err,
            .ar_v({h_m_arvalid, h_rf2_arvalid, h_rf_arvalid}), .ar_i({h_m_araddr, h_rf2_araddr, h_rf_araddr}), .ar_o({m_axi_araddr, m_rf2_axi_araddr, m_rf_axi_araddr}),
            .aw_i({h_rf_awaddr, h_m_awaddr}), .aw_o({m_rf_axi_awaddr, m_axi_awaddr}),
            .aw_v_d({h_rf_awvalid, h_m_awvalid}), .aw_r_d({h_rf_awready, h_m_awready}), .aw_v_m({o_rf_awvalid, o_m_awvalid}), .aw_r_m({m_rf_axi_awready, m_axi_awready}),
            .w_v_d({h_rf_wvalid, h_m_wvalid}), .w_last({m_rf_axi_wlast, m_axi_wlast}), .w_r_d({h_rf_wready, h_m_wready}), .w_v_m({o_rf_wvalid, o_m_wvalid}), .w_r_m({m_rf_axi_wready, m_axi_wready}), .kill);
        assign m_axi_wstrb    = h_m_wstrb & {8{!kill[0]}};
        assign m_rf_axi_wstrb = h_rf_wstrb & {64{!kill[1]}};
        assign o_win_err = |err;
        assign o_idle    = h_idle && !w_open && !r_open;
    end else begin : g_nowin
        assign h_s_awvalid = i_awvalid; assign o_awready = h_s_awready; assign h_s_wvalid = i_wvalid; assign o_wready = h_s_wready;
        assign o_bvalid = h_s_bvalid; assign h_s_bready = s_axi_bready && pass; assign s_axi_bresp = h_s_bresp;
        assign h_s_arvalid = i_arvalid; assign o_arready = h_s_arready;
        assign o_rvalid = h_s_rvalid; assign h_s_rready = s_axi_rready && pass; assign s_axi_rdata = h_s_rdata; assign s_axi_rresp = h_s_rresp;
        assign m_axi_araddr = h_m_araddr; assign m_rf_axi_araddr = h_rf_araddr; assign m_rf2_axi_araddr = h_rf2_araddr;
        assign m_axi_awaddr = h_m_awaddr; assign m_rf_axi_awaddr = h_rf_awaddr;
        assign {o_m_awvalid, o_m_wvalid, o_rf_awvalid, o_rf_wvalid} = {h_m_awvalid, h_m_wvalid, h_rf_awvalid, h_rf_wvalid};
        assign {h_m_awready, h_m_wready, h_rf_awready, h_rf_wready} = {m_axi_awready, m_axi_wready, m_rf_axi_awready, m_rf_axi_wready};
        assign m_axi_wstrb = h_m_wstrb; assign m_rf_axi_wstrb = h_rf_wstrb;
        assign o_win_err = 1'b0; assign o_idle = h_idle;
    end endgenerate

    // ---------------------------------------------------------------- the decoder
    dec_host #(
        .FBX(FBX), .FBY(FBY), .ITX_LANES(ITX_LANES), .ITX_UNROLL(ITX_UNROLL), .IP_LANES(IP_LANES), .FRAME_URAM(FRAME_URAM), .FRAME_WIN(FRAME_WIN),
        .FRAME_WIN2(FRAME_WIN2), .TILE_BUFW(TILE_BUFW), .SB128(SB128), .TE(TE), .REF_RING(REF_RING), .HW8(HW8), .TPE(TPE), .FL_RDSTALL(FL_RDSTALL),
        .SB_HOLD(SB_HOLD), .REG_COPIES(REG_COPIES), .PK10(PK10), .RCH2(RCH2), .FL_STRIP(FL_STRIP), .FB2_SLOTS(FB2_SLOTS), .REF_CACHE(REF_CACHE),
        .CQ_DEPTH(CQ_DEPTH), .EVQ_DEPTH(EVQ_DEPTH), .BRQ_DEPTH(BRQ_DEPTH), .XRQ_DEPTH(XRQ_DEPTH), .AXI_PROT(AXI_PROT), .NBQ(NBQ))
    u_host (
        .clk, .aresetn(h_rstn), .s_axi_awaddr(s_axi_awaddr[11:0]), .s_axi_awvalid(h_s_awvalid), .s_axi_awready(h_s_awready), .s_axi_wdata, .s_axi_wstrb,
        .s_axi_wvalid(h_s_wvalid), .s_axi_wready(h_s_wready), .s_axi_bresp(h_s_bresp), .s_axi_bvalid(h_s_bvalid), .s_axi_bready(h_s_bready),
        .s_axi_araddr(s_axi_araddr[11:0]), .s_axi_arvalid(h_s_arvalid), .s_axi_arready(h_s_arready), .s_axi_rdata(h_s_rdata), .s_axi_rresp(h_s_rresp),
        .s_axi_rvalid(h_s_rvalid), .s_axi_rready(h_s_rready), .m_axi_awaddr(h_m_awaddr), .m_axi_awlen, .m_axi_awsize, .m_axi_awburst, .m_axi_awcache,
        .m_axi_awprot, .m_axi_awvalid(h_m_awvalid), .m_axi_awready(h_m_awready), .m_axi_wdata, .m_axi_wstrb(h_m_wstrb), .m_axi_wlast,
        .m_axi_wvalid(h_m_wvalid), .m_axi_wready(h_m_wready), .m_axi_bresp, .m_axi_bvalid, .m_axi_bready, .m_axi_araddr(h_m_araddr), .m_axi_arlen,
        .m_axi_arsize, .m_axi_arburst, .m_axi_arcache, .m_axi_arprot, .m_axi_arvalid(h_m_arvalid), .m_axi_arready, .m_axi_rdata, .m_axi_rresp,
        .m_axi_rlast, .m_axi_rvalid, .m_axi_rready, .m_rf_axi_araddr(h_rf_araddr), .m_rf_axi_arlen, .m_rf_axi_arsize, .m_rf_axi_arburst,
        .m_rf_axi_arcache, .m_rf_axi_arprot, .m_rf_axi_arvalid(h_rf_arvalid), .m_rf_axi_arready, .m_rf_axi_rdata, .m_rf_axi_rresp, .m_rf_axi_rlast,
        .m_rf_axi_rvalid, .m_rf_axi_rready, .m_rf_axi_awaddr(h_rf_awaddr), .m_rf_axi_awlen, .m_rf_axi_awsize, .m_rf_axi_awburst, .m_rf_axi_awcache,
        .m_rf_axi_awprot, .m_rf_axi_awvalid(h_rf_awvalid), .m_rf_axi_awready(h_rf_awready), .m_rf_axi_wdata, .m_rf_axi_wstrb(h_rf_wstrb),
        .m_rf_axi_wlast, .m_rf_axi_wvalid(h_rf_wvalid), .m_rf_axi_wready(h_rf_wready), .m_rf_axi_bresp, .m_rf_axi_bvalid, .m_rf_axi_bready,
        .m_rf2_axi_araddr(h_rf2_araddr), .m_rf2_axi_arlen, .m_rf2_axi_arsize, .m_rf2_axi_arburst, .m_rf2_axi_arcache, .m_rf2_axi_arprot,
        .m_rf2_axi_arvalid(h_rf2_arvalid), .m_rf2_axi_arready, .m_rf2_axi_rdata, .m_rf2_axi_rresp, .m_rf2_axi_rlast, .m_rf2_axi_rvalid,
        .m_rf2_axi_rready, .irq(h_irq), .idle(h_idle), .dbg_read_en);
endmodule
