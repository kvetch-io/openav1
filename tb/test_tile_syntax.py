"""tile_syntax (the whole intra tile syntax decoder in RTL) vs tb/tile_model.py.

Streams come from tools/gen_stream.py (random syntax, no palette / no loop restoration yet), are parsed by
tb/obu_parser.py, decoded by the model (recording every block and transform block), and replayed through
the RTL tile by tile. Compared: every block record (position, size, skip, segment, modes, angles, CfL
alphas, filter-intra, tx size, CurrentQIndex, DeltaLF) and every transform block (plane, position, tx
size, tx type, eob, all Quant coefficients).

Env: TS_SEEDS (comma list or count, default "1,2,3"), TS_W/TS_H (default 128x96), TS_FMT (default random),
TS_IVF=a.ivf,b.obu (real streams; a.obu@3 or @3-5: only those decoded frames of it), TS_FRAMES=0,3 (with TS_IVF: only
these decoded-frame indices), TS_DEBUG=1.

TS_PAIR (needs the TPE=2 build; docs/eight-columns.md): the engine takes the tiles of a tile row two at a time and
switches at the end of every superblock row. next: neighbours; ends: the first with the last, the second with the last
but one, ... (a tile left over is decoded alone). Expected: the model's records of the two tiles decoded each alone,
their superblock rows alternating, and both working CDF sets as the two tiles alone leave them. TS_SCRUB=<seed> (with
TS_PAIR): at every switch the engine is held (sb_hold) until it is still, and every register that tb/tile_state.py does
not list as kept is overwritten with random bits: what the list leaves out must not matter. TS_TWIN=1 or syms (with
TS_PAIR): after a pair each of its tiles alone, their records (and symbols) compared bit for bit with the pair's.

TS_BP=<seed>[,ack=<%>][,sb=<n>][,feed=<%>][,pal=<n>] (K60-231): the engine runs against a reconstruction side like tile_engines' instead
of this bench's one record at a time: a record is taken in the clock it is offered (ev_store), its coefficients are popped
and its palette maps read behind it. ack: in how many of a hundred clocks tx_ack is given, in random runs (100, the default:
always); sb: a superblock start is held 0 .. n clocks (sb_hold); feed: behind so many of a hundred bytes there is a gap of
1 .. 40 clocks; pal: a palette block's end waits up to n clocks more. Without it every record with coefficients stops the
engine for as long as this bench pops them, which hides what happens at the engine's own pace.
TS_HDR_MOVE=<hdr|ihdr|mf_dst_dist>:<bit>:<clocks>: that bit turns over so many clocks after each tile's start. The RTL has to end the run there.
TS_FAST_START=1: a tile starts in the clock after the tile before is done, where the starting CDFs are the same (no read-back).
"""
import ast
import collections
import os
import random
import sys
from pathlib import Path
from types import SimpleNamespace

import cocotb
from px import PMASK, PW
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer, ValueChange

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "tools"))
import av1_tables as T          # noqa: E402
import cdf_map as M             # noqa: E402
import features                 # noqa: E402
import gen_stream as g          # noqa: E402
import obu_parser as op         # noqa: E402
import seq_model as sm          # noqa: E402
import tile_model as tm         # noqa: E402

PAIR = os.environ.get("TS_PAIR", "")
assert PAIR in ("", "next", "ends"), PAIR
SCRUB = os.environ.get("TS_SCRUB", "")
TWIN = os.environ.get("TS_TWIN", "")                    # with TS_PAIR: then each tile alone, compared bit for bit (syms: the symbols too)
assert TWIN in ("", "1", "syms"), TWIN
TWIN_SYMS = TWIN == "syms"
ACK_DELAY = int(os.environ.get("TS_ACK_DELAY", "0"))
# TS_PROF=<file.csv> (K60-186, docs/entropy-floor.md): after every tile of a real stream, the tile's clocks by state of
# the three syntax FSMs (perf_st, as TS_PERF_SYN of test_dec_host_inter.py writes them: tag, engine, fsm, state, clocks,
# so tools/syn_engines.py reads the file) and tile_syntax's simulation-only entropy profile (fsm prof_clk, prof_sym,
# prof_gsum, prof_same, prof_gap "<kind>:<clocks>", prof_pair "<kind before>><kind>"), as deltas over the tile, and
# what each 64-line superblock row of the tile holds in the stream (row_blk, row_tx, row_txnz, row_eob, row_nz). The
# engine column is the tile's index in its frame. The bench reads every coefficient of a transform block before it
# acknowledges it, so the clocks waiting for reconstruction here (prof_clk wait_recon) are the bench's, not a decoder's.
PROF = os.environ.get("TS_PROF", "")
PROF_FSMS = (("tile", "tile_syntax.sv", "t_t"), ("blk", "blk_syntax.sv", "st_t"), ("coef", "coef_rd.sv", "st_t"), ("mvs", "mv_stack.sv", "st_t"))
PROF_CLK = ["wait_recon", "cdf_copy", "sb_hold", "symbol", "stage2_next_read", "stage2_no_read", "req_waits_msac", "row_read_coef",
            "row_read_ctl", "tile_end", "coef_no_symbol", "ctl_no_symbol"]
PROF_KIND = ["all_zero", "eob_pt", "eob_extra", "eob_bit", "base_eob", "base", "range", "dc_sign", "sign", "golomb_len", "golomb_data",
             "blk_adaptive", "blk_bool", "partition", "lr_unit", "none"]
_prof_names = {}


def prof_enum(fname, tname):
    if (fname, tname) not in _prof_names:
        import re as _re
        src = (HERE.parent / "rtl" / fname).read_text()
        m = _re.search(r"typedef enum[^{]*\{([^}]*)\}\s*" + tname + r"\s*;", src, _re.S)
        _prof_names[(fname, tname)] = [x.strip() for x in _re.sub(r"//[^\n]*", "", m.group(1)).replace("\n", " ").split(",") if x.strip()]
    return _prof_names[(fname, tname)]


def prof_read(dut):
    out = {}
    for fsm, fname, tname in PROF_FSMS:
        inst = {"tile": dut, "blk": dut.u_blk, "coef": dut.u_coef, "mvs": dut.u_blk.u_mvs}[fsm]
        for i, n_ in enumerate(prof_enum(fname, tname)):
            out[(fsm, n_)] = int(inst.perf_st[i].value)
            if fsm == "blk":
                out[("blk_sym", n_)] = int(inst.perf_sym[i].value)
    for i, n_ in enumerate(PROF_CLK):
        out[("prof_clk", n_)] = int(dut.prof_clk[i].value)
    for i, n_ in enumerate(PROF_KIND):
        out[("prof_sym", n_)] = int(dut.prof_sym[i].value)
        out[("prof_gsum", n_)] = int(dut.prof_gsum[i].value)
        out[("prof_same", n_)] = int(dut.prof_same[i].value)
        for j in range(16):
            out[("prof_gap", f"{n_}:{j}")] = int(dut.prof_gap[16 * i + j].value)
            out[("prof_pair", f"{PROF_KIND[j]}>{n_}")] = int(dut.prof_pair[16 * j + i].value)
    return out


def prof_write(tag, k, base, cur):
    new = not os.path.exists(PROF)
    with open(PROF, "a") as fh:
        if new:
            fh.write("tag,engine,fsm,state,clocks\n")
        for (fsm, n_), v in sorted(cur.items()):
            if v - base.get((fsm, n_), 0):
                fh.write(f"{tag},{k},{fsm},{n_},{v - base.get((fsm, n_), 0)}\n")
DBG_TX = int(os.environ["TS_DBG_TX"]) if os.environ.get("TS_DBG_TX") else None
# coordinate widths: must match syn_pkg::MIW / SBW / PXW (4x4-unit, 64x64-superblock and pixel positions / counts)
from host_regs import MIW, SBW, PXW, HDR_FIELDS, IHDR_FIELDS, pack, unpack, hdr_vals, ihdr_vals, mf_ent, mf_dst_word   # noqa: E402,F401  (cocotb-free: the board driver shares them)
BLK_FIELDS = [
    ("r", MIW), ("c", MIW), ("bsize", 5), ("skip", 1), ("seg", 3), ("lossless", 1), ("has_chroma", 1), ("ymode", 5), ("uvmode", 4),
    ("angle_y", 3), ("angle_uv", 3), ("cfl_u", 6), ("cfl_v", 6), ("use_fi", 1), ("fi_mode", 3), ("txsz", 5), ("qidx", 8),
    ("delta_lf", 28), ("cdef_valid", 1), ("cdef_idx", 3), ("cdef_units", 4),
    ("pal_y", 4), ("pal_uv", 4),
    ("is_inter", 1), ("intrabc", 1), ("mv_row", 18), ("mv_col", 18),
    ("skip_mode", 1), ("ref0", 4), ("ref1", 4), ("mv1_row", 18), ("mv1_col", 18), ("motion_mode", 2), ("compound_type", 3),
    ("interintra", 1), ("interintra_mode", 2), ("wedge_interintra", 1), ("wedge_index", 4), ("wedge_sign", 1), ("mask_type", 1),
    ("comp_group_idx", 1), ("compound_idx", 1), ("interp0", 2), ("interp1", 2), ("cmv_intra", 1), ("sh", 462)]
TX_FIELDS = [("plane", 2), ("x", PXW), ("y", PXW), ("txsz", 5), ("txtype", 4), ("skip", 1), ("lossless", 1), ("nnz", 11)]
LR_FIELDS = [("plane", 2), ("unit_row", SBW), ("unit_col", SBW), ("lr_type", 2), ("wiener", 42), ("sgr_set", 4), ("xqd", 16)]



