  // strengths of 8 or 10 bits a sample (rtl/cdef_str.sv): primary 0 .. 15, times 4 at 10 bits, and any value up to that for luma, after the variance; secondary 0, 1, 2, 4, times 4
  // the shifts are max(0, damping - log2(strength)) with a damping of 2 .. 8
  assign ok = pri <= 6'd60 && sec <= 16 && (sec & (sec - 6'd1)) == 0 && adjp <= 8 && adjs <= 8;
