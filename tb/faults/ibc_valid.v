  // a block of 4 .. 128 samples a side inside a tile that starts at a superblock; whole-sample vectors; 4:2:0, 4:2:2, 4:4:4
  function pow2(input [5:0] v); pow2 = v != 0 && (v & (v - 6'd1)) == 0; endfunction
  // the block and the tile stand still from the vector's clock to the answer's; a tile is at most 1024 units wide
  reg [79:0] h; wire [79:0] now = {mi_row_start, mi_row_end, mi_col_start, mi_col_end, r, c, sb128}; always @(posedge clk) h <= now;
  assign ok = now == h && mi_col_end - mi_col_start <= 1024 && pow2(bw4) && pow2(bh4) && r >= mi_row_start && r < mi_row_end && c >= mi_col_start && c < mi_col_end
           && mi_row_start[3:0] == 0 && mi_col_start[3:0] == 0 && (!sb128 || (!mi_row_start[4] && !mi_col_start[4]))
           && mv_row[2:0] == 0 && mv_col[2:0] == 0 && (ssx || !ssy);