def blk_views(d):
    """The views of the record's shared space (syn_pkg rec_sh_t) added to an unpacked record: palette colours, chroma
    unit motion, OBMC neighbours, warp sums. Which one holds data follows from the record (see syn_pkg)."""
    sh, w = d["sh"], 8 * PW
    m = (1 << w) - 1
    d.update(col_v=(sh >> 2 * w) & m, col_u=(sh >> w) & m, col_y=sh & m, cmv=sh & ((1 << 304) - 1), obmc=sh,
             ls=sh & ((1 << 224) - 1))
    return d



def pack_cmv(cmv):
    """blk_rec_t.cmv from the model's chroma_mv_units: unit k at [76k +: 76]."""
    v = 0
    if cmv and not cmv["intra"]:
        for k, u in enumerate(cmv["units"]):
            rf0, rf1 = u["ref"][0], (u["ref"][1] if u["ref"][1] >= 0 else 15)
            mv0 = u["mvs"][0]
            mv1 = u["mvs"][1] if len(u["mvs"]) > 1 else (0, 0)
            w = rf0 | (rf1 << 4) | ((mv0[0] & 0xFFFF) << 8) | ((mv0[1] & 0xFFFF) << 24) | ((mv1[0] & 0xFFFF) << 40) \
                | ((mv1[1] & 0xFFFF) << 56) | (u["interp"][0] << 72) | (u["interp"][1] << 74)
            v |= w << (76 * k)
    return v


def pack_ls(ls):
    """blk_rec_t.ls: the seven least-squares sums, 32-bit two's complement, A00 lowest."""
    if not ls:
        return 0
    v = 0
    for i, a in enumerate(ls):
        assert -(1 << 31) <= a < (1 << 31), f"ls sum {i} = {a} outside 32 bits"
        v |= (a & 0xFFFFFFFF) << (32 * i)
    return v


def pack_obmc(ob):
    """blk_rec_t.obmc from the model's obmc_neighbours, in pairs: above k at [120k +: 51], left k at [120k + 51 +: 51]."""
    v = 0
    if ob:
        for base, lst in ((0, ob["above"]), (1, ob["left"])):
            for k, e in enumerate(lst):
                w = 1 | (e["off"] << 1) | (e["step4"] << 6) | (e["ref"] << 11) | ((e["mv"][0] & 0xFFFF) << 15) \
                    | ((e["mv"][1] & 0xFFFF) << 31) | (e["interp"][0] << 47) | (e["interp"][1] << 49)
                v |= w << (120 * k + 51 * base)
    return v


def to_signed(v, bits):
    return v - (1 << bits) if v >> (bits - 1) else v


class RecDecoder(tm.TileDecoder):
    """Records what the RTL emits: per block and per transform block."""

    def __init__(self, hdr, data, frame=None):
        super().__init__(hdr, data, None, frame=frame)
        self.tx_recs = []
        self.lr_recs = []
        self.row_marks = []           # per superblock row: how many blocks, transform blocks and LR units came before it
        self.symlog = []
        self.idmap = {}
        for name in M.TABLES:
            e = M.MAP[name]

            def walk(v, depth, idx):
                if depth == len(e["dims"]):
                    self.idmap[id(v)] = (M.RTL_ROW[M.addr(name, *idx)], e["N"])
                else:
                    for i, sub in enumerate(v):
                        walk(sub, depth + 1, idx + [i])
            walk(self.cdf[name], 0, [])

    def sym(self, cdf, name):
        pre = list(cdf)
        v = super().sym(cdf, name)
        self.symlog.append((name, self.idmap.get(id(cdf), ("?", len(cdf) - 1)), v, pre, self.dec.range))
        return v

    def L(self, n, name):
        v = super().L(n, name)
        self.symlog.append((name, "L%d" % n, v))
        return v

    def NS(self, n, name):
        # same bit consumption as SymbolDecoder.read_ns, through L() so every bool lands in the symbol log
        w = tm.floor_log2(n) + 1
        m = (1 << w) - n
        v = self.L(w - 1, name)
        if v < m:
            return v
        return (v << 1) - m + self.L(1, name)

    def NS(self, n, name):
        # read_ns through L so the literal bits land in the symbol log (same bit sequence as the spec)
        w = n.bit_length()
        m = (1 << w) - n
        v = self.L(w - 1, name)
        if v < m:
            return v
        return (v << 1) - m + self.L(1, name)

    def predict_block(self, plane, startX, startY, txSz, x, y, subX, subY, sbMiRow, sbMiCol, stepX, stepY):
        self.tx_recs.append(dict(plane=plane, x=startX, y=startY, txsz=txSz, skip=self.skip, txtype=0, eob=0, quant=[],
                                 lossless=self.Lossless))

    def coeffs(self, plane, startX, startY, txSz):
        eob = super().coeffs(plane, startX, startY, txSz)
        segEob = 512 if txSz in (tm.TX_16X64, tm.TX_64X16) else min(1024, T.Tx_Width[txSz] * T.Tx_Height[txSz])
        rec = self.tx_recs[-1]
        rec["txtype"] = self.PlaneTxType if eob > 0 else 0
        rec["eob"] = eob
        rec["quant"] = list(self.Quant[:segEob]) if eob > 0 else [0] * segEob
        return eob

    def clear_cdef(self, r, c):                 # called at every superblock's start, before anything is read
        if c == self.h.MiColStart:
            self.row_marks.append((len(self.blocks), len(self.tx_recs), len(self.lr_recs)))
        super().clear_cdef(r, c)

    def read_lr_unit(self, plane, unitRow, unitCol):
        super().read_lr_unit(plane, unitRow, unitCol)
        key = (plane, unitRow, unitCol)
        t = self.LrType[key]
        self.lr_recs.append(dict(plane=plane, unit_row=unitRow, unit_col=unitCol, lr_type=t,
                                 wiener=self.LrWiener.get(key, [[0, 0, 0], [0, 0, 0]]) if t == tm.RESTORE_WIENER else [[0, 0, 0], [0, 0, 0]],
                                 sgr_set=self.LrSgrSet.get(key, 0) if t == tm.RESTORE_SGRPROJ else 0,
                                 xqd=self.LrSgrXqd.get(key, [0, 0]) if t == tm.RESTORE_SGRPROJ else [0, 0]))

    def decode_block(self, r, c, subSize):
        super().decode_block(r, c, subSize)
        self.blocks[-1]["qidx"] = self.CurrentQIndex
        self.blocks[-1]["dlf"] = list(self.DeltaLF)
        self.blocks[-1]["lossless"] = self.Lossless
        self.blocks[-1]["has_chroma"] = self.HasChroma
        self.blocks[-1]["fim"] = self.filter_intra_mode
        b = self.blocks[-1]
        b["col_y"] = list(self.palette_colors_y[:self.PaletteSizeY])
        b["col_u"] = list(self.palette_colors_u[:self.PaletteSizeUV])
        b["col_v"] = list(self.palette_colors_v[:self.PaletteSizeUV])
        b["cmap_y"], b["cmap_uv"] = self.ColorMapY, self.ColorMapUV
        h = self.h
        b["os"] = (min(T.Block_Width[subSize], (h.MiCols - c) * 4), min(T.Block_Height[subSize], (h.MiRows - r) * 4))




def paired(a, b):
    """What one engine must emit for tiles a and b (RecDecoders, each decoded alone) taken in turn by superblock rows."""
    assert len(a.row_marks) == len(b.row_marks), "two tiles of one tile row with different numbers of superblock rows"
    out = SimpleNamespace(h=a.h, blocks=[], tx_recs=[], lr_recs=[], coef_store_check=a.coef_store_check)
    for d in (a, b):
        d.row_marks.append((len(d.blocks), len(d.tx_recs), len(d.lr_recs)))
    for i in range(len(a.row_marks) - 1):
        for d in (a, b):
            for k, name in enumerate(("blocks", "tx_recs", "lr_recs")):
                getattr(out, name).extend(getattr(d, name)[d.row_marks[i][k]:d.row_marks[i + 1][k]])
    return out


