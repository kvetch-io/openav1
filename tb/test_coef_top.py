"""coef_rd (+ sym_seq, cdf_store, msac) vs the Python model's coeffs( ).

For each trial ("tile"): random frame header (tb/obu_writer -> tb/obu_parser, as gen_stream does), a
TileDecoder driven by a RecordingDecoder with biased random picks, and a sequence of random transform
blocks decoded by dec.coeffs(). The recorded symbols are arithmetic-encoded into tile bytes and replayed
through the RTL block by block: phase A (all_zero), the intra_tx_type symbol through the block-level
sequencer port when the model read one, phase B (started once cq_room says the coefficient store can take the
block); then eob / culLevel / dcCategory / the non-zero count are compared. CDF adaptation is exercised end to end
since all blocks of a tile share one store.

Quant is compared through the coefficient store (K60-201): a consumer of its own (store_consumer) pops entries
in bursts and pauses, beside the pushes of the blocks decoded after, and each block's entries (its nnz_o of them,
in pop order) must be the model's non-zero coefficients in scan order, positions and values. coef_top's store is
2048 entries, so the run wraps its pointers and meets a store without room (both asserted at the end).

Before the first tile, resets in the middle of a block (COEF_RESETS, default 60), at any clock of either phase and with bytes that come late:
what follows must not see them. The cases of K60-286 are counted (a base symbol asked for in the clock of a range symbol, with and
without its coefficient as a neighbour; bits behind bits; stack visits a clock apart) and asserted at the end.

Env: COEF_TRIALS (default 8), COEF_BLOCKS (default 40), COEF_SEED (default 1).
"""
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "tools"))
import av1_tables as T          # noqa: E402
import cdf_map as M             # noqa: E402
import gen_stream as g          # noqa: E402
import msac_enc as me           # noqa: E402
import tile_model as tm         # noqa: E402


class Rec(me.RecordingDecoder):
    """RecordingDecoder that also remembers each symbol's name and CDF list identity."""

    def __init__(self, pick, dis):
        super().__init__(pick, dis)
        self.meta = []

    def read_symbol(self, cdf, name=""):
        self.meta.append((name, id(cdf)))
        return super().read_symbol(cdf, name)

    def read_bool(self, name=""):
        self.meta.append((name, None))
        return super().read_bool(name)


def make_pick(rng):
    st = {"type": rng.randrange(16), "glen": 0, "end": 0, "bad": False, "dense": False}            # bad: a Golomb length without an end (gen_tile)

    def pick(cdf, N, name):
        if st["dense"] and (name == "coeff_base" or name.startswith("eob_pt")):        # blocks with nearly all their coefficients
            return N - 1 if name != "coeff_base" else rng.choice([0, 1, 1, 2, 2, 2, 3])
        if name in ("coeff_base", "coeff_base_eob"):
            return min(N - 1, rng.choice([0, 0, 1, 2, 3, 3]))
        if name == "coeff_br":
            return rng.choice([0, 1, 2, 3, 3, 3])
        if name == "golomb_length_bit":
            if st["glen"] == 0:                         # the length this escape gets: 1 .. 20, the most there is
                st["end"] = 99 if st["bad"] else rng.choice([1, 1, 1, 2, 2, 3, 4, 5, 6, rng.randint(7, 20), 20])
            st["glen"] += 1
            if st["glen"] == st["end"]:
                st["glen"] = 0
                return 1
            return 0
        if name.startswith("eob_pt") and rng.random() < 0.3:
            return N - 1 - rng.randint(0, 1)            # blocks that are full, or nearly
        if name == "inter_tx_type" and N == 16:
            st["type"] += 1                                 # every type in turn, the 1-D ADST ones twice
            return (st["type"] * 5 + 3) % 16 if st["type"] % 3 else rng.choice([v for v in range(16) if T.Tx_Type_Inter_Inv_Set1[v] >= 12])
        if name == "all_zero":
            return rng.choice([0, 0, 0, 1])
        return rng.randint(0, N - 1)
    pick.st = st
    return pick


