// ibc_valid.sv: is an intra block copy's vector one the specification allows (is_mv_valid of 6.10.25, the part for
// use_intrabc)? The source must lie inside the tile, in 64x64 blocks finished INTRABC_DELAY_SB64 = 4 of them earlier, on or
// above a wavefront that falls 5 blocks (6 with 128x128 superblocks) a superblock row. A vector that breaks the rule reads
// samples of this frame that do not exist yet: whatever the frame before left in the memory (AV1-21,
// docs/damaged-streams.md). blk_syntax asks for every block; the answer to the inputs of one clock is there in the next.
//
// With dr = activeSbRow - srcSbRow and dc = srcSb64Col - activeSb64Col + 4 the specification's last three tests are
//   srcSb64 >= activeSb64 - 4  <=>  dc >= dr * totalSb64PerRow,    srcSbRow > activeSbRow  <=>  dr < 0,
//   srcSb64Col >= activeSb64Col - 4 + wfOffset  <=>  dc >= dr * gradient,
// so with dr >= 0 the two products are one, with the smaller factor (1 .. 6). The test for a fraction in the vector is not
// here: a block copy's vector is a sum of whole samples (blk_syntax: mv_int, mv_stack rounds the prediction).
module ibc_valid
  import syn_pkg::*;
(
    input  logic               clk,
    input  logic [MIW-1:0]     mi_row_start, mi_row_end, mi_col_start, mi_col_end,   // the tile
    input  logic               sb128, ssx, ssy,
    input  logic [MIW-1:0]     r, c,           // MiRow, MiCol
    input  logic [5:0]         bw4, bh4,       // the block in 4x4 units: 1 .. 32
    input  logic               has_chroma,
    input  logic signed [17:0] mv_row, mv_col, // 1/8 samples
    output logic               bad             // the vector of the clock before is not allowed
);
    localparam int PW = 18;                    // a position in samples, signed: MiRow * 4 + a vector of up to 2^17 / 8
    logic signed [PW-1:0] top, left, bot, right;                      // the source: first line and column (with a small block's chroma), last ones
    logic [2:0]  m;                            // min(totalSb64PerRow, gradient)
    logic [MIW-1:0] sb64s;                     // totalSb64PerRow - 1
    logic        far;                          // |Mv| >= 2^14
    logic signed [PW-1:0] src_t, src_l;
    logic [2:0]  grad;
    assign src_t = PW'(signed'({1'b0, r, 2'b00})) + PW'(mv_row >>> 3);
    assign src_l = PW'(signed'({1'b0, c, 2'b00})) + PW'(mv_col >>> 3);
    assign sb64s = (mi_col_end - mi_col_start - MIW'(1)) >> 4;
    assign grad  = sb128 ? 3'd6 : 3'd5;
    always_ff @(posedge clk) begin
        top   <= src_t - ((has_chroma && bh4 == 6'd1 && ssy) ? PW'(4) : PW'(0));
        left  <= src_l - ((has_chroma && bw4 == 6'd1 && ssx) ? PW'(4) : PW'(0));
        bot   <= src_t + PW'({bh4, 2'b00}) - PW'(1);
        right <= src_l + PW'({bw4, 2'b00}) - PW'(1);
        far   <= (mv_row >= 18'sd16384) || (mv_row <= -18'sd16384) || (mv_col >= 18'sd16384) || (mv_col <= -18'sd16384);
        m     <= (sb64s >= MIW'(grad)) ? grad : 3'(sb64s) + 3'd1;
    end
`ifndef SYNTHESIS
    int sh_fault; initial if (!$value$plusargs("sh_fault=%d", sh_fault)) sh_fault = 0;
`endif
    logic               outside;
    logic signed [11:0] dr, dc;                // in superblock rows and 64-sample columns
    logic signed [14:0] lim;
    always_comb begin
        outside = (top < PW'(signed'({1'b0, mi_row_start, 2'b00}))) || (left < PW'(signed'({1'b0, mi_col_start, 2'b00})))
               || (bot >= PW'(signed'({1'b0, mi_row_end, 2'b00}))) || (right >= PW'(signed'({1'b0, mi_col_end, 2'b00})));
        dr  = sb128 ? 12'(r >> 5) - 12'(bot >>> 7) : 12'(r >> 4) - 12'(bot >>> 6);
        dc  = 12'(right >>> 6) - 12'(c >> 4) + 12'sd4;
        lim = (m[0] ? 15'(dr) : 15'sd0) + (m[1] ? 15'(dr) <<< 1 : 15'sd0) + (m[2] ? 15'(dr) <<< 2 : 15'sd0);
        bad = far || outside || dr < 12'sd0 || 15'(dc) >= lim;
`ifndef SYNTHESIS
        if (sh_fault == 7 && left >= PW'(0) && left < PW'(4)) bad = 1'b1;   // a planted fault: a source at chroma column 0 or 1 is refused
`endif
    end
endmodule
