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
# 5.055 is the oldest version that builds the whole decoder of today (5.053: 15 warnings in dec_top, an internal error in dec_host). TS_ANY_VERILATOR=1 goes on with another, to test that one.
VERILATOR_MIN = (5, 55)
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
mod = sys.argv[2] if len(sys.argv) > 2 else "test_msac_fuzz" if top == "msac" and not os.environ.get("MSAC_TRACE") else f"test_{top}"
waves = os.environ.get("WAVES", "0") == "1"
waves_fmt = os.environ.get("WAVE_FMT", "fst")      # fst, or vcd (needs neither lz4 nor a working FST writer)
sys.path.insert(0, str(ROOT / "tb"))
r = get_runner("verilator")
# TS_MAKE_JOBS=n: compilers at a time in this build (cocotb's runner: 4). tools/nightly.sh sets 1, so that a build is one
# process at work like a simulation, and the nightly never runs more than NIGHTLY_PAR (WF-104)
if os.environ.get("TS_MAKE_JOBS"):
    assert hasattr(cocotb_tools.runner, "MAX_PARALLEL_BUILD_JOBS"), "TS_MAKE_JOBS: this cocotb has no MAX_PARALLEL_BUILD_JOBS"
    cocotb_tools.runner.MAX_PARALLEL_BUILD_JOBS = int(os.environ["TS_MAKE_JOBS"])
sys.path.insert(1, str(ROOT / "tools"))
import rtl_files
from build_lock import BuildLock
# the bench's RTL: what the top and the probes below use, in the order of the image's own list (tools/rtl_files.py, WF-106; until
# 2026-12-27 a second list by hand stood here)
probes = []
# frame-buffer / per-4x4 state capacity for the frame-level tops (dec_top, *_tb_top): FBX/FBY = log2 pixels,
# ML2 = log2 4x4 units (FBX-2 / FBY-2 covers the same picture). Defaults fit 1024x512; Argon needs more.
params = {}
if top == "fc_rstore":                                       # the builds without a frame window: RS_SUB=0 RS_WHOLE=1, a picture of 512 x 512
    params = {"SUB": int(os.environ.get("RS_SUB", "1")), "WHOLE": int(os.environ.get("RS_WHOLE", "0"))}
    if params["WHOLE"]:
        params.update(FBX=9, FBY=9, CW=7)
# the simulation frame memory under its unit fuzz (test_frame_mem): two readers, four writers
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
# FRAME_URAM=1 builds dec_top with the on-chip ring of the final picture (fb2, rtl/pic_ring.sv)
if top in ("dec_top", "dec_host") and os.environ.get("FRAME_URAM"):
    params["FRAME_URAM"] = int(os.environ["FRAME_URAM"])
if top == "pic_ring":                                            # the picture ring's own bench (K60-265)
    params = {k: int(os.environ.get(e, d)) for k, e, d in (("FBX", "FBX", "11"), ("NS", "FB2_SLOTS", "11"), ("STRIP", "FL_STRIP", "512"))}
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
# openav1_ip alone: dec_host's place is taken by a stand-in (tb/openav1_ip_stub.svh) behind dec_host's own header; IP_WIN=0: without the windows
if top == "openav1_ip":
    params = {"WIN": int(os.environ.get("IP_WIN", "1")), "ID_W": 4, "AXI_ID": 5, "QOS_STATE": 3, "QOS_REF": 6, "QOS_PIC": 9}
if top == "host_ctl" and os.environ.get("HC_UNIT"):              # bits of the watchdog's unit: 16 in the chip
    params["UNIT"] = int(os.environ["HC_UNIT"])
if top == "cdef_row" and os.environ.get("CR_N"):                # lanes of the CDEF line filter
    params["N"] = int(os.environ["CR_N"])
if top == "fc_top_tb_top" and os.environ.get("FC_CW"):           # log2 of the most 4x4 columns: 10 for a picture 4096 wide
    params["CW"] = int(os.environ["FC_CW"])
