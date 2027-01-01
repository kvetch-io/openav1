"""The decoder's host-side protocol, with no simulator dependency: the register map of rtl/dec_host.sv, the
header structs packed the way syn_pkg declares them (hdr_t, rec_hdr_t, lf_hdr_t), and HostDecoder, the sequence
that drives a frame through the register file (headers, CDF default rows, tile bytes, stage starts, done polls,
picture read-back). tb/test_dec_host_inter.py uses the packing from here under cocotb; tools/host/decode.py runs
HostDecoder on the Alveo U200 through the XDMA driver (tools/host/xdma.py). One definition of the protocol, so the board does what the test does."""
import array
import sys
import os
import time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import cdf_map as M     # noqa: E402

# coordinate widths: must match syn_pkg::MIW / SBW / PXW (4x4-unit, 64x64-superblock and pixel positions / counts)
MIW, SBW, PXW = 13, 9, 15

HDR_FIELDS = [  # (name, width) in syn_pkg::hdr_t order (MSB first)
    ("mi_rows", MIW), ("mi_cols", MIW), ("mi_row_start", MIW), ("mi_row_end", MIW), ("mi_col_start", MIW), ("mi_col_end", MIW),
    ("ssx", 1), ("ssy", 1), ("mono", 1), ("sb128", 1), ("bit_depth", 4), ("seg_enabled", 1), ("seg_preskip", 1),
    ("last_active_segid", 3), ("seg_skip_en", 8), ("lossless", 8), ("seg_qidx", 64), ("base_q_idx", 8), ("tx_mode", 2),
    ("reduced_tx_set", 1), ("allow_sct", 1), ("allow_intrabc", 1), ("enable_filter_intra", 1), ("enable_cdef", 1), ("cdef_bits", 2),
    ("coded_lossless", 1), ("delta_q_present", 1), ("delta_q_res", 2), ("delta_lf_present", 1), ("delta_lf_res", 2),
    ("delta_lf_multi", 1), ("disable_cdf_update", 1), ("lr_type", 6), ("lr_size", 6), ("frame_height", PXW), ("upscaled_width", PXW),
    ("use_superres", 1), ("superres_denom", 5)]
REC_FIELDS = [  # syn_pkg::rec_hdr_t order (MSB first)
    ("enable_intra_edge_filter", 1), ("dq_ydc", 7), ("dq_udc", 7), ("dq_uac", 7), ("dq_vdc", 7), ("dq_vac", 7),
    ("seg_altq_en", 8), ("seg_altq", 72), ("using_qmatrix", 1), ("qm_level", 96)]
ENT_FIELDS = [  # syn_pkg::mv_ent_t order (MSB first): one 4x4 unit's motion info in mv_mem
    ("is_inter", 1), ("ref0", 4), ("ref1", 4), ("mv_row", 16), ("mv_col", 16), ("mv1_row", 16), ("mv1_col", 16),
    ("newmv_fam", 1), ("globalmv_fam", 1), ("bsize", 5), ("skip_mode", 1), ("comp_group_idx", 1), ("compound_idx", 1),
    ("interp0", 2), ("interp1", 2), ("seg_pred", 1)]
IHDR_FIELDS = [  # syn_pkg::ihdr_t order (MSB first)
    ("is_inter", 1), ("reference_select", 1), ("skip_mode_present", 1), ("skip_mode_frame0", 3), ("skip_mode_frame1", 3),
    ("allow_hp_mv", 1), ("force_integer_mv", 1), ("interp_filter", 3), ("motion_mode_switchable", 1), ("allow_warped_motion", 1),
    ("use_ref_frame_mvs", 1), ("enable_dual_filter", 1), ("enable_interintra_compound", 1), ("enable_masked_compound", 1),
    ("enable_jnt_comp", 1), ("enable_order_hint", 1), ("order_hint_bits", 4), ("order_hint", 8), ("order_hints", 56),
    ("ref_sign_bias", 7), ("ref_scaled", 7), ("gm_type", 14), ("gm_params", 1008), ("seg_ref_en", 8), ("seg_ref_data", 24),
    ("seg_globalmv_en", 8), ("seg_update_map", 1), ("seg_temporal_update", 1),
    ("ref_dist_neg", 7)]
LF_FIELDS = [  # syn_pkg::lf_hdr_t order (MSB first)
    ("frame_width", PXW), ("frame_height", PXW), ("level", 24), ("sharpness", 3), ("delta_enabled", 1),
    ("ref_deltas", 56), ("mode_deltas", 14), ("delta_lf_multi", 1), ("seg_lf_en", 32), ("seg_lf_data", 224)]


def pack(fields, vals):
    v = 0
    for name, w in fields:
        x = vals[name]
        # a value outside the field is a layout bug, not something to truncate quietly (OrderHintBits 8 in a 3-bit field
        # reached the RTL as 0 and broke every relative-distance computation in the reconstruction; test13842 frame 11)
        assert -(1 << (w - 1)) <= x < (1 << w), f"pack: {name} = {x} does not fit {w} bits"
        x &= (1 << w) - 1
        v = (v << w) | x
    return v


def unpack(fields, v):
    out = {}
    total = sum(w for _, w in fields)
    pos = total
    for name, w in fields:
        pos -= w
        out[name] = (v >> pos) & ((1 << w) - 1)
    return out


