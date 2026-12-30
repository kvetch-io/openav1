  // the caller: phase A, then phase B or the next block; the configuration stands still from start_a to the end of phase B
  reg [1:0] ph; reg [5:0] cf; reg [5:0] tt;                 // 0 idle, 1 phase A, 2 between, 3 phase B
  always @(posedge clk) begin
    ph <= rst ? 2'd0 : start_a ? 2'd1 : (ph == 1 && done_a) ? 2'd2 : start_b ? 2'd3 : (ph == 3 && done_b) ? 2'd0 : ph;
    cf <= {cfg_tx, cfg_ptype}; tt <= {tx_type, dcs_ctx};
  end
  // a type by rows or columns (10 to 15) is read for sizes up to 16x16 only (get_tx_set: larger ones have DCT_DCT, or IDTX up to 32)
  wire side16 = cfg_tx < 5'd3 || (cfg_tx > 5'd4 && cfg_tx < 5'd9) || cfg_tx == 5'd13 || cfg_tx == 5'd14;
  // the sequencer: one answer a request, a symbol of the row's size; a bit (kind 2) in the next clock at the earliest, a symbol with a row in the one after
  reg o, o1; reg [3:0] on; always @(posedge clk) begin o <= !rst && (sq_go || (o && !sq_done)); o1 <= sq_go && sq_kind != 2'd2; if (sq_go) on <= sq_n; end
  assign ok = cfg_tx < 5'd19 && az_ctx < 4'd13 && dcs_ctx < 2'd3 && (!start_a || ((ph == 0 || ph == 2) && !start_b)) && (!start_b || (ph == 2 && cq_room))
           && (!start_b || tx_type < 5'd10 || side16)
           && (ph == 0 || start_a || {cfg_tx, cfg_ptype} == cf) && (ph != 3 || {tx_type, dcs_ctx} == tt) && (!sq_done || (o && !o1)) && sq_sym <= on && (!cq_pop || cq_count != 0) && !flush;
  // results count with their done, a request's fields with it
  assign see_all_zero = done_a && all_zero;
  assign see_eob_o = done_b ? eob_o : 11'd0; assign see_nnz_o = done_b ? nnz_o : 11'd0;
  reg db; always @(posedge clk) db <= done_b;
  assign see_cul_level = db ? cul_level : 6'd0; assign see_dc_category = db ? dc_category : 2'd0;
  assign see_sq_addr = sq_go ? sq_addr : 11'd0; assign see_sq_n = sq_go ? sq_n : 4'd0; assign see_sq_kind = sq_go ? sq_kind : 2'd0;
  reg pq; always @(posedge clk) pq <= cq_pop; assign see_cq_data = pq ? cq_data : 31'd0;
  assign see_cq_room = (ph == 2) && cq_room;
