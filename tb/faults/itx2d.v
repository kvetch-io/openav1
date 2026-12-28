  // What recon_top gives (its transform FSM, states X_*, and the instance u_itx). The size, and the types it may have (5.11.48, 6.10.19):
  // ADST up to 16 along its direction, identity up to 32; lossless is 4x4 with type 0
  function [6:0] dim(input [4:0] s, input hi); reg [2:0] w, h; begin
    case (s)
      5'd0: {w, h} = {3'd2, 3'd2}; 5'd1: {w, h} = {3'd3, 3'd3}; 5'd2: {w, h} = {3'd4, 3'd4}; 5'd3: {w, h} = {3'd5, 3'd5}; 5'd4: {w, h} = {3'd6, 3'd6};
      5'd5: {w, h} = {3'd2, 3'd3}; 5'd6: {w, h} = {3'd3, 3'd2}; 5'd7: {w, h} = {3'd3, 3'd4}; 5'd8: {w, h} = {3'd4, 3'd3}; 5'd9: {w, h} = {3'd4, 3'd5};
      5'd10: {w, h} = {3'd5, 3'd4}; 5'd11: {w, h} = {3'd5, 3'd6}; 5'd12: {w, h} = {3'd6, 3'd5}; 5'd13: {w, h} = {3'd2, 3'd4}; 5'd14: {w, h} = {3'd4, 3'd2};
      5'd15: {w, h} = {3'd3, 3'd5}; 5'd16: {w, h} = {3'd5, 3'd3}; 5'd17: {w, h} = {3'd4, 3'd6}; default: {w, h} = {3'd6, 3'd4};
    endcase
    dim = 7'd1 << (hi ? h : w); end
  endfunction
  wire [6:0] w = dim(tx_sz, 1'b0), h = dim(tx_sz, 1'b1);
  wire rdct = tx_type == 4'd0 || tx_type == 4'd1 || tx_type == 4'd4 || tx_type == 4'd11, cdct = tx_type == 4'd0 || tx_type == 4'd2 || tx_type == 4'd5 || tx_type == 4'd10;
  wire rid = tx_type == 4'd9 || tx_type == 4'd10 || tx_type == 4'd12 || tx_type == 4'd14, cid = tx_type == 4'd9 || tx_type == 4'd11 || tx_type == 4'd13 || tx_type == 4'd15;
  wire kind = tx_sz <= 5'd18 && (rdct || w <= (rid ? 7'd32 : 7'd16)) && (cdct || h <= (cid ? 7'd32 : 7'd16)) && (!lossless || (tx_sz == 5'd0 && tx_type == 4'd0))
           && (bit_depth == 4'd8 || bit_depth == 4'd10);
  // a coefficient lies in the block's part of the 32x32 and is clamped to 8 + bit depth bits (7.12.3)
  wire coef = {1'b0, coef_addr[4:0]} < {1'b0, w} && {1'b0, coef_addr[9:5]} < {1'b0, h}
           && (&coef_data[19:17] || ~|coef_data[19:17]) && (bit_depth == 4'd10 || coef_data[17] == coef_data[16]) && (bit_depth == 4'd10 || coef_data[16] == coef_data[15]);
  // clear, then the coefficients, then the start; the parameters stand still in between and while the block runs (xt, x_buf)
  wire [15:0] p = {tx_sz, tx_type, bit_depth, lossless, coef_buf, 1'b0}; reg [15:0] p1; reg armed, run;
  // a half may be read from the third clock after done on, until a block that is written to it starts; a block 64 wide has both
  reg [1:0] rdy, d1, d2; reg [6:0] tw0, tw1, th0, th1; reg vis; reg [15:0] be; integer k;
  wire [1:0] mine = (w == 7'd64) ? 2'b11 : coef_buf ? 2'b10 : 2'b01;
  wire [6:0] tw = res_buf ? tw1 : tw0, th = res_buf ? th1 : th0;
  always @(posedge clk) begin
    p1 <= p; armed <= !rst && !start && (coef_clr || armed); run <= !rst && (start || (run && !done));
    d1 <= (done && !rst) ? mine : 2'b00; d2 <= rst ? 2'b00 : d1; rdy <= rst ? 2'b00 : (rdy | d2) & ~(start ? mine : 2'b00);
    if (start && mine[0]) begin tw0 <= w; th0 <= h; end
    if (start && mine[1]) begin tw1 <= w; th1 <= h; end
    vis <= rdy[res_buf] && !rst && res_tw == tw && {1'b0, res_row} < th && res_off[1:0] == 2'd0 && $signed(res_off) >= -8'sd12 && $signed(res_off) < $signed({1'b0, tw});
  end
  assign ok = kind && (!coef_we || (coef && armed && !coef_clr)) && !((run || start) && (coef_we || coef_clr)) && (!start || (armed && !run && !coef_clr))
            && (!(armed || run) || p == p1);
  assign see_res_be16 = vis ? res_be16 : 16'd0;
  genvar i; generate for (i = 0; i < 16; i = i + 1) begin : g_o assign see_res_data16[20 * i +: 20] = (vis && res_be16[i]) ? res_data16[20 * i +: 20] : 20'd0; end endgenerate
