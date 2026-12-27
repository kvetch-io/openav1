// Simulation only, bound into tile_fetch by its ports alone, in the unit bench and in every dec_host suite (K60-121): a read of the tile
// bytes stays inside the 8-byte beats that hold the range one of the lanes was given at the last start, in one 64-byte line, and
// none starts while the row is done. Knows nothing of how tile_fetch works.
`ifndef SYNTHESIS
module tile_range_chk #(parameter int NL = 8) (
    input logic clk, input logic rst, input logic start, input logic row_done,
    input logic [NL-1:0] lane_en, input logic [NL-1:0][39:0] t_addr, input logic [NL-1:0][31:0] t_len,
    input logic [39:0] araddr, input logic [7:0] arlen, input logic arvalid, input logic arready
);
    logic [40:0] lo [NL], hi [NL];                           // the first beat's address, and one past the last beat
    logic        stands, idle, ok;                           // the offer was there a clock ago and not taken; the row is done
    longint      n;
    logic [40:0] a0, a1;
    assign a0 = {1'b0, araddr}; assign a1 = a0 + ((41'(arlen) + 41'd1) << 3);
    always_comb begin
        ok = 1'b0;
        for (int l = 0; l < NL; l++) if (a0 >= lo[l] && a1 <= hi[l]) ok = 1'b1;
        if (a0[2:0] != 3'd0 || a0[40:6] != 35'((a1 - 41'd1) >> 6)) ok = 1'b0;
    end
    always_ff @(posedge clk) begin
        stands <= !rst && arvalid && !arready;
        if (rst) idle <= 1'b1; else if (start) idle <= 1'b0; else if (row_done) idle <= 1'b1;
        if (rst || start) for (int l = 0; l < NL; l++) begin
            lo[l] <= {1'b0, t_addr[l][39:3], 3'd0};
            hi[l] <= (rst || !lane_en[l] || t_len[l] == 32'd0 || t_len[l] >= 32'h0400_0000 || 41'(t_addr[l]) + 41'(t_len[l]) > 41'h100_0000_0000) ? 41'd0
                     : (41'(t_addr[l]) + 41'(t_len[l]) + 41'd7) & ~41'd7;
        end
        if (!rst && arvalid && !stands) begin
            n <= n + 1;
            if (!ok) $fatal(1, "tile_range_chk %m: a read of %0d beats at 0x%0h, outside what the lanes were given", 32'(arlen) + 1, araddr);
            if (idle && !$past(row_done, 1)) $fatal(1, "tile_range_chk %m: a read at 0x%0h with the tile row done", araddr);
        end
    end
    final $display("tile_range_chk %m: %0d reads, all inside", n);
endmodule
bind tile_fetch tile_range_chk #(.NL(NL)) u_range_chk (.clk, .rst, .start, .row_done, .lane_en, .t_addr, .t_len, .araddr, .arlen, .arvalid, .arready);
`endif
