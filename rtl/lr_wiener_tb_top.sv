// Test wrapper: seven lr_wiener_h (the seven source lines of an output line) into one lr_wiener_v.
module lr_wiener_tb_top
  import px_pkg::*;
  import lr_wiener_pkg::*;
#(
    parameter int LUMA = 1,
    parameter int N = 8
) (
    input  logic                  clk,
    input  logic                  rst,
    input  logic                  v_in,
    input  logic [3:0]            bd,
    input  logic [20:0]           hcoef, vcoef,
    input  logic [7*(N+6)*PW-1:0] px,          // line r's samples at bits r * (N + 6) * PW
    output logic                  v_out,
    output logic [N*PW-1:0]       out
);
    logic [6:0] hv_v;
    logic [7*N*WIW-1:0] hv;
    generate for (genvar r = 0; r < 7; r++) begin : g_h
        lr_wiener_h #(.LUMA(LUMA), .N(N)) u_h (.clk, .rst, .v_in, .bd, .coef(hcoef), .px(px[r * (N + 6) * PW +: (N + 6) * PW]),
                                  .v_out(hv_v[r]), .out(hv[r * N * WIW +: N * WIW]));
    end endgenerate
    // the vertical coefficients travel with the line through the horizontal pass (two clocks)
    logic [20:0] vc1, vc2;
    always_ff @(posedge clk) begin vc1 <= vcoef; vc2 <= vc1; end
    lr_wiener_v #(.LUMA(LUMA), .N(N)) u_v (.clk, .rst, .v_in(hv_v[0]), .bd, .coef(vc2), .hv, .v_out, .out);
endmodule
