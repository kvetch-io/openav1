  // What itx2d gives (the instance u_unr): one of the seven programs, its range r (bit depth + 8 for rows, 16 for columns), both standing still
  // from two clocks before a pass until its last result; every element within r bits (rows: 7.12.3 clamps the coefficients to 8 + bit depth
  // bits; columns: the row pass clamps what it stores to 16)
  reg [7:0] p1; always @(posedge clk) p1 <= {prog, r};
  wire [31:0] fits; genvar i;
  generate for (i = 0; i < 32; i = i + 1) begin : g_i
    assign fits[i] = &in_vec[20 * i + 15 +: 5] || ~|in_vec[20 * i + 15 +: 5] || (r == 5'd18 && (&in_vec[20 * i + 17 +: 3] || ~|in_vec[20 * i + 17 +: 3]));
  end endgenerate
  assign ok = &fits && prog != 3'd7 && (r == 5'd16 || r == 5'd18) && p1 == {prog, r};
