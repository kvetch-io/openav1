  // a request as sym_seq makes one: a row of 1 .. 15 falling entries (inverted CDF), a count up to 32, kinds 0 .. 2
  genvar i; wire [14:0] good;
  generate for (i = 0; i < 15; i = i + 1) begin : g_ok
    if (i == 0) assign good[0] = req_cdf[15:0] < 16'd32768 && (req_cdf[15:0] != 0);
    else assign good[i] = i >= req_n ? req_cdf[16 * i +: 16] == 0 : req_cdf[16 * i +: 16] != 0 && req_cdf[16 * i +: 16] < req_cdf[16 * i - 16 +: 16];
  end endgenerate
  // bytes until the tile's end, then none until the next init, for each of two tiles; none on offer in the clock of init; a swap only
  // between symbols of a tile that has begun, with nothing asked in that clock
  reg e, ew, go, gow, acc, st, stw;                         // st: the tile has had its init; go: and was ready since
  always @(posedge clk) begin
    acc <= (req_valid || req_lit) && req_ready;
    if (rst) begin e <= 0; ew <= 0; go <= 0; gow <= 0; st <= 0; stw <= 0; end
    else if (init) begin e <= 0; go <= 0; st <= 1; end
    else if (swap) begin e <= ew; ew <= e; go <= gow; gow <= go; st <= stw; stw <= st; end
    else begin e <= e || in_eos; go <= go || (st && req_ready); end
  end
  assign ok = (!req_valid || (req_n != 0 && req_cnt <= 6'd32 && req_kind != 2'd3 && &good)) && !(req_valid && req_lit) && (!in_eos || !in_valid) && (!e || in_eos || init || swap)
           && !(init && in_valid) && (st || (!in_valid && !req_valid && !req_lit)) && (!swap || (go && !acc && !req_valid && !req_lit && !init && !in_eos));
  // an answer counts with its valid, the row's entries up to req_n and only when adapted (the reader takes those), two clocks after
  // the request; a literal's bit answers one clock after it and has no row (K60-286)
  reg [3:0] n1, n2; always @(posedge clk) begin n1 <= (req_ready && req_valid && req_kind == 0) ? req_n : 4'd0; n2 <= n1; end
  assign see_resp_sym = resp_valid ? resp_sym : 4'd0;
  assign see_resp_rng = resp_wb_valid ? resp_rng : 16'd0;
  assign see_resp_cnt = (resp_wb_valid && n2 != 0) ? resp_cnt : 6'd0;
  generate for (i = 0; i < 15; i = i + 1) begin : g_see
    assign see_resp_cdf[16 * i +: 16] = (resp_wb_valid && i < n2) ? resp_cdf[16 * i +: 16] : 16'd0;
  end endgenerate
