  // reconstruction's data counts two clocks after a request that was not killed in the clock between
  reg rq, rv; always @(posedge clk) begin rq <= rc_re; rv <= rq && !rc_kill; end
  assign see_rc_rdata = rv ? rc_rdata : 0; assign see_rc_rdata4 = rv ? rc_rdata4 : 0; assign see_rc_rdata16 = rv ? rc_rdata16 : 0;
