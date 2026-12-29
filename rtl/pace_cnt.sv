// What sets the pace of a frame (K60-230) and what late tile bytes cost it (K60-232): counters for measuring, nothing in
// the design reads them. docs/pace-counters.md has the derivation, the checks and what they cannot tell.
//
// The decoder is two stages with a deep store between them: the tile engines, and reconstruction with all that is
// behind it (prediction, transforms, the filter chain, the flush). The counters, all since the decoder's reset:
//   own[e]   clocks engine e worked on its tile for itself: busy, not waiting for room behind it (stores, a colour-map slot,
//            a band of the frame-state tables) and
//            not out of bytes. The most of the lanes of a tile row is the time that row takes however fast everything behind the
//            engines is; T_tile_busy less that (and less late_r) is the most a faster reconstruction could save.
//   late[e]  how many clocks earlier engine e would be where it is, had its bytes always been there. A clock without
//            bytes adds one. While it waits for reconstruction it is as late as reconstruction and no later.
//   ext[e]   clocks engine e waited for room in the extension memory of its deep store and for nothing else (ev_store x_wait,
//            K60-291): a part of what own[e] leaves out. They cost the frame nothing by themselves
//   late_r   the same of reconstruction: while it stands still for want of an event it becomes, clock by clock, as late as
//            the engine it waits for. At the end of the tile row: the clocks the frame lost to late bytes. (An engine
//            without bytes while reconstruction has work in store costs the frame nothing, and nothing is counted.)
// `late` of two stages with a store between them: a stage that has waited s clocks for the other goes on at
// max(its own time, the other's), so its lateness becomes min(its own + s, the other's).
// Conditions are registered first and counted a clock late, as the other counters (recon_top, dec_top).
module pace_cnt #(
    parameter int TE = 4                      // tile engines (4 as the card image's: tools/chip_check.py takes a block at its defaults)
) (
    input  logic          clk,
    input  logic          rst,
    input  logic          start,              // a tile row starts: its engines are as late as the row's start is
    input  logic [TE-1:0] busy,               // engine e is in its tile
    input  logic [TE-1:0] full,               // ... and waits for room behind it
    input  logic [TE-1:0] ext,                // ... and that room is in the deep store's extension memory alone
    input  logic [TE-1:0] hungry,             // ... and asks for a byte that is not there
    input  logic [$clog2(TE > 1 ? TE : 2)-1:0] cur,   // the engine that feeds reconstruction
    input  logic          idle,               // reconstruction has finished all it was given, the engine at cur has more to give
    input  logic [4:0]    sel,
    output logic [31:0]   val                 // 0: {16'hACE5, engines}  1: late_r  8 + e: own[e]  16 + e: late[e]  24 + e: ext[e]  else 0
);
    localparam int EW = $clog2(TE > 1 ? TE : 2);
    logic [TE-1:0] work_q, full_q, dry_q, ext_q;
    logic [EW-1:0] cur_q;
    logic          idle_q, start_q;
    always_ff @(posedge clk) begin
        work_q  <= busy & ~full & ~hungry;
        full_q  <= busy & full;
        ext_q   <= busy & ext;
        dry_q   <= busy & ~full & hungry;     // waiting for room comes first: bytes are not what holds it then
        cur_q   <= cur;
        idle_q  <= idle && !rst;
        start_q <= start && !rst;
    end
    logic [31:0] own [TE], late [TE], ext_n [TE], late_r, late_c;
    assign late_c = late[cur_q];
    always_ff @(posedge clk) begin
        for (int e = 0; e < TE; e++) begin
            if (rst) begin own[e] <= 32'd0; late[e] <= 32'd0; ext_n[e] <= 32'd0; end
            else begin
                if (work_q[e]) own[e] <= own[e] + 32'd1;
                if (ext_q[e]) ext_n[e] <= ext_n[e] + 32'd1;
                if (start_q)        late[e] <= late_r;
                else if (dry_q[e])  late[e] <= late[e] + 32'd1;
                else if (full_q[e]) late[e] <= (late[e] < late_r) ? late[e] + 32'd1 : late_r;
            end
        end
        if (rst) late_r <= 32'd0;
        else if (idle_q && !start_q) late_r <= (late_r < late_c) ? late_r + 32'd1 : late_c;
    end
    always_ff @(posedge clk) begin
        val <= 32'd0;
        if (sel == 5'd0) val <= {16'hACE5, 16'(TE)};
        if (sel == 5'd1) val <= late_r;
        for (int e = 0; e < TE; e++) begin
            if (sel == 5'(8 + e))  val <= own[e];
            if (sel == 5'(16 + e)) val <= late[e];
            if (sel == 5'(24 + e)) val <= ext_n[e];
        end
    end
endmodule
