  // one push a clock, a record's halves in neighbouring clocks, room for a pulse (the engine's rule: at most one superblock start and one record
  // between two transform records it was granted); the oldest event counts when it is offered, its record with a record's event
  reg h; always @(posedge clk) h <= !rst && !flush && blk_info;
  assign ok = !(sb_start && blk_info) && !(tx_done && (sb_start || blk_info)) && !(h && blk_info)
           && !(sb_start && ev_count >= 5'd15) && !(blk_info && (ev_count >= 5'd15 || br_count == 3'd4));
  assign see_out_kind = out_valid ? out_kind : 2'd0;
  assign see_out_sb_r = (out_valid && out_kind == 2'd2) ? out_sb_r : 0;
  assign see_out_sb_c = (out_valid && out_kind == 2'd2) ? out_sb_c : 0;
  assign see_out_tx = (out_valid && out_kind == 2'd0) ? out_tx : 0;
  assign see_out_blk = (out_valid && out_kind == 2'd1) ? out_blk : 0;