if top == "sr_stream" and os.environ.get("SR_NL"):                # samples the upscaler filters a clock (8, 4, 2, 1)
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
# HW8=2: reference patches eight words a cycle (ref_fetch's writer, mc_filt's patch store; K60-153, K60-94)
if top in ("dec_top", "dec_host", "recon_top", "mc_filt", "ref_fetch", "mc_lane") and os.environ.get("HW8"):
    params["HW8"] = int(os.environ["HW8"])
# PK10=1: the reference fetches read packed 10-bit pictures (ref_fetch PK10, docs/packed-ref.md; K60-164)
if top in ("dec_top", "dec_host", "recon_top", "ref_fetch", "mc_lane") and os.environ.get("PK10"):
    params["PK10"] = int(os.environ["PK10"])
# REG_COPIES=1: every part of the decoder with its own copy of the frame registers, as the chip has it (dec_top REG_COPIES, K60-277)
if top == "dec_host" and os.environ.get("REG_COPIES"):
    params["REG_COPIES"] = int(os.environ["REG_COPIES"])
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
# BRQ_DEPTH block records, XRQ_DEPTH extension words of theirs, each a power of two. Not in the build directory's name: give a sweep its TS_BUILD_TAG.
for _p in ("CQ_DEPTH", "EVQ_DEPTH", "BRQ_DEPTH", "XRQ_DEPTH"):
    if os.environ.get(_p) and (top in ("dec_top", "dec_host") or (top == "tile_syntax" and _p == "CQ_DEPTH")):
        params[_p] = int(os.environ[_p])
if top == "ev_store":                                            # the unit bench: small, so that it fills and wraps
    params = {"EVQ_DEPTH": int(os.environ.get("ES_EVQ", "16")), "BRQ_DEPTH": int(os.environ.get("ES_BRQ", "4")), "XRQ_DEPTH": int(os.environ.get("ES_XRQ", "8"))}
if top == "rec_fifo":                                            # the unit bench (test_rec_fifo): a short queue is full and empty often
    params = {"DEPTH": int(os.environ.get("RF_DEPTH") or 8)}
if top == "frame_state_w":                                       # the unit bench (test_frame_state_w): pictures up to 1024 wide
    params = {"FBX": 10, "SB128": int(os.environ.get("SB128") or 0)}
if top == "pic_flush":                                           # the unit bench: PF_<parameter> in the environment
    params = {k: int(os.environ.get("PF_" + k, d)) for k, d in dict(PK10=1, SB128=0, RLAT=2, PFA=2, BUFN=4, GROUP=1, OUTA=4, STRIP=0).items()}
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
# FL_STRIP=N: the picture leaves in strips of N luma columns (rtl/pic_flush.sv, K60-266)
# FB2_SLOTS=N: the ring of the final picture has N slots (rtl/pic_ring.sv; 11 by default)
for k in ("FL_STRIP", "FB2_SLOTS"):
    if top == "dec_host" and os.environ.get(k):
        params[k] = int(os.environ[k])
# SB_HOLD=N: superblocks of 128 between reconstruction and the filter chain (docs/column-chain.md section 9, K60-266)
if top in ("dec_top", "dec_host") and os.environ.get("SB_HOLD"):
    params["SB_HOLD"] = int(os.environ["SB_HOLD"])
# FRAME_WIN2, not 0 (with FRAME_URAM=1): fb2 (the final picture) as a ring of slots (rtl/pic_ring.sv)
if top in ("dec_top", "dec_host") and os.environ.get("FRAME_WIN2"):
    params["FRAME_WIN2"] = int(os.environ["FRAME_WIN2"])