def id_to_addr(dec):
    m = {}
    for name in M.INTRA_TABLES:
        e = M.MAP[name]

        def walk(v, depth, idx):
            if depth == len(e["dims"]):
                m[id(v)] = (M.RTL_ROW[M.addr(name, *idx)], e["N"])
            else:
                for i, sub in enumerate(v):
                    walk(sub, depth + 1, idx + [i])
        walk(dec.cdf[name], 0, [])
    return m


def area(t):
    return min(32, T.Tx_Width[t]) * min(32, T.Tx_Height[t])          # the most coefficients a block of the size has


def gen_tile(rng, nblocks, bad=False, room=0):
    """room: the free entries of a coefficient store that is popped only while a block waits: the sizes are such that every block, if one can, just has to. bad: behind the blocks one more that breaks the rule of 6.10.34 (20 Golomb length bits, none of them 1)"""
    fmt = rng.choice(["420", "444", "mono", "422"])
    bd = rng.choice([8, 10, 10])
    if fmt == "422":
        bd = rng.choice([10, 10])
    args = dict(fmt=fmt, bd=bd, w=64, h=64)
    seq, q = g.make_params(rng, args)
    d, h = g.parse_headers(seq, q)
    th = d.tile_header(h, 0, 0)
    pick = make_pick(rng); rec = Rec(pick, th.disable_cdf_update)
    dec = tm.TileDecoder(th, b"", None)
    dec.dec = rec
    idmap = id_to_addr(dec)
    cap = {}
    orig_az, orig_dc = dec.all_zero_ctx, dec.dc_sign_ctx

    def az(*a):
        cap["az"] = orig_az(*a)
        return cap["az"]

    def dcs(*a):
        cap["dcs"] = orig_dc(*a)
        return cap["dcs"]
    dec.all_zero_ctx, dec.dc_sign_ctx = az, dcs
    blocks = []; kinds = random.Random(rng.getrandbits(32))
    while len(blocks) < nblocks or bad:
        assert len(blocks) < nblocks + 400, "no block with an escape"
        pick.st["bad"] = len(blocks) >= nblocks
        plane = rng.randrange(th.NumPlanes)
        dec.is_inter = kinds.randint(0, 1)                  # the one-dimensional ADST types are read in inter blocks only,
        one_d = dec.is_inter and kinds.random() < 0.5       # in luma, up to 16x16
        if one_d:
            plane = 0
        dec.segment_id = rng.randrange(8) if th.segmentation_enabled else 0
        dec.Lossless = th.LosslessArray[dec.segment_id]
        if room:
            want = 16 if not blocks else 1024 if rng.random() < 0.1 else next((1 << k for k in range(4, 11) if 1 << k > room), 1024)
            pick.st["dense"] = rng.random() < 0.6
            if want > 256: plane = one_d = dec.is_inter = 0
        while True:
            txSz = rng.choice([rng.randrange(19)] * 4 + [tm.TX_32X32])
            if room and area(txSz) != want:
                continue
            if one_d and max(T.Tx_Width[txSz], T.Tx_Height[txSz]) > 16:
                continue
            if dec.Lossless:
                txSz = tm.TX_4X4
            if plane > 0 and T.Tx_Size_Sqr_Up[txSz] == tm.TX_64X64:
                continue
            break
        while True:
            dec.MiSize = rng.randrange(22)
            if dec.get_plane_residual_size(dec.MiSize, plane) != tm.BLOCK_INVALID:
                break
        dec.YMode = rng.randrange(13)
        dec.UVMode = rng.randrange(len(T.Mode_To_Txfm))
        dec.use_filter_intra = rng.randint(0, 1)
        dec.filter_intra_mode = rng.randrange(5)
        w4, h4 = T.Tx_Width[txSz] >> 2, T.Tx_Height[txSz] >> 2
        x4 = rng.randrange(0, max(1, th.MiCols - w4 + 1))
        y4 = rng.randrange(0, max(1, th.MiRows - h4 + 1))
        dec.MiRow = dec.MiCol = 0
        if dec.is_inter and plane:                          # takes the type of the luma block over it
            x4 >>= th.subsampling_x; y4 >>= th.subsampling_y
        for i in range(th.MiCols):
            dec.AboveLevelContext[plane][i] = rng.choice([0, 0, rng.randrange(64)])
            dec.AboveDcContext[plane][i] = rng.randrange(3)
        for i in range(th.MiRows):
            dec.LeftLevelContext[plane][i] = rng.choice([0, 0, rng.randrange(64)])
            dec.LeftDcContext[plane][i] = rng.randrange(3)
        cap.clear()
        n0 = len(rec.events)
        try:
            eob = dec.coeffs(plane, x4 * 4, y4 * 4, txSz)
        except AssertionError as e:
            assert pick.st["bad"] and "golomb_length_bit" in str(e), e
            blocks.append(dict(plane=plane, txSz=txSz, az_ctx=cap["az"], dcs_ctx=cap.get("dcs", 0), tx_type=dec.PlaneTxType, ev0=n0, ev1=len(rec.events), bad=True))
            break
        segEob = 512 if txSz in (tm.TX_16X64, tm.TX_64X16) else min(1024, T.Tx_Width[txSz] * T.Tx_Height[txSz])
        blocks.append(dict(plane=plane, txSz=txSz, az_ctx=cap["az"], dcs_ctx=cap.get("dcs", 0),
                           tx_type=dec.PlaneTxType, ev0=n0, ev1=len(rec.events), eob=eob,
                           quant=list(dec.Quant[:segEob]), dec=dec,
                           cul=dec.AboveLevelContext[plane][x4], dccat=dec.AboveDcContext[plane][x4]))
        if room: room = max(1, max(room, area(txSz) if eob else 0) - sum(1 for v in dec.Quant[:segEob] if v))
    data = me.encode_events(rec.events)
    return th, rec, idmap, blocks, data


