// When a block's clock may stop (docs/chip-idle.md, K60-289): `awake` lists the reasons to run, each a level made of registers of clk that is up
// for as long as the reason holds. The clock stops HOLD clocks after the last one fell and runs again in the clock behind the one in which
// one rose; `now` (a reset) opens the gate in its own clock.
//   clock      t        t + 1
//   a reason   rises
//   shut       1        0        so the block takes what is there at the end of t + 1
// The reasons together must cover all of the work. What still moves after the last one fell must be named where they are made; HOLD is a
// margin over it, not the way to cover it: +gate_hold=n shortens it in simulation, and tb/runner.py does so for dec_host.
`ifndef SYNTHESIS
    `define IDLE_GATE_SIM
`elsif CLK_GATE_SIM
    `define IDLE_GATE_SIM
`endif
module idle_gate #(
    parameter int N = 1,
    parameter int HOLD = 64                    // at least 2
) (
    input  logic         clk,
    input  logic         now,
    input  logic [N-1:0] awake,
    output logic         shut,                 // a register: the clock does not run (unless `now`)
    output logic         gclk
);
    localparam int W = $clog2(HOLD + 1);
    logic [W-1:0] n, hold;
    logic [N-1:0] on;
    logic         now_i, shut_i;
`ifndef IDLE_GATE_SIM
    assign hold = W'(HOLD);
    assign on = awake; assign now_i = now; assign shut_i = shut;
`else
    // +gate_hold=n: the hold (1 .. HOLD). +gate_drop=n: without reason n - 1 (N + 1: without `now`). +gate_late: the gate opens a clock late.
    // +gate_open: it never shuts
    int f_hold, f_drop; logic f_late, f_open, late_q;
    initial begin
        if (!$value$plusargs("gate_hold=%d", f_hold)) f_hold = HOLD;
        if (!$value$plusargs("gate_drop=%d", f_drop)) f_drop = 0;
        f_late = $test$plusargs("gate_late") != 0; f_open = $test$plusargs("gate_open") != 0;
        if (f_hold < 1 || f_hold > HOLD || f_drop > N + 1) $fatal(1, "idle_gate: +gate_hold=%0d +gate_drop=%0d", f_hold, f_drop);
        $display("[idle_gate] %m: hold %0d of %0d, reason dropped %0d, late %0d, never shut %0d", f_hold, HOLD, f_drop, f_late, f_open);
    end
    assign hold = W'(f_hold);
    always_comb begin
        on = awake; now_i = now;
        for (int i = 0; i < N; i++) if (f_drop == i + 1) on[i] = 1'b0;
        if (f_drop == N + 1) now_i = 1'b0;
        if (f_open) on = '1;
    end
    always_ff @(posedge clk) late_q <= shut;
    assign shut_i = shut || (f_late && late_q);
    longint c_all, c_shut, c_alone [N]; int c_n; logic sh_q;                // c_alone: clocks in which a reason was the only one
    initial begin c_all = 0; c_shut = 0; c_n = 0; sh_q = 1'b0; for (int i = 0; i < N; i++) c_alone[i] = 0; end
    always @(posedge clk) begin
        for (int i = 0; i < N; i++) if (!now && awake == (N'(1) << i)) c_alone[i] <= c_alone[i] + 1;
        c_all <= c_all + 1; sh_q <= shut_i && !now_i;
        if (shut_i && !now_i) begin c_shut <= c_shut + 1; if (!sh_q) c_n <= c_n + 1; end
    end
    final begin
        $write("[idle_gate] %m: shut in %0d of %0d clocks, %0d times; clocks held by one reason alone, reason 0 first:", c_shut, c_all, c_n);
        for (int i = 0; i < N; i++) $write(" %0d", c_alone[i]);
        $write("\n");
    end
`endif
    // n: the edges the block has had since the last reason fell
    always_ff @(posedge clk)
        if (now || (|on)) begin n <= '0; shut <= 1'b0; end
        else if (!shut) begin
            n <= n + 1'b1;
            shut <= (n + 1'b1 >= hold);
        end
    clk_gate u_g (.clk, .en(now_i || !shut_i), .gclk);
endmodule