def tile_groups(d, tl):
    """The frame's tiles as the engine takes them: lists of one or two positions in tl (TS_PAIR)."""
    if not PAIR:
        return [[k] for k in range(len(tl))]
    rows = {}
    for k, ti in enumerate(tl):
        rows.setdefault(d.tiles[ti][0].MiRowStart, []).append(k)
    out = []
    for ks in rows.values():
        ks.sort(key=lambda k: d.tiles[tl[k]][0].MiColStart)
        if PAIR == "next":
            out += [ks[i:i + 2] for i in range(0, len(ks), 2)]
        else:
            out += [[ks[i], ks[-1 - i]] for i in range(len(ks) // 2)] + ([[ks[len(ks) // 2]]] if len(ks) % 2 else [])
    return out


_feed_task = [None]


def start_feed(dut, coro):
    """Start a byte feeder for a tile, cancelling the previous tile's feeder first: a tile may carry trailing
    bytes the decoder never fetches (Argon streams do), which would leave the old feeder blocked and its bytes
    interleaving with the next tile's."""
    if _feed_task[0] is not None and not _feed_task[0].done():
        _feed_task[0].cancel()
    dut.in_valid.value = 0
    _feed_task[0] = cocotb.start_soon(coro)
    return _feed_task[0]

async def monitor_syms(dut, log):
    """Every accepted msac request: (row addr of the active sequencer, n, kind) and its symbol."""
    # requests may be accepted in the same cycle the previous response arrives: keep a FIFO, respond first
    pend = []
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.resp_valid.value) and pend:
            log.append(pend.pop(0) + (int(dut.resp_sym.value), int(dut.resp_rng.value)))
        if (int(dut.req_valid.value) or int(dut.req_lit.value)) and int(dut.req_ready.value):
            k = int(dut.sel_k.value)
            addr = int(dut.u_sq_k.l_addr.value) if k else int(dut.u_sq_c.l_addr.value)
            kind = 2 if int(dut.req_lit.value) else int(dut.req_kind.value)               # an equiprobable bool has no row, and goes out before the sequencer's registers know it
            pend.append(("k" if k else "c", 0 if kind == 2 else addr, 1 if kind == 2 else int(dut.req_n.value), kind))


async def monitor_tile_syms(dut, logs):
    """Per tile of the engine (0 / 1): every symbol's CDF row, size, kind, value and the range after it."""
    pend = []
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.resp_valid.value):
            pend[-1] = (pend[-1][0], pend[-1][1] + (int(dut.resp_sym.value),))
        if int(dut.u_msac.resp_wb_valid.value):          # with the symbol for an equiprobable bool, a clock later for the others
            t, rec = pend.pop(0)
            logs[t].append(rec + (int(dut.u_msac.resp_rng.value),))
        if (int(dut.req_valid.value) or int(dut.req_lit.value)) and int(dut.req_ready.value):
            sq = dut.u_sq_k if int(dut.sel_k.value) else dut.u_sq_c
            kind = 2 if int(dut.req_lit.value) else int(dut.req_kind.value)
            pend.append((int(dut.tile.value), (0, 1, 2) if kind == 2 else (int(sq.l_addr.value), int(dut.req_n.value), kind)))


async def monitor_nb(dut, log):
    """Every answered neighbour query: position/size and what blk_ctx returned."""
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.nb_valid.value):
            c = dut.u_ctx
            log.append(dict(r=int(c.q_r.value), c=int(c.q_c.value), bs=int(c.q_bs.value), au=int(dut.avail_u.value), al=int(dut.avail_l.value),
                            a_ymode=int(dut.a_ymode.value), l_ymode=int(dut.l_ymode.value), a_skip=int(dut.a_skip.value), l_skip=int(dut.l_skip.value),
                            a_misize=int(dut.a_misize.value), l_misize=int(dut.l_misize.value), a_txsz=int(dut.a_txsz.value), l_txsz=int(dut.l_txsz.value),
                            seg=(int(dut.seg_ul.value), int(dut.seg_u.value), int(dut.seg_l.value)),
                            lword=hex(int(c.l_word.value)), aword=hex(int(c.a_word.value))))


BP = None                                       # TS_BP: see the module's text
if os.environ.get("TS_BP"):
    _s, *_kv = os.environ["TS_BP"].split(",")
    BP = SimpleNamespace(seed=int(_s), ack=100, sb=0, feed=0, pal=0)
    for _k, _v in (x.split("=") for x in _kv):
        assert hasattr(BP, _k), f"TS_BP: {_k}?"
        setattr(BP, _k, int(_v))
    BP.n = collections.Counter(bp_ack=0, bp_sb=0, bp_gap=0, bp_fast=0)   # clocks a transform record stood before tx_ack, clocks of sb_hold, of gaps in the bytes; tiles started at once
    BP.rng = random.Random(BP.seed)              # the acknowledgements, holds and palettes
    BP.frng = random.Random(BP.seed + 1)         # the bytes
FAST_START = os.environ.get("TS_FAST_START") == "1"


def bp_gap():
    k = BP.frng.randint(1, 40) if BP and BP.frng.randrange(100) < BP.feed else 0
    if k: BP.n["bp_gap"] += k
    return k


HDR_MOVE = os.environ.get("TS_HDR_MOVE", "").split(":") if os.environ.get("TS_HDR_MOVE") else None
FEED_GAP = [int(x) for x in os.environ.get("TS_FEED_GAP", "0,0").split(",")]   # every N bytes, no bytes for M cycles (starvation)


async def feed_bytes(dut, data):
    dut.in_eos.value = 0
    for i, b in enumerate(data):
        if FEED_GAP[0] and i and i % FEED_GAP[0] == 0:
            dut.in_valid.value = 0
            await ClockCycles(dut.clk, FEED_GAP[1])
            await Timer(1, "ns")
        if BP and (n := bp_gap()):
            dut.in_valid.value = 0
            await ClockCycles(dut.clk, n)
            await Timer(1, "ns")
        dut.in_data.value = b
        dut.in_valid.value = 1
        while True:
            await ReadOnly()
            ok = int(dut.in_ready.value) == 1
            await RisingEdge(dut.clk)
            if ok:
                break
        await Timer(1, "ns")
    dut.in_valid.value = 0
    dut.in_eos.value = 1


async def feed_lanes(dut, lanes):
    """feed_bytes for the two byte lanes of a TPE = 2 build, each at its own pace. lanes: one or two tiles' bytes."""
    pos, gap = [0] * len(lanes), [0] * len(lanes)
    while True:
        v = e = data = 0
        for i, b in enumerate(lanes):
            if pos[i] >= len(b):
                e |= 1 << i
            elif gap[i]:
                gap[i] -= 1
            else:
                v |= 1 << i
                data |= b[pos[i]] << (8 * i)
        dut.in_valid.value, dut.in_eos.value, dut.in_data.value = v, e, data
        if e == (1 << len(lanes)) - 1:
            return
        await ReadOnly()
        while not (took := v & int(dut.in_ready.value)) and v | e == (1 << len(lanes)) - 1:
            await ValueChange(dut.in_ready)      # no lane is in a gap, so nothing can move before it changes: no need to look every clock
            await ReadOnly()
        await RisingEdge(dut.clk)
        for i in range(len(lanes)):
            if took >> i & 1:
                pos[i] += 1
                if FEED_GAP[0] and pos[i] % FEED_GAP[0] == 0:
                    gap[i] = FEED_GAP[1]
                if BP:
                    gap[i] += bp_gap()
        await Timer(1, "ns")


def gen(seed, w, h, fmt):
    rng = random.Random(seed)
    screen_env = os.environ.get("TS_SCREEN", "rand")      # 1 / 0 / rand
    # 8 and 10 bits only (K60-247): the draw had 12 in the third place, and the seeds keep every other choice
    args = dict(fmt=fmt, bd=rng.choice([8, 10, 10]), w=w, h=h, sb128=rng.random() < 0.3, tiles=rng.random() < 0.3,
                screen=(screen_env == "1") or (screen_env == "rand" and rng.random() < 0.5),
                lossless=rng.random() < 0.15, nolr=bool(os.environ.get("TS_NOLR")), frames=1)
    if fmt == "422":
        args["bd"] = rng.choice([10, 10])
    if os.environ.get("TS_BD"):
        args["bd"] = int(os.environ["TS_BD"])
    # TS_FORCE="qm_y=15;loop_filter_level=[20,20,9,0]": fields of the generated header set by hand (tools/gen_stream.py)
    args["force"] = {k.strip(): ast.literal_eval(v) for k, v in (f.split("=", 1) for f in os.environ.get("TS_FORCE", "").split(";") if f)}
    data, info = g.generate(seed, args)
    d = op.Decoder()
    d.feed_ivf(data)
    return d, args


def_rows = []                              # the frame's default CDF rows


async def serve_defaults(dut):
    """The bench's cdf_def: while the engine asks (def_rq), the rows go round, one a clock, each on def_q the clock after
    its number is on def_row. It starts at a row of its own, as an engine that joins another's round."""
    row = 700                              # in the order of the map; any order that comes round to every row will do
    dut.def_row.value = M.RTL_ROW[row]
    while True:
        await RisingEdge(dut.clk)
        if dut.def_rq.value.is_resolvable and int(dut.def_rq.value):
            dut.def_q.value = def_rows[row]
            row = (row + 1) % len(def_rows)
            dut.def_row.value = M.RTL_ROW[row]


async def move_header(dut, name, bit, clocks):
    for _ in range(int(clocks)):
        await RisingEdge(dut.clk)
    q = getattr(dut, name)
    q.value = int(q.value) ^ 1 << int(bit)


