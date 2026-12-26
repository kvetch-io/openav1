// The frame's default CDFs, one copy for all tile engines (K60-244; until then each cdf_store had its own): written by
// the host once per frame with the base_q_idx-dependent coefficient tables, copied into an engine's working store at a
// tile start. The rows go round on one bus: while any engine copies (rq), row `row` is read and is on `q` the clock after,
// and `row` steps on through the three classes of rows (cdf_rows), from the last to the first. An engine may join at any row and is done after CDF_ROWS of them, so
// engines that start together or one after the other do not wait for each other.
module cdf_def
  import cdf_map_pkg::*;
(
    input  logic                clk,
    input  logic                rst,
    input  logic                def_we,
    input  logic [CDF_AW-1:0]   def_addr,
    input  logic [245:0]        def_data,
    input  logic                rq,
    output logic [CDF_AW-1:0]   row,
    output logic [245:0]        q
);
    cdf_rows u_mem (.clk, .we(def_we), .wa(def_addr), .wc(1'b0), .wd(def_data), .re(rq), .ra(row), .rc(1'b0), .q);
    always_ff @(posedge clk)
        if (rst) row <= '0;
        else if (rq)
            case (row)
                CDF_AW'(CDF_ROWS4 - 1):               row <= CDF_AW'(CDF_BASE2);
                CDF_AW'(CDF_BASE2 + CDF_ROWS2 - 1):   row <= CDF_AW'(CDF_BASE16);
                CDF_AW'(CDF_BASE16 + CDF_ROWS16 - 1): row <= '0;
                default:                              row <= row + 1'b1;
            endcase
endmodule
