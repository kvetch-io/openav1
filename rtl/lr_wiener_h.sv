// Wiener loop restoration, horizontal pass of one line (see rtl/lr_wiener_pkg.sv).
module lr_wiener_h
  import px_pkg::*;
  import lr_wiener_pkg::*;
#(
    parameter int LUMA = 1,                  // 0: a chroma plane's build, whose c0 is always 0 (lr_wiener_pkg)
    parameter int N = 8
) (
    input  logic                  clk,
    input  logic                  rst,
    input  logic                  v_in,
    input  logic [3:0]            bd,
    input  logic [20:0]           coef,        // the horizontal filter's c0, c1, c2
    input  logic [(N+6)*PW-1:0]   px,          // source samples x - 3 .. x + N + 2
    output logic                  v_out,
    output logic [N*WIW-1:0]      out          // N signed intermediates
);
    logic signed [19:0] lo, hi;                // the clamp: -offset .. limit - offset
    always_comb begin
        lo = (bd == 4'd8) ? -20'sd2048 : -20'sd8192;
        hi = (bd == 4'd8) ? 20'sd6143 : 20'sd24575;
    end
    logic signed [4:0] c0; logic signed [5:0] c1; logic signed [6:0] c2;
    assign c0 = (LUMA != 0) ? coef[4:0] : 5'sd0; assign c1 = coef[12:7]; assign c2 = coef[20:14];
    logic v1;
    logic signed [PW+9:0] pa [N], pb [N];      // d is PW + 2 bits signed, |c0| <= 16, |c1| <= 32, |c2| <= 64
    always_ff @(posedge clk) begin
        v1 <= v_in && !rst; v_out <= v1 && !rst;
        for (int l = 0; l < N; l++) begin
            logic signed [PW+1:0] d [0:2]; logic signed [PW+10:0] s; logic signed [19:0] v;
            for (int t = 0; t < 3; t++)
                d[t] = (PW+2)'(px[(l + t) * PW +: PW]) + (PW+2)'(px[(l + 6 - t) * PW +: PW]) - (PW+2)'({px[(l + 3) * PW +: PW], 1'b0});
            pa[l] <= (PW+10)'({px[(l + 3) * PW +: PW], 7'd0}) + (PW+10)'(c0) * (PW+10)'(d[0]);
            pb[l] <= (PW+10)'(c1) * (PW+10)'(d[1]) + (PW+10)'(c2) * (PW+10)'(d[2]);
            s = (PW+11)'(pa[l]) + (PW+11)'(pb[l]) + (PW+11)'(4);
            v = 20'(s >>> 3);
            out[l * WIW +: WIW] <= (v < lo) ? WIW'(lo) : (v > hi) ? WIW'(hi) : WIW'(v);
        end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (v_in && !rst && !(coef_ok(coef) && (LUMA != 0 || coef[6:0] == 7'd0))) $fatal(1, "lr_wiener_h: coefficients %h outside read_lr_unit's ranges", coef);
`endif
endmodule
