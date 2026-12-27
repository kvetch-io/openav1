// Wiener loop restoration, vertical pass over seven intermediate lines (see rtl/lr_wiener_pkg.sv).
module lr_wiener_v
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
    input  logic [20:0]           coef,        // the vertical filter's c0, c1, c2
    input  logic [7*N*WIW-1:0]    hv,          // intermediate (line r, position l) at bits (r * N + l) * WIW, lines y - 3 .. y + 3
    output logic                  v_out,
    output logic [N*PW-1:0]       out
);
    logic bd12;
    logic [PW-1:0] mx;
    assign bd12 = (bd == 4'd12);
    assign mx = PW'((13'd1 << bd) - 13'd1);
    logic signed [4:0] c0; logic signed [5:0] c1; logic signed [6:0] c2;
    assign c0 = (LUMA != 0) ? coef[4:0] : 5'sd0; assign c1 = coef[12:7]; assign c2 = coef[20:14];
    function automatic logic signed [17:0] at(input logic [7*N*WIW-1:0] h, input int r, input int l);
        at = 18'(signed'(h[(r * N + l) * WIW +: WIW]));
    endfunction
    logic v1;
    logic signed [23:0] pa [N], pb [N];
    always_ff @(posedge clk) begin
        v1 <= v_in && !rst; v_out <= v1 && !rst;
        for (int l = 0; l < N; l++) begin
            logic signed [17:0] d [0:2]; logic signed [23:0] s; logic signed [14:0] v;
            for (int r = 0; r < 3; r++) d[r] = at(hv, r, l) + at(hv, 6 - r, l) - (at(hv, 3, l) <<< 1);
            pa[l] <= (24'(at(hv, 3, l)) <<< 7) + 24'(c0) * 24'(d[0]);
            pb[l] <= 24'(c1) * 24'(d[1]) + 24'(c2) * 24'(d[2]);
            s = pa[l] + pb[l] + (bd12 ? 24'sd256 : 24'sd1024);
            v = bd12 ? 15'(s >>> 9) : 15'(s >>> 11);
            out[l * PW +: PW] <= v[14] ? PW'(0) : (v[13:0] > 14'(mx)) ? mx : v[PW-1:0];
        end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (v_in && !rst && !(coef_ok(coef) && (LUMA != 0 || coef[6:0] == 7'd0))) $fatal(1, "lr_wiener_v: coefficients %h outside read_lr_unit's ranges", coef);
`endif
endmodule
