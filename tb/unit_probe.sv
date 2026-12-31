// Simulation only, bound into dec_host (UNIT_PROBE=1 in tb/runner.py): what each unit of the decoder does over time. Every 256 clocks a line in
// unit_probe.txt of the run directory: the clock, then for each signal of `c` in how many of the 256 clocks it was up. Drawn by tools/unit_chart.py.
module unit_probe #(parameter int TE = 4) (input logic clk, input logic [TE-1:0] sym, input logic [15:0] c);
    localparam int N = TE + 16;
    int fd; longint n; int unsigned k [0:N-1];               // all start at 0: Verilator's two-state variables, simulation only
    logic [N-1:0] v; assign v = {c, sym};
    initial begin fd = $fopen("unit_probe.txt", "w"); $fdisplay(fd, "# TE %0d", TE); end
    always_ff @(posedge clk) begin
        n <= n + 1;
        if (n[7:0] == 8'd255) begin
            $fwrite(fd, "%0d", n - 255);
            for (int i = 0; i < N; i++) begin $fwrite(fd, " %0d", k[i] + 32'(v[i])); k[i] <= 0; end
            $fdisplay(fd, "");
        end else for (int i = 0; i < N; i++) k[i] <= k[i] + 32'(v[i]);
    end
endmodule
module unit_probe_tap #(parameter int TE = 4) (input logic clk);
    logic [TE-1:0] sym;
    for (genvar e = 0; e < TE; e++) begin : g_s assign sym[e] = dec_host.u_dec.u_ts.g_e[e].u_ts.u_msac.resp_valid; end      // a symbol decoded
    wire [4:0] rs = dec_host.u_dec.u_rc.perf_rs_q;           // reconstruction's state, in PERF_SEL's numbering: 0 idle, 4 to 11 intra prediction, 12 on the residual
    unit_probe #(.TE(TE)) u_p (.clk, .sym, .c({
        dec_host.u_dec.frame_busy,                                                                                          // 15 the picture is open
        dec_host.u_dec.ld_busy,                                                                                             // 14 the frame's state is loaded
        dec_host.m_rf_axi_wvalid && dec_host.m_rf_axi_wready,                                                               // 13 picture flush: a beat to DRAM
        dec_host.u_dec.u_fc.g_p[0].u_pl.out_valid,                                                                          // 12 restoration, luma: a segment out
        dec_host.u_dec.u_fc.g_p[0].u_pl.co_valid,                                                                           // 11 CDEF, luma
        dec_host.u_dec.u_fc.g_p[0].u_pl.lo_valid && dec_host.u_dec.u_fc.g_p[0].u_pl.lo_ready,                               // 10 deblocking, luma: a block out
        dec_host.u_dec.u_rc.perf_m[30] || dec_host.u_dec.u_rc.perf_m[29],                                                   // 9 motion filter, chroma lane
        dec_host.u_dec.u_rc.perf_m[6] || dec_host.u_dec.u_rc.perf_m[5],                                                     // 8 motion filter, luma lane
        !dec_host.u_dec.u_rc.perf_m[17],                                                                                    // 7 reference fetch: rows on their way
        (dec_host.m_rf_axi_rvalid && dec_host.m_rf_axi_rready) || (dec_host.m_rf2_axi_rvalid && dec_host.m_rf2_axi_rready), // 6 a beat of a reference from DRAM
        dec_host.u_dec.u_rc.perf_m[11],                                                                                     // 5 blend and output pipelines hold words
        32'(dec_host.u_dec.u_rc.xs) != 0,                                                                                   // 4 inverse transform side
        rs >= 5'd12 && rs < 5'd24,                                                                                          // 3 residual added
        rs >= 5'd4 && rs < 5'd12,                                                                                           // 2 intra prediction
        rs != 5'd0,                                                                                                         // 1 reconstruction's transform side not idle
        |dec_host.u_dec.u_ts.e_busy}));                                                                                     // 0 some engine has a tile
endmodule
bind dec_host unit_probe_tap #(.TE(TE)) u_unit_probe (.clk);
