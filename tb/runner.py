"""cocotb 2.x runner: python tb/runner.py [top] [test_module]  (defaults: smoke / test_smoke)
Exits 0 only when at least one test ran and none failed.
Set WAVES=1 to record an FST trace in the build dir (slow and large for long replays); WAVE_FMT=vcd for a VCD; WAVE_DEPTH=1 traces only the top's ports (small, fast).
TS_BUILD_ONLY=1 builds and exits; TS_TEST_DIR=<dir> runs the test there instead of the build dir, so several
runs can share one build (keep it two levels below the repo, like build/<x>/, for the relative paths)."""
import json, os, re, subprocess, sys
from pathlib import Path
from xml.etree import ElementTree
import cocotb_tools.runner
from cocotb_tools.runner import get_runner

ROOT = Path(__file__).resolve().parent.parent
# The repo's own Verilator (toolchain/oss-cad-suite: 5.055 on atium since 2026-12-21, 5.053 on sexica) ahead of a system
# one: the Pi's apt 5.032
# miscompares pixels from the second 32-row band on (2026-10-19: "seed 1 mono" failed on every commit back to the
# pre-inter main under 5.032 and was identical under 5.053; the 2026-10-18 dec_host "row 32+" failure was the same)
_tc = ROOT / "toolchain" / "oss-cad-suite" / "bin"
if (_tc / "verilator").exists():
    os.environ["PATH"] = str(_tc) + os.pathsep + os.environ.get("PATH", "")
# An older one is refused (AV1-21): 5.032 (Debian's package) gives wrong samples without a word. The smallest case is the first
# block of `python tb/runner.py ipred` (8x4, 126 degrees: 20 of 32 samples wrong; right with -fno-reorder, and with 5.053).
# 5.053 is the oldest version seen right on the whole decoder. TS_ANY_VERILATOR=1 goes on with another, to test that one.
VERILATOR_MIN = (5, 53)
try:
    _v = subprocess.run(["verilator", "--version"], capture_output=True, text=True).stdout
except FileNotFoundError:
    _v = ""
_m = re.match(r"Verilator (\d+)\.(\d+)", _v)
if (not _m or (int(_m[1]), int(_m[2])) < VERILATOR_MIN) and os.environ.get("TS_ANY_VERILATOR") != "1":
    sys.exit(f"tb/runner.py: this needs Verilator {VERILATOR_MIN[0]}.{VERILATOR_MIN[1]:03d} or newer, the one on the PATH is "
             f"{_v.strip() or 'missing'}. Older ones simulate this decoder wrongly (5.032: wrong pixels, no error). ./bootstrap.sh "
             "fetches the OSS CAD Suite with a good one into toolchain/. TS_ANY_VERILATOR=1 runs it all the same.")
top = sys.argv[1] if len(sys.argv) > 1 else "smoke"
mod = sys.argv[2] if len(sys.argv) > 2 else f"test_{top}"
waves = os.environ.get("WAVES", "0") == "1"
waves_fmt = os.environ.get("WAVE_FMT", "fst")      # fst, or vcd (needs neither lz4 nor a working FST writer)
sys.path.insert(0, str(ROOT / "tb"))
r = get_runner("verilator")
# TS_MAKE_JOBS=n: compilers at a time in this build (cocotb's runner: 4). tools/nightly.sh sets 1, so that a build is one
# process at work like a simulation, and the nightly never runs more than NIGHTLY_PAR (WF-104)
if os.environ.get("TS_MAKE_JOBS"):
    assert hasattr(cocotb_tools.runner, "MAX_PARALLEL_BUILD_JOBS"), "TS_MAKE_JOBS: this cocotb has no MAX_PARALLEL_BUILD_JOBS"
    cocotb_tools.runner.MAX_PARALLEL_BUILD_JOBS = int(os.environ["TS_MAKE_JOBS"])