# SIM_FAST=1: optimise for simulation speed (Verilator -O3, compiler -O2, N threads); default is Verilator's -Os,
# which compiles fastest. SIM_THREADS overrides the thread count (default: the cores this process may use, at most 8).
build_args = ["-Wall", "-Wno-UNUSEDPARAM", "-Wno-UNUSEDSIGNAL", "-Wno-PINCONNECTEMPTY"] + (["--trace-fst"] if waves and waves_fmt == "fst" else []) \
             + (["--trace-depth", os.environ["WAVE_DEPTH"]] if waves and os.environ.get("WAVE_DEPTH") else [])
if os.environ.get("SIM_FAST", "0") == "1":
    threads = int(os.environ.get("SIM_THREADS", str(min(8, len(os.sched_getaffinity(0))))))
    build_args += ["-O3", "--x-assign", "fast", "--x-initial", ("unique" if os.environ.get("TS_XINIT") else "fast"), "-CFLAGS", "-O2", "--threads", str(threads), "-Wno-UNOPTTHREADS"]
# One build dir per configuration (build/<top> or build/<top>_fb<X>x<Y>), so Argon classes with different
# frame-buffer sizes build and run side by side instead of rebuilding one dir in turn.
build_dir = ROOT / "build" / (top + (f"_fb{params['FBX']}x{params['FBY']}" if "FBY" in params else "")
                              + (f"_l{params['ITX_LANES']}" if "ITX_LANES" in params else "")
                              + (f"_w{params['FRAME_WIN']}" if "FRAME_WIN" in params else "")
                              + (f"_tb{params['TILE_BUFW']}" if "TILE_BUFW" in params else "")
                              + ("_uram" if params.get("FRAME_URAM") else "") + ("_hw8" if params.get("HW8") else "") + ("_rch2" if params.get("RCH2") else "") + ("_pk10" if params.get("PK10") else "") + ("_cp" if params.get("REG_COPIES") else "") + ("_unr" if params.get("ITX_UNROLL") else "") + (f"_rs{params['FL_RDSTALL']}" if params.get("FL_RDSTALL") else "") + (f"_ip{params['IP_LANES']}" if "IP_LANES" in params else "") + (f"_nbq{params['NBQ']}" if "NBQ" in params else "") + (f"_nl{params['NL']}" if "NL" in params else "") + (f"_el{params['EL']}" if "EL" in params else "") + (f"_tw{params['TW']}" if "TW" in params else "") + (f"_tpe{params['TPE']}" if "TPE" in params else ""))
# TS_BUILD_TAG: a build directory of its own (build/<the usual name>_<tag>), so suites that run at the same time never
# share one: the usual name leaves out TE, REF_RING, SB128 ..., and two builds in one directory collide
# (tools/nightly.sh with NIGHTLY_PAR sets it to the suite's name)
if os.environ.get("TS_BUILD_TAG"):
    build_dir = build_dir.parent / (build_dir.name + "_" + os.environ["TS_BUILD_TAG"])
# PRED_PROBE=1: tb/pred_probe.sv bound into recon_top and tile_engines (four engines): the prediction side's signals on
# every change, pred_probe.txt and te_probe.txt in the run directory, read by tools/pred_split.py (K60-94)
if os.environ.get("PRED_PROBE") == "1":
    probes.append(ROOT / "tb" / "pred_probe.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"]
# MVW=1: tb/mv_win_check.sv bound in (docs/motion-stores.md): every read of the motion stores against their window, and
# mv_mem's answers against the full-size store it replaced (tb/mv_mem_full.sv)
if os.environ.get("MVW") == "1":
    probes += [ROOT / "tb" / "mv_mem_full.sv", ROOT / "tb" / "mv_win_check.sv"]
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP", "-Wno-BLKSEQ", "-Wno-lint"] + (["-DMVW_STACK_TB"] if top == "mv_stack_tb" else []) + (["-DMVW_DEC"] if top in ("dec_top", "dec_host") else [])
    build_dir = build_dir.parent / (build_dir.name + "_mvw")
