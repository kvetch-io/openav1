  // a beat counts when it is there, a request's row and group with the request; no start in the clock of a stop; cdf_pick's upper bits are 0
  assign ok = !(start && stop) && rb_data[63:54] == 0;
  assign see_beat = beat_v ? beat : 64'd0;
  assign see_rb_addr = rb_en ? rb_addr : 11'd0;
  assign see_rb_grp = rb_en ? rb_grp : 2'd0;
