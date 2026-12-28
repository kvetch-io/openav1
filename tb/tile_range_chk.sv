// Simulation only, bound into tile_fetch by its ports alone, in the unit bench and in every dec_host suite (K60-121): a read of the tile
// bytes stays inside the 8-byte beats that hold the range the host wrote for one of the lanes before the last start, in one 64-byte
// line, none is outside the address window when that is on (K60-282), and none starts while no row runs. Knows nothing of how tile_fetch works.
`ifndef SYNTHESIS
module tile_range_chk #(parameter int NL = 8) (
    input logic clk, input logic rst, input logic start, input logic row_done, input logic w_en,
    input logic [((NL > 1) ? $clog2(NL) : 1)-1:0] w_lane, input logic [1:0] w_word, input logic [31:0] w_data, input logic [NL-1:0] lane_en,
    input logic win_on, input logic [27:0] win_lo, input logic [27:0] win_hi,
    input logic [39:0] araddr, input logic [7:0] arlen, input logic arvalid, input logic arready
);
    logic [39:0] ad [NL];                                    // what the host wrote, and which words of it since the last start
    logic [31:0] ln [NL];
    logic [2:0]  got [NL];
    logic [40:0] lo [NL], hi [NL];                           // the first beat's address, and one past the last beat
    logic        stands, run, ok;                            // the offer was there a clock ago and not taken; a row runs
    longint      n;
    logic [40:0] a0, a1;
    assign a0 = {1'b0, araddr}; assign a1 = a0 + ((41'(arlen) + 41'd1) << 3);
    always_comb begin
        ok = 1'b0;
        for (int l = 0; l < NL; l++) if (a0 >= lo[l] && a1 <= hi[l]) ok = 1'b1;
        if (win_on && (a0[39:0] < {win_lo, 12'h000} || a1 - 41'd1 > {1'b0, win_hi, 12'hFFF})) ok = 1'b0;
        if (a0[2:0] != 3'd0 || a0[40:6] != 35'((a1 - 41'd1) >> 6)) ok = 1'b0;
    end
    always_ff @(posedge clk) begin
        stands <= !rst && arvalid && !arready;
        if (rst) run <= 1'b0; else if (start) run <= 1'b1; else if (row_done) run <= 1'b0;
        if (w_en && !run && !start) begin
            if (w_word == 2'd0) ad[w_lane][31:0] <= w_data;
            if (w_word == 2'd1) ad[w_lane][39:32] <= w_data[7:0];
            if (w_word == 2'd2) ln[w_lane] <= w_data;
            if (w_word != 2'd3) got[w_lane][w_word] <= 1'b1;
        end
        if (rst || start) for (int l = 0; l < NL; l++) begin
            got[l] <= '0;
            lo[l] <= {1'b0, ad[l][39:3], 3'd0};
            hi[l] <= (rst || !lane_en[l] || got[l] != 3'b111 || ln[l] == 32'd0 || ln[l] >= 32'h0400_0000 || 41'(ad[l]) + 41'(ln[l]) > 41'h100_0000_0000) ? 41'd0
                     : (41'(ad[l]) + 41'(ln[l]) + 41'd7) & ~41'd7;
        end
        if (!rst && arvalid && !stands) begin
            n <= n + 1;
            if (!ok) $fatal(1, "tile_range_chk %m: a read of %0d beats at 0x%0h, outside what the lanes were given", 32'(arlen) + 1, araddr);
            if (!run) $fatal(1, "tile_range_chk %m: a read at 0x%0h with no tile row running", araddr);
        end
    end
    final $display("tile_range_chk %m: %0d reads, all inside", n);
endmodule
bind tile_fetch tile_range_chk #(.NL(NL)) u_range_chk (.clk, .rst, .start, .row_done, .w_en, .w_lane, .w_word, .w_data, .lane_en, .win_on, .win_lo, .win_hi, .araddr, .arlen, .arvalid, .arready);
`endif