@cocotb.test()
async def tile_vs_model(dut):
    seeds_env = os.environ.get("TS_SEEDS", "1,2,3")
    seeds = [int(x) for x in seeds_env.split(",") if x] if "," in seeds_env else list(range(1, int(seeds_env) + 1))
    W = int(os.environ.get("TS_W", "128"))
    H = int(os.environ.get("TS_H", "96"))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("in_valid", "in_eos", "def_row", "def_q", "rb_en", "rb_addr", "rb_grp", "tile_start", "tx_ack", "cq_pop", "hdr", "ihdr", "blk_ack", "pm_slot", "pm_plane", "pm_x", "pm_y",
              "mf_we", "mf_wy8", "mf_wx8", "mf_went", "mf_dst_dist", "sp_we", "sp_wrow", "sp_wwc", "sp_wdata", "sb_hold", "two", "col_start_b", "col_end_b", "rb_tile"):
        if hasattr(dut, s):
            getattr(dut, s).value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    cocotb.start_soon(serve_defaults(dut))
    await RisingEdge(dut.clk)
    tpe2 = hasattr(dut, "in_ready") and len(dut.in_ready) == 2  # the build takes two tiles (TPE = 2)
    assert tpe2 or not (PAIR or SCRUB), "TS_PAIR / TS_SCRUB need the TPE=2 build"
    if SCRUB:
        import tile_state
        cocotb.start_soon(tile_state.scrub(dut, int(SCRUB)))
    stats = dict(tiles=0, blocks=0, txblocks=0, coefs=0, lrunits=0, palblocks=0, palpix=0, own_clocks=0, wide_inter=0)
    row_reset = [0]                                            # clears of the left contexts in a clock in which a skipped block's reset writes them (BUG-78)

    async def clears():
        while True:
            await RisingEdge(dut.u_ctx.clear_left)
            await ReadOnly()
            row_reset[0] += int(dut.u_ctx.rstt.value) == 3 and not int(dut.rst.value)     # R_L
    if hasattr(dut, "u_ctx"):
        cocotb.start_soon(clears())
    need = features.Need("syntax")                              # TS_NEED: what the frames parsed here must bring
    symlog = []
    debug = bool(os.environ.get("TS_DEBUG"))
    nblog = []
    if debug:
        cocotb.start_soon(monitor_syms(dut, symlog))
        cocotb.start_soon(monitor_nb(dut, nblog))

    def dump(dec):
        if not debug:
            return
        # normalise both logs to (kind, addr, n, value) and show the first divergence with context
        mnorm = []
        mcdf = {}
        for i_, entry in enumerate(dec.symlog):
            pass
        for name, where, v, *rest in dec.symlog:
            if isinstance(where, str) and where.startswith("L"):
                n = int(where[1:])
                for i in range(n - 1, -1, -1):
                    mnorm.append(("B", 0, 1, (v >> i) & 1, name))
            elif where[0] == "?":
                mnorm.append(("F", 0, 1, v, name))
            else:
                mnorm.append(("S", where[0], where[1] - 1, v, name))
                if rest and where[0] not in mcdf:
                    mcdf[where[0]] = rest[0]          # the model's CDF row content at its first use
        rnorm = []
        rrng = []
        for master, addr, n, kind, sym, rng in symlog:
            rnorm.append(("B" if kind == 2 else "F" if kind == 1 else "S", addr if kind == 0 else 0, n if kind == 0 else 1, sym, master))
            rrng.append(rng)
        mrng = []
        for name, where, v, *rest in dec.symlog:
            if isinstance(where, str) and where.startswith("L"):
                mrng.extend([None] * int(where[1:]))
            else:
                mrng.append(rest[1] if len(rest) > 1 else None)
        first = None
        for i in range(min(len(mnorm), len(rnorm))):
            if mnorm[i][:4] != rnorm[i][:4]:
                first = i
                break
        if first is None:
            first = min(len(mnorm), len(rnorm))
        dut._log.info(f"first divergence at symbol {first} (model {len(mnorm)} symbols, rtl {len(rnorm)})")
        for x in nblog[-3:]:
            dut._log.info(f"  NB {x}")
            r, c = x["r"], x["c"]
            S = dec.SegmentIds
            nb = dict(ul=S[r - 1][c - 1] if r > 0 and c > 0 else None, u=S[r - 1][c] if r > 0 else None, l=S[r][c - 1] if c > 0 else None)
            dut._log.info(f"     model SegmentIds at ({r},{c}): {nb}; MiSizes above/left: "
                          f"{dec.MiSizes[r - 1][c] if r > 0 else None}/{dec.MiSizes[r][c - 1] if c > 0 else None}")
        dut._log.info(f"  model blocks so far: {[(b['r'], b['c'], b['size'], b['seg'], b['skip']) for b in dec.blocks[:24]]}")
        for b in dec.blocks[:8]:
            dut._log.info(f"  MODEL BLK r={b['r']} c={b['c']} size={b['size']} skip={b['skip']} ymode={b['ymode']} tx={b['tx']}")
        for i in range(max(0, first - 20), min(first + 8, max(len(mnorm), len(rnorm)))):
            m = mnorm[i] if i < len(mnorm) else None
            r = rnorm[i] if i < len(rnorm) else None
            mr = mrng[i] if i < len(mrng) else None
            rr = rrng[i] if i < len(rrng) else None
            dut._log.info(f"  {i:5d} {'!!' if (m is None or r is None or m[:4] != r[:4]) else '  '} model {m}  rtl {r}  range model/rtl {mr}/{rr}{' <-- RANGE DIFFERS' if (mr is not None and rr is not None and mr != rr) else ''}")
        # CDF rows used up to and including the divergence: the model's row as first used vs the RTL's defaults
        seen = set()
        for i in range(0, min(first + 1, len(mnorm))):
            if mnorm[i][0] != "S" or mnorm[i][1] in seen:
                continue
            seen.add(mnorm[i][1])
            addr = mnorm[i][1]
            n = mnorm[i][2] + 1
            rtl_def = M.unpack_row(def_rows[M.MAP_ROW[addr]], n)
            same = "same" if list(mcdf.get(addr, [])) == list(rtl_def) else "DIFFERENT"
            dut._log.info(f"  CDF row {addr} ({mnorm[i][4]}): {same}; model first-use {mcdf.get(addr)}; the bench's default {rtl_def}")
    # real streams (TS_IVF=a.ivf,b.obu): every tile of every frame, records compared like the generated ones
    ivfs = [p for p in os.environ.get("TS_IVF", "").split(",") if p]
    jobs = []
    only = {}                                                    # label -> the frames of that stream (path@first[-last])
    if ivfs:
        for path in ivfs:
            path, _, fr = path.partition("@")
            if fr:
                a, _, b = fr.partition("-")
                only[os.path.basename(path)] = set(range(int(a), int(b or a) + 1))
            d = op.Decoder()
            with open(path, "rb") as fh:
                raw = fh.read()
            if path.endswith(".obu"):
                d.feed_annexb(raw)
            else:
                if path.endswith(".obu"):
                    d.feed_annexb(raw)
                else:
                    d.feed_ivf(raw)
            jobs.append((os.path.basename(path), d, dict(bd=d.tiles[0][0].BitDepth)))
    else:
        for seed in seeds:
            fmt = os.environ.get("TS_FMT") or random.Random(seed * 7).choice(["420", "444", "mono", "422"])
            d, args = gen(seed, W, H, fmt)
            jobs.append((f"seed {seed} {fmt}", d, args))
    for label, d, args in jobs:
        frames = list(getattr(d, "frames", None) or [list(range(len(d.tiles)))])
        frame_of = {ti: fi for fi, tl in enumerate(frames) for ti in tl}
        frames_sel = only.get(label) or {int(x) for x in os.environ.get("TS_FRAMES", "").split(",") if x}   # decoded-frame indices to run (default all)
        # the frame sequence: CDFs, the segmentation map and the motion field a frame inherits (seq_model), as the host
        # will program them; frames with show_existing_frame only update the sequence state
        seq = sm.SequenceState()
        hdr_iter = iter(getattr(d, "frame_headers", []))
        for fi, tl in enumerate(frames):
            if frames_sel and fi > max(frames_sel):
                break                       # nothing after the last frame asked for is needed (the model alone took hours on a 240-frame clip)
            h = None
            for h in hdr_iter:
                if h.show_existing_frame:
                    seq.show_existing(h)
                    continue
                break
            if h is None or h.show_existing_frame:
                h = d.tiles[tl[0]][0]
            ctx = seq.start_frame(h)
            if frames_sel and fi not in frames_sel:
                decs = [RecDecoder(d.tiles[ti][0], d.tiles[ti][1], frame=ctx) for ti in tl]
                for dec in decs:
                    dec.decode_tile()
                seq.end_frame(h, [sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)) for k, dec in enumerate(decs)], frame_cdfs=ctx.cdfs)
                continue
            loaded = [False]
            rows = M.rows_of(ctx.cdfs) if ctx.cdfs is not None else M.default_rows(h.base_q_idx)
            await load_frame_state(dut, h, ctx)
            decoders = [None] * len(tl)
            ran = []

            async def run_tiles(grp, decs, dec, tag, raw=None, syms=None):
                """The tiles at positions grp of tl through the engine: records against dec. Returns the clocks from the
                tile start to tile_done."""
                th = d.tiles[tl[grp[0]]][0]
                two = len(grp) == 2
                dut.hdr.value = pack(HDR_FIELDS, hdr_vals(th, decs[0], fi))
                dut.ihdr.value = pack(IHDR_FIELDS, ihdr_vals(th))
                if tpe2:
                    dut.two.value = int(two)
                    # without a second tile its columns are noise: nothing may read them
                    dut.col_start_b.value, dut.col_end_b.value = ((lambda t: (t.MiColStart, t.MiColEnd))(d.tiles[tl[grp[1]]][0]) if two else (5, 9))
                # the frame's starting CDFs (the defaults for base_q_idx, or the primary reference's saved ones)
                if not (FAST_START and loaded[0]):
                    def_rows[:] = rows
                    await RisingEdge(dut.clk)
                elif BP: BP.n["bp_fast"] += 1
                loaded[0] = True
                symlog.clear()
                nblog.clear()
                pbase = prof_read(dut) if PROF else None
                dut.tile_start.value = 1
                await RisingEdge(dut.clk)
                await Timer(1, "ns")
                dut.tile_start.value = 0
                if FAST_START:                          # msac still asks for the tile before's bytes in the clock of its init
                    dut.in_valid.value = 0
                    dut.in_eos.value = 0
                    await RisingEdge(dut.clk)
                    await Timer(1, "ns")
                if tpe2:
                    start_feed(dut, feed_lanes(dut, [d.tiles[tl[j]][1] for j in grp]))
                else:
                    start_feed(dut, feed_bytes(dut, d.tiles[tl[grp[0]]][1]))
                if HDR_MOVE:                            # planted: must end the run (rtl/tile_syntax.sv)
                    cocotb.start_soon(move_header(dut, *HDR_MOVE))
                symlog.clear()
                mon = cocotb.start_soon(monitor_tile_syms(dut, syms)) if syms is not None else None
                try:
                    clocks = await collect(dut, dec, tag, stats, raw)
                except AssertionError:
                    if not two:
                        dump(dec)
                    raise
                await (Timer(1, "ns") if FAST_START else ClockCycles(dut.clk, 4))
                if mon is not None:
                    mon.cancel()
                if PROF:
                    pcur = prof_read(dut)
                    # what a 64-line superblock row of the tile holds (the stream's, not the RTL's): block records,
                    # transform records, those with coefficients, their eob sum and non-zero coefficients
                    for m in dec.blocks:
                        pcur[("row_blk", str(m["r"] >> 4))] = pcur.get(("row_blk", str(m["r"] >> 4)), 0) + 1
                    for m in dec.tx_recs:
                        sr = str((m["y"] << (dec.h.subsampling_y if m["plane"] else 0)) >> 6)
                        pcur[("row_tx", sr)] = pcur.get(("row_tx", sr), 0) + 1
                        if not m["skip"] and m["eob"] > 0:
                            pcur[("row_txnz", sr)] = pcur.get(("row_txnz", sr), 0) + 1
                            pcur[("row_eob", sr)] = pcur.get(("row_eob", sr), 0) + m["eob"]
                            pcur[("row_nz", sr)] = pcur.get(("row_nz", sr), 0) + sum(1 for v in m["quant"] if v)
                    prof_write(f"{label} frame {fi} tile {grp[0]}", grp[0], pbase, pcur)
                return clocks

            for grp in tile_groups(d, tl):
                k, ti = grp[0], tl[grp[0]]
                two = len(grp) == 2
                th = d.tiles[ti][0]
                tag0 = f"{label} bd{args['bd']} frame {fi} tile {ti} ({th.MiColStart},{th.MiRowStart})" + (f" + tile {tl[grp[1]]}" if two else "")
                decs = [RecDecoder(*d.tiles[tl[j]], frame=ctx) for j in grp]
                for x in decs:
                    x.decode_tile()
                ran += [SimpleNamespace(h=x.h, blocks=x.blocks, tx_count=x.tx_count, qm_seq=x.qm_seq, LrType=x.LrType, cdef_idx=x.cdef_idx) for x in decs]
                dec = paired(*decs) if two else decs[0]
                raw = [[], []] if two else None
                syms = [[], []] if two and TWIN_SYMS else None
                clocks = await run_tiles(grp, decs, dec, tag0, raw, syms)
                stats["pairs"] = stats.get("pairs", 0) + int(two)
                if not th.FrameIsIntra:
                    stats["inter_blocks"] = stats.get("inter_blocks", 0) + sum(1 for b in dec.blocks if b.get("inter"))
                    stats["inter_frames"] = stats.get("inter_frames", 0) + (1 if k == 0 else 0)
                for t, j in enumerate(grp):
                    # the frame's saved CDFs: the working store after this tile, read back as the host will (rb port); of a
                    # pair always both
                    if (two or j == h.context_update_tile_id) and not FAST_START and os.environ.get("TS_RB", "1") == "1" and hasattr(dut, "rb_en"):
                        await check_cdf_readback(dut, decs[t], tag0, stats, t)
                    decoders[j] = sm.TileSummary(decs[t], keep_cdf=(j == h.context_update_tile_id))
                if two and TWIN:
                    # each of the two alone on the same engine: every bit of every record, every coefficient (and with
                    # TS_TWIN=syms every symbol) as in the pair; and the clocks
                    alone = []
                    for t, j in enumerate(grp):
                        r1, s1 = [[], []], ([[], []] if TWIN_SYMS else None)
                        alone.append(await run_tiles([j], [decs[t]], decs[t], f"{tag0}: tile {tl[j]} alone", r1, s1))
                        # compared kind by kind: where a block's end falls among its transform blocks' records depends on
                        # when those are taken (K60-231)
                        for x in (raw[t], r1[0]):
                            x.sort(key=lambda e: e[0])
                        assert not r1[1] and len(r1[0]) == len(raw[t]), f"{tag0}: {len(raw[t])} records of tile {tl[j]} in the pair, {len(r1[0])} alone"
                        bad = next((i for i, (x, y) in enumerate(zip(raw[t], r1[0])) if x != y), None)
                        assert bad is None, f"{tag0}: record {bad} of tile {tl[j]}: in the pair {raw[t][bad]}, alone {r1[0][bad]}"
                        stats["twin_records"] = stats.get("twin_records", 0) + len(r1[0])
                        if TWIN_SYMS:
                            assert s1[0] and syms[t] == s1[0], f"{tag0}: the symbols of tile {tl[j]} differ, {len(syms[t])} in the pair, {len(s1[0])} alone"
                            stats["twin_syms"] = stats.get("twin_syms", 0) + len(s1[0])
                    sw = 2 * (len(decs[0].row_marks) - 1) - 1
                    dut._log.info(f"{tag0}: TWIN pair {clocks} clocks, alone {alone[0]} + {alone[1]} = {sum(alone)}, difference {clocks - sum(alone)}, {sw} switches")
                del dec, decs
            need.add(label, ran[0].h, ran)
            seq.end_frame(h, decoders, frame_cdfs=ctx.cdfs)
    assert not PAIR or stats.get("pairs"), "TS_PAIR: no tile row with two tiles in these streams"
    # the engine's own clocks (not waiting for this bench's acknowledgements) against the suite's budget (tools/nightly.sh)
    if os.environ.get("TS_CLK_MAX"):
        assert stats["own_clocks"] <= int(os.environ["TS_CLK_MAX"]), f"{stats['own_clocks']} own clocks, budget {os.environ['TS_CLK_MAX']}"
    assert stats["tiles"] > 0, "no tile was decoded by the RTL (TS_IVF, TS_FRAMES, TS_SEEDS): not a pass"
    need.close(dut._log.info)
    dut._log.info(f"OK: {stats | dict(row_reset=row_reset[0]) | (dict(BP.n) if BP else {})}")


