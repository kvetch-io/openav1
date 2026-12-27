  // superblocks and blocks as the syntax stage names them: aligned, powers of two, a block inside its superblock and taken
  // only when `busy` allows; it is in before the next superblock starts; nothing is asked under reset
  function p2(input [5:0] x); p2 = x != 0 && (x & (x - 6'd1)) == 0; endfunction
  wire [12:0] m = {8'd0, sb128, 4'd15};
  reg w, s; reg [26:0] h; always @(posedge clk) begin w <= we; h <= {sb128, sb_r, sb_c}; s <= sb_new; end
  assign ok = !(rst && (we || sb_new)) && (sb_r & m) == 0 && (sb_c & m) == 0 && !(w && sb_new) && (sb_new || h == {sb128, sb_r, sb_c})
           && (!we || (!busy && !sb_new && p2(w_bw4) && p2(w_bh4) && (w_r & ~m) == sb_r && (w_c & ~m) == sb_c
                       && (w_r & (w_bh4 - 13'd1)) == 0 && (w_c & (w_bw4 - 13'd1)) == 0 && w_bw4 <= m + 13'd1 && w_bh4 <= m + 13'd1));
