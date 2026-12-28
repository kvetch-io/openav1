// Simulation only (FB2_PROBE=1 in tb/runner.py): what the final-picture memory fb2 is asked for, clock by clock, for a
// memory with fewer ports than the double-pumped one (K60-236, K60-265). Bound into dec_top. Two outputs:
//
// 1. Counters, always: "[fb2] name value ..." lines at the end of the simulation (tools/fb2_ports.py --sum adds the logs up).
//    One physical memory = 2^GA groups of four samples of one plane and one bank (even or odd x / 4), addressed by the
//    line of the ring (slot of the superblock row, line in it) as frame_mem_uram does. The ring matters: two picture lines a
//    ring apart share a memory. Counted for 4,096 groups (the memories of today) and for a whole slot of a plane.
// 2. +fb2_trace: fb2_probe.txt in the run directory, a line for each clock with something in it: "<clock> <hex>", most
//    significant first
//   in_n4[2:0] (3 x 2 bits, 0 = no segment of that plane), in_col[2:0] (3 x 12), out_hold[2:0]: what the filter chain
//   sends, and whether fc_out asks it to wait
//   re[1:0], then for both read ports plane (2 bits each), x / 4 (12), y (12); we[1:0] and the same for the write ports
// Control: rw_slot is counted a second time as if the ring had one slot fewer; that count must not stay 0 when the flush reads a
// row while the chain writes the one two below it.
module fb2_probe #(parameter int WIN = 0, parameter int SB128 = 0, parameter int FBX = 12) (
    input logic clk, input logic rst, input logic sb128, input logic hold_fc,
    input logic [2:0] in_valid, input logic [2:0][1:0] in_n4, input logic [2:0][11:0] in_col, in_y, input logic [2:0] hold,
    input logic [1:0] re, input logic [1:0][1:0] rp, input logic [1:0][11:0] rx, ry,
    input logic [1:0] we, input logic [1:0][1:0] wp, input logic [1:0][11:0] wx, wy
);
    int n, fd; logic [2:0][1:0] n4; bit trace;
    initial begin
        n = 0; fd = 0; trace = $test$plusargs("fb2_trace");
        if (trace) fd = $fopen("fb2_probe.txt", "w");
    end
    always_comb for (int p = 0; p < 3; p++) n4[p] = in_valid[p] ? in_n4[p] : 2'd0;
    always @(posedge clk) begin
        n <= n + 1;
        if (trace && ((|n4) || (|re) || (|we))) $fdisplay(fd, "%0d %h", n, {n4, in_col, hold, re, rp, rx, ry, we, wp, wx, wy});
    end

    // a memory's number: {plane, slot, unit of lines in the slot, bank}; slot rows of 64 or 128 luma lines, half in chroma
    localparam int GA = 12;                                  // 4,096 groups a memory
    function automatic int slot(input logic [1:0] p, input logic [11:0] y, input int win = WIN);
        int r; r = int'(y) >> ((SB128 != 0 && sb128 ? 7 : 6) - (p != 0 ? 1 : 0));
        return (win > 0) ? r % win : r;
    endfunction
    function automatic int mem(input logic [1:0] p, input logic [11:0] x, y);
        int ln; ln = int'(y) & ((SB128 != 0 && sb128 ? 128 : 64) / (p != 0 ? 2 : 1) - 1);
        // groups a line and bank: 2^(FBX-3) luma, half in chroma
        return (int'(p) << 24) | (slot(p, y) << 12) | ((ln >> (GA - (FBX - 3) + (p != 0 ? 1 : 0))) << 1) | int'(x[0]);
    endfunction

    longint c_clk, c_r, c_w, c_rw, c_w2, c_wbank, c_wbankv, c_wsame, c_rbank, c_rodd, c_rwbank, c_rwsame, c_rwslot, c_ctl;
    longint c_in, c_in2, c_in3, c_inodd, c_iny1, c_inc2, c_inrw, c_inrwsame, c_inrwslot, c_hold, c_holdr, c_holdw, c_fohold;
    int     d_min, d_max;                                    // luma: picture lines from the read to the write, smallest and largest
    initial begin
        {c_clk, c_r, c_w, c_rw, c_w2, c_wbank, c_wbankv, c_wsame, c_rbank, c_rodd, c_rwbank, c_rwsame, c_rwslot, c_ctl} = '0;
        {c_in, c_in2, c_in3, c_inodd, c_iny1, c_inc2, c_inrw, c_inrwsame, c_inrwslot, c_hold, c_holdr, c_holdw, c_fohold} = '0;
        d_min = 100000; d_max = -100000;
    end
    always @(posedge clk) if (!rst) begin
        automatic bit same = 0, sslot = 0, ctl = 0, bank = 0, isame = 0, isslot = 0;
        c_clk++;
        if (hold_fc) begin c_hold++; if (|re) c_holdr++; if (|we) c_holdw++; end
        if (|hold) c_fohold++;
        if (|re) begin
            c_r++;
            if (&re && rx[0][0] == rx[1][0]) c_rbank++;
            if (rx[0][0]) c_rodd++;
        end
        if (|we) c_w++;
        if (&we) begin
            c_w2++;
            if (wx[0][0] == wx[1][0]) c_wbank++;
            if ((wx[0][0] ^ (wp[0] == 2'd2)) == (wx[1][0] ^ (wp[1] == 2'd2))) c_wbankv++;
            if (mem(wp[0], wx[0], wy[0]) == mem(wp[1], wx[1], wy[1])) c_wsame++;       // one memory written twice in a clock
        end
        for (int i = 0; i < 2; i++) for (int j = 0; j < 2; j++) if (re[i] && we[j]) begin
            if (rx[i][0] == wx[j][0]) bank = 1;
            if (mem(rp[i], rx[i], ry[i]) == mem(wp[j], wx[j], wy[j])) same = 1;
            if (rp[i] == wp[j] && slot(rp[i], ry[i]) == slot(wp[j], wy[j])) sslot = 1;
            if (rp[i] == wp[j] && slot(rp[i], ry[i], WIN - 1) == slot(wp[j], wy[j], WIN - 1)) ctl = 1;
            if (rp[i] == 0 && wp[j] == 0) begin
                if (int'(wy[j]) - int'(ry[i]) < d_min) d_min <= int'(wy[j]) - int'(ry[i]);
                if (int'(wy[j]) - int'(ry[i]) > d_max) d_max <= int'(wy[j]) - int'(ry[i]);
            end
        end
        if (|re && |we) begin c_rw++; if (bank) c_rwbank++; if (same) c_rwsame++; if (sslot) c_rwslot++; if (ctl) c_ctl++; end
        // the chain's segments as they come, each plane written at once to its own memories (no deal, no FIFO)
        if (|n4) begin
            c_in++;
            if ($countones(in_valid) >= 2) c_in2++;
            if (&in_valid) c_in3++;
            if (in_valid[0] && in_col[0][0]) c_inodd++;
            if (in_valid[0] && in_n4[0] == 2'd1) c_iny1++;
            if ((in_valid[1] && in_n4[1] != 2'd1) || (in_valid[2] && in_n4[2] != 2'd1)) c_inc2++;
            for (int p = 0; p < 3; p++) for (int g = 0; g < int'(n4[p]); g++) for (int i = 0; i < 2; i++) if (re[i]) begin
                if (mem(rp[i], rx[i], ry[i]) == mem(2'(p), in_col[p] + 12'(g), in_y[p])) isame = 1;
                if (rp[i] == 2'(p) && slot(rp[i], ry[i]) == slot(2'(p), in_y[p])) isslot = 1;
            end
            if (|re) begin c_inrw++; if (isame) c_inrwsame++; if (isslot) c_inrwslot++; end
        end
    end
    final begin
        if (trace) $fclose(fd);
        $display("[fb2] clocks %0d read %0d write %0d both %0d | writes: two %0d, one bank %0d, V swapped %0d, one memory %0d | reads: one bank %0d, odd %0d | both: one bank %0d, rw_same %0d, rw_slot %0d (control %0d), luma lines %0d to %0d",
                 c_clk, c_r, c_w, c_rw, c_w2, c_wbank, c_wbankv, c_wsame, c_rbank, c_rodd, c_rwbank, c_rwsame, c_rwslot, c_ctl, d_min, d_max);
        $display("[fb2in] segment clocks %0d two planes %0d three %0d | luma odd column %0d, luma one group %0d, chroma two groups %0d | with a read %0d, in_same %0d, in_slot %0d | ring full %0d with read %0d with write %0d | fc_out holds %0d",
                 c_in, c_in2, c_in3, c_inodd, c_iny1, c_inc2, c_inrw, c_inrwsame, c_inrwslot, c_hold, c_holdr, c_holdw, c_fohold);
    end
endmodule

bind dec_top fb2_probe #(.WIN(FRAME_WIN2), .SB128(SB128), .FBX(FBX)) u_fb2_probe (.clk, .rst, .sb128(hdr.sb128), .hold_fc, .in_valid(fc_out_valid), .in_n4(fc_out_n4),
    .in_col({12'(fc_out_col[2]), 12'(fc_out_col[1]), 12'(fc_out_col[0])}), .hold(fc_out_hold),
    .in_y({12'(FBY'(fc_y0[2] + FBY'($signed(fc_out_y[2])))), 12'(FBY'(fc_y0[1] + FBY'($signed(fc_out_y[1])))), 12'(FBY'(fc_y0[0] + FBY'($signed(fc_out_y[0]))))}),
    .re({fl_re, fl_re}), .rp({fl_plane, fl_plane}), .rx({12'((fl_x + FBX'(4)) >> 2), 12'(fl_x >> 2)}), .ry({12'(fl_y), 12'(fl_y)}),
    .we(fo_we), .wp(fo_plane), .wx({12'(fo_x[1] >> 2), 12'(fo_x[0] >> 2)}), .wy({12'(fo_y[1]), 12'(fo_y[0])}));
