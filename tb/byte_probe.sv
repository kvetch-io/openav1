// Simulation only, bound into msac (BYTE_PROBE=1 in tb/runner.py, K60-121): the clock of every tile byte the arithmetic decoder takes,
// a line each in byte_probe.txt of the run directory, "I" where a tile starts. h: clocks it could have taken a byte and got none since
// the byte before (tools/tile_bytes.py takes them out).
module byte_probe (input logic clk, input logic rst, input logic init, input logic in_valid, input logic in_ready, input logic in_eos);
    int fd, h; longint n;                                    // both start at 0: Verilator's two-state variables, simulation only
    initial fd = $fopen("byte_probe.txt", "w");
    always_ff @(posedge clk) begin
        n <= n + 1;
        if (init) begin $fdisplay(fd, "I %0d", n); h <= 0; end
        else if (in_valid && in_ready) begin $fdisplay(fd, "%0d %0d", n, h); h <= 0; end
        else if (in_ready && !in_eos && !rst) h <= h + 1;
    end
endmodule
bind msac byte_probe u_byte_probe (.clk, .rst, .init, .in_valid, .in_ready, .in_eos);