# CUT_PROBE=1: tb/cut_probe.sv bound into tile_syntax and dec_host: spacing of block records, length of CDF saves and loads (K60-236)
if os.environ.get("CUT_PROBE") == "1":
    probes.append(ROOT / "tb" / "cut_probe.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"] + (["-DCUT_PROBE_HOST"] if top == "dec_host" else [])
if params.get("REF_CACHE"):
    probes.append(ROOT / "tb" / "ref_cache_shadow.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"]
    build_dir = build_dir.parent / (build_dir.name + f"_rc{params['REF_CACHE']}")
# REF_TRACE=1: every reference fetcher writes its requests and rows to a file (tb/rf_trace.sv, K60-281); give it its TS_BUILD_TAG
if os.environ.get("REF_TRACE") == "1":
    probes.append(ROOT / "tb" / "rf_trace.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP", "-Wno-BLKSEQ"]
# UNIT_PROBE=1: tb/unit_probe.sv bound into dec_host: what each unit does over time, unit_probe.txt in the run directory, drawn by tools/unit_chart.py
if os.environ.get("UNIT_PROBE") == "1":
    probes.append(ROOT / "tb" / "unit_probe.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP", "-Wno-WIDTH", "-Wno-UNUSED"]
# BYTE_PROBE=1: tb/byte_probe.sv bound into msac: the clock of every tile byte taken, byte_probe.txt in the run directory, read by
# tools/tile_bytes.py (K60-121)
if os.environ.get("BYTE_PROBE") == "1":
    probes.append(ROOT / "tb" / "byte_probe.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"]
# POW_REC=<file>: the port recorder written by tools/chip_power_rec.py, bound into the blocks whose power is wanted (docs/chip-power.md, K60-273)
if os.environ.get("POW_REC"):
    probes.append(Path(os.environ["POW_REC"]).resolve())
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP", "-Wno-lint"]
# REG_PROBE=1: tb/reg_tap_chk.sv bound into dec_host: a tap with each block's groups beside the decoder, compared with dec_host's own
# registers at every start (docs/chip-registers.md, K60-236). 2, 3: with a fault that must end the run
if os.environ.get("REG_PROBE") in ("1", "2", "3"):
    probes.append(ROOT / "tb" / "reg_tap_chk.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"] + [f"-DREG_PROBE_FAULT={int(os.environ['REG_PROBE']) - 1}"]
# COL_PROBE=1: tb/col_probe.sv bound into dec_top: when each superblock is complete and how the filter chain crosses a band's columns,
# col_probe.txt in the run directory, read by tools/chain_model.py (K60-257)
if os.environ.get("COL_PROBE") == "1":
    probes.append(ROOT / "tb" / "col_probe.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"]
# TS_XINIT with the whole decoder's bench: the RTL's checks are built in, and count from the end of the reset on (tb/xinit_stop.cpp, K60-293)
if (os.environ.get("TS_XINIT") and mod == "test_dec_host_inter") or os.environ.get("TS_CHECKS_COUNT") == "1":   # the second: never armed, so that a planted fault shows what it does to the pictures
    os.environ.pop("TS_XINIT_ARMED", None)
    build_args += ["-CFLAGS", "-DVL_USER_STOP", str(ROOT / "tb" / "xinit_stop.cpp")]
# TS_NOCHECK=1: the RTL as a synthesis reads it, without its own simulation checks. With TS_XINIT the first evaluation, at time 0, has random
# inputs and a random clock as well, before the bench has driven anything: a check that fires there says nothing (K60-32)
if os.environ.get("TS_NOCHECK") == "1":
    build_args += ["-DSYNTHESIS", "-UVERILATOR", "-DCLK_GATE_SIM"]                 # (the gate on the decoder's clock stays a real one, rtl/clk_gate.sv)