def ihdr_vals(th):
    """ihdr_t fields for frame header th (all zero for an intra frame, whose parser leaves the inter fields unset)."""
    z = dict((n, 0) for n, _ in IHDR_FIELDS)
    z["force_integer_mv"] = 1                 # every intra frame (the syntax reads whole-sample intrabc MVs)
    z["seg_update_map"] = 1
    if getattr(th, "FrameIsIntra", 1):
        return z
    g = lambda n, d=0: getattr(th, n, d)      # noqa: E731
    v = dict(is_inter=1, reference_select=g("reference_select"), skip_mode_present=g("skip_mode_present"),
             skip_mode_frame0=g("SkipModeFrame", [0, 0])[0], skip_mode_frame1=g("SkipModeFrame", [0, 0])[1],
             allow_hp_mv=g("allow_high_precision_mv"), force_integer_mv=g("force_integer_mv"),
             interp_filter=g("interpolation_filter"), motion_mode_switchable=g("is_motion_mode_switchable"),
             allow_warped_motion=g("allow_warped_motion"), use_ref_frame_mvs=g("use_ref_frame_mvs"),
             enable_dual_filter=g("enable_dual_filter"), enable_interintra_compound=g("enable_interintra_compound"),
             enable_masked_compound=g("enable_masked_compound"), enable_jnt_comp=g("enable_jnt_comp"),
             enable_order_hint=g("enable_order_hint"), order_hint_bits=g("OrderHintBits"), order_hint=g("order_hint"))
    oh, sb, sc, gt, gp = 0, 0, 0, 0, 0
    for i in range(7):
        ref = 1 + i
        oh |= (th.OrderHints[ref] & 0xFF) << (8 * i)
        sb |= (th.RefFrameSignBias[ref] & 1) << i
        xs = ((th.RefUpscaledWidths[ref] << 14) + th.FrameWidth // 2) // th.FrameWidth
        ys = ((th.RefFrameHeights[ref] << 14) + th.FrameHeight // 2) // th.FrameHeight
        sc |= int(xs != (1 << 14) or ys != (1 << 14)) << i
        gt |= (th.GmType[ref] & 3) << (2 * i)
        for j in range(6):
            p = th.gm_params[ref][j]
            assert -(1 << 23) <= p < (1 << 23), ("gm_params out of 24 bits", ref, j, p)
            gp |= (p & 0xFFFFFF) << (24 * (6 * i + j))
    v.update(order_hints=oh, ref_sign_bias=sb, ref_scaled=sc, gm_type=gt, gm_params=gp)
    sr_en = sr_d = sg = 0
    for s in range(8):
        sr_en |= int(bool(th.FeatureEnabled[s][5])) << s
        sr_d |= (th.FeatureData[s][5] & 7) << (3 * s)
        sg |= int(bool(th.FeatureEnabled[s][7])) << s
    v.update(seg_ref_en=sr_en, seg_ref_data=sr_d, seg_globalmv_en=sg,
             seg_update_map=int(getattr(th, "segmentation_update_map", 1)), seg_temporal_update=int(getattr(th, "segmentation_temporal_update", 0)))
    # 7.19: the frame-state writer saves a block's reference only when its relative distance to this frame is negative
    dn = 0
    if getattr(th, "enable_order_hint", 0):
        m = 1 << (th.OrderHintBits - 1)
        for i in range(7):
            diff = th.OrderHints[i + 1] - th.order_hint
            if (diff & (m - 1)) - (diff & m) < 0:
                dn |= 1 << i
    v.update(ref_dist_neg=dn)
    z.update(v)
    return z


def seg_qindex(th, s):
    """get_qindex(ignoreDeltaQ = 1, segment s) from the frame header alone (spec 7.12.2): the base index plus
    the segment's alt-q feature when it is active."""
    if th.segmentation_enabled and th.FeatureEnabled[s][0]:
        return max(0, min(255, th.base_q_idx + th.FeatureData[s][0]))
    return th.base_q_idx


def hdr_vals(th, dec=None, frame_parity=0):
    """hdr_t fields for tile header th. dec (a tile_model.TileDecoder) supplies get_qindex when given; without
    it the header rule above is used, which is the same function."""
    qidx = (lambda s: dec.get_qindex(1, s)) if dec is not None else (lambda s: seg_qindex(th, s))
    v = dict(mi_rows=th.MiRows, mi_cols=th.MiCols, mi_row_start=th.MiRowStart, mi_row_end=th.MiRowEnd,
             mi_col_start=th.MiColStart, mi_col_end=th.MiColEnd, ssx=th.subsampling_x, ssy=th.subsampling_y,
             mono=1 if th.NumPlanes == 1 else 0, sb128=th.use_128x128_superblock, bit_depth=th.BitDepth,
             seg_enabled=th.segmentation_enabled, seg_preskip=th.SegIdPreSkip, last_active_segid=th.LastActiveSegId,
             seg_skip_en=sum((th.FeatureEnabled[s][6] & 1) << s for s in range(8)),
             lossless=sum((th.LosslessArray[s] & 1) << s for s in range(8)),
             seg_qidx=sum((qidx(s) & 0xFF) << (8 * s) for s in range(8)),
             base_q_idx=th.base_q_idx, tx_mode=th.TxMode, reduced_tx_set=th.reduced_tx_set,
             allow_sct=th.allow_screen_content_tools, allow_intrabc=th.allow_intrabc, enable_filter_intra=th.enable_filter_intra, enable_cdef=th.enable_cdef,
             cdef_bits=th.cdef_bits, coded_lossless=th.CodedLossless, delta_q_present=th.delta_q_present,
             delta_q_res=th.delta_q_res, delta_lf_present=th.delta_lf_present, delta_lf_res=th.delta_lf_res,
             delta_lf_multi=th.delta_lf_multi, disable_cdf_update=th.disable_cdf_update,
             lr_type=sum(th.FrameRestorationType[p] << (2 * p) for p in range(3)),
             lr_size=sum(((th.LoopRestorationSize[p].bit_length() - 1 - 5) & 3) << (2 * p) for p in range(3)),   # log2(size) - 5: 32 .. 256
             frame_height=th.FrameHeight, upscaled_width=th.UpscaledWidth,
             use_superres=th.use_superres, superres_denom=th.SuperresDenom if th.use_superres else 8)
    return v


def rec_vals(th):
    return dict(enable_intra_edge_filter=th.enable_intra_edge_filter,
                dq_ydc=th.DeltaQYDc, dq_udc=th.DeltaQUDc, dq_uac=th.DeltaQUAc, dq_vdc=th.DeltaQVDc, dq_vac=th.DeltaQVac if hasattr(th, "DeltaQVac") else th.DeltaQVAc,
                seg_altq_en=sum((th.FeatureEnabled[s][0] & 1) << s for s in range(8)),
                seg_altq=sum((th.FeatureData[s][0] & 0x1FF) << (9 * s) for s in range(8)),
                using_qmatrix=th.using_qmatrix,
                qm_level=sum((th.SegQMLevel[p][s] & 0xF) << ((p * 8 + s) * 4) for p in range(3) for s in range(8)))


CDEF_FIELDS = [("damping", 3), ("bits", 2), ("y_str", 48), ("uv_str", 48)]   # syn_pkg::cdef_hdr_t order (MSB first)
CH_WORDS = 4


def cdef_vals(th):
    return dict(damping=th.cdef_damping, bits=th.cdef_bits,
                y_str=sum((th.cdef_y_strengths[i] & 63) << (6 * i) for i in range(8)),
                uv_str=sum((th.cdef_uv_strengths[i] & 63) << (6 * i) for i in range(8)))


def cdef_on(hdr):
    return bool(hdr.enable_cdef and not hdr.CodedLossless and not hdr.allow_intrabc)


def lf_vals(th):
    return dict(frame_width=th.FrameWidth, frame_height=th.FrameHeight,
                level=sum((th.loop_filter_level[i] & 63) << (6 * i) for i in range(4)),
                sharpness=th.loop_filter_sharpness, delta_enabled=th.loop_filter_delta_enabled,
                ref_deltas=sum((th.loop_filter_ref_deltas[i] & 0x7F) << (7 * i) for i in range(8)),
                mode_deltas=sum((th.loop_filter_mode_deltas[i] & 0x7F) << (7 * i) for i in range(2)),
                delta_lf_multi=th.delta_lf_multi,
                seg_lf_en=sum((th.FeatureEnabled[s][1 + i] & 1) << (8 * i + s) for i in range(4) for s in range(8)),
                seg_lf_data=sum((th.FeatureData[s][1 + i] & 0x7F) << (7 * (8 * i + s)) for i in range(4) for s in range(8)))


# ---------------------------------------------------------------- register map (rtl/dec_host.sv)
R_ID, R_CFG, R_CTRL, R_START, R_STATUS, R_PERF_SYN, R_PERF_REC = 0x000, 0x004, 0x008, 0x00C, 0x010, 0x014, 0x018
R_ERR = 0x1E8                              # what went wrong since the frame start, a sticky bit a cause (0 on images before 2026-12-26)
ERR_STATUS = 0x387F                         # the causes that STATUS bit 2 shows too
ERR_NAMES = {0: "a Golomb length past the specification's limit", 1: "an intra block copy vector the specification forbids",
             2: "a tile outside this build's limits (bit depth, superblock size, chroma format, tile columns) or outside a frame",
             3: "an inter feature the decoder does not have", 4: "a reference read failed on the bus", 5: "a frame-state load failed on the bus",
             6: "a motion-projection read failed on the bus", 7: "a picture row's write failed on the bus", 8: "a frame-state write failed on the bus",
             9: "a CDF save failed on the bus", 10: "a tile register written while a tile row ran or by a part of a word, or a tile without its registers, of 64 MB or more, past the 40-bit address, or outside the address window",
             11: "a read of tile bytes failed on the bus",
             12: "a tile needed more bytes than it has: a damaged stream or a wrong length",
             13: "the frame was started before the one before it had left the decoder"}
# interrupt, watchdog, lock, and what the build is (rtl/host_ctl.sv, docs/datasheet.md "Interrupt, idle, lock"); all read 0 in images before batch 39
R_IRQ_STATUS, R_IRQ_MASK, R_WATCHDOG, R_READ_LOCK, R_VERSION, R_FEAT_SIZE, R_FEAT = 0x8C0, 0x8C4, 0x8C8, 0x8CC, 0x8D0, 0x8D4, 0x8D8
IRQ_TILE, IRQ_FRAME, IRQ_LEFT, IRQ_LOAD, IRQ_SAVE, IRQ_ERR, IRQ_WATCHDOG, IRQ_IDLE = (1 << i for i in range(8))
VERSION_MAJOR = 1                          # this driver's: an image with another one is refused
R_PERF_SEL, R_PERF_VAL = 0x1E0, 0x1E4                        # reconstruction's per-state cycle counters, one at a time
# the states, in the order of rtl/recon_top.sv's enums (tools/check_perf_names.py holds the two together)
RECON_RS = ("R_IDLE R_SETUP R_PAL R_PAL_LAST R_EDGE R_IP_START R_IP_W R_CFL_L R_CFL_D R_CFL_D2 R_CFL_START R_CFL_W R_RESID R_DQ "
            "R_DQ_LAST R_DQ_LAST2 R_ITX_START R_ITX_W R_ADD R_ADD_LAST R_ADD_LAST2 R_ADD_LAST3 R_ADD_LAST4 R_FIN R_MIW").split()
RECON_BST = ("B_IDLE B_FT0 B_FT1 B_FT2 B_FT3 B_FT4 B_WR B_WR_W B_MC_INIT B_MC_WSET B_MC_WSET_W B_MC_PL B_MC_UNIT B_MC_STRIP "
             "B_MC_STRIPM B_MC_STRIP2 B_MC_FETCH B_MC_NEXT B_MC_DRAIN B_MC_PLEND B_MC_OB B_MC_MASK B_MC_II").split()
# the counters behind the FSMs' unused indices: why reconstruction waits (recon_top, 25 .. 31) and what holds it from
# outside, with the read channel's traffic (dec_top, 32 + 23 .. 31)
RECON_WHY = {25: "W_no_block_record", 26: "W_block_waits_prev_block", 27: "W_block_waits_tx_parity", 28: "W_tx_waits_mc_drain",
             29: "W_tx_waits_prediction", 30: "W_nothing_offered", 31: "W_sb_start_waits",
             55: "H_superblocks",  # no place for the next superblock's mode info (dec_top SB_HOLD, K60-266); "H_fb0_window" until K60-256, 0 in the images between
             56: "H_row_store",  # 0 since K60-266 F2: the row store has the places of the mode-info stores, 55 counts for both
             57: "H_frame_state", 58: "H_fb2_ring", 59: "T_tile_busy",
             60: "T_loader_ar_waits_memory", 61: "T_loader_read_beats", 62: "T_ref_fetch_ar_waits_memory", 63: "T_sb_events"}
# inside motion compensation (recon_top perf_mc, PERF_SEL 64 + index): which of the fetch engine and the filter the
# strips wait for, what each is doing, and what moved
RECON_MC = ("M_strip_waits_run_queue M_strip_waits_fetch_engine M_run_waits_patch M_run_waits_filter_h M_run_waits_blend "
            "M_filt_h_busy M_filt_v_busy M_filt_h_and_v M_filt_run_between_sides M_filt_out_fifo M_filt_idle M_out_not_drained "
            "M_rf_addr_idle M_rf_ring_full M_rf_writer_busy M_rf_waits_data M_rf_writer_waits_buffer M_rf_engine_idle "
            "M_rf_reads M_rf_beats M_patch_writes M_patch_multi_writes M_filt_out_clocks "
            "M_idle_pipeline_busy M_idle_pipeline_empty M_fetch_and_filter M_fetch_only M_filter_only "
            "M_lb_strip_waits M_lb_h_busy M_lb_v_busy M_lb_run_held").split()      # the chroma lane (rtl/mc_lane.sv)
# the pace counters (rtl/pace_cnt.sv, docs/pace-counters.md, K60-230 / K60-232), PERF_SEL 96 + index of the module: which
# side sets the pace, and the clocks lost to late tile bytes. Index 0 tells an image that has them: older ones show a
# motion-compensation count there (PERF_SEL 64 + ..), which cannot reach PACE_ID << 16 (2.9 G clocks) within a frame.
PACE_SEL, PACE_ID = 96, 0xACE5
PACE_LATE, PACE_OWN, PACE_ENG_LATE, PACE_EXT = 1, 8, 16, 24          # PACE_EXT: waits for the extension memory (K60-291); an image before it reads 0


def pace_sels(ident):
    """[(PERF_SEL, name)] of an image whose PERF_SEL 96 reads `ident`; [] for one without the counters."""
    if ident >> 16 != PACE_ID:
        return []
    te = ident & 0xFFFF
    return ([(PACE_SEL + PACE_LATE, "P_late")] + [(PACE_SEL + PACE_OWN + e, f"P_own{e}") for e in range(te)]
            + [(PACE_SEL + PACE_ENG_LATE + e, f"P_late{e}") for e in range(te)]
            + [(PACE_SEL + PACE_EXT + e, f"P_ext{e}") for e in range(te)])


def pace_frame(rows):
    """The columns a frame gets from its tile rows' readings (dicts of the counters, cumulative within the frame, in
    order): P_engines = the sum over its tile rows of the busiest engine's own clocks, then P_late and the last reading
    of each engine's counters. {} for an image without them."""
    last = rows[-1]
    own = [n for n in last if n.startswith("P_own")]
    if not own:
        return {}
    tot, prev = 0, dict.fromkeys(own, 0)
    for r in rows:
        tot += max(r[n] - prev[n] for n in own)
        prev = r
    return {"P_engines": tot, **{n: v for n, v in last.items() if n.startswith("P_")}}


R_TILE_ENG, R_TILE_COL = 0x038, 0x060                          # tile engines: mask, columns per engine (+4e)
R_LANE_COL, R_LANE_ORDER = 0x300, 0x340                        # the columns per lane where an engine takes two columns (CFG[31:28] = 1), and the lanes' order
CTRL_ENG_SHIFT, CTRL_ENG_MASK = 24, 7 << 24                     # CTRL[26:24]: the lane whose CDF rows are read back
R_TILE_RD, TILE_LEN_MAX = 0x800, (1 << 26) - 1   # + 0x10 per lane: address low, high, length of its tile in DRAM. Write only (rtl/tile_fetch.sv, K60-121)
R_DEF_ADDR = 0x02C
R_DMA_CFG, R_DMA_STATUS, R_DMA_BEATS, R_DMA_PLANE = 0x180, 0x188, 0x18C, 0x190   # + 0x10 per plane
DMA_BUSY, DMA_ERR, DMA_FLUSH_BUSY = 1, 4, 8
DMA_CFG_AUTO = 1 << 8                      # window builds: released superblock rows flushed to the plane bases as they finish
R_DEF, R_HDR, R_RH, R_LH, R_CH = 0x040, 0x080, 0x0C0, 0x100, 0x140
R_IH = 0x200                                 # ihdr_t, 64 words
R_SLOT, R_REF_SLOT, R_REF_CFG = 0x400, 0x600, 0x604        # reference slot table (0x40 per slot, 0x10 per plane), ref_frame_idx, fmt16
R_FS_CFG, R_FS_MV_LO, R_FS_MV_HI, R_FS_MV_ROWB = 0x1C0, 0x1C4, 0x1C8, 0x1CC   # frame-state sideband (rtl/frame_state_w.sv)
R_FS_SEG_LO, R_FS_SEG_HI, R_FS_SEG_ROWB, R_FS_STATUS = 0x1D0, 0x1D4, 0x1D8, 0x1DC
R_LD_CFG, R_LD_SEG_LO, R_LD_SEG_HI, R_LD_SEG_ROWB, R_LD_CDF_LO, R_LD_CDF_HI = 0x700, 0x704, 0x708, 0x70C, 0x710, 0x714   # stage B loader
R_SV_CDF_LO, R_SV_CDF_HI, R_SV_ENG = 0x718, 0x71C, 0x720
R_MF_NSRC, R_MF_DST0, R_MF_DST1, R_MF_SRC = 0x724, 0x728, 0x72C, 0x740     # the projection engine's table (0x20 per source)
START_LOAD, START_SAVE = 1 << 6, 1 << 7
FS_BUSY, FS_WR_ERR = 1 << 0, 1 << 1                           # the sideband writes; the error is cleared by START_FRAME
FS_LD_BUSY, FS_LD_DONE, FS_LD_ERR, FS_SV_BUSY, FS_SV_DONE, FS_SV_ERR = 1 << 2, 1 << 3, 1 << 4, 1 << 5, 1 << 6, 1 << 7
CDF_AREA_BYTES = M.ROWS * 32
DEF_AREA_BYTES = (CDF_AREA_BYTES + 4095) & ~4095              # a default-rows area: one per M.default_class, in CDF area form
ID_VALUE = 0xA71D0001
ST_TILE_BUSY, ST_TILE_DONE, ST_UNSUP = 1 << 0, 1 << 1, 1 << 2
ST_TILE_OWED = 1 << 5                       # the memory still answers reads of tile bytes: their buffer is not free
START_TILE, START_FRAME = 1, 2
ST_FRAME_DONE = 1 << 4
# The soft reset (docs/datasheet.md, Reset) lasts at least RST_CLOCKS decoder clocks. A host cannot count those: it reads a register RST_READS times, one after
# another, before it clears the bit. One such read takes RST_READ_CLOCKS at least on the fastest bus there is (measured: tb/test_dec_host_reset.py).
RST_CLOCKS, RST_READS, RST_READ_CLOCKS = 16, 8, 3
CTRL_RST, CTRL_PIPE = 1, 1 << 1   # CTRL_PIPE: images built before 2026-11-18 run a frame under the sequencer only with it; later ones ignore it
HDR_WORDS, RH_WORDS, LH_WORDS = 8, 7, 13     # words of each header window actually written
IH_WORDS = (sum(w for _, w in IHDR_FIELDS) + 31) // 32


def words(v, n):
    return [(v >> (32 * i)) & 0xFFFFFFFF for i in range(n)]


# Picture rows are STRIDE_ROT bytes past a multiple of 256 apart (K60-112). At a stride of 3840 = 15 x 256 every row
# of a 4K picture starts in the same DDR4 bank group, and a reference fetch that walks down the rows pays the
# controller's same-group spacing on every read: the memory twin gave 10.0 controller clocks a read at 3840 against
# 3.7 at 3904. On the card (u200-k4rb80, 4K clip, 2026-11-28): ref_fetch_ar_waits_memory 28,270 -> 15,032 clocks a
# frame, the frame 2,334,555 -> 2,299,863 clocks.
STRIDE_ROT = 64
# TS_STRIDE_MULT=<bytes>: a bench whose picture rows are a multiple of so many bytes apart instead (the reference caches' second index, K60-281)
STRIDE_MULT = int(os.environ.get("TS_STRIDE_MULT") or 0)

# Packed 10-bit pictures (docs/packed-ref.md, K60-164): in a PK10 build (CFG bit 3) a 10-bit picture is flushed and
# read as beats of 51 samples, sample k of a beat at bits [10 k +: 10] of its 64 bytes (little-endian), every row on
# whole beats. PK10_BUILD says whether the decoder in front of this module is such a build: the benches take it from
# the build's parameter (PK10=1 in the environment), HostDecoder.identify() from the card's CFG register.
PK_SAMPLES = 51
PK10_BUILD = bool(int(os.environ.get("PK10", "0")))
CFG_PK10 = 1 << 3
CFG_WRITE_ONLY = 1 << 23                   # the headers and the like cannot be read back (dec_host REG_COPIES, the chip; K60-277); FBX is [22:16]
CFG_GUARDS = 1 << 2                        # with bit 31: the address window for tile bytes and ERR bit 12 are there
TILE_WIN_ALL = (0, (1 << 28) - 1)
R_TILE_WIN = 0x880                         # first page, last page (address bits 39:12), {lock, on}
CFG_TILE_RD = 1 << 31                       # the decoder reads the tiles' bytes from DRAM; an image without it took them through registers
DMA_CFG_PK10 = 1 << 1
REF_CFG_PK10 = 1 << 1


def packed(hdr):
    """The picture of this frame is stored packed: a PK10 build and 10 bits a sample."""
    return PK10_BUILD and hdr.BitDepth == 10


def pack_row(row):
    """A picture row as packed beats (the last beat's missing samples zero)."""
    out = bytearray()
    for i in range(0, len(row), PK_SAMPLES):
        v = 0
        for k, smp in enumerate(row[i:i + PK_SAMPLES]):
            v |= int(smp) << (10 * k)
        out += v.to_bytes(64, "little")
    return bytes(out)


def unpack_rows(data, W, H, stride, off0=0):
    """H packed rows of W samples from data (rows stride bytes apart from off0) as a list of array("H"). With numpy
    (the card's host) a 3840 x 2160 plane is one vectorised pass; without it, row by row."""
    nb = -(-W // PK_SAMPLES)
    try:
        import numpy as np
    except ImportError:
        np = None
    rows = []
    if np is not None:
        buf = np.frombuffer(data, dtype=np.uint8)
        idx = (off0 + np.arange(H, dtype=np.int64)[:, None] * stride + np.arange(nb * 64, dtype=np.int64)[None, :])
        q = buf[idx].reshape(H, nb, 8, 8).view("<u8").reshape(H, nb, 8)     # eight 64-bit words a beat
        out = np.empty((H, nb, PK_SAMPLES), dtype=np.uint16)
        for k in range(PK_SAMPLES):
            w_, sh = (10 * k) >> 6, (10 * k) & 63
            v = q[:, :, w_] >> np.uint64(sh)
            if sh > 54:
                v = v | (q[:, :, w_ + 1] << np.uint64(64 - sh))
            out[:, :, k] = (v & np.uint64(0x3FF)).astype(np.uint16)
        out = out.reshape(H, nb * PK_SAMPLES)[:, :W]
        for y in range(H):
            a = array.array("H"); a.frombytes(out[y].tobytes())
            rows.append(a)
        return rows
    for y in range(H):
        off = off0 + y * stride
        a = array.array("H")
        for b in range(nb):
            v = int.from_bytes(data[off + 64 * b: off + 64 * b + 64], "little")
            a.extend((v >> (10 * k)) & 0x3FF for k in range(min(PK_SAMPLES, W - PK_SAMPLES * b)))
        rows.append(a)
    return rows


def dma_layout(hdr, base, visible=True):
    """Where the DMA engine puts the picture: per plane (base, stride, W, H) with the dav1d sample format
    (bytes for 8-bit, 16-bit little-endian otherwise; packed(hdr): whole beats of 51 samples, see PK10_BUILD)
    and the stride rounded up to 8 bytes, then up to STRIDE_ROT
    modulo 256, which makes it a multiple of 64; planes follow each other from a base that is one too. The bytes between the end of a row and the next row are never written
    by the card: the host zeroes the picture region once (XdmaStage.zero), because unwritten DDR4 has no valid
    ECC and answers a read-back with SLVERR. Returns (planes, total bytes)."""
    bps = 1 if hdr.BitDepth == 8 else 2
    planes, off = [], 0
    for p in range(hdr.NumPlanes):
        W, H = plane_size(hdr, p, visible)
        stride = -(-W // PK_SAMPLES) * 64 if packed(hdr) else (W * bps + 7) & ~7
        stride += -stride % STRIDE_MULT if STRIDE_MULT else (STRIDE_ROT - stride) % 256
        # the flush writes 64-byte beats (K60-101): every row starts on one
        if (base + off) % 64 or stride % 64:
            raise HostError(f"dma_layout: plane {p} at 0x{base + off:x}, stride {stride}: both must be multiples of 64")
        planes.append((base + off, stride, W, H))
        off += stride * H
    return planes, off


def ref_seq(ph, store, fmt16, pk10=False):
    """The reference slot table (0x400: per slot and plane the picture's base / stride in DDR, per slot its size and
    the 7.11.3.3 scale factors for this frame) and REF_SLOT / REF_CFG for the inter frame ph. store[slot] =
    dict(planes=[(base, stride) per plane], upscaled_width, frame_height), as the flush left the pictures. pk10: the
    pictures are packed 10-bit ones (REF_CFG bit 1, a PK10 build: CFG bit 3; docs/packed-ref.md), the strides theirs."""
    seq = []
    ref_slot = 0
    for i in range(7):
        slot = ph.ref_frame_idx[i]
        ref_slot |= slot << (3 * i)
        st = store[slot]
        for p, (base, stride) in enumerate(st["planes"]):
            a = R_SLOT + 0x40 * slot + 0x10 * p
            seq += [(a, base & 0xFFFFFFFF), (a + 4, base >> 32), (a + 8, stride)]
        xsc = ((st["upscaled_width"] << 14) + ph.FrameWidth // 2) // ph.FrameWidth
        ysc = ((st["frame_height"] << 14) + ph.FrameHeight // 2) // ph.FrameHeight
        seq += [(R_SLOT + 0x40 * slot + 0x30, st["upscaled_width"] | (st["frame_height"] << 16)),
                (R_SLOT + 0x40 * slot + 0x34, xsc | (ysc << 16))]
    seq += [(R_REF_SLOT, ref_slot), (R_REF_CFG, (1 if fmt16 else 0) | (REF_CFG_PK10 if pk10 else 0))]
    return seq


def size_vals(w, h):
    """The header fields that say how large a picture without super-resolution is: START refuses a frame in which they do not fit each other."""
    return dict(mi_rows=h + 7 >> 3 << 1, mi_cols=w + 7 >> 3 << 1, frame_height=h, upscaled_width=w)


def dma_regs(hdr, base, visible=True):
    """The (address, value) register writes that program the DMA engine for the picture at base. Its size is the header's."""
    planes, total = dma_layout(hdr, base, visible)
    seq = [(R_DMA_CFG, (0 if hdr.BitDepth == 8 else 1) | (DMA_CFG_PK10 if packed(hdr) else 0) | ((hdr.NumPlanes - 1) << 4))]
    for p, (b, stride, W, H) in enumerate(planes):
        r = R_DMA_PLANE + 0x10 * p
        seq += [(r, b & 0xFFFFFFFF), (r + 4, b >> 32), (r + 8, stride)]
    return seq, planes, total


def fs_layout(hdr, base):
    """The frame-state sideband areas of a frame at base (docs/frame-state.md): the MV words (one per 8x8 unit of the
    MiRows >> 1 x MiCols >> 1 field, lines padded to 8 bytes) then the segment ids (one byte per 4x4 unit, lines padded
    to 8 bytes). Returns dict(mv_base, mv_rowb, mv_bytes, seg_base, seg_rowb, seg_bytes, total)."""
    w8, h8 = hdr.MiCols >> 1, hdr.MiRows >> 1
    mv_rowb = (w8 * 4 + 7) & ~7
    mv_bytes = mv_rowb * h8
    seg_rowb = (hdr.MiCols + 7) & ~7
    seg_bytes = seg_rowb * hdr.MiRows
    seg_base = (base + mv_bytes + 4095) & ~4095
    cdf_base = (seg_base + seg_bytes + 4095) & ~4095          # stage B: the frame's saved CDF rows (CDF_AREA_BYTES)
    return dict(mv_base=base, mv_rowb=mv_rowb, mv_bytes=mv_bytes, seg_base=seg_base, seg_rowb=seg_rowb, seg_bytes=seg_bytes,
                cdf_base=cdf_base, total=cdf_base + CDF_AREA_BYTES - base)


def fs_regs(hdr, base, enable=True):
    """The register writes that point the sideband DMA at the areas of fs_layout(hdr, base)."""
    L = fs_layout(hdr, base)
    seq = [(R_FS_MV_LO, L["mv_base"] & 0xFFFFFFFF), (R_FS_MV_HI, L["mv_base"] >> 32), (R_FS_MV_ROWB, L["mv_rowb"]),
           (R_FS_SEG_LO, L["seg_base"] & 0xFFFFFFFF), (R_FS_SEG_HI, L["seg_base"] >> 32), (R_FS_SEG_ROWB, L["seg_rowb"]),
           (R_FS_CFG, int(enable))]
    return seq, L


def ld_regs(seg=None, cdf_base=None, zero_seg=False, mf=None):
    """Stage B: the loader's registers. seg: (base, rowb) of the segment-id area to load, or None; zero_seg: write a zero
    map instead; cdf_base: the CDF area to load (None: the host writes rows / defaults as before); mf: mf_table(...)
    for the projection engine (None: the host writes the motion field). Then START_LOAD."""
    cfg = (1 if seg else 0) | (2 if cdf_base is not None else 0) | (4 if zero_seg else 0) | (8 if mf is not None else 0)
    seq = [(R_LD_CFG, cfg)]
    if seg:
        seq += [(R_LD_SEG_LO, seg[0] & 0xFFFFFFFF), (R_LD_SEG_HI, seg[0] >> 32), (R_LD_SEG_ROWB, seg[1])]
    if cdf_base is not None:
        seq += [(R_LD_CDF_LO, cdf_base & 0xFFFFFFFF), (R_LD_CDF_HI, cdf_base >> 32)]
    if mf is not None:
        b = lambda v: v & 0xFF
        dd = mf["dst"]
        seq += [(R_MF_NSRC, len(mf["src"])), (R_MF_DST0, sum(b(dd[i]) << (8 * i) for i in range(4))), (R_MF_DST1, sum(b(dd[4 + i]) << (8 * i) for i in range(3)))]
        for si, sdesc in enumerate(mf["src"]):
            r = R_MF_SRC + 0x20 * si
            off = sdesc["off"]
            seq += [(r, sdesc["base"] & 0xFFFFFFFF), (r + 4, sdesc["base"] >> 32), (r + 8, sdesc["rowb"]),
                    (r + 12, (int(sdesc["sign"] > 0) << 8) | b(sdesc["tocur"])),
                    (r + 16, sum(b(off[i]) << (8 * i) for i in range(4))), (r + 20, sum(b(off[4 + i]) << (8 * i) for i in range(3)))]
    return seq


def mf_table(h, slots, mv_area_of, rel):
    """The projection engine's table for frame header h (spec 7.9's source selection, computed on the host from the order
    hints): slots[i] has .mi_rows/.mi_cols/.frame_type/.saved_order_hints/.ref_frames (seq_model.Slot), mv_area_of(slot) ->
    (base, rowb) of that slot's MV sideband or None, rel(a, b) = get_relative_dist. Returns dict(src=[...], dst=[7]) or
    None when the frame uses no motion field."""
    import seq_model as sm
    if h.FrameIsIntra or not h.use_ref_frame_mvs:
        return None
    srcs = []

    def project(src, sign):
        slot = slots[h.ref_frame_idx[src - sm.LAST_FRAME]]
        if slot.mi_rows != h.MiRows or slot.mi_cols != h.MiCols or slot.frame_type in (sm.INTRA_ONLY_FRAME, sm.KEY_FRAME) or slot.ref_frames is None:
            return 0
        area = mv_area_of(slot)
        if area is None:
            raise HostError("mf_table: a projecting source has no MV sideband area on the card")
        tocur = rel(h.OrderHints[src], h.order_hint)
        srcs.append(dict(base=area[0], rowb=area[1], sign=sign, tocur=tocur,
                         off=[rel(h.OrderHints[src], slot.saved_order_hints[r]) for r in range(1, 8)]))
        return 1
    lastIdx = h.ref_frame_idx[0]
    if slots[lastIdx].saved_order_hints[sm.ALTREF_FRAME] != h.OrderHints[sm.GOLDEN_FRAME]:
        project(sm.LAST_FRAME, -1)
    refStamp = 1                                  # MFMV_STACK_SIZE - 2
    if rel(h.OrderHints[sm.BWDREF_FRAME], h.order_hint) > 0:
        if project(sm.BWDREF_FRAME, 1):
            refStamp -= 1
    if rel(h.OrderHints[sm.ALTREF2_FRAME], h.order_hint) > 0:
        if project(sm.ALTREF2_FRAME, 1):
            refStamp -= 1
    if rel(h.OrderHints[sm.ALTREF_FRAME], h.order_hint) > 0 and refStamp >= 0:
        if project(sm.ALTREF_FRAME, 1):
            refStamp -= 1
    if refStamp >= 0:
        project(sm.LAST2_FRAME, -1)
    return dict(src=srcs, dst=[rel(h.order_hint, h.OrderHints[d]) for d in range(1, 8)])


def load_seq(th, seg=None, cdf_base=None, zero_seg=False, mf=None):
    """Everything the host writes to start a frame's load, in order: the frame's header (the loader and the projection
    engine take mi_rows / mi_cols from it: with the previous frame's header the projection covers the previous
    frame's height), the loader's registers, START_LOAD. One function for the host (frame_state_load) and the
    simulation twin, which wrote the loader's registers without the header until 2026-11-19 (BUG-11)."""
    seq = [(R_HDR + 4 * i, w) for i, w in enumerate(words(pack(HDR_FIELDS, hdr_vals(th, None, 0)), HDR_WORDS))]
    seq += [(R_IH + 4 * i, w) for i, w in enumerate(words(pack(IHDR_FIELDS, ihdr_vals(th)), IH_WORDS))]
    seq += ld_regs(seg=seg, cdf_base=cdf_base, zero_seg=zero_seg, mf=mf)
    seq.append((R_START, START_LOAD))
    return seq


def lanes_of(sizes, te, tpe):
    """The lane of each tile column of a tile row, from the columns' coded sizes in bytes (left to right). Up to te columns: one
    an engine, in order. More (tpe = 2): the heaviest with the lightest, so that the busiest engine has as little as this
    rule gives (docs/eight-columns.md section 6: a tile row takes as long as its busiest engine); an engine is left with one
    column when there are fewer than 2 te, and that is one of the heaviest. Lane 2e has the lower column of its pair."""
    n = len(sizes)
    if n > te * tpe:
        raise HostError(f"{n} tile columns on {te} engines of {tpe}")
    if n <= te:
        return [tpe * c for c in range(n)]
    by = sorted(range(n), key=lambda c: (-sizes[c], c)) + [None] * (te * tpe - n)      # heaviest first, then the places nobody takes
    lanes = [None] * n
    for e in range(te):
        for t, c in enumerate(sorted(c for c in (by[e], by[-1 - e]) if c is not None)):
            lanes[c] = 2 * e + t
    return lanes


def lane_regs(cols, lanes, te, tpe):
    """The register writes that give a tile row its lanes: cols = [(MiColStart, MiColEnd), ...] from left to right, lanes =
    lanes_of(...). LANE_ORDER names every lane once, the row's from left to right and then the rest."""
    base = R_LANE_COL if tpe > 1 else R_TILE_COL
    seq = [(base + 4 * l, (e << 16) | s) for l, (s, e) in zip(lanes, cols)]
    if tpe > 1:
        order = list(lanes) + [l for l in range(te * tpe) if l not in lanes]
        seq.append((R_LANE_ORDER, sum(l << (4 * p) for p, l in enumerate(order))))
    return seq + [(R_TILE_ENG, sum(1 << l for l in lanes))]


def tile_row_regs(cols, spans, te, tpe):
    """A tile row whose bytes the decoder reads itself (docs/tile-bytes.md): cols as lane_regs has them, spans = [(address,
    bytes), ...] of the tiles in DRAM, any byte address, from left to right. Returns (the lanes, the register writes); START_TILE
    comes after them. For benches and host software alike. The decoder counts in these registers: a start uses them up, so every
    row needs all three of each lane, they read back as 0, and a write while a row runs is refused (ERR bit 10)."""
    lanes = lanes_of([n for _, n in spans], te, tpe)
    return lanes, lane_regs(cols, lanes, te, tpe) + tile_regs(lanes, spans)


def tile_regs(lanes, spans):
    """The address and length registers of tile_row_regs alone (a tile row of one tile has its columns in the frame's header)."""
    seq = []
    for l, (a, n) in zip(lanes, spans, strict=True):
        if not (0 <= n <= TILE_LEN_MAX and 0 <= a and a + n <= 1 << 40):
            raise HostError(f"a tile of {n} bytes at 0x{a:x}: past the 40-bit address or longer than {TILE_LEN_MAX}")
        seq += [(R_TILE_RD + 16 * l, a & 0xFFFFFFFF), (R_TILE_RD + 16 * l + 4, a >> 32), (R_TILE_RD + 16 * l + 8, n)]
    return seq


def sv_regs(cdf_base, engine):
    """Stage B: where lane `engine`'s CDF rows go on START_SAVE (CDF_AREA_BYTES at cdf_base)."""
    return [(R_SV_CDF_LO, cdf_base & 0xFFFFFFFF), (R_SV_CDF_HI, cdf_base >> 32), (R_SV_ENG, engine)]


def fs_unpack_mv(hdr, data, rowb):
    """The MV area bytes -> (ref_frames, mvs) per 8x8 unit: ref 0 = none (spec NONE), else LAST_FRAME..ALTREF_FRAME;
    mv = (row, col) in 1/8 samples."""
    w8, h8 = hdr.MiCols >> 1, hdr.MiRows >> 1
    refs, mvs = [], []
    for y8 in range(h8):
        rr, mm = [], []
        for x8 in range(w8):
            w = int.from_bytes(data[y8 * rowb + 4 * x8: y8 * rowb + 4 * x8 + 4], "little")
            ref = w & 7
            col = (w >> 3) & 0x1FFF
            row = (w >> 16) & 0x1FFF
            col -= 0x2000 if col & 0x1000 else 0
            row -= 0x2000 if row & 0x1000 else 0
            rr.append(ref); mm.append((row, col))
        refs.append(rr); mvs.append(mm)
    return refs, mvs


def fs_pack_mv(hdr, ref_frames, mvs, rowb):
    """The inverse of fs_unpack_mv from a saved frame of the model (7.19 MfRefFrames / MfMvs per 4x4 unit): the MV area
    bytes, one word per 8x8 unit taken at its [2 y8 + 1][2 x8 + 1] unit as frame_state_w does; ref 0 = none."""
    w8, h8 = hdr.MiCols >> 1, hdr.MiRows >> 1
    out = bytearray(rowb * h8)
    if ref_frames is None:                                   # nothing saved: every unit without a reference
        return bytes(out)
    for y8 in range(h8):
        for x8 in range(w8):
            ref = ref_frames[2 * y8 + 1][2 * x8 + 1]
            w = 0
            if ref > 0:
                row, col = mvs[2 * y8 + 1][2 * x8 + 1]
                w = (ref & 7) | ((col & 0x1FFF) << 3) | ((row & 0x1FFF) << 16)
            out[y8 * rowb + 4 * x8: y8 * rowb + 4 * x8 + 4] = w.to_bytes(4, "little")
    return bytes(out)


def fs_pack_seg(hdr, segment_ids, rowb):
    """The inverse of fs_unpack_seg: SegmentIds[row][col] per 4x4 unit (None: a map of zeros) as the segment-id area."""
    out = bytearray(rowb * hdr.MiRows)
    if segment_ids is not None:
        for r in range(hdr.MiRows):
            out[r * rowb: r * rowb + hdr.MiCols] = bytes(segment_ids[r][:hdr.MiCols])
    return bytes(out)


def fs_pack_cdf(rows):
    """CDF rows (cdf_map.rows_of: one integer of ROW_BITS a row) as the CDF area: 32 bytes a row, little-endian."""
    return b"".join((int(v) & ((1 << M.ROW_BITS) - 1)).to_bytes(32, "little") for v in rows)


def fs_unpack_seg(hdr, data, rowb):
    """The segment-id area bytes -> SegmentIds[row][col] per 4x4 unit."""
    return [list(data[r * rowb: r * rowb + hdr.MiCols]) for r in range(hdr.MiRows)]


def unpack_dma(hdr, data, planes, raw=False):
    """The DMA image back into plane rows (data: the bytes from the first plane's base). Rows are lists of ints, or
    with raw=True the samples as they came: bytes (8-bit) or array("H") (16-bit little-endian, the host's order).
    Raw rows index and compare like lists but cost no conversion: turning a 1080p picture into lists took ~30 ms a
    frame on the U200 host (2026-11-02), ten times the PCIe read itself. A packed picture (packed(hdr)) comes back as
    the same array("H") rows."""
    bps = 1 if hdr.BitDepth == 8 else 2
    base0 = planes[0][0]
    out = []
    for b, stride, W, H in planes:
        if packed(hdr):
            rows = unpack_rows(data, W, H, stride, b - base0)
            out.append(rows if raw else [a.tolist() for a in rows])
            continue
        rows = []
        for y in range(H):
            off = b - base0 + y * stride
            row = data[off:off + W * bps]
            if bps == 1:
                rows.append(row if raw else list(row))
            else:
                a = array.array("H"); a.frombytes(row)            # 16-bit little-endian samples (the host is little-endian)
                rows.append(a if raw else a.tolist())
        out.append(rows)
    return out


def pool_target(base, stride, pool, store, areas, tag=""):
    """The frame buffer the next picture goes to: the first of `pool` buffers of `stride` bytes from `base` that no
    live reference slot holds a picture in (store: slot -> entry with mem = [(address, stride)...] where the card put
    it) and that none of the live slots' state areas sit in (areas: per slot, dict(seg, cdf, mv) with addresses or
    (address, ...) tuples, or None). Stage B needs the second half (docs/frame-state.md): a slot's segment map and CDF
    rows can live in another frame's buffer (7.20 passes the primary slot's on to a frame that kept them) and the
    card's loader reads them for later frames, so a buffer is live while any slot names areas in it even when no slot
    holds its picture. test5439 (2026-11-01): frame 8 took frame 0's buffer and saved its state over the areas slots 0-6
    still named; frame 9 then loaded frame 8's state for a reference that carried frame 0's (1,604 samples off by one).
    One rule for decode_frames_inter and the simulation twin (tb/test_dec_host_inter.py, TS_POOL), so a recycling bug
    fails where the pictures are compared instead of on the card."""
    busy = set()
    for e in store.values():
        if e.get("mem"):
            addr = e["mem"][0][0]
            if base <= addr < base + pool * stride:
                busy.add(base + ((addr - base) // stride) * stride)
    for a in areas:
        for v in (a or {}).values():
            addr = v[0] if isinstance(v, tuple) else v
            if isinstance(addr, int) and base <= addr < base + pool * stride:
                busy.add(base + ((addr - base) // stride) * stride)
    target = next((base + k * stride for k in range(pool) if base + k * stride not in busy), None)
    if target is None:
        raise HostError(f"{tag}: every one of the {pool} frame buffers holds a live reference")
    return target


def plane_size(hdr, plane, visible=True):
    """(width, height) of a plane: the visible picture (dav1d's output) or the whole decoded MI area."""
    sx = hdr.subsampling_x if plane else 0
    sy = hdr.subsampling_y if plane else 0
    if visible:
        return (hdr.UpscaledWidth + sx) >> sx, (hdr.FrameHeight + sy) >> sy
    return (hdr.MiCols * 4) >> sx, (hdr.MiRows * 4) >> sy


def put_ctrl(dut, v):
    """CTRL set by a bench without the bus, in the clock that has just begun. Bit 0 stands in dec_top's reset registers in the same clocks (rtl/rst_ff.sv,
    one for each tile engine and one for the rest), so they are set with it."""
    dut.ctrl.value = v
    for i in range(len(dut.rst_e)):
        dut.g_rst[i].u_ff.r.value = v & CTRL_RST


async def soft_reset(ax):
    """The soft reset for a bench, on a tb/axil.py master, given as HostDecoder.reset gives it. Counts the clocks it lasts and returns them: under
    RST_CLOCKS is an error."""
    import cocotb
    from cocotb.triggers import ReadOnly, RisingEdge, Timer
    up = [0]

    async def meter():
        while True:
            await RisingEdge(ax.clk); await ReadOnly()
            up[0] += int(ax.dut.ctrl.value) & CTRL_RST
    m = cocotb.start_soon(meter())
    await ax.write(R_CTRL, CTRL_RST)
    for _ in range(RST_READS):
        await ax.read(R_CTRL)
    await ax.write(R_CTRL, 0)
    while int(ax.dut.ctrl.value) & CTRL_RST:                 # (the write is on its way)
        await RisingEdge(ax.clk); await ReadOnly()
    m.cancel()
    await RisingEdge(ax.clk)
    await Timer(1, "ns")                                     # where AxiLite leaves off too
    assert up[0] >= RST_CLOCKS, f"the soft reset lasted {up[0]} clocks, {RST_CLOCKS} are asked for"
    return up[0]


class PictureClocks:
    """The clocks of a whole picture from the counters there are (K60-302, docs/pace-counters.md "Whole pictures"). Reconstruction's block FSM is in
    one state in every clock, so the B_ counters together are the clocks since the soft reset, and outside the tile rows only B_IDLE moves. It is read
    where something begins or ends; each method is a list of register accesses (a generator: ("r", address) or ("w", address, value)), so that the host
    (HostDecoder.count) and a bench (count_on) make the same ones.
      load, loaded    around START of the frame's loads (segment map, CDF rows); a projection goes on behind them and is not waited for
      start, started  around START of the frame
      resume, pause   before a tile row's start or the CDF save between two rows; at the row's end, or the save's. From pause to resume the decoder waits for the host
      saving          behind START of the CDF save: the picture does not end before it
      end             after the last tile row, until frame, picture flush and frame state are all through: the last write is answered
    The host sees an end only by asking, so each is taken between two readings; what is given is the later one, never too few clocks, and `slack` is how many
    too many it can be. On a decoder whose clock stops when it is idle the count stands still soon after the end, HOLD clocks and a few late."""
    BUSY = ((R_STATUS, 1 << 3), (R_DMA_STATUS, 1 << 3), (R_FS_STATUS, 1))        # in the order in which they end for good

    def __init__(self):
        self.gaps = self.slack = self.load_clocks = self.lo = 0; self.frozen = False

    @staticmethod
    def park():
        yield "w", R_PERF_SEL, 32                            # B_IDLE
        yield "r", R_PERF_VAL; yield "r", R_PERF_VAL         # the registered read-out settles behind the select

    def load(self):
        yield from self.park()
        self.l0 = yield "r", R_PERF_VAL

    def loaded(self):
        l1 = lo = yield "r", R_PERF_VAL
        while True:
            if (yield "r", R_FS_STATUS) & 1 << 3: break      # FS_LD_DONE
            lo = yield "r", R_PERF_VAL
        hi = yield "r", R_PERF_VAL
        self.load_clocks, self.slack = hi - self.l0, hi - lo + l1 - self.l0

    def start(self):
        yield from self.park()
        self.c0 = yield "r", R_PERF_VAL

    def started(self):
        self.c1 = self.since = yield "r", R_PERF_VAL
        self.slack += self.c1 - self.c0

    def resume(self):
        self.gaps += (yield "r", R_PERF_VAL) - self.since

    def pause(self):
        self.since = yield "r", R_PERF_VAL

    def saving(self):
        lo = yield "r", R_PERF_VAL
        while not (yield "r", R_FS_STATUS) & 1 << 6:         # FS_SV_DONE
            lo = yield "r", R_PERF_VAL
        self.lo = lo

    def end(self):
        lo = max(self.since, self.lo)
        while True:
            c = yield "r", R_PERF_VAL
            for a, bit in self.BUSY:
                if (yield "r", a) & bit: break
            else: break
            lo = c
        self.hi = was = yield "r", R_PERF_VAL
        for _ in range(48):                                  # HOLD is 64 clocks, a read four or more
            c = yield "r", R_PERF_VAL
            if c == was:
                self.hi, self.frozen = c, True; break
            was = c
        self.slack += self.hi - lo

    def columns(self, hist):
        """What a frame's line gets; hist: the counters, read after end()."""
        whole = self.hi - self.c0 + sum(v for n, v in hist.items() if n.startswith("B_") and n != "B_IDLE")
        return dict(C_load=self.load_clocks, C_start_to_end=whole, C_host_gaps=self.gaps, C_picture=whole - self.gaps, C_sum=self.load_clocks + whole - self.gaps,
                    C_tail=self.hi - self.since, C_slack=self.slack, C_frozen=int(self.frozen))


async def count_on(ax, steps):
    """PictureClocks' accesses on a tb/axil.py master."""
    v = None
    try:
        while True:
            op = steps.send(v)
            v = await ax.read(op[1]) if op[0] == "r" else await ax.write(op[1], op[2])
    except StopIteration:
        pass


class HostError(Exception):
    pass


def features(version, size, feat, geom):
    """What VERSION, FEAT_SIZE and FEAT say, checked against the geometry CFG gave; {} for an image without them (they read 0)."""
    if not version:
        return {}
    if version >> 16 != VERSION_MAJOR:
        raise HostError(f"VERSION reads 0x{version:08x}: this driver is for major version {VERSION_MAJOR}")
    f = dict(version=(version >> 16, version & 0xFFFF), max_width=size & 0xFFFF, max_height=size >> 16, depths=[b for i, b in enumerate((8, 10, 12)) if feat >> 8 + i & 1],
             formats=[n for i, n in ((11, "4:2:2/4:4:4"), (12, "4:2:0"), (13, "mono")) if feat >> i & 1], film_grain=bool(feat >> 14 & 1), cache_kb=feat >> 24)
    says = (f["max_width"], f["max_height"], feat & 15, feat >> 4 & 15, bool(feat >> 16 & 1), bool(feat >> 20 & 1))
    cfg = (1 << geom["fbx"], 1 << geom["fby"], geom["te"], geom["tpe"], geom["pk10"], geom["sb128"])
    if says != cfg:
        raise HostError(f"FEAT says {says}, CFG {cfg} (width, height, engines, columns an engine, packed references, 128 superblocks)")
    return f


class HostDecoder:
    """Drives one register file (regs.rd(addr) / regs.wr(addr, value), each one 32-bit bus transfer) through a
    frame the way tb/test_dec_host_inter.py does in simulation. Synchronous: meant for software on the PS."""
    def __init__(self, regs, poll_timeout=30.0, log=None, fast=None):
        """fast: an optional bulk backend (tools/host/hostlib.py over the C helper) with write_seq(addrs, vals)
        and poll(addr, mask, value, timeout) -> value or None; the protocol stays here, only the word moving goes there."""
        self.r = regs
        self.fast = fast
        self.poll_timeout = poll_timeout
        self.log = log or (lambda s: None)
        self.stats = dict(frames=0, tiles=0, bytes=0, pixels=0, writes=0, reads=0)
        self.recover = False                         # decode_frames_inter: a frame that fails is lost, the stream goes on (docs/damaged-streams.md)
        self.raw_planes = False                      # yield pictures as raw rows (unpack_dma raw=True): the board / card hosts set it
        self._def_seq = {}                      # base_q_idx -> the CDF default rows as a write sequence

    # -- primitives (TS_REG_LOG=<file>: every register write and read as "w addr value" / "r addr value" lines, so a
    # simulation twin and a board run of the same stream can be diffed; the bulk backend's traffic is not logged)
    write_only = False                           # CFG bit 23, set by identify()
    _reg_log = open(os.environ["TS_REG_LOG"], "w") if os.environ.get("TS_REG_LOG") else None

    def wr(self, a, v):
        self.r.wr(a, v)
        self.stats["writes"] += 1
        if self._reg_log: self._reg_log.write(f"w {a:03x} {v & 0xFFFFFFFF:08x}\n")

    def readable(self, a):
        """In a WRITE_ONLY build (CFG bit 23, the chip) the registers only the decoder's parts use read 0: a read of one is a mistake here."""
        if self.write_only and (0x080 <= a < 0x180 or 0x200 <= a < 0x320 or a in (R_LANE_ORDER, R_REF_SLOT, R_REF_CFG) or 0x060 <= a < 0x080):
            raise HostError(f"0x{a:03x} cannot be read back in this build (CFG bit 23)")

    def rd(self, a):
        self.readable(a)
        self.stats["reads"] += 1
        v = self.r.rd(a)
        if self._reg_log: self._reg_log.write(f"r {a:03x} {v & 0xFFFFFFFF:08x}\n")
        return v

    def write_wide(self, base, v, nwords):
        for i, w in enumerate(words(v, nwords)):
            self.wr(base + 4 * i, w)

    def write_refs(self, ph, store, fmt16):
        """The reference slot table and ref_frame_idx for an inter frame: store[slot] = dict(planes=[(base, stride), ...],
        upscaled_width, frame_height) describes the picture each slot holds (where the flush put it, docs/picture-memory.md)."""
        self.write_seq(ref_seq(ph, store, fmt16))

    def read_cdf_rows(self, rows=None):
        """The tile's working CDF store (the adapted rows after a tile; only between tiles): DEF_ADDR bit 31 reads a
        row back into DEF_DATA. rows: an iterable of row addresses (default all of them)."""
        out = {}
        for i in (range(M.ROWS) if rows is None else rows):
            self.wr(R_DEF_ADDR, i | (1 << 31))
            v = 0
            for k in range(8):
                v |= self.rd(R_DEF + 4 * k) << (32 * k)
            out[i] = v & ((1 << M.ROW_BITS) - 1)
        return out

    def frame_state_load(self, th, tag, seg=None, cdf_base=None, zero_seg=False, mf=None):
        """Stage B (docs/frame-state.md): the card loads the frame's segment map and / or CDF rows from a reference slot's
        areas and projects the motion field (rtl/fs_load.sv, rtl/mf_project.sv), before the frame's first tile. The frame
        header goes first: the loader and the projection engine take mi_rows / mi_cols from it."""
        seq = load_seq(th, seg=seg, cdf_base=cdf_base, zero_seg=zero_seg, mf=mf)
        self.write_seq(seq[:-1])
        self.count("load")
        self.write_seq(seq[-1:])                         # START_LOAD
        t_ld = time.monotonic()
        self.count("loaded")
        st = self.poll(R_FS_STATUS, FS_LD_DONE, FS_LD_DONE, f"{tag}: frame-state load")
        self.stats["ld_time"] = self.stats.get("ld_time", 0.0) + time.monotonic() - t_ld   # the host's wait on the loader group
        if st & FS_LD_ERR:
            raise HostError(f"{tag}: the frame-state loader reported a read error (FS_STATUS 0x{st:08x})")
        self.stats["ld_frames"] = self.stats.get("ld_frames", 0) + 1

    def frame_state_save(self, cdf_base, engine, tag):
        """Stage B: lane `engine`'s CDF rows (the context tile's, after its tile row) to cdf_base on the card."""
        t_sv = time.monotonic()
        self.write_seq(sv_regs(cdf_base, engine) + [(R_START, START_SAVE)])
        self.count("saving")
        st = self.poll(R_FS_STATUS, FS_SV_DONE, FS_SV_DONE, f"{tag}: CDF save")
        self.stats["sv_time"] = self.stats.get("sv_time", 0.0) + time.monotonic() - t_sv   # the host's wait on the CDF save (between tile rows)
        if st & FS_SV_ERR:
            raise HostError(f"{tag}: the CDF save reported a write error (FS_STATUS 0x{st:08x})")
        self.stats["sv_frames"] = self.stats.get("sv_frames", 0) + 1

    def frame_state_wait(self, tag):
        """The frame's last sideband row (motion field, segment ids) is on the card, and every write of it was answered well."""
        st = self.poll(R_FS_STATUS, FS_BUSY, 0, f"{tag}: frame-state sideband DMA idle")
        if st & FS_WR_ERR:
            raise HostError(f"{tag}: the frame-state sideband reported a write error (FS_STATUS 0x{st:08x})")

    def write_seq(self, pairs):
        """(address, value) pairs in order, or a prebuilt (addrs, vals) pair of arrays for the fast backend."""
        if self.fast is not None:
            if isinstance(pairs, tuple):
                self.fast.write_seq(*pairs)
                self.stats["writes"] += len(pairs[0])
            else:
                self.fast.write_seq([a for a, _ in pairs], [v for _, v in pairs])
                self.stats["writes"] += len(pairs)
        elif isinstance(pairs, tuple):
            for a, v in zip(*pairs):
                self.wr(a, v)
        else:
            for a, v in pairs:
                self.wr(a, v)

    def default_rows_seq(self, base_q_idx):
        """The CDF default rows of a base_q_idx as a write sequence (8 data words + the address write per row),
        computed once: the rows take 60 ms to generate and 11 k words to marshal."""
        seq = self._def_seq.get(base_q_idx)
        if seq is None:
            pairs = []
            for i, row in enumerate(M.default_rows(base_q_idx)):
                pairs += [(R_DEF + 4 * k, w) for k, w in enumerate(words(row, 8))]
                pairs.append((R_DEF_ADDR, i))
            addrs, vals = [a for a, _ in pairs], [v for _, v in pairs]
            seq = self._def_seq[base_q_idx] = self.fast.seq_arrays(addrs, vals) if self.fast is not None else (addrs, vals)
        return seq

    def poll(self, a, mask, value, what):
        self.readable(a)
        if self.fast is not None:
            v = self.fast.poll(a, mask, value, self.poll_timeout)
            self.stats["reads"] += 1
            if v is None:
                raise HostError(f"{what}: timeout after {self.poll_timeout}s (0x{a:03x} reads 0x{self.rd(a):08x})")
            return v
        t0 = time.monotonic()
        while True:
            v = self.rd(a)
            if (v & mask) == value:
                return v
            if time.monotonic() - t0 > self.poll_timeout:
                raise HostError(f"{what}: timeout after {self.poll_timeout}s (0x{a:03x} reads 0x{v:08x})")

    def identify(self):
        ident = self.rd(R_ID)
        if ident != ID_VALUE:
            raise HostError(f"ID register reads 0x{ident:08x}, expected 0x{ID_VALUE:08x}: no decoder at this address?")
        cfg = self.rd(R_CFG)
        if not cfg & CFG_TILE_RD:
            raise HostError(f"CFG reads 0x{cfg:08x}: this image takes its tile bytes through registers (batch 33 and older); drive it with the host software of its own commit")
        self.geom = dict(fbx=cfg >> 16 & 0x7F, fby=cfg >> 8 & 0xFF, lanes=cfg >> 4 & 0xF, uram=cfg & 1, sb128=bool(cfg >> 1 & 1),
                         te=max(1, cfg >> 24 & 0xF), tpe=(cfg >> 28 & 7) + 1, pk10=bool(cfg & CFG_PK10))
        self.write_only = bool(cfg & CFG_WRITE_ONLY)
        self.geom.update(features(self.rd(R_VERSION), self.rd(R_FEAT_SIZE), self.rd(R_FEAT), self.geom))
        self.wr(R_DMA_PLANE + 12, 0x00080008)        # a register for the picture's size until 2026-12-30; it reads 0 since, and the size is the header's
        if self.rd(R_DMA_PLANE + 12):
            raise HostError("this image takes the picture's size through a register of its own (SIZE, batch 37 and older); drive it with the host software of its own commit")
        global PK10_BUILD
        PK10_BUILD = self.geom["pk10"]               # the layout, the DMA / REF format bits and the read-back follow the build
        return self.geom

    def reset(self):
        self.wr(R_CTRL, CTRL_RST)
        for _ in range(RST_READS):      # each waited for: this is what holds the reset for RST_CLOCKS
            self.rd(R_CTRL)
        self.wr(R_CTRL, 0)
        # The reset does not stop the two engines that write to DRAM (rtl/dec_host.sv: the picture flush, the frame-state and
        # CDF writer). After a frame that was given up they may still run, and would write the next frame's rows into the old
        # buffer (docs/damaged-streams.md, AV1-21): nothing of the next frame is set up before both are idle.
        self.poll(R_DMA_STATUS, DMA_FLUSH_BUSY, 0, "reset: the picture flush of the frame before does not end (no answer on the write channel?)")
        self.poll(R_FS_STATUS, 1, 0, "reset: the frame-state writer of the frame before does not end (no answer on the write channel?)")
        # nor are the tiles' bytes of the frame before overwritten while the memory still reads them
        self.poll(R_STATUS, ST_TILE_OWED, 0, "reset: reads of the frame before's tile bytes are not answered (the read channel?)")

    # -- stages
    perf_tiles = None                                # a list: perf_note appends one record per tile (row); None = off

    def perf_note(self, tag, nbytes, t_start, last=True):
        """With perf_tiles set (decode.py --perf-tiles): the host's view of one tile row (seconds from the start to tile done) beside
        the card's own counters of that tile (PERF_SYN: cycles the syntax decoder waited for reconstruction; PERF_REC: cycles
        reconstruction had nothing queued, i.e. waited for syntax). Two register reads per tile row, after tile done: nothing in the timed part.
        last=False: another tile row of the frame follows. The filter chain works on while the host reads, and what it catches up
        reconstruction does not wait for in the next row: the pause shortens the frame's tile clocks. Reading all counters there
        moved whole clips by 2 %, with the host's speed of the day (K60-294); so only the engines' own clocks are read
        (pace_frame needs them after every row), the rest after the frame's last row. gap_s: the pause before this row, None for a frame's first."""
        if self.perf_tiles is None:
            return
        rec = {"tag": tag, "bytes": nbytes, "tile_s": time.monotonic() - t_start, "syn_stall": self.rd(R_PERF_SYN), "rec_idle": self.rd(R_PERF_REC),
               "gap_s": None if self._row_done is None else t_start - self._row_done}
        if self.perf_recon:                              # reconstruction's state histogram since the frame's reset
            if last and self.clocks is not None:
                rec["recon"] = None                      # read when the picture is through (count_end)
            else:
                rec["recon"] = self.read_recon_hist() if last else self.read_own()
                if not last and self.clocks is not None:
                    self.wr(R_PERF_SEL, 32)              # B_IDLE again; it is read next behind the next row's registers
        self.perf_tiles.append(rec)

    perf_recon = False
    clocks = None                                    # PictureClocks of the frame at work when the counters are wanted (perf_recon); a plain run makes none of its accesses

    def count(self, step):
        """One of PictureClocks' steps, on the frame at work."""
        if self.clocks is None:
            return
        steps, v, t0 = getattr(self.clocks, step)(), None, time.monotonic()
        try:
            while True:
                op = steps.send(v)
                v = self.rd(op[1]) if op[0] == "r" else self.wr(op[1], op[2])
                if time.monotonic() - t0 > self.poll_timeout:
                    return                                   # the usual wait behind it says what did not end
        except StopIteration:
            pass

    _row_done = None                                 # when the host saw the tile row before done; None before a frame's first
    _own_sels = None                                 # [(PERF_SEL, P_own name)] of this image, read once

    def read_own(self):
        """{P_own<e>: clocks} alone, four register accesses an engine; {} for an image without the pace counters."""
        if self._own_sels is None:
            self.wr(R_PERF_SEL, PACE_SEL)
            self.rd(R_PERF_VAL); self.rd(R_PERF_VAL)
            self._own_sels = [(i, n) for i, n in pace_sels(self.rd(R_PERF_VAL)) if n.startswith("P_own")]
        out = {}
        for i, n in self._own_sels:
            self.wr(R_PERF_SEL, i)
            self.rd(R_PERF_VAL); self.rd(R_PERF_VAL)
            out[n] = self.rd(R_PERF_VAL)
        return out

    def read_recon_hist(self):
        """{state name: clocks since the decoder's last reset} for both of reconstruction's FSMs (PERF_SEL / PERF_VAL).
        An image without the registers reads zeros; one without the pace counters gives no P_ names."""
        out = {}
        for base, names in ((0, RECON_RS), (32, RECON_BST)):
            for i, n in enumerate(names):
                self.wr(R_PERF_SEL, base + i)
                self.rd(R_PERF_VAL)                      # the registered read-out settles behind the select
                out[n] = self.rd(R_PERF_VAL)
        for i, n in RECON_WHY.items():
            self.wr(R_PERF_SEL, i)
            self.rd(R_PERF_VAL); self.rd(R_PERF_VAL)     # dec_top registers the read-out once more
            out[n] = self.rd(R_PERF_VAL)
        for i, n in enumerate(RECON_MC):
            self.wr(R_PERF_SEL, 64 + i)
            self.rd(R_PERF_VAL); self.rd(R_PERF_VAL)
            out[n] = self.rd(R_PERF_VAL)
        self.wr(R_PERF_SEL, PACE_SEL)
        self.rd(R_PERF_VAL); self.rd(R_PERF_VAL)
        for i, n in pace_sels(self.rd(R_PERF_VAL)):      # none on an image without the pace counters
            self.wr(R_PERF_SEL, i)
            self.rd(R_PERF_VAL); self.rd(R_PERF_VAL)
            out[n] = self.rd(R_PERF_VAL)
        return out

    def count_end(self):
        """The frame's last answer is in: its counters, with the whole picture's clocks."""
        if self.clocks is not None and hasattr(self.clocks, "hi"):
            hist = self.read_recon_hist()
            self.perf_tiles[-1]["recon"] = {**hist, **self.clocks.columns(hist)}

    def tile_row_seq(self, tiles, tag, dec=None):
        """(each tile's lane, the register writes of a tile row up to its start), for run_tile_row's `ready`: worked out before the frame
        starts, because packing the headers in Python between two rows is time the filter chain catches up in (perf_note)."""
        te, tpe = (getattr(self, "geom", {}).get(k, 1) for k in ("te", "tpe"))
        if len(tiles) > te * tpe:
            raise HostError(f"{tag}: {len(tiles)} tile columns on a {te}-engine build" + (f" of {tpe} columns an engine" if tpe > 1 else ""))
        th0 = tiles[0][0]
        spans = [s for _, s in tiles]
        seq = [(R_HDR + 4 * i, w) for i, w in enumerate(words(pack(HDR_FIELDS, hdr_vals(th0, dec, 0)), HDR_WORDS))]
        seq += [(R_RH + 4 * i, w) for i, w in enumerate(words(pack(REC_FIELDS, rec_vals(th0)), RH_WORDS))]
        seq += [(R_IH + 4 * i, w) for i, w in enumerate(words(pack(IHDR_FIELDS, ihdr_vals(th0)), IH_WORDS))]
        if len(tiles) == 1:                              # lane 0, the header's columns (TILE_ENG is 0 between rows)
            lanes = [0]
            seq += tile_regs(lanes, spans)
        else:
            lanes, lseq = tile_row_regs([(th.MiColStart, th.MiColEnd) for th, _ in tiles], spans, te, tpe)
            seq += lseq
        return lanes, seq

    def run_tile_row(self, tiles, tag, dec=None, rows=None, ready=None, last=True):
        """The tiles of one tile row ([(th, (address, bytes)), ...] in column order, their bytes in the card's memory) through TE engines
        at once (rtl/tile_engines.sv): the headers once (the row's rows), the lanes' columns, order and mask (lanes_of), each lane's address
        and length, the CDF rows (broadcast; rows=False: the card's loader wrote them), one start, tile done. The decoder reads the bytes
        itself (docs/tile-bytes.md). ready: this row's tile_row_seq; last: no tile row of the frame follows. Returns each tile's lane."""
        th0 = tiles[0][0]
        lanes, seq = ready or self.tile_row_seq(tiles, tag, dec)
        self.write_seq(seq)
        if rows is None:
            self.write_seq(self.default_rows_seq(th0.base_q_idx))
        elif rows is not False:
            pairs = []
            for i, row in enumerate(rows):
                pairs += [(R_DEF + 4 * k, w) for k, w in enumerate(words(row, 8))]
                pairs.append((R_DEF_ADDR, i))
            self.write_seq(pairs)
        self.count("resume")
        self.wr(R_START, START_TILE)
        t0 = time.monotonic()
        st = self.poll(R_STATUS, ST_TILE_DONE, ST_TILE_DONE, f"{tag}: tile done")
        t_done = time.monotonic()
        self.count("pause")
        nbytes = sum(n for _, (_, n) in tiles)
        self.perf_note(tag, nbytes, t0, last)
        self._row_done = t_done
        if len(tiles) > 1:
            self.wr(R_TILE_ENG, 0)
        if st & ST_UNSUP:
            raise HostError(f"{tag}: {self.error_text()}")
        self.stats["tiles"] += len(tiles)
        self.stats["bytes"] += nbytes
        return lanes

    # -- a whole stream
    @staticmethod
    def window_ok(hdr, n_tile_cols=1, fbx=None, fby=None, sb128=False, te=1, tpe=1):
        """Whether a window build takes the frame: 8 or 10 bits, sb64, 4:2:0 or mono, at most TE x TPE tile columns, and (when
        the image's geometry is known: identify()) a picture no wider than 1 << FBX and no taller than 1 << FBY; sb128 builds (CFG bit 1) take 128x128 superblocks."""
        return hdr.BitDepth in (8, 10) and (sb128 or not hdr.use_128x128_superblock) and (hdr.NumPlanes == 1 or (hdr.subsampling_x and hdr.subsampling_y)) \
            and n_tile_cols <= max(1, te * tpe) \
            and (fbx is None or hdr.UpscaledWidth <= (1 << fbx)) and (fby is None or hdr.FrameHeight <= (1 << fby))

    def frame_pipe_start(self, hdr, n_tile_cols):
        """A frame under the decoder's sequencer: the in-loop filters trail the tile decoder by superblock rows under the decoder's
        frame sequencer, which needs the filter headers and the tile-column count before the tiles."""
        self.write_wide(R_LH, pack(LF_FIELDS, lf_vals(hdr)), LH_WORDS)
        if cdef_on(hdr):
            self.write_wide(R_CH, pack(CDEF_FIELDS, cdef_vals(hdr)), CH_WORDS)
        self.wr(R_CTRL, CTRL_PIPE | (n_tile_cols << 16))
        self.count("start")
        self.wr(R_START, START_FRAME)
        self.count("started")

    def error_text(self):
        """ERR in words."""
        v = self.rd(R_ERR)
        return "; ".join(t for b, t in ERR_NAMES.items() if v >> b & 1) or "the decoder reports an error (STATUS bit 2)"

    def error_check(self, tag):
        """At a frame's end, its rows written: any cause in ERR loses the frame."""
        if self.rd(R_ERR):
            raise HostError(f"{tag}: {self.error_text()}")

    def frame_pipe_finish(self, tag):
        self.poll(R_STATUS, ST_FRAME_DONE, ST_FRAME_DONE, f"{tag}: pipelined frame done")
        self.wr(R_CTRL, 0)

    def flush_wait(self, tag):
        """Window builds: after frame_done, until every released row has been written to DDR; a write error on any
        of the frame's flushes (DMA_STATUS bit 2, sticky until the next frame start) is an error here."""
        self.poll(R_DMA_STATUS, DMA_FLUSH_BUSY, 0, f"{tag}: row flush")
        st = self.rd(R_DMA_STATUS)
        if st & DMA_ERR:
            raise HostError(f"{tag}: a row flush reported a write error (DMA_STATUS 0x{st:08x})")

    def decode_frames_inter(self, dec, dma, name="stream", pool=8, want_planes=True):
        """Inter streams on a RING build (docs/picture-memory.md step A; tb/test_dec_host_inter.py is the simulation
        twin): every frame pipelined under the sequencer with CDEF / super-res / LR, flushed into one of `pool`
        frame buffers carved from dma = (base, size, read(offset, n), write(offset, bytes)); the references of later frames are those
        flushed pictures (the slot table points at them). No model on the host: the frame-to-frame state stays on the
        card (docs/frame-state.md). The card writes each frame's MV words and segment ids next to its picture, saves the
        context tile's CDF rows beside them, loads the next frame's segment map and CDF rows from the primary slot's
        areas and projects the motion field (rtl/fs_load.sv, rtl/mf_project.sv); the host keeps the slot table and
        where each slot's areas are. Every frame must fit the image. Yields (fi, hdr, planes, timings); planes is the
        flushed picture (None with want_planes=False). With self.recover a frame that fails (every wait has the limit
        poll_timeout) is yielded without planes and with timings = dict(error=why), and the stream goes on.
        A frame that starts from the default CDFs gets them from the loader too: the top of the region holds one CDF
        area per default class, written through `write` the first time a clip needs it. (Until 2026-11-30 the host
        wrote the defaults through the register file: 13,509 writes, 12 ms of every key frame on the card, K60-131.)
        (Until 2026-11-19 two older ways existed: the host's model decoding alongside and writing the segment map and
        the motion field through registers, and the state read back from the card and written again. Both wrote the
        whole motion field, which the band store cannot take: docs/motion-field-band.md.)"""
        import seq_model as sm
        base, size, read, write = dma
        # the top of the region: the default-rows areas, then the tiles' bytes of one frame, room for the largest of the stream
        tile_room = max((sum(len(dec.tiles[ti][1]) for ti in idx) for idx in dec.frames), default=0)
        tile_off = (size - tile_room) & ~0xFFF
        def_off = tile_off - M.DEFAULT_CLASSES * DEF_AREA_BYTES
        def_at = {}                                      # default class -> its area's address, once written
        stride = (def_off // pool) & ~0xFFF
        seq = sm.CardSequenceState()
        store = {}                                       # slot -> dict(upscaled_width, frame_height, mem=[(base, stride)...])

        def one_frame(fi, tag, ph, tile_idx):
            if not ph.FrameIsIntra:
                missing = [s_ for s_ in ph.ref_frame_idx if s_ not in store]
                if missing:
                    raise HostError(f"{tag}: reference slot {missing[0]} holds no picture")
            ld = seq.start_frame_load(ph)                # the slot areas the card loads from
            hdr0 = dec.tiles[tile_idx[0]][0]
            cdf_ld = ld["cdf"]
            from_defaults = cdf_ld is None or isinstance(cdf_ld, tuple)
            if from_defaults:                            # no primary slot, or a slot that kept its frame's starting defaults
                q = hdr0.base_q_idx if cdf_ld is None else cdf_ld[1]
                k = M.default_class(q)
                if k not in def_at:
                    write(def_off + k * DEF_AREA_BYTES, fs_pack_cdf(M.default_rows(q)))
                    def_at[k] = base + def_off + k * DEF_AREA_BYTES
                cdf_ld = def_at[k]
            mf_tab = mf_table(ph, seq.slots, lambda sl: getattr(sl, "areas", {}).get("mv"), lambda a, b: sm.SequenceState.relative_dist(ph, a, b))
            n_tile_cols = len({dec.tiles[ti][0].MiColStart for ti in tile_idx})
            if hdr0.BitDepth not in (8, 10):
                raise HostError(f"{tag}: {hdr0.BitDepth}-bit video is not supported (8 and 10 are)")
            # the twin (tb/test_dec_host_inter.py) lets the model stand in for a frame the build cannot take; here there is no model
            if not self.window_ok(hdr0, n_tile_cols, **{k: v for k, v in getattr(self, "geom", {}).items() if k in ("fbx", "fby", "sb128", "te", "tpe")}):
                raise HostError(f"{tag}: outside the image's limits (sb128 / non-4:2:0 / tile columns / intrabc / wider than 1 << FBX or taller than 1 << FBY)")
            t = {}
            self.clocks = PictureClocks() if self.perf_recon and self.perf_tiles is not None else None
            t0 = time.monotonic()
            # the flush target: a frame buffer no live reference slot holds a picture or state areas in; a picture
            # still being read back (overlap_read) keeps its buffer until the read is done
            self.pending_reads = [(t_, f_) for t_, f_ in getattr(self, "pending_reads", []) if not f_.done()]
            target = pool_target(base, stride, pool, store, [getattr(s_, "areas", None) for s_ in seq.slots]
                                 + [{"rd": t_} for t_, f_ in self.pending_reads], tag)
            dseq, layout, total = dma_regs(hdr0, target, not hdr0.allow_intrabc)   # an intrabc frame flushes its whole decoded (MI) area: its own copy source
            self.last_target = target                    # where this frame's picture lands (tools/host/decode.py --show)
            if total > stride:
                raise HostError(f"{tag}: a {total}-byte picture does not fit a {stride}-byte frame buffer (pool {pool} in {size} bytes)")
            self.reset()
            if not ph.FrameIsIntra:
                self.write_seq(ref_seq(ph, {s_: dict(planes=e["mem"], upscaled_width=e["upscaled_width"], frame_height=e["frame_height"])
                                           for s_, e in store.items()}, hdr0.BitDepth > 8, pk10=packed(hdr0)))
            # the frame-state sideband areas follow the picture in the same frame buffer
            fs_seq, fsL = fs_regs(hdr0, target + ((total + 4095) & ~4095))
            if (fsL["mv_base"] - target) + fsL["total"] > stride:
                raise HostError(f"{tag}: picture + frame state ({total} + {fsL['total']} bytes) do not fit a {stride}-byte frame buffer")
            dseq = dseq + fs_seq
            # the card loads the segment map (or zeroes it) and the CDF rows; the motion field is projected band by band behind
            self.frame_state_load(hdr0, tag, seg=ld["seg"], cdf_base=cdf_ld,
                                  zero_seg=(ld["seg"] is None and not ph.FrameIsIntra), mf=mf_tab)
            self.write_seq([(a, (v | DMA_CFG_AUTO) if a == R_DMA_CFG else v) for a, v in dseq])
            # the frame's tile bytes in one piece; the reset has waited for the last read of the ones before
            spans, at = [], base + tile_off
            for ti in tile_idx:
                spans.append((at, len(dec.tiles[ti][1]))); at += spans[-1][1]
            t_wr = time.monotonic()
            write(tile_off, b"".join(dec.tiles[ti][1] for ti in tile_idx))
            t["tile_write"] = time.monotonic() - t_wr
            self.stats["tw_time"] = self.stats.get("tw_time", 0.0) + t["tile_write"]
            # every tile row's registers before the first one starts: (tiles, their ids, tag, tile_row_seq)
            tile_rows = []
            for k, ti in enumerate(tile_idx):
                th = dec.tiles[ti][0]
                if not tile_rows or th.MiRowStart != tile_rows[-1][0][0][0].MiRowStart:
                    tile_rows.append(([], []))
                tile_rows[-1][0].append((th, spans[k])); tile_rows[-1][1].append(k)
            tile_rows = [(row, ks, tag_, self.tile_row_seq(row, tag_)) for row, ks in tile_rows
                         for tag_ in [f"{tag} tile row {row[0][0].MiRowStart}"]]
            self._row_done = None
            self.frame_pipe_start(hdr0, n_tile_cols)
            t["setup"] = time.monotonic() - t0
            t0 = time.monotonic()
            dis = getattr(ph, "disable_frame_end_update_cdf", 0)

            def run_row(row, row_k, tag_, ready, last):
                """The tiles of a tile row go to the engines together (run_tile_row). After the
                context tile's row the card saves that tile's lane's CDF rows (unless the frame-end update is disabled,
                when the slot keeps the rows the frame started with)."""
                lanes = self.run_tile_row(row, tag_, dec=None, rows=False, ready=ready, last=last)   # the loader wrote the rows
                if ph.context_update_tile_id in row_k and not dis:
                    if not last:                         # the next row waits for the save: its clocks are the picture's
                        self.count("resume")
                    self.frame_state_save(fsL["cdf_base"], lanes[row_k.index(ph.context_update_tile_id)], tag)
                    if not last:
                        self.count("pause")
            for k, r in enumerate(tile_rows):
                run_row(*r, last=k == len(tile_rows) - 1)
            t["tiles"] = time.monotonic() - t0
            t0 = time.monotonic()
            self.count("end")
            self.frame_pipe_finish(tag)
            t["finish"] = time.monotonic() - t0                  # the trailing filter rows after the last tile
            self.flush_wait(tag)
            self.error_check(tag)
            self.count_end()
            t["filters"] = time.monotonic() - t0                     # finish + the DDR flush of the released rows
            t0 = time.monotonic()
            if want_planes and getattr(self, "overlap_read", False):
                # the read-back runs in a thread (pread releases the GIL) while the card decodes the next frame; the caller
                # gets a Future and resolves it a frame later (tools/host/decode.py --overlap)
                if not hasattr(self, "_rd_pool"):
                    from concurrent.futures import ThreadPoolExecutor
                    self._rd_pool = ThreadPoolExecutor(max_workers=1)
                _hdr, _tgt, _tot, _lay = hdr0, target, total, layout
                planes = self._rd_pool.submit(lambda: unpack_dma(_hdr, read(_tgt - base, _tot), _lay, raw=self.raw_planes))
                self.pending_reads.append((target, planes))
            else:
                planes = unpack_dma(hdr0, read(target - base, total), layout, raw=self.raw_planes) if want_planes else None
            self.stats["pixels"] += sum(W * H for _, _, W, H in layout)
            t["read"] = time.monotonic() - t0
            # the state stays on the card; the slot table records where (7.20's rules: a frame that kept the previous
            # segment map verbatim or disabled the frame-end CDF update passes its primary slot's area on)
            t_fs = time.monotonic()
            self.frame_state_wait(tag)
            verbatim = getattr(ph, "segmentation_enabled", 0) and not getattr(ph, "segmentation_update_map", 1)
            prim = ld["prim"]
            # a map kept verbatim is the primary slot's only when that slot's frame has this frame's dimensions
            # (ld["seg"] carries that check); otherwise the card wrote the zero map into this frame's own area
            seg_a = prim["seg"] if (verbatim and prim and ld["seg"] is not None) else (fsL["seg_base"], fsL["seg_rowb"])
            cdf_a = ((prim["cdf"] if prim else ("defaults", hdr0.base_q_idx)) if dis else fsL["cdf_base"])
            seq.end_frame_load(ph, dict(seg=seg_a, cdf=cdf_a, mv=(fsL["mv_base"], fsL["mv_rowb"])))
            t["state"] = time.monotonic() - t_fs
            t["fsb"] = dict(fsL, seg=("loaded" if ld["seg"] else "zeroed" if not ph.FrameIsIntra else "none"),
                            cdf=("defaults (loaded from the card's default area)" if from_defaults else "loaded"), mf_srcs=(len(mf_tab["src"]) if mf_tab else None), saved=not dis)
            if mf_tab:
                self.stats["mf_srcs"] = self.stats.get("mf_srcs", 0) + len(mf_tab["src"])
            entry = dict(upscaled_width=ph.UpscaledWidth, frame_height=ph.FrameHeight, mem=[(b, st) for b, st, _, _ in layout])
            for i in range(8):
                if (ph.refresh_frame_flags >> i) & 1:
                    store[i] = entry
            self.stats["frames"] += 1
            return fi, hdr0, planes, t

        hdr_iter = iter(dec.frame_headers)
        for fi, tile_idx in enumerate(dec.frames):
            tag = f"{name} frame {fi}"
            ph = None
            for ph in hdr_iter:
                if ph.show_existing_frame:
                    seq.show_existing(ph)
                    if ph.frame_type == 0:
                        e = store.get(ph.frame_to_show_map_idx)          # None: that frame was lost, and now every slot is
                        store = {i: e for i in range(8)} if e else {}
                    continue
                break
            if ph is None or ph.show_existing_frame:
                raise HostError(f"{tag}: no parsed frame header")
            try:
                item = one_frame(fi, tag, ph, tile_idx)
            except HostError as e:
                if not self.recover:
                    raise
                # The frame is lost. The reset ends what still runs; if it fails too, the decoder is gone and that error goes
                # up. The slots the frame would have refreshed hold nothing, so the frames that need them are lost by name.
                self.reset()
                for i in range(8):
                    if (ph.refresh_frame_flags >> i) & 1:
                        store.pop(i, None)
                        seq.slots[i] = sm.Slot()
                item = fi, dec.tiles[tile_idx[0]][0], None, dict(error=str(e))
            yield item


def mf_ent(mv, den):
    """mf_ent_t (rtl/syn_pkg.sv): the saved vector and its reference distance; den 0: no vector."""
    return ((mv[0] & 0x1FFF) << 18) | ((mv[1] & 0x1FFF) << 5) | den if den else 0


def mf_dst_word(dst):
    """refToDst[1..7], signed 8 bits each (MF_DST)."""
    return sum((max(-128, min(127, d)) & 0xFF) << (8 * i) for i, d in enumerate(dst))