async def feed_bytes(dut, data, slow):
    """slow: every byte waits up to that many clocks, so msac runs dry and a symbol takes any number of clocks"""
    rng = random.Random(len(data))
    dut.in_eos.value = 0
    for b in data:
        for _ in range(rng.randint(0, slow) if slow else 0):
            await RisingEdge(dut.clk); await Timer(1, "ns")
        dut.in_data.value = b
        dut.in_valid.value = 1
        while True:
            await ReadOnly()
            ok = int(dut.in_ready.value) == 1
            await RisingEdge(dut.clk)
            if ok:
                break
        await Timer(1, "ns")
        if slow:
            dut.in_valid.value = 0
    dut.in_valid.value = 0
    dut.in_eos.value = 1


async def wait_pulse(dut, sig, what, limit=200000):
    for _ in range(limit):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(sig.value) == 1:
            await Timer(1, "ns")
            return
        await Timer(1, "ns")
    raise AssertionError(f"timeout waiting for {what}")


def to_signed(v, bits):
    return v - (1 << bits) if v >> (bits - 1) else v


async def monitor_syms(dut, log):
    """Log every msac request as accepted: (row addr, n, kind, first CDF entries + counter) and its symbol."""
    pend = None
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if (int(dut.req_valid.value) or int(dut.req_lit.value)) and int(dut.req_ready.value):
            cdf = int(dut.req_cdf.value)
            n = int(dut.req_n.value)
            ents = [32768 - ((cdf >> (16 * k)) & 0xFFFF) for k in range(n)]
            pend = (int(dut.u_sq_c.l_addr.value) if not int(dut.sel_t.value) else "tb", n, 2 if int(dut.req_lit.value) else int(dut.req_kind.value), ents, int(dut.req_cnt.value))
        if int(dut.resp_valid.value) and pend is not None:
            log.append(pend + (int(dut.resp_sym.value),))
            pend = None