# CHIP_NETLIST=<dir>: a chip run's netlist bound beside the RTL, every output compared at every clock (written and run by tools/chip_lockstep.py, K60-288)
if os.environ.get("CHIP_NETLIST"):
    _n = Path(os.environ["CHIP_NETLIST"]).resolve()
    build_args += ["-Wno-fatal", "-Wno-lint", "-Wno-style", "-Wno-UNOPTFLAT", "-Wno-MULTITOP", "-Wno-DECLFILENAME", str(_n / "nlib" / "libnl_lib.a"), *map(str, sorted(_n.glob("*.cpp")))]
# SRAM_OLD=1: a memory's word read in the clock of its write is the old one, not the inverted one (px_pkg.sv sram_clash, K60-311). Always with a netlist beside
# the RTL (a fault would be in both alike) and for recordings that a netlist is replayed against
if os.environ.get("SRAM_OLD") == "1" or any(os.environ.get(k) for k in ("CHIP_NETLIST", "POW_REC", "RECON_REC")):
    build_args += ["-DSRAM_OLD"]
    build_dir = build_dir if os.environ.get("TS_BUILD_TAG") else build_dir.parent / (build_dir.name + "_old")
# HELD_JUNK=1: data registers and memory outputs whose enable is off take random bits instead of keeping their value, so that a use
# without its valid is seen (K60-283)
if os.environ.get("HELD_JUNK") == "1":
    build_args += ["-DHELD_JUNK"]
    build_dir = build_dir.parent / (build_dir.name + "_junk")
# RECON_REC=<file>: tools/recon_replay.py's recorder bound into recon_top: its ports clock by clock, recon_ports.bin in the run directory (AV1-31).
# recon_replay: recon_top alone on such a recording; the top is a file the tool writes (RR_SV)
if os.environ.get("RECON_REC"):
    probes.append(Path(os.environ["RECON_REC"]))
    build_args += ["-Wno-BLKSEQ", "-Wno-DECLFILENAME", "-Wno-MULTITOP"]
if top == "recon_replay":
    params = {}; build_args += ["-Wno-lint", "-Wno-style", "-Wno-BLKSEQ", "-Wno-MULTITOP", "-Wno-DECLFILENAME"] + (["-DFLAT_PORTS"] if os.environ.get("TS_NETLIST") else [])
# TS_IP=1: dec_host's benches through the top around it (rtl/openav1_ip.sv, K60-315); TS_IP=win: with its address windows, TS_IP=hit: see dec_host_tb.ip_windows
hdl = top
if top == "dec_host" and os.environ.get("TS_IP"):
    hdl = "openav1_ip"; params["WIN"] = int(os.environ["TS_IP"] != "1")
    build_dir = build_dir.parent / (build_dir.name + ("_ipw" if params["WIN"] else "_ip"))
if top == "openav1_ip":
    build_dir = build_dir.parent / (build_dir.name + f"_w{params['WIN']}" + (f"_{os.environ['TS_BUILD_TAG']}" if os.environ.get("TS_BUILD_TAG") else ""))
try:
    sources = rtl_files.Tree(ROOT).files(hdl, *probes) + probes if top != "recon_replay" else [*rtl_files.Tree(ROOT).files("recon_top"), Path(os.environ["RR_SV"])]
except rtl_files.BadList as e:
    sys.exit(f"%Error: tb/runner.py: {e}")
# tb/tile_range_chk.sv is in every build that has a tile_fetch: no read outside the beats of the ranges the lanes were given (K60-121)
if ROOT / "rtl" / "tile_fetch.sv" in sources:
    sources.append(ROOT / "tb" / "tile_range_chk.sv")
    build_args += ["-Wno-DECLFILENAME", "-Wno-MULTITOP"]
