// The frame's default CDF rows arrive over 64 wires (K60-264, docs/chip-wires.md): a row's groups in order, not always clock on
// clock; the row goes to cdf_def in the clock of its last group. The groups are cdf_pick's: 0, 1, 2 and 3 of a row of
// up to 16 symbols, 3 alone of a shorter one. Each comes with its number, so a row that was given up in the middle is
// overwritten by the next one's first groups and never written.
module cdf_gather
  import cdf_map_pkg::*;
(
    input  logic              clk,
    input  logic              rst,
    input  logic              we,
    input  logic [CDF_AW-1:0] addr,
    input  logic [1:0]        grp,
    input  logic [63:0]       d,
    output logic              row_we,
    output logic [245:0]      row
);
    logic [191:0] acc;
    logic         wide;
    assign wide   = addr[CDF_AW-1] && addr[CDF_AW-2];
    assign row_we = we && (grp == 2'd3);
    assign row    = wide ? {d[53:0], acc} : {d[53:48], 192'd0, d[47:0]};
    always_ff @(posedge clk)
        if (we)
            case (grp)
                2'd0: acc[63:0]    <= d;
                2'd1: acc[127:64]  <= d;
                2'd2: acc[191:128] <= d;
                default: ;
            endcase
`ifndef SYNTHESIS
    // a row's groups come in order and are of one row
    logic [1:0] ck_n; logic [CDF_AW-1:0] ck_a;
    always_ff @(posedge clk)
        if (rst) ck_n <= '0;
        else if (we) begin
            ck_a <= addr; ck_n <= wide ? grp + 2'd1 : 2'd0;
            if (wide ? (grp != ck_n || (grp != 2'd0 && addr != ck_a)) : (grp != 2'd3 || ck_n != 2'd0))
                $fatal(1, "cdf_gather %m: group %0d of row %0d, expected group %0d (row %0d)", grp, addr, wide ? ck_n : 2'd3, ck_a);
        end
`else
    logic unused; assign unused = rst;
`endif
endmodule
