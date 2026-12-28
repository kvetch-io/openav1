// Bench only (REF_TRACE=1, K60-281): what each reference fetcher asks for and when, a text file a fetcher (rf_trace_<instance>.txt in the test's
// directory), read by tools/cache_replay.cpp. Bound to every ref_fetch; nothing of it is in the decoder. All numbers hexadecimal but clocks.
//   Q <clock> <base> <stride> <x0> <y0> <w> <h> <r_lo> <r_hi> <trim_x>    a request accepted (x0, y0: 17 bits, two's complement)
//   W <alloc> <ready> <take> <end> <address> <beats> <stall>              a row, when its last words leave: clocks at which it got its line buffer,
//      its last beat came, the writer took it and finished it; its first beat's address, its beats; clocks the writer stood ready
//      with this row's data there and its patch buffer still being read
module rf_trace #(parameter int RING = 16, parameter int SW = 4) (
    input logic clk, input logic rst, input logic accept, input logic alloc, input logic rx_last_q, input logic wr_take, input logic wr_last, input logic w_last, input logic held,
    input logic [SW-1:0] slot_ar, input logic [SW-1:0] slot_rx, input logic [SW-1:0] slot_tk, input logic [SW-1:0] slot_wr,
    input logic [39:0] row_a, input logic [15:0] beats_c,
    input logic [39:0] req_base, input logic [31:0] req_stride, input logic signed [16:0] req_x0, input logic signed [16:0] req_y0,
    input logic [6:0] req_w, input logic [6:0] req_h, input logic [6:0] req_r_lo, input logic [6:0] req_r_hi, input logic req_trim_x
);
    int f, cyc, stall;
    initial begin f = 0; cyc = 0; stall = 0; end
    int t_a [RING], t_r [RING], t_t [RING], t_h [RING];
    logic [39:0] a [RING]; logic [15:0] nb [RING];
    logic [SW-1:0] rx_q;
    always @(posedge clk) begin
        cyc <= cyc + 1; rx_q <= slot_rx;
        if (!rst) begin
            if (accept) begin
                if (f == 0) f = $fopen($sformatf("rf_trace_%m.txt"), "w");
                $fwrite(f, "Q %0d %h %h %h %h %h %h %h %h %h\n", cyc, req_base, req_stride, req_x0, req_y0, req_w, req_h, req_r_lo, req_r_hi, req_trim_x);
            end
            if (alloc) begin t_a[slot_ar] <= cyc; a[slot_ar] <= {row_a[39:6], 6'd0}; nb[slot_ar] <= beats_c; end
            if (rx_last_q) t_r[rx_q] <= cyc;
            stall <= wr_take ? 0 : stall + 32'(held);
            if (wr_last) $fwrite(f, "W %0d %0d %0d %0d %h %0d %0d\n", t_a[slot_wr], t_r[slot_wr], t_t[slot_wr], cyc, a[slot_wr], nb[slot_wr], t_h[slot_wr]);
            if (wr_last && w_last) $fflush(f);              // a forked run ends without its final blocks
            if (wr_take) begin t_t[slot_tk] <= cyc; t_h[slot_tk] <= stall; end
        end
    end
    final if (f != 0) $fclose(f);
endmodule
bind ref_fetch rf_trace #(.RING(RING), .SW(SW)) u_trace (.clk, .rst, .accept, .alloc, .rx_last_q, .wr_take, .wr_last, .w_last, .held(perf_flags[4]), .slot_ar, .slot_rx, .slot_tk, .slot_wr,
    .row_a, .beats_c, .req_base, .req_stride, .req_x0, .req_y0, .req_w, .req_h, .req_r_lo, .req_r_hi, .req_trim_x);