async def store_consumer(dut, ctl, rng):
    """Reconstruction's side of the coefficient store: pops whenever it likes (never from an empty store), every
    clock for a while, at random, not at all (until a block has waited for room a few clocks, or 20000 clocks), or only
    while a block waits, so that every block starts with the store as full as it may be (cq_room's border, K60-292). One tile fills it so for blocks of every size,
    and keeps the entries in pop order (ctl["got"]).
    Counts the pops that fall in the clock of a push and the pushes into the last free block's worth."""
    c = dut.u_coef
    popping = False
    mode, left = 0, 0
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if popping:
            d = int(dut.cq_data.value)
            ctl["got"].append((d >> 21, to_signed(d & 0x1FFFFF, 21)))
        ctl["held_before"] = ctl["held"]; ctl["held"] = cnt = int(c.cq_count.value)
        we = int(c.cq_we.value)
        ctl["max_count"] = max(ctl["max_count"], cnt)
        ctl["pushes"] += we
        await Timer(1, "ns")
        if left == 0:
            mode = rng.choice([0, 0, 1, 2, 3, 3])
            left = rng.randrange(1, 400) if mode < 2 else 20000
        if ctl["full"]:
            mode, left = 3, 1
        if mode == 2 and (ctl["waiting"] or ctl["drain"]):
            left = min(left, 30)
        left -= 1
        popping = cnt > 0 and (mode == 0 or (mode == 1 and rng.random() < 0.5) or (mode == 3 and (ctl["waiting"] or ctl["drain"])))
        dut.cq_pop.value = 1 if popping else 0
        if popping and we:
            ctl["pop_beside_push"] += 1


async def case_counter(dut, n):
    """The clocks in which the coefficient reader does what K60-286 added."""
    c, q = dut.u_coef, dut.u_sq_c
    last_step = False
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        fast, step, lit = int(c.fast.value), int(c.step.value), int(q.lit_now.value) and int(q.req_ready.value)
        if fast and int(c.br_i.value) == 3 and int(c.level_end.value) >= 12: n["base_behind_4th"] += 1
        if fast and int(c.level_end.value) >= 3: n["base_behind_range_nb" if int(c.r_hit.value) else "base_behind_range"] += 1
        if fast and int(c.level_end.value) >= 3 and int(c.c.value) + 1 == int(c.eob.value): n["behind_last_coef"] += 1
        if step and last_step: n["visits_in_a_row"] += 1
        if lit and int(q.done.value): n["bit_behind_bit"] += 1
        if lit and not int(q.busy.value): n["bit_from_idle"] += 1
        if int(q.lit_now.value) and not lit: n["bit_waits"] += 1
        last_step = step


async def resets(dut, rng, times, blocks, data):
    """Starts the tile, a block or a few, and pulls the reset somewhere in it."""
    states = set()
    for _ in range(times):
        dut.cdf_update_en.value = rng.randint(0, 1)
        dut.init.value = 1
        await RisingEdge(dut.clk); await Timer(1, "ns")
        dut.init.value = 0
        feed = cocotb.start_soon(feed_bytes(dut, data, rng.choice([0, 0, 20])))
        left = rng.randrange(20, 900)
        while left > 0:
            b = rng.choice(blocks)
            dut.cfg_tx.value = b["txSz"]; dut.cfg_ptype.value = int(b["plane"] > 0); dut.az_ctx.value = b["az_ctx"]
            dut.tx_type.value = b["tx_type"]; dut.dcs_ctx.value = b["dcs_ctx"]
            for start, done in ((dut.start_a, dut.done_a), (dut.start_b, dut.done_b)):
                if start is dut.start_b and not int(dut.cq_room.value):
                    left = 0
                start.value = int(left > 0)
                while left > 0:
                    await RisingEdge(dut.clk); await Timer(1, "ns")
                    start.value = 0; left -= 1
                    if int(done.value):
                        await RisingEdge(dut.clk); await Timer(1, "ns")
                        break
        states.add(int(dut.u_coef.st.value))
        dut.start_a.value = 0; dut.start_b.value = 0; dut.rst.value = 1
        feed.cancel(); dut.in_valid.value = 0; dut.in_eos.value = 0
        await ClockCycles(dut.clk, rng.choice([1, 1, 3])); await Timer(1, "ns")
        dut.rst.value = 0
        assert int(dut.u_coef.st.value) == 0 and not int(dut.u_sq_c.busy.value) and int(dut.u_coef.cq_count.value) == 0, "not idle after a reset"
    return len(states)


