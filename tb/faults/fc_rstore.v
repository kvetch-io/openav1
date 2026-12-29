  // reconstruction's data counts two clocks after a request that was not killed in the clock between; of a 4-wide request only its
  // group of four and its sample count: the other groups are not read (re_b), what they hold is left from before
  reg rq, rv, r16a, r16b, ca, cb; always @(posedge clk) begin rq <= rc_re; rv <= rq && !rc_kill; r16a <= rc_r16; r16b <= r16a; ca <= rc_col; cb <= ca; end
  assign see_rc_rdata = rv ? rc_rdata : 0; assign see_rc_rdata4 = rv ? rc_rdata4 : 0; assign see_rc_rcol = (rv && cb) ? rc_rcol : 0; assign see_rc_rdata16 = (rv && r16b) ? rc_rdata16 : 0;
  // the chain's block counts in the clock after a read that was not held off, for the planes that read
  reg [2:0] bkv; always @(posedge clk) bkv <= bk_re & ~bk_hold;
  genvar k; generate for (k = 0; k < 3; k = k + 1) begin : g_bk assign see_bk_data[160 * k +: 160] = bkv[k] ? bk_data[160 * k +: 160] : 0; end endgenerate
