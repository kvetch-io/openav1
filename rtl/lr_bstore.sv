// Boundary line store of the streaming filter chain's restoration stage (docs/filter-chain.md), one plane: the four
// deblocked lines around each stripe boundary (two above the stripe's first line B, two from it on), which
// restoration reads instead of CDEF's output across a stripe boundary (7.17.6).
//   In: the boundary lines as lr_bconv picks them out of the deblock stage's blocks (upscaled by sr_stream when the
//   frame uses super-resolution): line segments column by column, wr_last on a column's last line, the tag
//   {boundary k modulo 4, line 0 .. 3}. The store counts the segment columns from band_start.
//   Read: boundary bl_k at 4x4 column bl_col, the first column of a segment of 8 samples (4 in a horizontally
//   subsampled plane) in a clock with bl_re; in the next clock, and only there, the lines B - 2, B - 1, B, B + 1 of the segment, line i at
//   bits i * 8 PW.
// Four boundaries are kept (bl_k modulo 4). In a band of 128 lines restoration reads boundaries k and k + 1 while the
// deblock stage of the same band writes into k, k + 1 and k + 2 (the two lines above k + 2 are final by then), so
// three are alive at once; the deblock stage must not be a band ahead of restoration's reads.
// Lines that were never written (outside the picture) read as whatever the memory holds: lr_stream does not use them.
// Memory: four memories (one a line) of 8 samples (4 with SUB) by {boundary, segment column}. A plane has at most 1 << (CW - 1)
// segment columns: CW is log2 of the most 4x4 columns of a plane (fc_top, dec_top FCW = FBX - 2) and a segment is two
// of them, or one of a plane half as wide (ssx); the upscaled picture of super-resolution fits the same frame memory.
module lr_bstore
  import px_pkg::*;
  import syn_pkg::*;
#(
    parameter int CW = 10,                   // log2 of the most 4x4 columns of the (luma) plane
    parameter int SUB = 0                    // 1: the plane is always subsampled (ssx = 1): a segment is 4 samples, 4 PW bits a line
) (
    input  logic            clk,
    input  logic            rst,
    input  logic            ssx,             // segments of one 4x4 column (else two)
    input  logic            band_start,
    input  logic            wr_valid,
    input  logic [8*PW-1:0]     wr_line,
    input  logic [8:0]      wr_tag,
    input  logic            wr_last,
    input  logic            bl_re,
    input  logic [SBW:0]    bl_k,
    input  logic [CW-1:0]   bl_col,
    output logic [32*PW-1:0]    bl_rd
);
    localparam int LW = (SUB != 0) ? 4*PW : 8*PW;
    if (SUB != 0) begin : g_sub logic unused_hi; assign unused_hi = ^wr_line[8*PW-1:4*PW]; end
    logic [CW-1:0] w_seg;
    logic [CW-2:0] r_seg;
    assign r_seg = ssx ? bl_col[CW-2:0] : bl_col[CW-1:1];
    always_ff @(posedge clk) begin
        if (rst || band_start) w_seg <= '0;
        else if (wr_valid && wr_last) w_seg <= w_seg + CW'(1);
    end
    generate for (genvar l = 0; l < 4; l++) begin : g_l
        (* ram_style = "block" *) logic [LW-1:0] mem [1 << (CW + 1)];
        logic [LW-1:0] q;
        always_ff @(posedge clk) begin
            if (wr_valid && wr_tag[1:0] == 2'(l)) mem[{wr_tag[3:2], w_seg[CW-2:0]}] <= wr_line[LW-1:0];
            if (bl_re) q <= mem[{bl_k[1:0], r_seg}];
`ifndef SYNTHESIS
            else q <= ~q;                      // an answer nobody asked for is wrong in every bit
            if (px_pkg::sram_clash(bl_re && wr_valid && wr_tag[1:0] == 2'(l) && {wr_tag[3:2], w_seg[CW-2:0]} == {bl_k[1:0], r_seg})) q <= ~mem[{bl_k[1:0], r_seg}];
`endif
        end
        assign bl_rd[8*PW * l +: 8*PW] = (8*PW)'(q);
    end endgenerate
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (SUB != 0 && !rst && wr_valid && !ssx) $fatal(1, "lr_bstore: an 8-sample segment in a store of 4");
    always_ff @(posedge clk) if (!rst && bl_re && wr_valid && {wr_tag[3:2], w_seg[CW-2:0]} == {bl_k[1:0], r_seg})
        $fatal(1, "lr_bstore: boundary %0d, segment column %0d, line %0d read in the clock of its write", bl_k, r_seg, wr_tag[1:0]);
    always_ff @(posedge clk)
        if (!rst && !band_start && wr_valid && w_seg >= CW'(1 << (CW - 1)))
            $fatal(1, "lr_bstore: segment column %0d written, the store holds %0d", w_seg, 1 << (CW - 1));
`endif
endmodule
