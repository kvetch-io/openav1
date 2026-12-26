// Simulation only (FB2_PROBE=1 in tb/runner.py): what the final-picture memory fb2 is asked for, clock by clock, for a
// memory with fewer ports than the double-pumped one (K60-236, tools/fb2_ports.py). fb2_probe.txt in the run directory,
// a line for each clock with something in it: "<clock> <hex>", most significant first
//   in_n4[2:0] (3 x 2 bits, 0 = no segment of that plane), in_col[2:0] (3 x 12), out_hold[2:0]: what the filter chain
//   sends, and whether fc_out asks it to wait
//   re[1:0], then for both read ports plane (2 bits each), x / 4 (12), y (12); we[1:0] and the same for the write ports
// Bound into dec_top.
module fb2_probe (
    input logic clk,
    input logic [2:0] in_valid, input logic [2:0][1:0] in_n4, input logic [2:0][11:0] in_col, input logic [2:0] hold,
    input logic [1:0] re, input logic [1:0][1:0] rp, input logic [1:0][11:0] rx, ry,
    input logic [1:0] we, input logic [1:0][1:0] wp, input logic [1:0][11:0] wx, wy
);
    int n, fd; logic [2:0][1:0] n4;
    initial begin n = 0; fd = $fopen("fb2_probe.txt", "w"); end
    always_comb for (int p = 0; p < 3; p++) n4[p] = in_valid[p] ? in_n4[p] : 2'd0;
    always @(posedge clk) begin
        n <= n + 1;
        if ((|n4) || (|re) || (|we)) $fdisplay(fd, "%0d %h", n, {n4, in_col, hold, re, rp, rx, ry, we, wp, wx, wy});
    end
    final $fclose(fd);
endmodule

bind dec_top fb2_probe u_fb2_probe (.clk, .in_valid(fc_out_valid), .in_n4(fc_out_n4),
    .in_col({12'(fc_out_col[2]), 12'(fc_out_col[1]), 12'(fc_out_col[0])}), .hold(fc_out_hold),
    .re({fl_re, fl_re}), .rp({fl_plane, fl_plane}), .rx({12'((fl_x + FBX'(4)) >> 2), 12'(fl_x >> 2)}), .ry({12'(fl_y), 12'(fl_y)}),
    .we(fo_we), .wp(fo_plane), .wx({12'(fo_x[1] >> 2), 12'(fo_x[0] >> 2)}), .wy({12'(fo_y[1]), 12'(fo_y[0])}));