EXTRA = {"ipred": ["ipred_sel.sv"], "fc_lfifo": [], "sr_stream": ["cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "syn_pkg.sv"], "fc_out": ["fc_lfifo.sv"], "fc_rstore": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv"], "fc_top_tb_top": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv", "cdef_pkg.sv", "lr_pkg.sv", "mi_store.sv", "sram_1r1w.sv", "lf_cbuf.sv", "lf_filt.sv", "lf_edge.sv", "lf_feed.sv", "lf_stream.sv", "cdef_dir.sv", "cdef_str.sv", "cdef_row.sv", "cdef_stream.sv", "lr_wiener_pkg.sv", "lr_wiener_h.sv", "lr_wiener_v.sv", "lr_sgr_ab.sv", "lr_sgr_f.sv", "lr_sgr_eng.sv", "lr_stream.sv", "lr_bconv.sv", "lr_bstore.sv", "sr_stream.sv", "fc_lfifo.sv", "fc_plane.sv", "fc_top.sv"], "fc_plane_tb_top": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv", "cdef_pkg.sv", "lr_pkg.sv", "mi_store.sv", "sram_1r1w.sv", "lf_cbuf.sv", "lf_filt.sv", "lf_edge.sv", "lf_feed.sv", "lf_stream.sv", "cdef_dir.sv", "cdef_str.sv", "cdef_row.sv", "cdef_stream.sv", "lr_wiener_pkg.sv", "lr_wiener_h.sv", "lr_wiener_v.sv", "lr_sgr_ab.sv", "lr_sgr_f.sv", "lr_sgr_eng.sv", "lr_stream.sv", "lr_bconv.sv", "lr_bstore.sv", "sr_stream.sv", "fc_lfifo.sv", "fc_plane.sv"], "lr_sgr_ab": ["lr_pkg.sv"], "lr_bstore": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv"], "lr_stage_tb_top": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv", "lr_pkg.sv", "lr_wiener_pkg.sv", "lr_wiener_h.sv", "lr_wiener_v.sv", "lr_sgr_ab.sv", "lr_sgr_f.sv", "lr_sgr_eng.sv", "lr_stream.sv", "lr_bconv.sv", "lr_bstore.sv"], "lr_stream": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv", "lr_pkg.sv", "lr_wiener_pkg.sv", "lr_wiener_h.sv", "lr_wiener_v.sv", "lr_sgr_ab.sv", "lr_sgr_f.sv", "lr_sgr_eng.sv"], "lr_wiener_tb_top": ["lr_wiener_pkg.sv", "lr_wiener_h.sv", "lr_wiener_v.sv"], "cdef_stream": ["cdef_pkg.sv", "blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv", "sram_1r1w.sv", "lf_cbuf.sv", "cdef_dir.sv", "cdef_str.sv", "cdef_row.sv"], "cdef_row": ["cdef_pkg.sv"], "cdef_dir": ["cdef_pkg.sv"], "cdef_str": ["cdef_pkg.sv", "blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv"], "lf_stream": ["sram_1r1w.sv", "lf_cbuf.sv", "lf_filt.sv"], "lf_stage_tb_top": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv", "mi_store.sv", "sram_1r1w.sv", "lf_cbuf.sv", "lf_filt.sv", "lf_edge.sv", "lf_feed.sv", "lf_stream.sv"], "lf_edge": ["blk_tables_pkg.sv", "tx_tables_pkg.sv", "cdf_map_pkg.sv", "syn_pkg.sv"], "itx_lvl": ["itx_pair.sv"], "itx_unr": [], "cfl": ["sram_1r1w.sv"], "mc_filt": ["mc_tables_pkg.sv"], "mc_lane": ["mc_tables_pkg.sv", "mc_filt.sv", "ref_fetch.sv"], "warp_setup": ["mc_tables_pkg.sv"], "ref_fetch": [], "frame_mem_uram": [], "itx2d": ["itx_pair.sv", "itx_lvl.sv", "itx_unr.sv", "itx_row.sv"],
         "coef_top": ["cdf_map_pkg.sv", "tx_tables_pkg.sv", "scan_rom.sv", "cdf_rows.sv", "cdf_def.sv", "cdf_store.sv", "msac.sv", "sym_seq.sv", "sram_1r1w.sv", "coef_rd.sv"],
         "tile_syntax": ["cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "syn_pkg.sv", "scan_rom.sv", "cdf_rows.sv", "cdf_store.sv", "cdf_pick.sv", "msac.sv",
                         "sym_seq.sv", "coef_rd.sv", "blk_ctx.sv", "pal_ctx.sv", "pal_syntax.sv", "sram_1r1w.sv", "mv_mem.sv", "mf_band.sv", "seg_band.sv", "mv_stack.sv", "ibc_valid.sv", "blk_syntax.sv", "lr_syntax.sv"],
         "dec_top": ["cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "q_tables_pkg.sv", "syn_pkg.sv", "sb_marker.sv", "scan_rom.sv", "cdf_rows.sv", "cdf_def.sv", "cdf_store.sv", "cdf_pick.sv", "cdf_gather.sv", "msac.sv",
                     "sym_seq.sv", "coef_rd.sv", "blk_ctx.sv", "pal_ctx.sv", "pal_syntax.sv", "sram_1r1w.sv", "mv_mem.sv", "mf_band.sv", "seg_band.sv", "mv_stack.sv", "ibc_valid.sv", "blk_syntax.sv", "lr_syntax.sv", "tile_syntax.sv",
                     "itx_pair.sv", "itx_lvl.sv", "itx_unr.sv", "itx_row.sv", "itx2d.sv", "ipred_sel.sv", "ipred.sv", "cfl.sv", "qm_rom.sv", "mc_tables_pkg.sv", "mc_filt.sv", "ibc_here.sv", "ibc_fetch.sv", "ref_fetch.sv", "rf_axi_mux.sv", "mc_lane.sv", "warp_setup.sv", "warp_strip.sv", "frame_mem.sv", "frame_mem_w.sv", "edge_line.sv", "frame_mem_uram.sv", "recon_top.sv",
                     "cdef_pkg.sv", "lr_pkg.sv", "mi_store.sv", "frame_state_w.sv", "fs_load.sv", "mf_project.sv", "ev_store.sv", "pace_cnt.sv", "rec_fifo.sv", "tile_engines.sv",
                     # the streaming filter chain
                     "lf_cbuf.sv", "lf_filt.sv", "lf_edge.sv", "lf_feed.sv", "lf_stream.sv", "cdef_dir.sv", "cdef_str.sv", "cdef_row.sv", "cdef_stream.sv",
                     "lr_wiener_pkg.sv", "lr_wiener_h.sv", "lr_wiener_v.sv", "lr_sgr_ab.sv", "lr_sgr_f.sv", "lr_sgr_eng.sv", "lr_stream.sv", "lr_bconv.sv", "lr_bstore.sv",
                     "sr_stream.sv", "fc_lfifo.sv", "fc_plane.sv", "fc_top.sv", "fc_rstore.sv", "fc_out.sv"],
         "frame_state_w": ["cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "syn_pkg.sv"],
         "reg_tap": ["blk_tables_pkg.sv", "syn_pkg.sv", "reg_bus_pkg.sv"],
         "ev_store": ["blk_tables_pkg.sv", "syn_pkg.sv", "sram_1r1w.sv"],
         "axi_rd_guard": [], "rf_axi_mux": [], "pic_flush": [], "tile_fetch": ["sram_1r1w.sv"],
         "mf_band": ["blk_tables_pkg.sv", "syn_pkg.sv"],
         "cdf_store": ["cdf_map_pkg.sv", "cdf_rows.sv"], "cdf_wires_tb_top": ["cdf_map_pkg.sv", "cdf_rows.sv", "cdf_def.sv", "cdf_store.sv", "cdf_gather.sv", "cdf_pick.sv", "cdf_save.sv"], "ibc_here": ["cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "syn_pkg.sv"],
         "ibc_valid": ["cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "syn_pkg.sv"],
         "mv_mem": ["blk_tables_pkg.sv", "syn_pkg.sv", "sram_1r1w.sv"], "mv_stack_tb": ["blk_tables_pkg.sv", "syn_pkg.sv", "sram_1r1w.sv", "mv_mem.sv", "mf_band.sv", "mv_stack.sv"]}
EXTRA["dec_host"] = EXTRA["dec_top"] + ["cdf_save.sv", "dec_top.sv", "axi_rd_guard.sv", "ref_cache.sv", "pic_flush.sv", "tile_fetch.sv"]          # the AXI-Lite host interface around the decoder
sources = [ROOT / "rtl" / f for f in ["px_pkg.sv"] + EXTRA.get(top, [])] + [ROOT / "rtl" / f"{top}.sv"]
# frame-buffer / per-4x4 state capacity for the frame-level tops (dec_top, *_tb_top): FBX/FBY = log2 pixels,
# ML2 = log2 4x4 units (FBX-2 / FBY-2 covers the same picture). Defaults fit 1024x512; Argon needs more.
params = {}
# the simulation frame memory under its unit fuzz (test_frame_mem_uram): two readers, four writers
if top == "frame_mem":
    params["NRD"] = 2; params["NWR"] = 4
if top in ("dec_top", "dec_host") and os.environ.get("FBX"):
    params = {"FBX": int(os.environ["FBX"]), "FBY": int(os.environ.get("FBY", os.environ["FBX"]))}
# tile_syntax alone: FBX/FBY size its motion-info memory and the inter bands like dec_top does for a frame of that size
# mv_mem alone (test_mv_mem): line stores of 128 columns unless MVM_ML2C says otherwise
if top == "mv_mem":
    params = {"ML2C": int(os.environ.get("MVM_ML2C", "7"))}
if top == "tile_syntax":
    if os.environ.get("FBX"):
        fbx, fby = int(os.environ["FBX"]), int(os.environ.get("FBY", os.environ["FBX"]))
        params = {"ML2C": fbx - 2, "MFL2R": fby - 3, "MFL2C": fbx - 3, "SPL2R": fby - 2, "SPL2W": fbx - 6}
    else:
        # whole-frame bands for any Argon frame (up to 8192 x 8192): the RTL defaults are board-sized (2026-10-19:
        # test10147, 4352 px tall, aliased its previous segmentation map in a 512-row band)
        params = {"MFL2R": 10, "MFL2C": 10, "SPL2R": 11, "SPL2W": 7}
# TPE=2: a tile engine that can take two tiles of a tile row in turn (docs/eight-columns.md, K60-179); dec_top, dec_host: TE x TPE lanes
if top in ("tile_syntax", "dec_top", "dec_host") and os.environ.get("TPE"):
    params["TPE"] = int(os.environ["TPE"])
# ITX_LANES=2 builds the K26 configuration (two transform engines); vectors for a 2-lane netlist replay must be
# recorded from this build, since the lane count changes the cycle cadence (2026-10-12: a 4-lane recording
# replayed against the 2-lane netlist mismatched from the first transform block on).
if top in ("dec_top", "dec_host", "recon_top") and os.environ.get("ITX_LANES"):
    params["ITX_LANES"] = int(os.environ["ITX_LANES"])
# FRAME_URAM=1 builds dec_top with the on-chip UltraRAM memory of the final picture (fb2)
if top in ("dec_top", "dec_host") and os.environ.get("FRAME_URAM"):
    params["FRAME_URAM"] = int(os.environ["FRAME_URAM"])
# TILE_BUFW=N: how far dec_host reads a tile's bytes ahead, in 8-byte words a lane (16 or more; 32 by default)
if top == "dec_host" and os.environ.get("TILE_BUFW"):
    params["TILE_BUFW"] = int(os.environ["TILE_BUFW"])
# FRAME_WIN=N, not 0 (with FRAME_URAM=1): a window build, superblock rows flushed to DDR as they are final (docs/picture-memory.md)
if top in ("dec_top", "dec_host") and os.environ.get("FRAME_WIN"):
    params["FRAME_WIN"] = int(os.environ["FRAME_WIN"])
# TE=N: N tile engines (the tile columns of a tile row decoded at once, rtl/tile_engines.sv)
if top in ("dec_top", "dec_host") and os.environ.get("TE"):
    params["TE"] = int(os.environ["TE"])
if top in ("lf_filt", "lf_stream") and os.environ.get("LF_CHROMA_ONLY") == "1":   # the chroma-only build of the deblock filter / stage
    params["LUMA"] = 0
if top == "lr_wiener_tb_top" and os.environ.get("LW_N"):       # lanes of the Wiener line modules
    params["N"] = int(os.environ["LW_N"])
if top == "lr_wiener_tb_top" and os.environ.get("LW_CHROMA") == "1":   # the chroma planes' build: no outermost tap
    params["LUMA"] = 0
if top in ("lr_stream", "lr_stage_tb_top"):                       # the restoration stage: LR_CHROMA=1 the 4:2:0 chroma build, =2 chroma with any segment, LR_SG=C1,C0 the self-guided engine's columns a clock
    if os.environ.get("LR_CHROMA") and top == "lr_stream":
        params["LUMA"] = 0; params["SUB"] = int(os.environ["LR_CHROMA"] == "1")
    if os.environ.get("LR_SG") and top == "lr_stream":
        params["SG1"], params["SG0"] = (int(x) for x in os.environ["LR_SG"].split(","))
if top == "cdef_row" and os.environ.get("CR_N"):                # lanes of the CDEF line filter
    params["N"] = int(os.environ["CR_N"])
if top == "sr_stream" and os.environ.get("SR_NL"):                # samples the upscaler filters a clock (8, 4, 2)
    params["NL"] = int(os.environ["SR_NL"])
if top == "cdef_stream" and os.environ.get("CDEF_NL"):           # lanes of the CDEF stage's line filter (4: the chroma planes' build)
    params["NL"] = int(os.environ["CDEF_NL"])
if top == "lf_filt" and os.environ.get("LFF_PIPE") == "1":      # the deblocking sample filter in its two-stage form
    params["PIPE"] = 1
# REF_RING=N: ref_fetch line buffers (reference rows in flight ahead of the writer; the U200 image's U200_REF_RING)
if top in ("dec_top", "dec_host") and os.environ.get("REF_RING"):
    params["REF_RING"] = int(os.environ["REF_RING"])
if top in ("ref_fetch", "mc_lane") and os.environ.get("REF_RING"):   # the same on the blocks' own benches (K60-94)
    params["RING"] = int(os.environ["REF_RING"])
# HW8=1: reference patches eight words a cycle (ref_fetch's writer, mc_filt's patch store and horizontal pass; K60-153)
if top in ("dec_top", "dec_host", "recon_top", "mc_filt", "ref_fetch", "mc_lane") and os.environ.get("HW8"):
    params["HW8"] = int(os.environ["HW8"])
# PK10=1: the reference fetches read packed 10-bit pictures (ref_fetch PK10, docs/packed-ref.md; K60-164)
if top in ("dec_top", "dec_host", "recon_top", "ref_fetch", "mc_lane") and os.environ.get("PK10"):
    params["PK10"] = int(os.environ["PK10"])
# FL_RDSTALL=n: the row flush's reads refused in n of 16 clocks (dec_host, simulation only; K60-263)
if top == "dec_host" and int(os.environ.get("FL_RDSTALL", "0")):
    params["FL_RDSTALL"] = int(os.environ["FL_RDSTALL"])
# RCH2=1: a read channel per reference fetcher (recon_top without rf_axi_mux; K60-162)
if top in ("dec_top", "dec_host", "recon_top") and os.environ.get("RCH2"):
    params["RCH2"] = int(os.environ["RCH2"])
# REF_CACHE=<KB>: a line cache in front of each reference fetch's read port (rtl/ref_cache.sv, K60-281; with RCH2=1), and with it the
# shadow that has every hit compared with memory (tb/ref_cache_shadow.sv, axi_mem.py watch_cache)
if top == "dec_host" and int(os.environ.get("REF_CACHE") or 0):
    params["REF_CACHE"] = int(os.environ["REF_CACHE"])
if top == "ref_cache":                                           # the unit bench: RC_KB, RC_WAYS
    params = {"KB": int(os.environ.get("RC_KB") or 16), "WAYS": int(os.environ.get("RC_WAYS") or 4)}
# ITX_UNROLL=1: the inverse transform's unrolled engine, one vector a clock (rtl/itx_unr.sv in itx2d; K60-165)
if top in ("dec_top", "dec_host", "recon_top", "itx2d") and os.environ.get("ITX_UNROLL"):
    params["ITX_UNROLL"] = int(os.environ["ITX_UNROLL"])
# IP_LANES=8: the intra predictor with eight pixel lanes (rtl/ipred.sv NL; 4 without it; docs/intra-throughput.md, K60-172)
if top in ("dec_top", "dec_host", "recon_top") and os.environ.get("IP_LANES"):
    params["IP_LANES"] = int(os.environ["IP_LANES"])
# NBQ=N: block records the reconstruction stage holds (rec_fifo / recon_top NBQ; 4 without it; docs/prediction-lookahead.md, K60-208)
if top in ("dec_top", "dec_host") and os.environ.get("NBQ"):
    params["NBQ"] = int(os.environ["NBQ"])
if top == "cfl" and os.environ.get("CFL_LANES"):                # pixels a clock out of the CfL block (rtl/cfl.sv EL, K60-174)
    params["EL"] = int(os.environ["CFL_LANES"])
if top == "ipred" and os.environ.get("IP_LANES"):
    params["NL"] = int(os.environ["IP_LANES"])
# ITX_TW=N: the transform benches at the decoder's word width (recon_top builds itx2d with TW = 20; the benches read ITX_TW too)
if top in ("itx2d", "itx_unr", "itx_lvl") and os.environ.get("ITX_TW"):
    params["TW"] = int(os.environ["ITX_TW"])
# SB128=1: the window build takes 128x128 superblocks (128-line window rows, deeper mode-info rings)
# the per-engine stores between syntax and reconstruction (K60-201 / K60-202): CQ_DEPTH coefficients, EVQ_DEPTH events,
# BRQ_DEPTH block records, each a power of two. Not in the build directory's name: give a sweep its TS_BUILD_TAG.
for _p in ("CQ_DEPTH", "EVQ_DEPTH", "BRQ_DEPTH"):
    if os.environ.get(_p) and (top in ("dec_top", "dec_host") or (top == "tile_syntax" and _p == "CQ_DEPTH")):
        params[_p] = int(os.environ[_p])
if top == "ev_store":                                            # the unit bench: small, so that it fills and wraps
    params = {"EVQ_DEPTH": int(os.environ.get("ES_EVQ", "16")), "BRQ_DEPTH": int(os.environ.get("ES_BRQ", "4"))}
if top == "frame_state_w":                                       # the unit bench (test_frame_state_w): pictures up to 1024 wide
    params = {"FBX": 10, "SB128": int(os.environ.get("SB128") or 0)}
if top == "pic_flush":                                           # the unit bench: PF_<parameter> in the environment
    params = {k: int(os.environ.get("PF_" + k, d)) for k, d in dict(PK10=1, SB128=0, RLAT=2, PFA=2, BUFN=4, GROUP=1, OUTA=4).items()}
if top == "tile_fetch":                                          # the unit bench: TF_NL lanes, TF_BUFW words of 8 bytes a lane
    params = {"NL": int(os.environ.get("TF_NL") or 8), "BUFW": int(os.environ.get("TF_BUFW") or 32)}
if top == "ibc_fetch":                                           # the unit bench: a picture of the card's size
    params = {"FBX": 12, "FBY": 12}
if top == "msac" and os.environ.get("TPE"):                      # the tiles whose state it keeps (test_msac_fuzz: two in turn)
    params["TPE"] = int(os.environ["TPE"])
if top == "cdf_store":                                           # the unit bench: a copy of the rows a tile
    params = {"TPE": int(os.environ.get("TPE") or 2)}
if top == "ibc_here":
    params = {"FRAME_WIN": int(os.environ.get("IH_FRAME_WIN") or 5)}
if top == "pace_cnt":                                            # the unit bench: as many engines as the bench drives
    params = {"TE": int(os.environ.get("TE") or "4")}
# reg_tap, the unit bench (K60-236): RT_KEEP the groups it keeps (hex), NL lanes, TPE tile columns an engine
if top == "reg_tap":
    params = {"KEEP": int(os.environ.get("RT_KEEP") or "1FF", 16), "NL": int(os.environ.get("NL") or 8), "TPE": int(os.environ.get("TPE") or 2)}
if top in ("dec_top", "dec_host") and os.environ.get("SB128"):
    params["SB128"] = int(os.environ["SB128"])
# FRAME_WIN2=N (with FRAME_URAM=1): fb2 (the final picture) as an UltraRAM ring of N superblock rows (docs/picture-memory.md)
if top in ("dec_top", "dec_host") and os.environ.get("FRAME_WIN2"):
    params["FRAME_WIN2"] = int(os.environ["FRAME_WIN2"])
# SIM_FAST=1: optimise for simulation speed (Verilator -O3, compiler -O2, N threads); default is Verilator's -Os,
# which compiles fastest. SIM_THREADS overrides the thread count (default: all cores).
build_args = ["-Wall", "-Wno-UNUSEDPARAM", "-Wno-UNUSEDSIGNAL", "-Wno-PINCONNECTEMPTY"] + (["--trace-fst"] if waves and waves_fmt == "fst" else []) \
             + (["--trace-depth", os.environ["WAVE_DEPTH"]] if waves and os.environ.get("WAVE_DEPTH") else [])
if os.environ.get("SIM_FAST", "0") == "1":
    threads = int(os.environ.get("SIM_THREADS", str(os.cpu_count() or 1)))
    build_args += ["-O3", "--x-assign", "fast", "--x-initial", ("unique" if os.environ.get("TS_XINIT") else "fast"), "-CFLAGS", "-O2", "--threads", str(threads), "-Wno-UNOPTTHREADS"]
# One build dir per configuration (build/<top> or build/<top>_fb<X>x<Y>), so Argon classes with different
# frame-buffer sizes build and run side by side instead of rebuilding one dir in turn.
build_dir = ROOT / "build" / (top + (f"_fb{params['FBX']}x{params['FBY']}" if "FBY" in params else "")
                              + (f"_l{params['ITX_LANES']}" if "ITX_LANES" in params else "")
                              + (f"_w{params['FRAME_WIN']}" if "FRAME_WIN" in params else "")
                              + (f"_tb{params['TILE_BUFW']}" if "TILE_BUFW" in params else "")
                              + ("_uram" if params.get("FRAME_URAM") else "") + ("_hw8" if params.get("HW8") else "") + ("_rch2" if params.get("RCH2") else "") + ("_pk10" if params.get("PK10") else "") + ("_unr" if params.get("ITX_UNROLL") else "") + (f"_rs{params['FL_RDSTALL']}" if params.get("FL_RDSTALL") else "") + (f"_ip{params['IP_LANES']}" if "IP_LANES" in params else "") + (f"_nbq{params['NBQ']}" if "NBQ" in params else "") + (f"_nl{params['NL']}" if "NL" in params else "") + (f"_el{params['EL']}" if "EL" in params else "") + (f"_tw{params['TW']}" if "TW" in params else "") + (f"_tpe{params['TPE']}" if "TPE" in params else ""))
# TS_BUILD_TAG: a build directory of its own (build/<the usual name>_<tag>), so suites that run at the same time never
# share one: the usual name leaves out TE, REF_RING, SB128 ..., and two builds in one directory collide
# (tools/nightly.sh with NIGHTLY_PAR sets it to the suite's name)
if os.environ.get("TS_BUILD_TAG"):
    build_dir = build_dir.parent / (build_dir.name + "_" + os.environ["TS_BUILD_TAG"])
# PRED_PROBE=1: tb/pred_probe.sv bound into recon_top and tile_engines (four engines): the prediction side's signals on
# every change, pred_probe.txt and te_probe.txt in the run directory, read by tools/pred_split.py (K60-94)
if os.environ.get("PRED_PROBE") == "1":
    sources.append(ROOT / "tb" / "pred_probe.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"]
# MVW=1: tb/mv_win_check.sv bound in (docs/motion-stores.md): every read of the motion stores against their window, and
# mv_mem's answers against the full-size store it replaced (tb/mv_mem_full.sv)
if os.environ.get("MVW") == "1":
    sources += [ROOT / "tb" / "mv_mem_full.sv", ROOT / "tb" / "mv_win_check.sv"]
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP", "-Wno-BLKSEQ", "-Wno-lint"] + (["-DMVW_STACK_TB"] if top == "mv_stack_tb" else []) + (["-DMVW_DEC"] if top in ("dec_top", "dec_host") else [])
    build_dir = build_dir.parent / (build_dir.name + "_mvw")
# FB2_PROBE=1: tb/fb2_probe.sv bound into dec_top: the final-picture memory's accesses and the chain's segments, fb2_probe.txt
# in the run directory, read by tools/fb2_ports.py (K60-236)
if os.environ.get("FB2_PROBE") == "1":
    sources.append(ROOT / "tb" / "fb2_probe.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"]
# CUT_PROBE=1: tb/cut_probe.sv bound into tile_syntax and dec_host: spacing of block records, length of CDF saves and loads (K60-236)
if os.environ.get("CUT_PROBE") == "1":
    sources.append(ROOT / "tb" / "cut_probe.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"] + (["-DCUT_PROBE_HOST"] if top == "dec_host" else [])
if params.get("REF_CACHE"):
    sources += [ROOT / "tb" / "ref_cache_shadow.sv"]
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"]
    build_dir = build_dir.parent / (build_dir.name + f"_rc{params['REF_CACHE']}")
# REF_TRACE=1: every reference fetcher writes its requests and rows to a file (tb/rf_trace.sv, K60-281); give it its TS_BUILD_TAG
if os.environ.get("REF_TRACE") == "1":
    sources += [ROOT / "tb" / "rf_trace.sv"]
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP", "-Wno-BLKSEQ"]
# BYTE_PROBE=1: tb/byte_probe.sv bound into msac: the clock of every tile byte taken, byte_probe.txt in the run directory, read by
# tools/tile_bytes.py (K60-121)
if os.environ.get("BYTE_PROBE") == "1":
    sources.append(ROOT / "tb" / "byte_probe.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"]
# tb/tile_range_chk.sv is in every build that has a tile_fetch: no read outside the beats of the ranges the lanes were given (K60-121)
if ROOT / "rtl" / "tile_fetch.sv" in sources:
    sources.append(ROOT / "tb" / "tile_range_chk.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"]
# REG_PROBE=1: tb/reg_tap_chk.sv bound into dec_host: a tap with each block's groups beside the decoder, compared with dec_host's own
# registers at every start (docs/chip-registers.md, K60-236). 2, 3: with a fault that must end the run
if os.environ.get("REG_PROBE") in ("1", "2", "3"):
    sources += [ROOT / "rtl" / "reg_bus_pkg.sv", ROOT / "rtl" / "reg_tap.sv", ROOT / "tb" / "reg_tap_chk.sv"]
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"] + [f"-DREG_PROBE_FAULT={int(os.environ['REG_PROBE']) - 1}"]
# COL_PROBE=1: tb/col_probe.sv bound into dec_top: when each superblock is complete and how the filter chain crosses a band's columns,
# col_probe.txt in the run directory, read by tools/chain_model.py (K60-257)
if os.environ.get("COL_PROBE") == "1":
    sources.append(ROOT / "tb" / "col_probe.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"]
# COL_SHADOW=1: tb/col_shadow.sv, the filter chain by superblock columns as a shadow whose holds stop reconstruction (step A of
# docs/column-chain.md, K60-257)
if os.environ.get("COL_SHADOW") == "1":
    sources.append(ROOT / "tb" / "col_shadow.sv")
    build_args += ["-DCOL_SHADOW", "-Wno-DECLFILENAME", "-Wno-MULTITOP"]
    build_dir = build_dir.parent / (build_dir.name + "_cols")
# TS_NOCHECK=1: the RTL as a synthesis reads it, without its own simulation checks. With TS_XINIT the first evaluation, at time 0, has random
# inputs and a random clock as well, before the bench has driven anything: a check that fires there says nothing (K60-32)
if os.environ.get("TS_NOCHECK") == "1":
    build_args += ["-DSYNTHESIS"]
# tools/fault_run.py (docs/fault-runs.md): TS_SHOW=1 prints what would be built and exits; TS_NETLIST=<module>=<file> builds with that
# file in place of rtl/<module>.sv; TS_RUN_ONLY=1 runs what was built before without calling Verilator or make, so that many
# runs can start beside each other from one build
if os.environ.get("TS_SHOW") == "1":
    print(json.dumps(dict(top=top, sources=[str(s) for s in sources], parameters=params, build_dir=str(build_dir))))
    sys.exit(0)
if os.environ.get("TS_NETLIST"):
    _m, _f = os.environ["TS_NETLIST"].split("=", 1)
    assert ROOT / "rtl" / f"{_m}.sv" in sources, f"TS_NETLIST: {top} is not built from rtl/{_m}.sv"
    sources = [Path(_f) if s == ROOT / "rtl" / f"{_m}.sv" else s for s in sources]
    build_args += ["-Wno-lint", "-Wno-style", "-Wno-UNOPTFLAT", "-Wno-MULTITOP", "-Wno-DECLFILENAME",
                   "--no-assert-case"]                          # Yosys writes its muxes as parallel cases; Verilator checks them before the loops through a vector have settled
if os.environ.get("TS_RUN_ONLY") == "1":
    r._build_command = lambda: []
# FM_CHIP=1: frame_mem_uram with the chip flow's memory, words of four samples in synth/chip/chip_ram_2rw.sv (bin/chip_synth.sh -D CHIP; K60-247)
if os.environ.get("FM_CHIP") == "1":
    assert ROOT / "rtl" / "frame_mem_uram.sv" in sources, f"FM_CHIP: {top} has no frame_mem_uram"
    sources += [ROOT / "synth" / "chip" / "chip_ram_2rw.sv"]; build_args += ["-DCHIP", "-Wno-DECLFILENAME"]
r.build(sources=sources, hdl_toplevel=top, parameters=params,
        build_dir=build_dir, build_args=build_args, waves=waves)
if os.environ.get("TS_BUILD_ONLY") == "1":
    sys.exit(0)
# TS_TEST_DIR: run two levels below it with an rtl link beside, so qm_rom's "../../rtl/qm_rom.hex" (relative to
# the run directory, build/<top>/ by default) still resolves there (2026-10-19: $readmemh silently found nothing)
if os.environ.get("TS_TEST_DIR"):
    tdir = Path(os.environ["TS_TEST_DIR"]).resolve()
    test_dir = tdir / "sim" / "run"; test_dir.mkdir(parents=True, exist_ok=True)
    if not (tdir / "rtl").exists():
        (tdir / "rtl").symlink_to(ROOT / "rtl")
else:
    test_dir = build_dir
plusargs = [f"+vis={os.environ['TS_VIS']}"] if os.environ.get("TS_VIS") else []
# TS_XINIT=<seed>: every register and memory starts random instead of zero (Verilator --x-initial unique +
# +verilator+rand+reset+2), to catch state the RTL reads before writing; hardware starts from whatever the last decode left
if os.environ.get("TS_XINIT"):
    plusargs += ["+verilator+rand+reset+2", f"+verilator+seed+{int(os.environ['TS_XINIT'])}"]   # decode-progress trace (docs/vis-trace.md)
# TS_PLUSARGS="+a +b": extra plusargs for the simulation (e.g. +fm_poison: frame_mem_uram's idle read ports return random data)
plusargs += os.environ.get("TS_PLUSARGS", "").split()
results = r.test(hdl_toplevel=top, test_module=mod, build_dir=build_dir, test_dir=test_dir, waves=waves, plusargs=plusargs)
# The exit status is the tests' (WF-95): cocotb's runner checks its results file only under pytest and returns normally after
# a failed test, so until 2026-12-25 a bench that failed, or never ran, ended with status 0. A bench whose streams gave it
# nothing to compare says so itself (the assertions on frames and tiles before each OK line).
suites = ElementTree.parse(results).getroot().iter("testsuite") if results.is_file() else []
n = {k: 0 for k in ("tests", "failures", "errors", "skipped")}
for s in suites:
    for k in n:
        n[k] += int(s.get(k, 0))
if n["failures"] + n["errors"]:
    sys.exit(f"tb/runner.py: {n['failures'] + n['errors']} of {n['tests']} tests failed ({top}, {mod})")
if n["tests"] - n["skipped"] <= 0:
    sys.exit(f"%Error: tb/runner.py: no test ran ({top}, {mod}): {'every test was skipped' if n['tests'] else 'none in ' + str(results)}")