def model_syms(rec, idmap, lo, hi):
    out = []
    for (kind, cdf, v, na), (name, cid) in zip(rec.events[lo:hi], rec.meta[lo:hi]):
        if kind == "B":
            out.append((name, "bool", v))
        else:
            out.append((name, idmap.get(cid, ("?", len(cdf) - 1)), cdf[:-2], cdf[-1], v))
    return out


@cocotb.test()
async def coef_vs_model(dut):
    symlog = []
    if os.environ.get("COEF_DEBUG"):
        cocotb.start_soon(monitor_syms(dut, symlog))
    trials = int(os.environ.get("COEF_TRIALS", "8"))
    nblocks = int(os.environ.get("COEF_BLOCKS", "40"))
    rng = random.Random(int(os.environ.get("COEF_SEED", "1")))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("in_valid", "in_eos", "init", "cdf_update_en", "def_we", "cdf_init", "start_a", "start_b", "tb_go", "cq_pop"):
        getattr(dut, s).value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    cases = dict(base_behind_range=0, base_behind_range_nb=0, base_behind_4th=0, behind_last_coef=0, visits_in_a_row=0, bit_behind_bit=0, bit_from_idle=0, bit_waits=0)
    counter = None
    seen = set()                                           # (transform size, class) of the blocks with coefficients
    stats = dict(waits={}, blocks=0, all_zero=0, txtype=0, coefs=0, syms=0)
    cq = dict(got=[], pushes=0, pop_beside_push=0, max_count=0, room_waits=0, checked=0, waiting=False, drain=False, held=0, held_before=0, full=False)
    owed = []                                              # blocks whose entries are not all popped yet: (tag, nnz, block)
    taken = 0                                              # entries of cq["got"] already compared

    def settle():
        nonlocal taken
        while owed and len(cq["got"]) - taken >= owed[0][1]:
            tag_, n_, b_ = owed.pop(0)
            ent = cq["got"][taken:taken + n_]
            taken += n_
            if "bad" in b_:                                # its first level of 15 stays 15: no data bits behind such a length
                assert next(abs(v) for _, v in ent if abs(v) >= 15) == 15, f"{tag_}: {ent}"
                continue
            err = b_["dec"].coef_store_check(ent, b_["quant"], b_["txSz"], b_["tx_type"], b_["eob"])
            assert err is None, f"{tag_}: coefficient store: {err}"
            cq["checked"] += n_
    for t in range(trials):
        if trials > 8 and t == 5:                           # nothing popped until a block waits: it starts with the store as full as it may be, for every size. The first is a 4x4 at an empty store, whose one bit in 16ths is the highest
            cq["drain"] = True
            while int(dut.u_coef.cq_count.value) or cq["held"]:
                await RisingEdge(dut.clk); await Timer(1, "ns")
            cq["drain"] = False
        cq["full"] = trials > 8 and t == 5
        th, rec, idmap, blocks, data = gen_tile(random.Random(292) if cq["full"] else rng, 5 * nblocks if cq["full"] else nblocks, t == trials - 1, (1 << (len(dut.u_coef.cq_count) - 1)) if cq["full"] else 0)
        stats["syms"] += len(rec.events)
        # defaults for this frame's base_q_idx
        for i, row in enumerate(M.default_rows(th.base_q_idx)):
            dut.def_we.value = 1
            dut.def_addr.value = M.RTL_ROW[i]
            dut.def_data.value = row
            await RisingEdge(dut.clk)
        dut.def_we.value = 0
        dut.cdf_init.value = 1
        await RisingEdge(dut.clk)
        dut.cdf_init.value = 0
        while True:
            await ReadOnly()
            b = int(dut.cdf_busy.value)
            await RisingEdge(dut.clk)
            if not b:
                break
        await Timer(1, "ns")
        if t == 0:
            rr = random.Random(286); nst = await resets(dut, rr, int(os.environ.get("COEF_RESETS", "60")), blocks, data)
            stats["reset_states"] = nst
            dut.cdf_init.value = 1                          # the resets' blocks adapted the rows
            await RisingEdge(dut.clk); await Timer(1, "ns")
            dut.cdf_init.value = 0
            while int(dut.cdf_busy.value):
                await RisingEdge(dut.clk); await Timer(1, "ns")
            cocotb.start_soon(store_consumer(dut, cq, random.Random(201)))   # its own generator: the blocks stay the ones they were
            counter = cocotb.start_soon(case_counter(dut, cases))
        dut.cdf_update_en.value = 0 if th.disable_cdf_update else 1
        dut.init.value = 1
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        dut.init.value = 0
        cocotb.start_soon(feed_bytes(dut, data, 60 if t == 1 else 0))
        for bi, b in enumerate(blocks):
            tag = f"tile {t} block {bi} plane {b['plane']} txSz {b['txSz']} type {b['tx_type']}"
            ev = rec.events[b["ev0"]:b["ev1"]]
            meta = rec.meta[b["ev0"]:b["ev1"]]
            dut.cfg_tx.value = b["txSz"]
            dut.cfg_ptype.value = 1 if b["plane"] > 0 else 0
            dut.az_ctx.value = b["az_ctx"]
            dut.start_a.value = 1
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            dut.start_a.value = 0
            await wait_pulse(dut, dut.done_a, tag + " done_a")
            az = int(dut.all_zero.value)
            assert az == ev[0][2], f"{tag}: all_zero {az} vs {ev[0][2]}"
            await RisingEdge(dut.clk)                       # done_a comes with the symbol (K60-41): the next start a clock later
            await Timer(1, "ns")
            stats["blocks"] += 1
            if az:
                stats["all_zero"] += 1
                continue
            seen.add((b["txSz"], 0 if b["tx_type"] < 10 else 1 + b["tx_type"] % 2))                    # the scan: 2D, by rows, by columns
            k = 1
            if meta[k][0] in ("intra_tx_type", "inter_tx_type"):
                addr, N = idmap[meta[k][1]]
                dut.tb_addr.value = addr
                dut.tb_n.value = N - 1
                dut.tb_kind.value = 0
                dut.tb_go.value = 1
                await RisingEdge(dut.clk)
                await Timer(1, "ns")
                dut.tb_go.value = 0
                await wait_pulse(dut, dut.tb_done, tag + " tb_done")
                got = int(dut.tb_sym.value)
                await RisingEdge(dut.clk)                  # start_b asks for its symbol at once: not in the clock of tb_done
                await Timer(1, "ns")
                assert got == ev[k][2], f"{tag}: {meta[k][0]} {got} vs {ev[k][2]}"
                stats["txtype"] += 1
                k += 1
            assert meta[k][0].startswith("eob_pt"), f"{tag}: unexpected symbol order {meta[k][0]}"
            dut.tx_type.value = b["tx_type"]
            dut.dcs_ctx.value = b["dcs_ctx"]
            waited = 0
            cq["waiting"] = True
            need = min(32, T.Tx_Width[b["txSz"]]) * min(32, T.Tx_Height[b["txSz"]])
            while True:                                    # as the block level does (blk_syntax S_TX_B)
                free = (1 << (len(dut.u_coef.cq_count) - 1)) - cq["held_before"]                # cq_room is a clock late
                assert int(dut.cq_room.value) == (free >= need), f"{tag}: cq_room {int(dut.cq_room.value)} with {free} entries free for {need}"
                if free < need: stats["waits"][need] = stats["waits"].get(need, 0) + 1
                if free >= need: break
                await RisingEdge(dut.clk)
                await Timer(1, "ns")
                waited += 1
                assert waited < 100000, f"{tag}: no room in the coefficient store after {waited} clocks"
            cq["waiting"] = False
            cq["room_waits"] += 1 if waited else 0
            dut.start_b.value = 1
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            dut.start_b.value = 0
            await wait_pulse(dut, dut.done_b, tag + " done_b")
            await RisingEdge(dut.clk)                      # cul_level and dc_category are there a clock after done_b
            await Timer(1, "ns")
            nnz = int(dut.nnz_o.value)
            eob = int(dut.eob_o.value)
            cul = int(dut.cul_level.value)
            dcc = int(dut.dc_category.value)
            if "bad" in b:
                assert int(dut.nonconformant.value) == 1, f"{tag}: a Golomb length without an end is not reported"
                owed.append((tag, nnz, b)); settle(); stats["nonconformant"] = 1
                dut.start_a.value = 1
                await RisingEdge(dut.clk); await Timer(1, "ns")
                dut.start_a.value = 0
                assert int(dut.nonconformant.value) == 0, f"{tag}: the report stays over the next block's start"
                break
            hdr_msgs = []
            if int(dut.nonconformant.value):
                hdr_msgs.append("nonconformant flag")
            if eob != b["eob"]:
                hdr_msgs.append(f"eob {eob} vs {b['eob']}")
            if cul != b["cul"]:
                hdr_msgs.append(f"culLevel {cul} vs {b['cul']}")
            if dcc != b["dccat"]:
                hdr_msgs.append(f"dcCategory {dcc} vs {b['dccat']}")
            q = b["quant"]
            n_model = sum(1 for v in q if v)
            if nnz < n_model:                              # more only by a Golomb value that wrapped to 0 (coef_store_check)
                hdr_msgs.append(f"non-zero count {nnz} vs {n_model}")
            owed.append((tag, nnz, b))
            settle()
            if hdr_msgs:
                names = [m[0] for m in meta[k:k + 40]]
                if symlog:
                    ms = model_syms(rec, idmap, b["ev0"], b["ev1"])
                    dut._log.info("MODEL symbols (name, (addr, N) | bool, value):")
                    for i, x in enumerate(ms[:60]):
                        dut._log.info(f"  m{i}: {x}")
                    dut._log.info("RTL symbols (addr, n=N-1, kind, sym):")
                    for i, x in enumerate(symlog[-len(ms) - 4:]):
                        dut._log.info(f"  r{i}: {x}")
                raise AssertionError(f"{tag}: {'; '.join(hdr_msgs)}; "
                                     f"model nonzero {[(p, v) for p, v in enumerate(q) if v][:12]}; symbols {names}")
            stats["coefs"] += sum(1 for v in q if v)
        # let the byte feeder finish (eos)
        await ClockCycles(dut.clk, 4)
    cq["drain"] = True
    for _ in range(20000):                                 # the consumer drains what is left
        settle()
        if not owed:
            break
        await RisingEdge(dut.clk)
    assert not owed, f"coefficient store: {len(owed)} blocks never popped whole (first {owed[0][0]}, {len(cq['got']) - taken} entries waiting)"
    await ClockCycles(dut.clk, 4)
    assert len(cq["got"]) == taken and int(dut.u_coef.cq_count.value) == 0, \
        f"coefficient store: {len(cq['got']) - taken} entries beyond the blocks' counts, {int(dut.u_coef.cq_count.value)} left"
    depth = 1 << (len(dut.u_coef.cq_count) - 1)
    assert cq["pop_beside_push"] > 0, "coefficient store: no pop in the clock of a push"
    if trials * nblocks >= 240:                            # the default run and longer ones
        assert cq["pushes"] > depth, f"coefficient store: {cq['pushes']} pushes do not wrap its {depth} entries"
        assert cq["room_waits"] > 0, "coefficient store: no block waited for room"
    assert stats.get("nonconformant"), "no block broke the rule"
    if trials * nblocks >= 240 and "_slow" not in os.environ.get("TS_PLUSARGS", ""):
        assert all(v >= 50 for v in cases.values()) and stats["reset_states"] >= 8, f"cases hardly met: {cases}, resets in {stats['reset_states']} states"
    dut._log.info(f"clocks waited for room, by the entries needed: {dict(sorted(stats['waits'].items()))}"); stats["waits"] = len(stats["waits"]); stats.update(cases); stats["scans"] = len(seen)           # of 37: 19 sizes in 2D, the nine up to 16x16 by rows and by columns too (OK_NEED)
    dut._log.info(f"OK: {stats}; coefficient store ({depth} entries): {cq['pushes']} pushes, {cq['checked']} entries compared, "
                  f"{cq['pop_beside_push']} pops in the clock of a push, most held {cq['max_count']}, {cq['room_waits']} blocks waited for room")
