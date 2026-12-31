// The host's register writes as every block sees them (docs/chip-registers.md, K60-236): the bus and what a tap keeps of it.
package reg_bus_pkg;
    import syn_pkg::*;

    // 48 wires, all from flip-flops in the register shell, one write a clock, no answer
    typedef struct packed {
        logic        rstn;               // aresetn: clears the registers. A soft reset (CTRL bit 0) is a write like any other and clears none
        logic        v;                  // a write in this clock
        logic [9:0]  a;                  // word address
        logic [3:0]  be;                 // byte enables
        logic [31:0] d;
    } reg_bus_t;

    // the groups a block can keep (reg_tap KEEP)
    localparam int K_HDR = 'h001, K_IHDR = 'h002, K_RH = 'h004, K_LH = 'h008, K_CH = 'h010,
                           K_REF  = 'h020,              // reference slot table, slots, format
                           K_CUR  = 'h040,              // the current picture's planes and format (intra block copy)
                           K_MF   = 'h080,              // the motion-field projection's sources and distances
                           K_LANE = 'h100;              // the lanes' columns, order and mask, n_tile_cols
    localparam int K_DST = 'h200;                       // the motion field's distances alone (MF_DST), which the engines read: also in K_MF

    typedef struct packed {
        hdr_t          hdr;
        ihdr_t         ihdr;
        rec_hdr_t      rh;
        lf_hdr_t       lh;
        cdef_hdr_t     ch;
        logic [1727:0] ref_planes;       // K_REF: 72 bits a plane, {stride, base}, slot by slot, as recon_top takes them
        logic [255:0]  ref_dims, ref_scales;
        logic [20:0]   ref_slot;
        logic [1:0]    ref_cfg;          // {pk10, fmt16}
        logic [215:0]  cur_planes;       // K_CUR
        logic [1:0]    cur_cfg;          // DMA_CFG [1:0]: {packed, 16-bit samples}
        logic [2:0]    mf_nsrc;          // K_MF, as mf_project takes them
        logic [199:0]  mf_src_base;
        logic [79:0]   mf_src_rowb;
        logic [4:0]    mf_src_sign;
        logic [39:0]   mf_src_tocur;
        logic [279:0]  mf_src_off;
        logic [55:0]   mf_dst_dist;
        logic [7:0]    eng_mask;         // K_LANE: eight lanes at most; the lanes a build has not read 0
        logic [8*MIW-1:0] col_start, col_end;
        logic [31:0]   lane_order;       // a nibble a place, as LANE_ORDER; 0 with one tile an engine
        logic [5:0]    n_tile_cols;
    } reg_vals_t;

    // MF_NSRC [2:0] as it is kept, in dec_host and in the copies: mf_project has five sources, 6 and 7 count as 5 (K60-303)
    function automatic logic [2:0] mf_nsrc_of(input logic [2:0] n);
        return (n > 3'd5) ? 3'd5 : n;
    endfunction
    // The low bits of an address or a step are not kept and read 0 (BUG-107): a picture's bases and strides count in 64 bytes, those of the state areas
    // (motion vectors, segment map, CDF rows) in 8, a beat of the port that goes there. With others a burst could be of length 0 at the end of a 4 KB page
    localparam logic [31:0] PIC_AL = 32'hFFFF_FFC0, AREA_AL = 32'hFFFF_FFF8;
    // gm_params as the syntax can make them, 14 bits of 24 (15 for the two diagonal elements, which stand around 1.0, or are 0 in an intra frame's
    // cleared header). AV1 specification 5.9.25 (read_global_param): decode_signed_subexp_with_ref gives -4096 .. 4096 (mx = 1 << GM_ABS_ALPHA_BITS =
    // GM_ABS_TRANS_BITS = 12), shifted left by 1 for elements 2 .. 5, plus 1 << 16 for 2 and 5, by 10 for elements 0 and 1 (by 13 or 14 with 9 or 8 bits when the type is
    // TRANSLATION: also multiples of 1 << 10 below 1 << 22); ROTZOOM copies element 3 negated and element 2. The bits left out are constants or copies
    // of a kept one; reg_gm gives a value back as it was when the syntax can have made it.
    function automatic logic [1007:0] reg_gm(input logic [1007:0] g);
        logic [1007:0] o; logic [23:0] x;
        for (int i = 0; i < 42; i++) begin
            x = g[24 * i +: 24];
            case (i % 6)
                0, 1:    o[24 * i +: 24] = {x[23:10], 10'd0};
                2, 5:    o[24 * i +: 24] = {7'd0, x[16], x[14], x[14:1], 1'b0};
                default: o[24 * i +: 24] = {{9{x[14]}}, x[14:1], 1'b0};
            endcase
        end
        return o;
    endfunction

    // LH and CH as the filter chain of plane p reads them (rtl/lf_edge.sv, rtl/cdef_str.sv; tools/prove_reg_small.sh proves that neither sees the
    // difference). Of the four loop-filter segment features luma takes the first two (vertical, horizontal), a chroma plane its own one, as it does of the
    // levels; plane 0's copy keeps all four levels, because dec_top makes fc_lf_on from them. CDEF: the plane's own strengths. p < 0: all of it.
    function automatic lf_hdr_t reg_lh(input lf_hdr_t h, input int p);
        reg_lh = h;
        if (p >= 0)
            for (int i = 0; i < 4; i++)
                if (p == 0 ? i > 1 : i != p + 1) begin
                    reg_lh.seg_lf_en[8 * i +: 8] = '0; reg_lh.seg_lf_data[56 * i +: 56] = '0;
                    if (p != 0) reg_lh.level[6 * i +: 6] = '0;
                end
    endfunction
    function automatic cdef_hdr_t reg_ch(input cdef_hdr_t h, input int p);
        reg_ch = h;
        if (p == 0) reg_ch.uv_str = '0;
        if (p > 0)  reg_ch.y_str = '0;
        if (p >= 0) reg_ch.bits = '0;
    endfunction

    // HDR and IHDR as one reader takes them, the fields nobody there reads 0. The chip's synthesis keeps the modules apart, so a register that only drives an
    // unread port would be built. tools/prove_reg_read.sh finds the bits that are read, through all levels, and fails when one is missing here.
    localparam int R_ALL = 0, R_LUMA = 1, R_REC = 2, R_TEG = 3, R_PORT = 4;      // filter chain of plane 0 and dec_top's sequencer; recon_top; the lanes; dec_top's ports
    function automatic hdr_t reg_hdr(input hdr_t h, input int who);
        reg_hdr = '0;
        if (who == R_ALL) reg_hdr = h;
        if (who == R_LUMA || who == R_REC || who == R_PORT) begin reg_hdr.mi_rows = h.mi_rows; reg_hdr.mi_cols = h.mi_cols; end
        if (who == R_LUMA || who == R_REC || who == R_PORT || who == R_TEG) reg_hdr.sb128 = h.sb128;
        if (who == R_LUMA || who == R_REC) begin reg_hdr.ssx = h.ssx; reg_hdr.ssy = h.ssy; reg_hdr.mono = h.mono; reg_hdr.bit_depth = h.bit_depth; reg_hdr.seg_enabled = h.seg_enabled; end
        if (who == R_LUMA) begin
            reg_hdr.allow_intrabc = h.allow_intrabc; reg_hdr.enable_cdef = h.enable_cdef; reg_hdr.coded_lossless = h.coded_lossless; reg_hdr.lr_type = h.lr_type; reg_hdr.lr_size = h.lr_size;
            reg_hdr.frame_height = h.frame_height; reg_hdr.upscaled_width = h.upscaled_width; reg_hdr.use_superres = h.use_superres; reg_hdr.superres_denom = h.superres_denom;
        end
        if (who == R_REC) begin reg_hdr.mi_row_start = h.mi_row_start; reg_hdr.mi_row_end = h.mi_row_end; reg_hdr.base_q_idx = h.base_q_idx; reg_hdr.delta_q_present = h.delta_q_present; end
`ifdef REG_WHOLE
        reg_hdr = h;                          // for tools/prove_reg_read.sh, which looks for what is read
`endif
    endfunction
    function automatic ihdr_t reg_ihdr(input ihdr_t h, input int who);
        reg_ihdr = '0;
        if (who == R_ALL) begin reg_ihdr = h; end
        if (who == R_REC) begin
            reg_ihdr.force_integer_mv = h.force_integer_mv; reg_ihdr.enable_order_hint = h.enable_order_hint; reg_ihdr.order_hint_bits = h.order_hint_bits; reg_ihdr.order_hint = h.order_hint;
            reg_ihdr.order_hints = h.order_hints; reg_ihdr.ref_scaled = h.ref_scaled; reg_ihdr.gm_type = h.gm_type; reg_ihdr.gm_params = h.gm_params;
        end
        if (who == R_PORT) reg_ihdr.ref_dist_neg = h.ref_dist_neg;
`ifdef REG_WHOLE
        reg_ihdr = h;                          // for tools/prove_reg_read.sh, which looks for what is read
`endif
    endfunction

    // the groups in k, everything else 0: the registers behind a 0 have no reader and are not built
    function automatic reg_vals_t reg_keep(input reg_vals_t r, input int k);
        reg_vals_t v;
        v = '0;
        if ((k & K_HDR) != 0)  v.hdr  = r.hdr;
        if ((k & K_IHDR) != 0) v.ihdr = r.ihdr;
        if ((k & K_RH) != 0)   v.rh   = r.rh;
        if ((k & K_LH) != 0)   v.lh   = r.lh;
        if ((k & K_CH) != 0)   v.ch   = r.ch;
        if ((k & K_REF) != 0) begin v.ref_planes = r.ref_planes; v.ref_dims = r.ref_dims; v.ref_scales = r.ref_scales; v.ref_slot = r.ref_slot; v.ref_cfg = r.ref_cfg; end
        if ((k & K_CUR) != 0) begin v.cur_planes = r.cur_planes; v.cur_cfg = r.cur_cfg; end
        if ((k & K_MF) != 0) begin
            v.mf_nsrc = r.mf_nsrc; v.mf_src_base = r.mf_src_base; v.mf_src_rowb = r.mf_src_rowb; v.mf_src_sign = r.mf_src_sign;
            v.mf_src_tocur = r.mf_src_tocur; v.mf_src_off = r.mf_src_off; v.mf_dst_dist = r.mf_dst_dist;
        end
        if ((k & K_DST) != 0) v.mf_dst_dist = r.mf_dst_dist;
        if ((k & K_LANE) != 0) begin v.eng_mask = r.eng_mask; v.col_start = r.col_start; v.col_end = r.col_end; v.lane_order = r.lane_order; v.n_tile_cols = r.n_tile_cols; end
        return v;
    endfunction

    // what a tap gives out: the groups in k, gm_params and the filter fields in their small form, HDR and IHDR as reader who takes them
    function automatic reg_vals_t reg_part(input reg_vals_t r, input int k, gm14, pl, who);
        reg_part = reg_keep(r, k);
        if (gm14 != 0) reg_part.ihdr.gm_params = reg_gm(reg_part.ihdr.gm_params);
        reg_part.lh = reg_lh(reg_part.lh, pl); reg_part.ch = reg_ch(reg_part.ch, pl);
        reg_part.hdr = reg_hdr(reg_part.hdr, who); reg_part.ihdr = reg_ihdr(reg_part.ihdr, who);
    endfunction
endpackage