class LrWire:
    """A restoration unit's record from its bytes, as rtl/lr_send.sv describes them: the bench's own reading of the wires."""
    def __init__(self):
        self.got = []

    def clock(self, v, d):
        """The whole record (lr_rec_t's bits) in the clock of its last byte, else None."""
        if not v:
            return None
        self.got.append(d)
        kind = self.got[0] >> 6
        if len(self.got) < {1: 8, 2: 6}.get(kind, 3):
            return None
        w = int.from_bytes(bytes(self.got + [0] * (8 - len(self.got))), "big"); self.got = []
        pos = w >> 42                                        # {lr_type 2, plane 2, unit_row 9, unit_col 9}
        f = dict(plane=pos >> 18 & 3, unit_row=pos >> 9 & 511, unit_col=pos & 511, lr_type=kind, wiener=0, sgr_set=0, xqd=0)
        if kind == 1:
            f["wiener"] = w & (1 << 42) - 1
        elif kind == 2:
            f["sgr_set"], f["xqd"] = w >> 38 & 15, w >> 22 & 0xFFFF
        return pack(LR_FIELDS, f)


async def read_rows(dut):
    """Every row of a working CDF store through the read-back port (dec_top's lane rb_sel, or tile_syntax's rb_tile), a group
    asked for every clock, each on rb_data (tile_syntax: rec_w's lower 64 bits) two clocks after its request."""
    asks = [(i, g) for i in range(M.ROWS) for g, _ in M.row_groups(i, 0)]
    got = [[] for _ in range(M.ROWS)]
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    for n in range(len(asks) + 2):
        dut.rb_en.value = n < len(asks)
        if n < len(asks):
            dut.rb_addr.value, dut.rb_grp.value = M.RTL_ROW[asks[n][0]], asks[n][1]
        await ReadOnly()
        if n >= 2:
            got[asks[n - 2][0]].append(int(dut.rb_data.value) if hasattr(dut, "rb_data") else int(dut.rec_w.value) & (1 << 64) - 1)
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
    return [M.row_of_groups(i, g) for i, g in enumerate(got)]


async def check_cdf_readback(dut, dec, tag0, stats, tile=0):
    """Every row of the working CDF store after a tile equals the model's adapted CDFs (counters included)."""
    want = M.rows_of(dec.cdf)
    if hasattr(dut, "rb_tile"):
        dut.rb_tile.value = tile
    bad = [i for i, v in enumerate(await read_rows(dut)) if v != want[i]]
    if bad:
        name = next(n for n in M.TABLES if M.MAP[n]["base"] <= bad[0] < M.MAP[n]["base"] + M.MAP[n]["rows"])
        raise AssertionError(f"{tag0}: {len(bad)} CDF rows of its tile {tile} differ after the tile, first row {bad[0]} ({name}+{bad[0] - M.MAP[name]['base']})")
    stats["rb_rows"] = stats.get("rb_rows", 0) + M.ROWS


