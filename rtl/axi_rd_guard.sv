// axi_rd_guard.sv: an AXI read port of the decoder across a soft reset (AV1-21, docs/damaged-streams.md). The reset clears
// the fetch engines at once, but the bus is not reset with them: an address on offer must stay until it is taken, and every
// burst taken is still answered. The engines would withdraw the address and take the late beats for their next frame's.
// This holds the offer, throws the owed beats away, and lets the engines' next address through only when nothing is owed.
// Under aresetn it is cut off as well, from the first clock edge on, without an offer: the engines get that reset a clock later than this module
// (dec_host rst_e), and at power-up their registers are not known before. Outside a reset it is wires. One ID, answers in order. e_rready: the engines take the beat (1 for those that take every
// one; the reference cache lets a missed line's beat wait while it delivers hits, K60-281); owed beats are taken at once.
module axi_rd_guard #(
    parameter int LN = 7                       // bursts that may be owed: fewer than 1 << LN
) (
    input  logic        clk,
    input  logic        aresetn,
    input  logic        quit,                  // the engines are in reset from the next clock on
    output logic        live,                  // an address is on offer or a burst is not answered to its end
    output logic        drain,                 // after a reset, until nothing is owed: the engines are cut off
    // the engines
    input  logic [39:0] e_araddr,
    input  logic [7:0]  e_arlen,
    input  logic        e_arvalid,
    output logic        e_arready,
    output logic        e_rvalid,
    input  logic        e_rready,
    // the bus
    output logic [39:0] m_araddr,
    output logic [7:0]  m_arlen,
    output logic        m_arvalid,
    input  logic        m_arready,
    input  logic        m_rlast,
    input  logic        m_rvalid,
    output logic        m_rready
);
    logic          held;                       // the offer the reset would have withdrawn
    logic [39:0]   h_addr;
    logic [7:0]    h_len;
    logic [LN-1:0] owed;                       // bursts taken and not answered to the end
    assign m_araddr  = drain ? h_addr : e_araddr;
    assign m_arlen   = drain ? h_len : e_arlen;
    assign m_arvalid = drain ? held : e_arvalid;
    assign e_arready = m_arready && !drain;
    assign e_rvalid  = m_rvalid && !drain;
    assign m_rready  = e_rready || drain;
    assign live      = m_arvalid || owed != '0;
    always_ff @(posedge clk) begin
        if (!aresetn) begin drain <= 1'b1; held <= 1'b0; owed <= '0; h_addr <= '0; h_len <= '0; end
        else begin
            owed  <= owed + LN'(m_arvalid && m_arready) - LN'(m_rvalid && m_rready && m_rlast);
            drain <= quit || (drain && (held || owed != '0));
            if (quit && !drain) begin held <= e_arvalid && !m_arready; h_addr <= e_araddr; h_len <= e_arlen; end
            else if (m_arready) held <= 1'b0;
        end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (aresetn) begin
        if (m_rvalid && owed == '0) $fatal(1, "axi_rd_guard: a read beat nobody asked for");
        if (&owed && m_arvalid && m_arready) $fatal(1, "axi_rd_guard: more bursts owed than it can count");
    end
`endif
endmodule
