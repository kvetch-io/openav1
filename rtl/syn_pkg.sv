// Shared types for the tile syntax decoder.
package syn_pkg;
    import px_pkg::PW;
    // Coordinate widths. Every position and count in the decoder is sized from these three, so a taller or wider
    // frame needs only the frame-buffer parameters (FBX/FBY -> ML2R/ML2C) raised to match: the widths below are
    // the hard ceiling the hardware can address at all. Each covers both coordinates (0 .. 2^N - 1) and the
    // matching count (mi_rows, frame_height, ...), which is why they hold one bit more than the coordinate alone.
    localparam int MIW = 13;         // 4x4 (MI) row/col: mi_rows / mi_cols up to 4096 = 16384 px (FBY/FBX = 14)
    localparam int SBW = 9;          // 64x64 superblock rows / cols: up to 256 = 16384 px
    localparam int PXW = 15;         // pixel row/col: frame_height / upscaled_width up to 16384
    localparam int MIS = MIW + 2;    // signed MI position with headroom for neighbour offsets (-32 .. +)

    // Frame/tile-level parameters the syntax needs (software parses the headers and fills this in).
    typedef struct packed {
        logic [MIW-1:0] mi_rows;
        logic [MIW-1:0] mi_cols;
        logic [MIW-1:0] mi_row_start;
        logic [MIW-1:0] mi_row_end;
        logic [MIW-1:0] mi_col_start;
        logic [MIW-1:0] mi_col_end;
        logic        ssx;
        logic        ssy;
        logic        mono;
        logic        sb128;
        logic [3:0]  bit_depth;
        logic        seg_enabled;
        logic        seg_preskip;              // SegIdPreSkip
        logic [2:0]  last_active_segid;
        logic [7:0]  seg_skip_en;              // FeatureEnabled[s][SEG_LVL_SKIP]
        logic [7:0]  lossless;                 // LosslessArray[s]
        logic [63:0] seg_qidx;                 // get_qindex(1, s) per segment, 8 x 8 bits
        logic [7:0]  base_q_idx;
        logic [1:0]  tx_mode;                  // 0 ONLY_4X4, 1 LARGEST, 2 SELECT
        logic        reduced_tx_set;
        logic        allow_sct;                // allow_screen_content_tools
        logic        allow_intrabc;            // use_intrabc is read per block
        logic        enable_filter_intra;
        logic        enable_cdef;
        logic [1:0]  cdef_bits;
        logic        coded_lossless;
        logic        delta_q_present;
        logic [1:0]  delta_q_res;
        logic        delta_lf_present;
        logic [1:0]  delta_lf_res;
        logic        delta_lf_multi;
        logic        disable_cdf_update;
        logic [5:0]  lr_type;                  // FrameRestorationType[p] at [2p+1:2p] (0 NONE, 1 WIENER, 2 SGRPROJ, 3 SWITCHABLE)
        logic [5:0]  lr_size;                  // log2(LoopRestorationSize[p]) - 5 at [2p+1:2p] (32 .. 256; chroma units can be 32)
        logic [PXW-1:0] frame_height;
        logic [PXW-1:0] upscaled_width;
        logic        use_superres;             // 7.16 upscaling: LR unit columns scale by SuperresDenom / SUPERRES_NUM
        logic [4:0]  superres_denom;           // SuperresDenom (9..16)
    } hdr_t;

    // Inter frame header (software fills this in; zero for intra frames). 64-word host window.
    typedef struct packed {
        logic        is_inter;                 // !FrameIsIntra
        logic        reference_select;
        logic        skip_mode_present;
        logic [2:0]  skip_mode_frame0;         // SkipModeFrame[0..1] (LAST_FRAME .. ALTREF_FRAME = 1 .. 7)
        logic [2:0]  skip_mode_frame1;
        logic        allow_hp_mv;              // allow_high_precision_mv
        logic        force_integer_mv;         // (cur_frame_force_integer_mv)
        logic [2:0]  interp_filter;            // interpolation_filter (4 = SWITCHABLE)
        logic        motion_mode_switchable;   // is_motion_mode_switchable
        logic        allow_warped_motion;
        logic        use_ref_frame_mvs;
        logic        enable_dual_filter;
        logic        enable_interintra_compound;
        logic        enable_masked_compound;
        logic        enable_jnt_comp;
        logic        enable_order_hint;
        logic [3:0]  order_hint_bits;          // OrderHintBits (1 .. 8: a 3-bit field held 8 as 0; test13842 frame 11)
        logic [7:0]  order_hint;               // OrderHint of this frame
        logic [55:0] order_hints;              // OrderHints[LAST_FRAME + i] at [8i +: 8]
        logic [6:0]  ref_sign_bias;            // RefFrameSignBias[LAST_FRAME + i] at bit i
        logic [6:0]  ref_scaled;               // is_scaled(LAST_FRAME + i) (7.11.3.3)
        logic [13:0] gm_type;                  // GmType[LAST_FRAME + i] at [2i +: 2]
        logic [1007:0] gm_params;              // gm_params[LAST_FRAME + i][j], signed 24 bits at [24 (6i + j) +: 24]
        logic [7:0]  seg_ref_en;               // FeatureEnabled[s][SEG_LVL_REF_FRAME]
        logic [23:0] seg_ref_data;             // FeatureData[s][SEG_LVL_REF_FRAME] at [3s +: 3]
        logic [7:0]  seg_globalmv_en;          // FeatureEnabled[s][SEG_LVL_GLOBALMV]
        logic        seg_update_map;           // segmentation_update_map (1 when primary_ref_frame is NONE)
        logic        seg_temporal_update;      // segmentation_temporal_update
        logic [6:0]  ref_dist_neg;             // get_relative_dist(OrderHints[LAST_FRAME + i], OrderHint) < 0 at bit i (7.19: which
                                               // references the frame-state writer may save; rtl/frame_state_w.sv)
    } ihdr_t;

    // Frame-level parameters only the reconstruction stage needs (software fills this in).
    typedef struct packed {
        logic        enable_intra_edge_filter;
        logic signed [6:0] dq_ydc;             // DeltaQYDc, DeltaQUDc, DeltaQUAc, DeltaQVDc, DeltaQVAc
        logic signed [6:0] dq_udc;
        logic signed [6:0] dq_uac;
        logic signed [6:0] dq_vdc;
        logic signed [6:0] dq_vac;
        logic [7:0]  seg_altq_en;              // FeatureEnabled[s][SEG_LVL_ALT_Q]
        logic [71:0] seg_altq;                 // FeatureData[s][SEG_LVL_ALT_Q], 8 x signed 9 bits
        logic        using_qmatrix;
        logic [95:0] qm_level;                 // SegQMLevel[plane][seg] at [(plane*8+seg)*4 +: 4]
    } rec_hdr_t;

    // Frame-level parameters of the deblocking loop filter (spec 7.14; software fills this in).
    typedef struct packed {
        logic [PXW-1:0] frame_width;              // FrameWidth (pixels; edges at x >= FrameWidth are not filtered)
        logic [PXW-1:0] frame_height;
        logic [23:0] level;                    // loop_filter_level[0..3], 6 bits each at [6i +: 6]
        logic [2:0]  sharpness;
        logic        delta_enabled;            // loop_filter_delta_enabled
        logic [55:0] ref_deltas;               // loop_filter_ref_deltas[0..7] (INTRA_FRAME .. ALTREF_FRAME), signed 7 bits at [7i +: 7]
        logic [13:0] mode_deltas;              // loop_filter_mode_deltas[0..1], signed 7 bits at [7i +: 7]
        logic        delta_lf_multi;
        logic [31:0] seg_lf_en;                // FeatureEnabled[seg][SEG_LVL_ALT_LF_Y_V + i] at [8i + seg]
        logic [223:0] seg_lf_data;             // FeatureData[seg][SEG_LVL_ALT_LF_Y_V + i], signed 7 bits at [7 (8i + seg) +: 7]
    } lf_hdr_t;

    // Frame-level CDEF parameters (spec 7.15; software fills this in; only run when enable_cdef && !CodedLossless && !allow_intrabc).
    typedef struct packed {
        logic [2:0]  damping;                  // cdef_damping (3..6)
        logic [1:0]  bits;                     // cdef_bits
        logic [47:0] y_str;                    // cdef_y_strengths[i] = (pri << 2) | sec at [6i +: 6]
        logic [47:0] uv_str;
    } cdef_hdr_t;

    // Per-4x4 loop-filter state kept by mi_store (from the block records).
    typedef struct packed {
        logic [4:0]  bsize;
        logic        skip;
        logic [2:0]  seg;
        logic [27:0] delta_lf;                 // 4 x signed 7 bits
        logic [2:0]  ref0;                     // RefFrame[0]: 0 INTRA_FRAME, 1 .. 7 LAST_FRAME .. ALTREF_FRAME (7.14.4 ref deltas)
        logic        mode_type;                // 1 for the inter modes other than GLOBALMV / GLOBAL_GLOBALMV (7.14.4 mode deltas)
    } mi_lf_t;

    // Per loop-restoration-unit record (read_lr_unit).
    typedef struct packed {
        logic [1:0]  plane;
        logic [SBW-1:0] unit_row;              // LR units are >= 64 px, so unit positions / counts fit the superblock width
        logic [SBW-1:0] unit_col;
        logic [1:0]  lr_type;                  // RESTORE_NONE / WIENER / SGRPROJ
        logic [41:0] wiener;                   // [pass][tap] signed 7 bits: pass1 tap2 .. pass0 tap0 (LSB)
        logic [3:0]  sgr_set;
        logic [15:0] xqd;                      // 2 x signed 8 bits, xqd[1] in the upper byte
    } lr_rec_t;
    // What the filter reads of a unit from mi_store (the position is the request's).
    typedef struct packed {
        logic [1:0]  lr_type;
        logic [41:0] wiener;
        logic [3:0]  sgr_set;
        logic [15:0] xqd;
    } lr_unit_t;

    // The block record's shared space (K60-146, docs/block-record.md): four field groups that no block uses together
    // share 408 bits. The palette colours belong to an intra block that is not block copy (5.11.46 palette_mode_info is
    // read from intra_frame_mode_info / intra_block_mode_info only, not with use_intrabc); cmv to an inter block 4 samples
    // wide (4:2:x) or high (x:2:0); obmc and ls to motion_mode OBMC and LOCALWARP, which read_motion_mode (5.11.27)
    // allows only when Min(Block_Width, Block_Height) >= 8, so never with cmv. Which view holds data is decided by
    // fields of the record itself (blk_syntax S_RBC writes one view or zero): read a view only under its condition.
    typedef struct packed {                    // pal_y != 0 || pal_uv != 0 (intra, not block copy)
        logic [408-24*PW-1:0] unused;
        logic [8*PW-1:0] col_v;                // palette colours, colour k at [PW k +: PW] (not sorted)
        logic [8*PW-1:0] col_u;                // sorted
        logic [8*PW-1:0] col_y;                // lowest: a luma palette alone is one extension word (brec_x)
    } rec_pal_t;
    typedef struct packed {                    // inter (not block copy), motion_mode SIMPLE, cmv_intra clear
        logic [103:0] unused;
        // chroma of a sub-8x8 luma block (7.11.3.1 / compute_prediction: a 4-wide block with 4:2:x or a 4-high block
        // with x:2:0): the motion of the luma 4x4 each chroma prediction unit takes (unit k at [76k +: 76]: ref0[3:0],
        // ref1[7:4], mv0 row[23:8] col[39:24], mv1 row[55:40] col[71:56] (signed 16), interp0[73:72], interp1[75:74]);
        // units in row-major order, unused zero; all zero for any other inter block with motion_mode SIMPLE
        logic [303:0] units;
    } rec_cmv_t;
    typedef struct packed {                    // inter (not block copy), motion_mode LOCALWARP
        logic [183:0] unused;
        // the least-squares sums of 7.11.3.8 over the warp samples (A00, A01, A11, Bx0, Bx1, By0, By1, signed 32 bits
        // each, A00 at [31:0])
        logic [223:0] sums;
    } rec_ls_t;
    typedef union packed {
        rec_pal_t     pal;
        rec_cmv_t     cmv;
        // inter (not block copy), motion_mode OBMC (7.11.3.10): the overlap neighbours in pairs: above k at
        // [102k +: 51], left k at [102k + 51 +: 51], k = 0 .. 3, each: valid[0], offset from the block in 4x4s[5:1], step4[10:6], ref0[14:11], mv row
        // [30:15] col[46:31] (signed 16), interp0[48:47], interp1[50:49]
        logic [407:0] obmc;
        rec_ls_t      ls;
    } rec_sh_t;                                // zero for a block that uses none of the four

    // Per-block record emitted by the syntax decoder.
    typedef struct packed {
        logic [MIW-1:0] r;
        logic [MIW-1:0] c;
        logic [4:0]  bsize;
        logic        skip;
        logic [2:0]  seg;
        logic        lossless;
        logic        has_chroma;
        logic [4:0]  ymode;                    // YMode: intra 0 .. 12, inter 13 .. 24
        logic [3:0]  uvmode;
        logic signed [2:0] angle_y;
        logic signed [2:0] angle_uv;
        logic signed [5:0] cfl_u;
        logic signed [5:0] cfl_v;
        logic        use_fi;
        logic [2:0]  fi_mode;
        logic [4:0]  txsz;
        logic [7:0]  qidx;                     // CurrentQIndex after this block's delta
        logic [27:0] delta_lf;                 // 4 x signed 7 bits
        logic        cdef_valid;
        logic [2:0]  cdef_idx;
        logic [3:0]  cdef_units;               // 64x64 units of the superblock this cdef_idx applies to
        logic [3:0]  pal_y;                    // palette sizes (0 = no palette)
        logic [3:0]  pal_uv;                   // (colours: sh.pal)
        logic        is_inter;                 // inter block or intra block copy (use_intrabc)
        logic        intrabc;                  // use_intrabc
        logic signed [17:0] mv_row;            // Mv[0] in 1/8 luma samples (integer for intrabc; 0, 0 there: the vector is not allowed, the block has no source)
        logic signed [17:0] mv_col;
        // inter blocks (5.11.23 .. 5.11.33); zero otherwise
        logic        skip_mode;
        logic [3:0]  ref0;                     // RefFrame[0..1]: 0 INTRA_FRAME, 1 .. 7 LAST .. ALTREF, 15 NONE
        logic [3:0]  ref1;
        logic signed [17:0] mv1_row;           // Mv[1]
        logic signed [17:0] mv1_col;
        logic [1:0]  motion_mode;              // 0 SIMPLE, 1 OBMC, 2 LOCALWARP
        logic [2:0]  compound_type;            // 0 WEDGE, 1 DIFFWTD, 2 AVERAGE, 3 INTRA, 4 DISTANCE
        logic        interintra;
        logic [1:0]  interintra_mode;
        logic        wedge_interintra;
        logic [3:0]  wedge_index;
        logic        wedge_sign;
        logic        mask_type;
        logic        comp_group_idx;
        logic        compound_idx;
        logic [1:0]  interp0;                  // interp_filter[dir]
        logic [1:0]  interp1;
        // chroma of a sub-8x8 luma block (7.11.3.1 / compute_prediction): someUseIntra over the covered luma 4x4s
        logic        cmv_intra;
        rec_sh_t     sh;                       // palette colours / chroma unit motion / OBMC neighbours / warp sums
    } blk_rec_t;

    // How the record travels and is stored between a tile engine and reconstruction (K60-291, docs/block-record.md): a part that goes with
    // the block's event, a main word, and 0 to 4 extension words with the shared space. lossless, txsz, skip_mode, comp_group_idx and
    // compound_idx stay in the engine: nobody reads them from the record.
    typedef struct packed {                    // in the event memory: the payload of a block's event
        logic [7:0]     qidx;
        logic [27:0]    delta_lf;
        logic [MIW-1:0] c;
        logic [4:0]     bsize;
    } brec_e_t;
    typedef struct packed {                    // only an inter block or block copy has these
        logic [17:0] mv_row, mv_col, mv1_row, mv1_col;
        logic [3:0]  ref0, ref1;
        logic [1:0]  motion_mode;
        logic [2:0]  compound_type;
        logic        interintra;
        logic [1:0]  interintra_mode;
        logic        wedge_interintra;
        logic [3:0]  wedge_index;
        logic        wedge_sign, mask_type;
        logic [1:0]  interp0, interp1;
        logic        cmv_intra;
    } brec_inter_t;
    typedef struct packed {                    // only an intra block has these
        logic [$bits(brec_inter_t)-35:0] unused;
        logic [3:0]  uvmode;
        logic [2:0]  angle_y, angle_uv;
        logic [5:0]  cfl_u, cfl_v;
        logic        use_fi;
        logic [2:0]  fi_mode;
        logic [3:0]  pal_y, pal_uv;
    } brec_intra_t;
    typedef union packed { brec_inter_t p; brec_intra_t i; } brec_kind_t;
    typedef struct packed {
        logic [2:0]     xn;                    // extension words
        logic [MIW-1:0] r;
        logic           skip;
        logic [2:0]     seg;
        logic           has_chroma, is_inter, intrabc;
        logic [4:0]     ymode;
        logic           cdef_valid;
        logic [2:0]     cdef_idx;
        logic [3:0]     cdef_units;
        brec_kind_t     k;                     // .p with is_inter or intrabc, else .i
    } brec_m_t;
    localparam int BREC_X = 120;               // an extension word: palettes with chroma and warp sums are two
    localparam int BREC_P = 102;               // OBMC: a pair of neighbours a word
    localparam int BREC_XMAX = 4;              // words a record can have
    localparam int BREC_1 = $bits(brec_e_t) + $bits(brec_m_t);   // on the wires in the clock of blk_info; the words follow, one a clock
    function automatic logic brec_obmc(input logic is_inter, input logic intrabc, input logic [1:0] motion_mode);
        return is_inter && !intrabc && (motion_mode == 2'd1);
    endfunction
    function automatic logic [2:0] brec_xn(input blk_rec_t b);
        logic [2:0] n;
        n = 3'd0;
        if (b.is_inter && !b.intrabc) begin
            if (b.motion_mode == 2'd1) begin                       // the neighbours of a side come without a gap from pair 0 on
                for (int k = 0; k < 4; k++) if (b.sh.obmc[BREC_P * k] || b.sh.obmc[BREC_P * k + 51]) n = 3'(k + 1);
            end else if (b.motion_mode == 2'd2) n = 3'd2;
            else n = (b.sh.cmv.units[76 * 3 +: 4] != 4'd0) ? 3'd3 : (b.sh.cmv.units[76 +: 4] != 4'd0) ? 3'd2 : (b.sh.cmv.units[0 +: 4] != 4'd0) ? 3'd1 : 3'd0;   // a unit's ref0 is 1 .. 7
        end else if (!b.intrabc) n = (b.pal_uv != 4'd0) ? 3'd2 : (b.pal_y != 4'd0) ? 3'd1 : 3'd0;
        return n;
    endfunction
    function automatic logic [BREC_X-1:0] brec_x(input blk_rec_t b, input logic [1:0] k);
        logic [BREC_X*4-1:0] a;
        a = (BREC_X*4)'(b.sh);
        return brec_obmc(b.is_inter, b.intrabc, b.motion_mode) ? BREC_X'(b.sh.obmc[BREC_P * int'(k) +: BREC_P]) : a[BREC_X * int'(k) +: BREC_X];
    endfunction
    function automatic brec_e_t brec_e(input blk_rec_t b);
        return '{qidx: b.qidx, delta_lf: b.delta_lf, c: b.c, bsize: b.bsize};
    endfunction
    function automatic brec_m_t brec_m(input blk_rec_t b);
        brec_m_t m;
        m = '0;
        m.xn = brec_xn(b); m.r = b.r; m.skip = b.skip; m.seg = b.seg; m.has_chroma = b.has_chroma; m.is_inter = b.is_inter; m.intrabc = b.intrabc; m.ymode = b.ymode;
        m.cdef_valid = b.cdef_valid; m.cdef_idx = b.cdef_idx; m.cdef_units = b.cdef_units;
        if (b.is_inter || b.intrabc)
            m.k.p = '{mv_row: b.mv_row, mv_col: b.mv_col, mv1_row: b.mv1_row, mv1_col: b.mv1_col, ref0: b.ref0, ref1: b.ref1, motion_mode: b.motion_mode,
                      compound_type: b.compound_type, interintra: b.interintra, interintra_mode: b.interintra_mode, wedge_interintra: b.wedge_interintra,
                      wedge_index: b.wedge_index, wedge_sign: b.wedge_sign, mask_type: b.mask_type, interp0: b.interp0, interp1: b.interp1, cmv_intra: b.cmv_intra};
        else
            m.k.i = '{unused: '0, uvmode: b.uvmode, angle_y: b.angle_y, angle_uv: b.angle_uv, cfl_u: b.cfl_u, cfl_v: b.cfl_v, use_fi: b.use_fi, fi_mode: b.fi_mode,
                      pal_y: b.pal_y, pal_uv: b.pal_uv};
        return m;
    endfunction
    // The record again. x: the shared space as it stands in the window; a pair of neighbours that did not come has old bits there and is
    // made invalid. The fields of the other kind are what an engine writes for a block without them.
    function automatic blk_rec_t brec_whole(input brec_e_t e, input brec_m_t m, input logic [407:0] x);
        blk_rec_t b;
        b = '0;
        b.qidx = e.qidx; b.delta_lf = e.delta_lf; b.c = e.c; b.bsize = e.bsize;
        b.r = m.r; b.skip = m.skip; b.seg = m.seg; b.has_chroma = m.has_chroma; b.is_inter = m.is_inter; b.intrabc = m.intrabc; b.ymode = m.ymode;
        b.cdef_valid = m.cdef_valid; b.cdef_idx = m.cdef_idx; b.cdef_units = m.cdef_units;
        b.ref1 = 4'd15; b.compound_type = 3'd2;
        b.sh = x;
        if (m.is_inter || m.intrabc) begin
            b.mv_row = m.k.p.mv_row; b.mv_col = m.k.p.mv_col; b.mv1_row = m.k.p.mv1_row; b.mv1_col = m.k.p.mv1_col; b.ref0 = m.k.p.ref0; b.ref1 = m.k.p.ref1;
            b.motion_mode = m.k.p.motion_mode; b.compound_type = m.k.p.compound_type; b.interintra = m.k.p.interintra; b.interintra_mode = m.k.p.interintra_mode;
            b.wedge_interintra = m.k.p.wedge_interintra; b.wedge_index = m.k.p.wedge_index; b.wedge_sign = m.k.p.wedge_sign; b.mask_type = m.k.p.mask_type;
            b.interp0 = m.k.p.interp0; b.interp1 = m.k.p.interp1; b.cmv_intra = m.k.p.cmv_intra;
        end else begin
            b.uvmode = m.k.i.uvmode; b.angle_y = m.k.i.angle_y; b.angle_uv = m.k.i.angle_uv; b.cfl_u = m.k.i.cfl_u; b.cfl_v = m.k.i.cfl_v;
            b.use_fi = m.k.i.use_fi; b.fi_mode = m.k.i.fi_mode; b.pal_y = m.k.i.pal_y; b.pal_uv = m.k.i.pal_uv;
        end
        if (brec_obmc(m.is_inter, m.intrabc, m.k.p.motion_mode))
            for (int k = 0; k < 4; k++) if (3'(k) >= m.xn) begin b.sh.obmc[BREC_P * k] = 1'b0; b.sh.obmc[BREC_P * k + 51] = 1'b0; end
        return b;
    endfunction

    // Per-4x4 motion information of the current frame (spec IsInters / RefFrames / Mvs / MiSizes as the MV
    // stack needs them); mv_mem keeps the part that is read again
    // Motion info of one 4x4 unit of the current frame (mv_mem): what the MV stack, the warp-sample and OBMC scans and
    // the inter neighbour contexts read back (spec IsInters / RefFrames / Mvs / YModes (two bits of it) / MiSizes /
    // SkipModes / CompGroupIdxs / CompoundIdxs / InterpFilters / Above|LeftSegPredContext). 88 bits; mv_mem stores 84 or 75 of them.
    typedef struct packed {
        logic        is_inter;                 // IsInters (intra block copy included)
        logic [3:0]  ref0;                     // RefFrames[0]: 0 INTRA_FRAME, 1 .. 7 LAST_FRAME .. ALTREF_FRAME
        logic [3:0]  ref1;                     // RefFrames[1]: 15 = NONE
        logic signed [15:0] mv_row;            // Mvs[0] (|mv| < 1 << 14 by conformance; 16 bits hold it)
        logic signed [15:0] mv_col;
        logic signed [15:0] mv1_row;           // Mvs[1]
        logic signed [15:0] mv1_col;
        logic        newmv_fam;                // YMode has a NEWMV component (NEWMV, NEW_NEWMV, NEAR_NEWMV, NEW_NEARMV, NEAREST_NEWMV, NEW_NEARESTMV)
        logic        globalmv_fam;             // YMode is GLOBALMV or GLOBAL_GLOBALMV
        logic [4:0]  bsize;
        logic        skip_mode;
        logic        comp_group_idx;
        logic        compound_idx;
        logic [1:0]  interp0;                  // InterpFilters[dir]
        logic [1:0]  interp1;
        logic        seg_pred;                 // seg_id_predicted of the block (Above / LeftSegPredContext)
    } mv_ent_t;

    // Per-transform-block record. The block's non-zero coefficients are nnz entries of its engine's coefficient store
    // (coef_rd), pushed before the record is offered and popped by reconstruction in record order.
    typedef struct packed {
        logic [1:0]  plane;
        logic [PXW-1:0] x;                        // start pixel (plane units)
        logic [PXW-1:0] y;
        logic [4:0]  txsz;
        logic [3:0]  txtype;
        logic        skip;                     // block skip: no coefficients
        logic        lossless;
        logic [10:0] nnz;                      // the block's entries in the coefficient store (0..1024)
    } tx_rec_t;
    // ---- the motion field (K60-253): one entry per 8x8 unit, the saved vector and its reference distance (spec 7.9.2 refOffset). The
    // vector toward a reference is formed when it is read (rtl/mf_band.sv), not when it is stored.
    typedef struct packed {
        logic signed [12:0] row, col;             // |component| <= REFMVS_LIMIT = 4095, larger ones are not saved (spec 7.19)
        logic [4:0]         den;                  // 1 .. MAX_FRAME_DISTANCE = 31; 0: no vector (the spec's MV_INVALID)
    } mf_ent_t;                                   // 31 bits
    // mv_projection (spec 7.9.3) in three steps: K = mf_clip31(numerator) * mf_divm(denominator), x = component * K, mf_rnd14(x)
    // Div_Mult[1..31] (av1_tables); index 1 = 16384 is the only one past 14 bits, so the ROM is 15 bits wide
    function automatic logic [14:0] mf_divm(input logic [4:0] d);
        case (d)
            5'd1: mf_divm = 15'd16384; 5'd2: mf_divm = 15'd8192; 5'd3: mf_divm = 15'd5461; 5'd4: mf_divm = 15'd4096; 5'd5: mf_divm = 15'd3276;
            5'd6: mf_divm = 15'd2730; 5'd7: mf_divm = 15'd2340; 5'd8: mf_divm = 15'd2048; 5'd9: mf_divm = 15'd1820; 5'd10: mf_divm = 15'd1638;
            5'd11: mf_divm = 15'd1489; 5'd12: mf_divm = 15'd1365; 5'd13: mf_divm = 15'd1260; 5'd14: mf_divm = 15'd1170; 5'd15: mf_divm = 15'd1092;
            5'd16: mf_divm = 15'd1024; 5'd17: mf_divm = 15'd963; 5'd18: mf_divm = 15'd910; 5'd19: mf_divm = 15'd862; 5'd20: mf_divm = 15'd819;
            5'd21: mf_divm = 15'd780; 5'd22: mf_divm = 15'd744; 5'd23: mf_divm = 15'd712; 5'd24: mf_divm = 15'd682; 5'd25: mf_divm = 15'd655;
            5'd26: mf_divm = 15'd630; 5'd27: mf_divm = 15'd606; 5'd28: mf_divm = 15'd585; 5'd29: mf_divm = 15'd564; 5'd30: mf_divm = 15'd546;
            5'd31: mf_divm = 15'd528; default: mf_divm = 15'd0;
        endcase
    endfunction
    // clip3(-31, 31, num) as a 6-bit signed value
    function automatic logic signed [5:0] mf_clip31(input logic signed [7:0] num);
        mf_clip31 = (num > 8'sd31) ? 6'sd31 : (num < -8'sd31) ? -6'sd31 : 6'(num);
    endfunction
    // round2signed(x, 14) clipped to +-16383
    function automatic logic signed [15:0] mf_rnd14(input logic signed [34:0] x);
        logic signed [34:0] r;
        r = (x >= 0) ? ((x + 35'sd8192) >>> 14) : -((-x + 35'sd8192) >>> 14);
        mf_rnd14 = (r > 35'sd16383) ? 16'sd16383 : (r < -35'sd16383) ? -16'sd16383 : 16'(r);
    endfunction
endpackage