async def load_frame_state(dut, h, ctx):
    """The frame-side state of an inter frame into the DUT's band memories: the previous segmentation map (3 bits per
    4x4, 16 per word; zeros when there is none) and the motion field (one entry per 8x8 and reference; valid = 0 for
    the spec's MV_INVALID). Intra frames clear both (nothing reads them)."""
    if h.FrameIsIntra and not hasattr(dut, "sp_we"):
        return
    prev = ctx.prev_segment_ids
    rows, cols = h.MiRows, h.MiCols
    for r in range(rows):
        for wc in range((cols + 15) // 16):
            w = 0
            if prev is not None:
                for k in range(16):
                    c = wc * 16 + k
                    if c < cols:
                        w |= (prev[r][c] & 7) << (3 * k)
            dut.sp_we.value = 1
            dut.sp_wrow.value = r
            dut.sp_wwc.value = wc
            dut.sp_wdata.value = w
            await RisingEdge(dut.clk)
    dut.sp_we.value = 0
    mf = ctx.mf_saved
    if not h.FrameIsIntra:
        dut.mf_dst_dist.value = mf_dst_word(ctx.mf_dst) if mf is not None else 0
        for y8 in range(rows >> 1):                 # the field is (MiRows >> 1) x (MiCols >> 1); one more row or column
            for x8 in range(cols >> 1):             # aliases onto row / column 0 of an exactly-sized band (test1861 frame 7)
                e = mf[y8][x8] if (mf is not None and y8 < len(mf) and x8 < len(mf[y8])) else None
                dut.mf_we.value = 1
                dut.mf_wy8.value = y8
                dut.mf_wx8.value = x8
                dut.mf_went.value = mf_ent(*e) if e else 0
                await RisingEdge(dut.clk)
        dut.mf_we.value = 0


def as_raw(kind, bits):
    """A record as compared between two runs of the RTL: every bit, but for a cdef_idx that is not valid (cdef_valid 0) and
    the palette colours past a plane's palette size, which are left over from an earlier palette block (nobody reads them)."""
    if kind == "blk":
        r = unpack(BLK_FIELDS, bits)
        if not r["cdef_valid"]:
            r["cdef_idx"] = 0
        if not r["is_inter"] and not r["intrabc"]:                   # sh = {col_v, col_u, col_y}, colour k at [PW k +: PW]
            for at, n in ((0, r["pal_y"]), (8 * PW, r["pal_uv"]), (16 * PW, r["pal_uv"])):
                r["sh"] &= ~(((1 << 8 * PW) - (1 << PW * n)) << at)
        return tuple(sorted(r.items()))
    return bits


def own_clocks(dut):
    return sum(int(dut.prof_clk[i].value) for i in range(3, len(PROF_CLK)) if i != 9)     # as tile_syntax's p_own: no wait, no tile start or end


# how a record travels (syn_pkg brec_*): with blk_info its event part and main word, then the extension words
REC_E = [("qidx", 8), ("delta_lf", 28), ("c", MIW), ("bsize", 5)]
REC_M = [("xn", 3), ("r", MIW), ("skip", 1), ("seg", 3), ("has_chroma", 1), ("is_inter", 1), ("intrabc", 1), ("ymode", 5), ("cdef_valid", 1), ("cdef_idx", 3), ("cdef_units", 4)]
REC_P = [("mv_row", 18), ("mv_col", 18), ("mv1_row", 18), ("mv1_col", 18), ("ref0", 4), ("ref1", 4), ("motion_mode", 2), ("compound_type", 3), ("interintra", 1),
         ("interintra_mode", 2), ("wedge_interintra", 1), ("wedge_index", 4), ("wedge_sign", 1), ("mask_type", 1), ("interp0", 2), ("interp1", 2), ("cmv_intra", 1)]
REC_I = [("unused", 66), ("uvmode", 4), ("angle_y", 3), ("angle_uv", 3), ("cfl_u", 6), ("cfl_v", 6), ("use_fi", 1), ("fi_mode", 3), ("pal_y", 4), ("pal_uv", 4)]
REC_X = 120


def rec_pieces(bits):
    """What the wires must carry for a block record: the value beside blk_info, and the extension words."""
    d = unpack(BLK_FIELDS, bits); sh = d["sh"]
    inter, n = d["is_inter"] and not d["intrabc"], 0
    if inter and d["motion_mode"] == 1:
        n = max([k + 1 for k in range(4) if sh >> REC_X * k & 1 or sh >> REC_X * k + 51 & 1], default=0)
    elif inter and d["motion_mode"] == 2:
        n = 2
    elif inter:
        n = {0: 0, 1: 1, 2: 2, 3: 3, 4: 3}[max([k + 1 for k in range(4) if sh >> 76 * k & 15], default=0)]
    elif not d["intrabc"]:
        n = 2 if d["pal_uv"] else 1 if d["pal_y"] else 0
    d.update(xn=n, unused=0)
    first = pack(REC_E + REC_M + (REC_P if d["is_inter"] or d["intrabc"] else REC_I), {k: v for k, v in d.items() if k in REC_NAMES})
    return first, [sh >> REC_X * k & (1 << REC_X) - 1 for k in range(n)]


REC_NAMES = {k for k, _ in REC_E + REC_M + REC_P + REC_I}


async def watch_blocks(dut, tile_of, seen):
    """The block records at each block's end (compared with the model by the caller), and that the wires carry the same."""
    words, sent, ended = [], 0, 0
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if words:
            w, got = words.pop(0), int(dut.rec_w.value) & (1 << REC_X) - 1
            assert got == w, f"block record {sent - 1}: extension word on the wires {got:x}, in the engine {w:x}"
        if int(dut.blk_info.value):
            assert not words, f"block record {sent} before the last word of the one ahead"
            first, words = rec_pieces(int(dut.blk_rec.value))
            assert int(dut.rec_w.value) == first, f"block record {sent}: on the wires {int(dut.rec_w.value):x}, in the engine {first:x}"
            sent += 1
        if int(dut.blk_done.value):
            ended += 1
            assert sent == ended, f"{ended} blocks have ended, {sent} records have been on the wires"
            seen.append((tile_of(), int(dut.blk_rec.value)))


async def bp_drive(dut):
    """TS_BP: tx_ack and sb_hold."""
    dut.sb_hold.value = 0
    ack = n = hold = 0
    was_sb = False
    while True:
        if n == 0:
            ack, n = int(BP.rng.randrange(100) < BP.ack), BP.rng.randint(1, 12)
        n -= 1
        dut.tx_ack.value = ack
        if BP.sb and not SCRUB:
            sb = int(dut.st.value) == 2                                      # T_SB
            if sb and not was_sb:
                hold = BP.rng.randint(0, BP.sb)
            elif hold:
                hold -= 1
            was_sb = sb
            dut.sb_hold.value = int(hold > 0); BP.n["bp_sb"] += hold > 0
        await RisingEdge(dut.clk)
        await Timer(1, "ns")


async def bp_take(dut, tile_of, q):
    """TS_BP: the records taken, each a tx_done with tx_ack."""
    while True:
        await RisingEdge(dut.clk)
        await Timer(2, "ns")
        done = int(dut.tx_done.value)
        BP.n["bp_ack"] += done and not int(dut.tx_ack.value)
        if done and int(dut.tx_ack.value):
            q.append((tile_of(), int(dut.tx_rec.value)))


async def bp_pop(dut, q, out):
    """TS_BP: the coefficients of the records in q, popped behind them -> out."""
    while True:
        while not q:
            await RisingEdge(dut.clk)
            await Timer(3, "ns")
        t, bits = q[0]
        ent = []
        for _ in range(unpack(TX_FIELDS, bits)["nnz"]):
            dut.cq_pop.value = 1
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            dut.cq_pop.value = 0
            d = int(dut.cq_data.value)
            ent.append((d >> 21, to_signed(d & 0x1FFFFF, 21)))
        out.append((t, bits, ent))
        q.pop(0)


async def bp_pal(dut, dec, tag0, stats, maps):
    """TS_BP: palette blocks let go while a slot is free for the next (tile_engines), their maps read behind them. maps[0]:
    those not read yet."""
    todo, made, read = [], 0, 0                                              # model blocks whose map waits to be read

    async def let_go():
        nonlocal made
        blocks = iter([b for b in dec.blocks if b["pal"][0] or b["pal"][1]])
        while True:
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            if int(dut.pal_hold.value):
                m = next(blocks, None)
                assert m is not None, f"{tag0}: RTL holds a palette block beyond the model's last"
                if n := BP.rng.randint(0, BP.pal):
                    await ClockCycles(dut.clk, n)
                while made + 1 - read > 3:                                   # the slot for the next one is still being read
                    await RisingEdge(dut.clk)
                await Timer(1, "ns")
                todo.append(m)
                made += 1
                maps[0] += 1
                dut.blk_ack.value = 1
                await RisingEdge(dut.clk)
                await Timer(1, "ns")
                dut.blk_ack.value = 0
    lg = cocotb.start_soon(let_go())
    try:
        while True:
            await RisingEdge(dut.clk)
            await Timer(2, "ns")
            if not todo:
                continue
            m = todo.pop(0)
            dut.pm_slot.value = read % 4
            for plane, cm in ((0, m["cmap_y"]), (1, m["cmap_uv"])):
                if not m["pal"][plane]:
                    continue
                osw, osh = m["os"]
                if plane:
                    osw >>= dec.h.subsampling_x
                    osh >>= dec.h.subsampling_y
                    osw += 2 if (T.Block_Width[m["size"]] >> dec.h.subsampling_x) < 4 else 0
                    osh += 2 if (T.Block_Height[m["size"]] >> dec.h.subsampling_y) < 4 else 0
                for y in range(osh):
                    for x in range(osw):
                        dut.pm_plane.value, dut.pm_x.value, dut.pm_y.value = plane, x, y
                        await RisingEdge(dut.clk)
                        await Timer(2, "ns")
                        v = int(dut.pm_idx.value)
                        assert v == cm[y][x], f"{tag0} palette block at ({m['r']},{m['c']}) plane {plane}: map ({y},{x}) {v}, model {cm[y][x]}"
                stats["palpix"] += osw * osh
            stats["palblocks"] += 1
            read += 1
            maps[0] -= 1
    finally:
        lg.cancel()


async def collect(dut, dec, tag0, stats, raw=None):
    if BP is None:
        return await collect_(dut, dec, tag0, stats, raw)
    tile_of = (lambda: int(dut.tile.value)) if hasattr(dut, "tile") else (lambda: 0)
    q, out, maps = [], [], [0]
    tasks = [cocotb.start_soon(c) for c in (bp_drive(dut), bp_take(dut, tile_of, q), bp_pop(dut, q, out), bp_pal(dut, dec, tag0, stats, maps))]
    try:
        cycles = await collect_(dut, dec, tag0, stats, raw, (q, out, maps))
    finally:
        for t in tasks:
            t.cancel()
    await Timer(1, "ns")
    for s in ("tx_ack", "blk_ack", "cq_pop", "sb_hold"):
        getattr(dut, s).value = 0
    return cycles


async def collect_(dut, dec, tag0, stats, raw=None, bp=None):
            tile_of = (lambda: int(dut.tile.value)) if hasattr(dut, "tile") else (lambda: 0)
            pal_slot = 0                           # colour-map slots are used in turn from the tile start (K60-213)
            blk_i = 0
            tx_i = 0
            lr_i = 0
            lr_wire = LrWire()
            cq_popped = 0
            own0 = own_clocks(dut)
            cycles = 0
            idle = 0
            # a block may end while its last transform block's record waits, or its coefficients are popped below (K60-231):
            # blk_done, one clock long, has its own watcher
            seen = []
            watcher = cocotb.start_soon(watch_blocks(dut, tile_of, seen))
            tile_end = False                       # TS_BP: tile_done has been, records are still being read
            acked = False                          # the clock that took an acknowledgement is looked at too: the engine goes on in it
            while True:
                if not acked:
                    await RisingEdge(dut.clk)
                acked = False
                await ReadOnly()
                cycles += 1
                idle += 1
                if idle > 100_000 + 4_000 * FEED_GAP[1]:                # (a starved feed: a large block's bytes take that long)
                    state = (f"tile st={int(dut.st.value)} blk st={int(dut.u_blk.st.value)} coef st={int(dut.u_coef.st.value)} "
                             f"ctx q/w/t/r={int(dut.u_ctx.qst.value)}/{int(dut.u_ctx.wst.value)}/{int(dut.u_ctx.tst.value)}/{int(dut.u_ctx.rstt.value)} "
                             f"msac st={int(dut.u_msac.state.value)} wcnt={int(dut.u_msac.wcnt.value)} eos={int(dut.u_msac.eos.value)} "
                             f"k_busy={int(dut.k_busy.value)} sel_k={int(dut.sel_k.value)} tx_done={int(dut.tx_done.value)} "
                             f"sp={int(dut.sp.value)} blk_active={int(dut.blk_active.value)}")
                    raise AssertionError(f"{tag0}: hang after {blk_i} blocks / {tx_i} tx blocks (model: {len(dec.blocks)} / {len(dec.tx_recs)}); {state}")
                if int(dut.err_golomb.value) or int(dut.err_ibc.value) or int(dut.err_pad.value):
                    raise AssertionError(f"{tag0}: RTL reports an error in the stream (Golomb {int(dut.err_golomb.value)}, block copy {int(dut.err_ibc.value)}, bytes ran out {int(dut.err_pad.value)})")
                done = int(dut.tile_done.value)
                if bp:
                    tile_end = tile_end or done
                    done = tile_end and not (bp[0] or bp[1] or bp[2][0])
                elif int(dut.pal_hold.value):
                    # palette block held: read the onscreen colour index map(s) through pm_*, compare, release
                    idle = 0
                    got = unpack(BLK_FIELDS, int(dut.blk_rec.value))
                    assert blk_i < len(dec.blocks), f"{tag0}: RTL holds a palette block beyond the model's last block"
                    m = dec.blocks[blk_i]
                    await Timer(1, "ns")
                    dut.pm_slot.value = pal_slot
                    for plane, size_key, cmap_key in ((0, "pal_y", "cmap_y"), (1, "pal_uv", "cmap_uv")):
                        if got[size_key] == 0:
                            continue
                        cm = m[cmap_key]
                        assert cm is not None, f"{tag0} block {blk_i}: RTL has a {cmap_key} but the model has none"
                        osw, osh = m["os"]
                        if plane:
                            osw >>= dec.h.subsampling_x
                            osh >>= dec.h.subsampling_y
                            if (T.Block_Width[m["size"]] >> dec.h.subsampling_x) < 4:
                                osw += 2
                            if (T.Block_Height[m["size"]] >> dec.h.subsampling_y) < 4:
                                osh += 2
                        bad = []
                        for y in range(osh):
                            for x in range(osw):
                                dut.pm_plane.value = plane
                                dut.pm_x.value = x
                                dut.pm_y.value = y
                                await RisingEdge(dut.clk)
                                await ReadOnly()
                                v = int(dut.pm_idx.value)
                                if v != cm[y][x]:
                                    bad.append((y, x, v, cm[y][x]))
                                await Timer(1, "ns")
                        assert not bad, f"{tag0} block {blk_i} at ({m['r']},{m['c']}) plane {plane}: {len(bad)} colour-map mismatches (y, x, rtl, model), first {bad[:8]}"
                        stats["palpix"] += osw * osh
                    stats["palblocks"] += 1
                    pal_slot = (pal_slot + 1) % 4
                    dut.blk_ack.value = 1
                    await RisingEdge(dut.clk)
                    await Timer(1, "ns")
                    dut.blk_ack.value = 0
                    acked = True
                    continue
                while seen:
                    idle = 0
                    blk_tile, blk_bits = seen.pop(0)
                    got = blk_views(unpack(BLK_FIELDS, blk_bits))
                    assert blk_i < len(dec.blocks), f"{tag0}: RTL produced extra block {got}"
                    m = dec.blocks[blk_i]
                    exp = dict(r=m["r"], c=m["c"], bsize=m["size"], skip=m["skip"], seg=m["seg"], lossless=m["lossless"],
                               has_chroma=m["has_chroma"], ymode=m["ymode"], uvmode=m["uvmode"], angle_y=m["angle"][0],
                               angle_uv=m["angle"][1], cfl_u=m["cfl"][0], cfl_v=m["cfl"][1], use_fi=m["fi"], fi_mode=m["fim"] if m["fi"] else 0,
                               txsz=m["tx"], qidx=m["qidx"], dlf=m["dlf"],
                               pal_y=m["pal"][0], pal_uv=m["pal"][1], col_y=m["col_y"], col_u=m["col_u"], col_v=m["col_v"],
                               is_inter=m.get("intrabc", 0) or m.get("inter", 0), intrabc=m.get("intrabc", 0),
                               mv_row=(m["mvs"][0][0] if m.get("inter") else (m["mv"][0] if m.get("mv") else 0)),
                               mv_col=(m["mvs"][0][1] if m.get("inter") else (m["mv"][1] if m.get("mv") else 0)))
                    if m.get("inter"):
                        rf = m["ref"]
                        exp.update(skip_mode=m["skip_mode"], ref0=rf[0], ref1=(rf[1] if rf[1] >= 0 else 15),
                                   mv1_row=(m["mvs"][1][0] if len(m["mvs"]) > 1 else 0), mv1_col=(m["mvs"][1][1] if len(m["mvs"]) > 1 else 0),
                                   motion_mode=m["motion_mode"], compound_type=m["compound_type"], interintra=m["interintra"],
                                   interintra_mode=m.get("interintra_mode", 0), wedge_interintra=m.get("wedge_interintra", 0),
                                   wedge_index=m.get("wedge_index", 0), wedge_sign=m.get("wedge_sign", 0), mask_type=m.get("mask_type", 0),
                                   comp_group_idx=m.get("comp_group_idx", 0), compound_idx=m.get("compound_idx", 1),
                                   interp0=m["interp"][0], interp1=m["interp"][1],
                                   cmv_intra=(m["cmv"]["intra"] if m.get("cmv") else 0))
                    elif "skip_mode" in m:                      # an intra block of an inter frame: the inter fields at their defaults
                        exp.update(skip_mode=0, ref0=0, ref1=15, mv1_row=0, mv1_col=0, motion_mode=0, compound_type=2, interintra=0,
                                   interintra_mode=0, wedge_interintra=0, wedge_index=0, wedge_sign=0, mask_type=0, comp_group_idx=0,
                                   compound_idx=1, interp0=0, interp1=0, cmv_intra=0)
                    # the shared space: at most one of the four groups per block (the exclusion the union rests on, checked
                    # on the model's values); a palette block's colours are compared below up to the palette size, every
                    # other block's whole space (zero when the block uses none of the four)
                    sh_groups = [(k, v) for k, v in (("cmv", pack_cmv(m.get("cmv")) if m.get("inter") else 0),
                                                     ("obmc", pack_obmc(m.get("obmc")) if m.get("inter") else 0),
                                                     ("ls", pack_ls(m.get("ls")) if m.get("inter") else 0),
                                                     ("pal", m["pal"][0] or m["pal"][1])) if v]
                    assert len(sh_groups) <= 1, f"{tag0} block {blk_i} at ({m['r']},{m['c']}): the model uses {[k for k, _ in sh_groups]} together"
                    if not (m["pal"][0] or m["pal"][1]):
                        exp["sh"] = sh_groups[0][1] if sh_groups else 0

                    def cols(v, n):
                        return [(v >> (PW * k)) & PMASK for k in range(n)]
                    gsigned = dict(got, angle_y=to_signed(got["angle_y"], 3), angle_uv=to_signed(got["angle_uv"], 3),
                                   cfl_u=to_signed(got["cfl_u"], 6), cfl_v=to_signed(got["cfl_v"], 6),
                                   mv_row=to_signed(got["mv_row"], 18), mv_col=to_signed(got["mv_col"], 18),
                                   mv1_row=to_signed(got["mv1_row"], 18), mv1_col=to_signed(got["mv1_col"], 18),
                                   dlf=[to_signed((got["delta_lf"] >> (7 * i)) & 0x7F, 7) for i in range(4)],
                                   col_y=cols(got["col_y"], m["pal"][0]), col_u=cols(got["col_u"], m["pal"][1]), col_v=cols(got["col_v"], m["pal"][1]))
                    bad = {k: (gsigned[k], exp[k]) for k in exp if gsigned[k] != exp[k]}
                    assert not bad, f"{tag0} block {blk_i} at ({m['r']},{m['c']}) size {m['size']}: mismatches (rtl, model) {bad}"
                    if raw is not None:
                        raw[blk_tile].append(("blk", as_raw("blk", blk_bits)))
                    blk_i += 1
                    stats["blocks"] += 1
                    # inter blocks over 64 samples with a residual: the only ones with several max-tx units in the transform-size walk
                    if m.get("inter") and not m["skip"] and max(T.Block_Width[m["size"]], T.Block_Height[m["size"]]) > 64:
                        stats["wide_inter"] = stats.get("wide_inter", 0) + 1
                lr_bits = lr_wire.clock(int(dut.lr_v.value), int(dut.lr_d.value))
                if lr_bits is not None:
                    idle = 0
                    got = unpack(LR_FIELDS, lr_bits)
                    assert lr_i < len(dec.lr_recs), f"{tag0}: RTL produced extra LR unit {got}"
                    m = dec.lr_recs[lr_i]
                    gw = [[to_signed((got["wiener"] >> (7 * (3 * p + j))) & 0x7F, 7) for j in range(3)] for p in range(2)]
                    gx = [to_signed((got["xqd"] >> (8 * i)) & 0xFF, 8) for i in range(2)]
                    g = dict(plane=got["plane"], unit_row=got["unit_row"], unit_col=got["unit_col"], lr_type=got["lr_type"], wiener=gw, sgr_set=got["sgr_set"], xqd=gx)
                    bad = {k: (g[k], m[k]) for k in m if g[k] != m[k]}
                    assert not bad, f"{tag0} LR unit {lr_i}: mismatches (rtl, model) {bad}"
                    if raw is not None:
                        raw[tile_of()].append(("lr", lr_bits))
                    lr_i += 1
                    stats["lrunits"] += 1
                if DBG_TX is not None and DBG_TX - 18 <= tx_i <= DBG_TX:
                    # blk_ctx internals around a transform block (TS_DBG_TX=<record index>): the write of the previous
                    # block's categories and the read that forms this block's contexts
                    c = dut.u_ctx
                    if int(c.tx_we.value):
                        dut._log.info(f"DBG tx_we at tx_i {tx_i}: plane {int(c.t_plane.value)} x4 {int(c.t_x4.value)} y4 {int(c.t_y4.value)} w4 {int(c.t_w4.value)} h4 {int(c.t_h4.value)} dccat {int(c.w_dccat.value)} cul {int(c.w_cul.value)} tst {int(c.tst.value)} rstt {int(c.rstt.value)} t_we_pend {int(c.t_we_pend.value)} t_pend {int(c.t_pend.value)} tx_req {int(c.tx_req.value)} rbc_we {int(c.rbc_we.value)}")
                    if int(c.al_we.value):
                        dut._log.info(f"DBG al_we at tx_i {tx_i}: waddr {int(c.al_waddr.value):x} wdata {int(c.al_wdata.value):032x} rdata {int(c.al_rdata.value):032x} tst {int(c.tst.value)} rstt {int(c.rstt.value)}")
                    if int(c.tx_valid.value):
                        dut._log.info(f"DBG tx_valid at tx_i {tx_i}: plane {int(c.t_plane.value)} x4 {int(c.t_x4.value)} y4 {int(c.t_y4.value)} dcs_ctx {int(c.dcs_ctx.value)} dcs +{int(c.dcs_p_r.value)} -{int(c.dcs_m_r.value)} a_msk {int(c.a_msk.value):04x} l_msk {int(c.l_msk.value):04x} t_aw {int(c.t_aw.value):032x} t_lw {int(c.t_lw.value):032x}")
                if bp:
                    while bp[1]:                    # taken by bp_take, their coefficients popped by bp_pop
                        idle = 0
                        t_, bits, ent = bp[1].pop(0)
                        got = unpack(TX_FIELDS, bits)
                        assert tx_i < len(dec.tx_recs), f"{tag0}: RTL produced extra tx block {got}"
                        m = dec.tx_recs[tx_i]
                        bad = {k: (got[k], m[k]) for k in ("plane", "x", "y", "txsz", "txtype", "skip", "lossless") if got[k] != m[k]}
                        assert not bad, f"{tag0} tx block {tx_i}: mismatches (rtl, model) {bad}"
                        if raw is not None:
                            raw[t_].append(("tx", bits))
                        if not m["skip"] and m["eob"] > 0:
                            if raw is not None:
                                raw[t_].append(("cq", tuple(ent)))
                            err = dec.coef_store_check(ent, m["quant"], m["txsz"], m["txtype"], m["eob"])
                            assert err is None, f"{tag0} tx block {tx_i}: coefficient store: {err}"
                            cq_popped += got["nnz"]
                            stats["coefs"] += sum(1 for v in m["quant"] if v)
                        else:
                            assert got["nnz"] == 0, f"{tag0} tx block {tx_i}: a block without coefficients with {got['nnz']} entries"
                        tx_i += 1
                        stats["txblocks"] += 1
                    if done and not (bp[0] or bp[1]):
                        break
                    continue
                if int(dut.tx_done.value):
                    idle = 0
                    got = unpack(TX_FIELDS, int(dut.tx_rec.value))
                    assert tx_i < len(dec.tx_recs), f"{tag0}: RTL produced extra tx block {got}"
                    m = dec.tx_recs[tx_i]
                    exp = dict(plane=m["plane"], x=m["x"], y=m["y"], txsz=m["txsz"], txtype=m["txtype"], skip=m["skip"], lossless=m["lossless"])
                    bad = {k: (got[k], exp[k]) for k in exp if got[k] != exp[k]}
                    if bad:
                        br_ = unpack(BLK_FIELDS, int(dut.blk_rec.value))
                        bad["rtl_blk_rec"] = {k: br_[k] for k in ("r", "c", "bsize", "skip", "txsz", "is_inter", "seg", "lossless")}
                    assert not bad, f"{tag0} tx block {tx_i} (block {blk_i - 1}): mismatches (rtl, model) {bad}"
                    if raw is not None:
                        raw[tile_of()].append(("tx", int(dut.tx_rec.value)))
                    if not m["skip"] and m["eob"] > 0:
                        # the block's entries of the coefficient store (K60-201), popped as reconstruction pops them
                        q = m["quant"]
                        assert got["nnz"] >= sum(1 for v in q if v), f"{tag0} tx block {tx_i}: record's non-zero count {got['nnz']} vs {sum(1 for v in q if v)}"
                        await Timer(1, "ns")
                        ent = []
                        dut.cq_pop.value = 1
                        for _ in range(got["nnz"]):
                            await RisingEdge(dut.clk)
                            await ReadOnly()
                            d = int(dut.cq_data.value)
                            ent.append((d >> 21, to_signed(d & 0x1FFFFF, 21)))
                            await Timer(1, "ns")
                        dut.cq_pop.value = 0
                        if raw is not None:
                            raw[tile_of()].append(("cq", tuple(ent)))
                        err = dec.coef_store_check(ent, q, m["txsz"], m["txtype"], m["eob"])
                        assert err is None, f"{tag0} tx block {tx_i}: coefficient store: {err}"
                        cq_popped += got["nnz"]                 # (the engine is already pushing the next block's: K60-41)
                        stats["coefs"] += sum(1 for v in q if v)
                    else:
                        assert got["nnz"] == 0, f"{tag0} tx block {tx_i}: a block without coefficients with {got['nnz']} entries"
                        await Timer(1, "ns")
                    if ACK_DELAY:
                        await ClockCycles(dut.clk, ACK_DELAY)
                        await Timer(1, "ns")
                    dut.tx_ack.value = 1
                    await RisingEdge(dut.clk)
                    await Timer(1, "ns")
                    dut.tx_ack.value = 0
                    acked = True
                    tx_i += 1
                    stats["txblocks"] += 1
                if done:
                    break
            watcher.cancel()
            assert int(dut.cq_count.value) == 0, f"{tag0}: {int(dut.cq_count.value)} entries left in the coefficient store after {cq_popped}"
            assert blk_i == len(dec.blocks), f"{tag0}: RTL emitted {blk_i} blocks, model {len(dec.blocks)}"
            assert tx_i == len(dec.tx_recs), f"{tag0}: RTL emitted {tx_i} tx blocks, model {len(dec.tx_recs)}"
            assert lr_i == len(dec.lr_recs), f"{tag0}: RTL emitted {lr_i} LR units, model {len(dec.lr_recs)}"
            stats["tiles"] += 1
            stats["own_clocks"] = stats.get("own_clocks", 0) + own_clocks(dut) - own0
            dut._log.info(f"{tag0}: OK {len(dec.blocks)} blocks, {len(dec.tx_recs)} tx blocks, {len(dec.lr_recs)} LR units, {cycles} cycles")
            return cycles