if top == "openav1_ip":
    _st = build_dir.parent / (build_dir.name + ".src") / "dec_host.sv"; _st.parent.mkdir(parents=True, exist_ok=True)
    _h = (ROOT / "rtl" / "dec_host.sv").read_text()
    _h = _h[_h.index("\nmodule dec_host"):]
    _new = _h[:_h.index("\n);") + 3] + "\n" + (ROOT / "tb" / "openav1_ip_stub.svh").read_text()
    if not _st.exists() or _st.read_text() != _new: _st.write_text(_new)
    sources = [s for s in rtl_files.Tree(ROOT).files(hdl) if s.name.endswith("_pkg.sv") or s.name in ("ip_reset.sv", "ip_gate.sv", "axi_win.sv")] + [_st, ROOT / "rtl" / "openav1_ip.sv"]
# GATE_TWIN=1: a second dec_top on the clock that never stops beside dec_host's, every output compared in every clock (tools/gate_twin.py, K60-289)
if top == "dec_host" and os.environ.get("GATE_TWIN") == "1":
    build_dir = build_dir.parent / (build_dir.name + "_twin")
    _tw = build_dir.parent / (build_dir.name + ".src") / "dec_host.sv"
    subprocess.run([sys.executable, str(ROOT / "tools" / "gate_twin.py"), str(ROOT / "rtl"), str(_tw)], check=True)
    sources = [_tw if s == ROOT / "rtl" / "dec_host.sv" else s for s in sources]
    build_args += ["-Wno-DECLFILENAME", "--x-initial", "0"]          # (random starts would differ between the two)
if os.environ.get("CHIP_NETLIST"):
    sources += [_n / "nl_chk.sv", _n / "nlib" / "nl_lib.sv"]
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
# Verilator's precompiled headers (*.gch) are 300 of a dec_host build's 430 MB and no use after the link: they are emptied then, their
# times kept, so that make still finds the build up to date (every shard of a suite calls it) (WF-91). A build with something to
# compile needs whole ones again: the empty ones go before make, which writes them new.
_cmds = r._build_command
def _build_command():
    cmds = _cmds()
    for c in cmds:
        if c[0] == "make":
            c[:] = ["sh", "-c", 'd=$1; shift; "$@" -q > /dev/null 2>&1 || find "$d" -maxdepth 1 -name "*.gch" -size 0 -delete; exec "$@"', "sh", str(build_dir)] + c
    return cmds
r._build_command = _build_command
def _build():
    r.build(sources=sources, hdl_toplevel=hdl, parameters=params,
            build_dir=build_dir, build_args=build_args, waves=waves)
    for _g in build_dir.glob("*.gch"):
        _t = _g.stat()
        if _t.st_size:
            os.truncate(_g, 0); os.utime(_g, ns=(_t.st_atime_ns, _t.st_mtime_ns))
# No other run builds in this folder, or in one that a simulation runs from; the runs with a TS_TEST_DIR (shards) share it (tb/build_lock.py, WF-109)
_lock = BuildLock(build_dir)
if os.environ.get("TS_TEST_DIR") and os.environ.get("TS_BUILD_ONLY") != "1":
    _lock.shared(_build, lambda: os.environ.get("TS_RUN_ONLY") != "1" and cocotb_tools.runner.outdated(build_dir / hdl, sources))
else:
    _lock.alone()
    _build()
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
# TS_PLUSARGS="+a +b": extra plusargs for the simulation (e.g. +ring_clash_go: rtl/pic_ring.sv)
plusargs += os.environ.get("TS_PLUSARGS", "").split()
# the gate on the decoder's clock (rtl/idle_gate.sv) shuts 4 clocks after the last reason to run, the fewest that work, and not after the chip's 64:
# so every suite of dec_host shuts it in the short gaps too, and 64 is a margin. TS_PLUSARGS=+gate_hold=64 is the chip's
if top == "dec_host" and not any(a.startswith("+gate_hold") for a in plusargs):
    plusargs.append("+gate_hold=4")
results = r.test(hdl_toplevel=hdl, test_module=mod, build_dir=build_dir, test_dir=test_dir, waves=waves, plusargs=plusargs)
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
