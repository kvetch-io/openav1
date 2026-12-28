  // One place of the picture is watched, any one (its plane, line and pair of groups are what the read port shows in the reset): what a read
  // of it returns counts, two clocks later, once both its groups have been written and until another superblock row takes the slot. Reads of
  // places never written, and rd_data in a clock nobody reads for, count for nothing. (Written for FBX=9 FBY=9 FRAME_WIN2=3 SB128=1.)
  function [2:0] row(input ch, input [8:0] y); reg [8:0] l; begin l = ch ? {y[7:0], 1'b0} : y; row = sb128 ? {1'b0, l[8:7]} : l[8:6]; end endfunction
  function [1:0] slot(input [2:0] r); slot = r % 3; endfunction
  reg sb; always @(posedge clk) if (rst) sb <= sb128;
  reg [2:0] v; reg [26:0] y; reg [20:0] col;               // the segments as the block has them registered
  always @(posedge clk) begin v <= rst ? 3'd0 : in_valid; col <= in_col; y <= {y0[26:18] + in_y[26:18], y0[17:9] + in_y[17:9], y0[8:0] + in_y[8:0]}; end
  reg [1:0] wp; reg [8:0] wl; reg [5:0] wx; always @(posedge clk) if (rst) begin wp <= rd_plane; wl <= rd_y; wx <= rd_x[8:3]; end
  wire [8:0] yw = y[9 * wp +: 9]; wire [6:0] cw = col[7 * wp +: 7]; wire vw = v[wp];
  reg [1:0] kn;
  always @(posedge clk)
    if (rst) kn <= 2'd0;
    else if (vw && yw == wl) begin
      if (wp == 0) begin if (cw[6:1] == wx) kn <= 2'd3; end
      else if (cw[6:1] == wx) kn[cw[0]] <= 1'b1;
    end else if (vw && slot(row(wp != 0, yw)) == slot(row(wp != 0, wl)) && row(wp != 0, yw) != row(wp != 0, wl)) kn <= 2'd0;
  reg q1, q2; always @(posedge clk) begin q1 <= rd_re && !rst && kn == 2'd3 && rd_plane == wp && rd_y == wl && rd_x[8:3] == wx; q2 <= q1 && !rst; end
  assign see_rd_data = q2 ? rd_data : 0;
  // the stream's superblock size stays; luma at even columns, chroma 4:2:0 inside its half picture, reads of eight samples in planes 0 .. 2;
  // a slot is never written and read in one clock (tb/formal/ring_rules.py)
  wire [2:0] c; genvar k;
  generate for (k = 0; k < 3; k = k + 1) begin : g_c
    assign c[k] = v[k] && rd_re && rd_plane == k && slot(row(k != 0, y[9 * k +: 9])) == slot(row(k != 0, rd_y));
  end endgenerate
  assign ok = (rst || sb128 == sb) && !(v[0] && col[0]) && !(v[1] && (y[17] || col[13])) && !(v[2] && (y[26] || col[20])) && c == 3'd0
           && !(rd_re && (rd_x[2:0] != 3'd0 || rd_plane == 2'd3 || (rd_plane != 2'd0 && (rd_y[8] || rd_x[8]))));
