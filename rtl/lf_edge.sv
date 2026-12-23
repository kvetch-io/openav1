// Deblocking edge decision (spec 7.14.2 - 7.14.5) for one 4x4 position and one pass, combinational: whether the edge
// is filtered, the filter size and the strength, from the mode info of the position and of its neighbour across the
// edge. The logic (strength(), the edge tests, the level fallback to the neighbour) is a module of its own so that the
// streaming deblock stage (rtl/lf_stream.sv, docs/filter-chain.md) can take a block's two edges a clock.
// The strength of 7.14.4 is a function of the level and the frame's sharpness alone (rtl/lf_stream.sv lf_strength), so
// only the level leaves here:
//   ent : what the position is to the neighbours after it in this pass: {size class of its transform across the edge,
//         level}. A size class is 0 / 1 / 2 for 4 / 8 / 16 samples or more (no filter is wider than 16, 7.14.3)
//   prv : the ent of the position across the edge, made when that position was cur
//   par : {size class of the filter, level}, level = 0 when the edge is not filtered (not a transform edge that 7.14.2
//         lets through, outside the frame, the picture's left / top border, or level 0 on both sides)
module lf_edge
  import blk_tables_pkg::*;
  import tx_tables_pkg::*;
  import syn_pkg::*;
(
    input  hdr_t        hdr,
    input  lf_hdr_t     lh,
    input  logic [1:0]  plane,
    input  logic        pss,               // 0: the vertical edge on the position's left, 1: the horizontal edge on its top
    input  logic [MIW-1:0] row, col,       // the position in 4x4 luma units (a chroma position: the luma unit it starts at)
    input  mi_lf_t      cur,               // mode info at (row | subY, col | subX)
    input  logic [4:0]  cur_tx,            // the loop-filter transform size of the plane there
    input  logic [7:0]  prv,
    output logic [7:0]  ent,
    output logic [7:0]  par
);
    logic        sub_x, sub_y;
    logic [PXW-1:0] x, y, xp, yp;
    always_comb begin
        sub_x = (plane != 2'd0) && hdr.ssx;
        sub_y = (plane != 2'd0) && hdr.ssy;
        x = PXW'(col) << 2; y = PXW'(row) << 2;
        xp = x >> sub_x; yp = y >> sub_y;
    end
    function automatic logic [5:0] clip63(input logic signed [9:0] v);
        clip63 = (v < 0) ? 6'd0 : (v > 10'sd63) ? 6'd63 : 6'(v);
    endfunction
    function automatic logic [5:0] level_of(input mi_lf_t info, input logic [1:0] pl, input logic ps);
        logic [1:0] i;
        logic signed [6:0] dlf;
        logic [5:0] base, lvl_seg;
        logic [4:0] seg_i;
        i = (pl == 2'd0) ? 2'(ps) : 2'(pl + 2'd1);
        dlf = lh.delta_lf_multi ? 7'(info.delta_lf[7 * i +: 7]) : 7'(info.delta_lf[6:0]);
        base = clip63(10'(dlf) + 10'(signed'({4'b0, lh.level[6 * i +: 6]})));
        lvl_seg = base;
        seg_i = {i, info.seg};
        if (hdr.seg_enabled && lh.seg_lf_en[seg_i])
            lvl_seg = clip63(10'(signed'(lh.seg_lf_data[7 * seg_i +: 7])) + 10'(signed'({4'b0, lvl_seg})));
        if (lh.delta_enabled) begin
            // 7.14.4: the reference frame's delta, plus the mode delta for inter blocks, both scaled by lvlSeg >> 5
            logic signed [9:0] dl;
            dl = 10'(signed'(lh.ref_deltas[7 * info.ref0 +: 7]));
            if (info.ref0 != 3'd0) dl = dl + 10'(signed'(lh.mode_deltas[7 * info.mode_type +: 7]));
            lvl_seg = clip63(10'(signed'({4'b0, lvl_seg})) + (dl <<< (lvl_seg >> 5)));
        end
        level_of = lvl_seg;
    endfunction
    logic [5:0]  lvl;
    logic [4:0]  plane_size;
    logic        is_blk_edge, is_tx_edge, apply_filter, in_pic;
    logic [6:0]  tx_len;
    logic [1:0]  cls, cls_min;
    always_comb begin
        plane_size = subsampled_size(cur.bsize, sub_x, sub_y);
        if (!pss) begin
            tx_len = tx_width(cur_tx);
            is_blk_edge = (xp & (PXW'(blk_w(plane_size)) - PXW'(1))) == PXW'(0);
            is_tx_edge  = (xp & (PXW'(tx_len) - PXW'(1))) == PXW'(0);
        end else begin
            tx_len = tx_height(cur_tx);
            is_blk_edge = (yp & (PXW'(blk_h(plane_size)) - PXW'(1))) == PXW'(0);
            is_tx_edge  = (yp & (PXW'(tx_len) - PXW'(1))) == PXW'(0);
        end
        cls = (tx_len >= 7'd16) ? 2'd2 : (tx_len >= 7'd8) ? 2'd1 : 2'd0;
        ent = {cls, level_of(cur, plane, pss)};
        apply_filter = is_tx_edge && (is_blk_edge || !cur.skip || cur.ref0 == 3'd0);   // 7.14.2: tx edges inside a skipped INTER block are not filtered
        in_pic = (x < lh.frame_width) && (y < lh.frame_height) && !(!pss && x == PXW'(0)) && !(pss && y == PXW'(0));
        cls_min = (prv[7:6] < cls) ? prv[7:6] : cls;
        lvl = (ent[5:0] != 6'd0) ? ent[5:0] : prv[5:0];         // level 0 at the position: the neighbour's level
        par = {(plane != 2'd0 && cls_min[1]) ? 2'd1 : cls_min, (in_pic && apply_filter) ? lvl : 6'd0};
    end
endmodule
