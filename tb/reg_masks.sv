// Which bits the copies of the frame registers keep, as constants for tools/prove_reg_read.sh: every register 1 through reg_part, as dec_top's taps
// call it, and through the ties of dec_top's ports. An instance here for each kind of tap in dec_top (g_cp) and one for the ports.
module reg_masks
  import syn_pkg::*;
  import reg_bus_pkg::*;
(
    output reg_vals_t e, r, q, l,        // an engine pair, reconstruction, the lanes, the luma filter plane
    output hdr_t ph, output ihdr_t pi    // dec_top's ports
);
    reg_vals_t one; assign one = '1;
    assign e = reg_part(one, K_HDR | K_IHDR | K_DST, 0, -1, R_ALL);
    assign r = reg_part(one, K_HDR | K_IHDR | K_RH | K_REF | K_CUR, 0, -1, R_REC);
    assign q = reg_part(one, K_HDR | K_LANE, 0, -1, R_TEG);
    assign l = reg_part(one, K_LH | K_CH | K_HDR, 0, -1, R_LUMA);
    assign ph = reg_hdr('1, R_PORT); assign pi = reg_ihdr('1, R_PORT);
endmodule
