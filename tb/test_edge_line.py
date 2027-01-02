"""Fuzz the unfiltered last-line copy (rtl/edge_line.sv) against a Python model: random reconstruction writes
(single lanes and groups with lane enables, lines biased towards superblock rows' last lines) and random edge reads
every clock, in each of the four (sb128, ssy) settings. Checks the contract dec_top and recon_top rely on: only writes
to a last line are kept; one copy per superblock-row parity and plane; a read is answered two cycles after the request
with sel = "the line was a last line", the aligned group and the requested lane; a sample written in the
same cycle as its read may be anything, as in a chip's memory, and the others of its group are right (K60-311; dec_top stops if it uses one); without a request sel stays 0, whatever the read address says; sel_early is sel a clock before. Since K60-139 also writes of an aligned run of 16 samples with one enable a
sample (we16), in cycles without a 4-wide write to the same plane class. Env: EL_ITERS (default 6000 per setting), EL_SEED.
"""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer

FBX = int(os.environ.get("FBX", "9"))
FBY = int(os.environ.get("FBY", "9"))
NETLIST = "TS_NETLIST" in os.environ       # tools/fault_run.py: what is simulation only (clash) is not there
from px import PW


def lg_h(plane, sb128, ssy):
    return (7 if sb128 else 6) - (1 if (plane != 0 and ssy) else 0)


def is_last(plane, y, sb128, ssy):
    m = (1 << lg_h(plane, sb128, ssy)) - 1
    return (y & m) == m


def par(plane, y, sb128, ssy):
    return (y >> lg_h(plane, sb128, ssy)) & 1


@cocotb.test()
async def edge_line_vs_model(dut):
    iters = int(os.environ.get("EL_ITERS", "6000"))
    rng = random.Random(int(os.environ.get("EL_SEED", "1")))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.we.value = 0; dut.re.value = 0; dut.be.value = 0; dut.sb128.value = 0; dut.ssy.value = 0
    dut.we_c.value = 0; dut.we_d.value = 0; dut.we16.value = 0
    stats = {"wide": 0, "wide_kept": 0, "lane": 0, "lane_with_luma": 0, "writes_kept": 0, "writes_dropped": 0, "reads_sel": 0, "reads_other": 0, "same_cycle": 0, "cross_parity": 0, "idle_last": 0, "struck": 0}
    XG = 12                                                  # groups in play per setting: few, so reads meet earlier writes
    setting = 0
    for sb128 in (0, 1):
        for ssy in (0, 1):
            base = [32 * setting, 16 * setting, 16 * setting]; setting += 1   # each setting its own groups, nothing stale from the
            # last one; over the settings both halves of the picture (chroma has half luma's groups)
            mem = {}                                         # (parity, plane, group) -> [4 lanes]
            last_par = {}                                    # (plane, group) -> parity written last
            pend = []                                        # (due edge, sel, group as read, lane)
            hit = 0                                          # the samples of the last read written in its clock: clash, which dec_top's stop goes by
            early = None                                     # what sel_early must be after the next edge

            def rand_line(plane):
                h = 1 << lg_h(plane, sb128, ssy)
                row = rng.randrange((1 << FBY) // h)
                return row * h + (h - 1 if rng.random() < 0.6 else rng.randrange(h))

            for cyc in range(iters + 3):
                await RisingEdge(dut.clk)
                await ReadOnly()
                if early is not None:
                    assert int(dut.sel_early.value) == early, f"edge {cyc} (sb128 {sb128} ssy {ssy}): sel_early {int(dut.sel_early.value)}, expected {early}"
                    early = None
                    assert NETLIST or int(dut.clash.value) == hit, f"edge {cyc} (sb128 {sb128} ssy {ssy}): clash {int(dut.clash.value):04b}, expected {hit:04b}"
                # ---- the read requested two cycles ago is on the outputs now
                while pend and pend[0][0] == cyc:
                    _, sel, exp4, lane = pend.pop(0)
                    assert int(dut.sel.value) == sel, f"edge {cyc} (sb128 {sb128} ssy {ssy}): sel {int(dut.sel.value)}, expected {sel}"
                    if sel:
                        got4 = int(dut.rdata4.value); got = int(dut.rdata.value)
                        for l, v in enumerate(exp4):
                            assert v is None or (got4 >> (PW * l)) & ((1 << PW) - 1) == v, f"edge {cyc} (sb128 {sb128} ssy {ssy}): group {got4:012x}, lane {l} expected {v:03x}"
                        assert exp4[lane] is None or got == exp4[lane], f"edge {cyc}: lane {lane} sample {got:03x}, expected {exp4[lane]:03x}"
                await Timer(1, "ns")
                # ---- this cycle's requests (sampled at the next edge)
                dut.sb128.value = sb128; dut.ssy.value = ssy
                if cyc >= iters:
                    dut.we.value = 0; dut.we_c.value = 0; dut.we_d.value = 0; dut.re.value = 0; dut.we16.value = 0
                    continue
                w = None
                if rng.random() < 0.6:
                    pl = rng.randrange(3); g = base[pl] + rng.randrange(XG); y = rand_line(pl)
                    if rng.random() < 0.3:
                        lane = rng.randrange(4); be = 1 << lane; x = 4 * g + lane        # a single-sample write
                    else:
                        be = rng.randrange(1, 16); x = 4 * g
                    data = [rng.randrange(1 << PW) for _ in range(4)]
                    dut.we.value = 1; dut.be.value = be; dut.wplane.value = pl; dut.wx.value = x; dut.wy.value = y
                    dut.wdata.value = sum(v << (PW * l) for l, v in enumerate(data))
                    w = (pl, g, y, be, data)
                else:
                    dut.we.value = 0
                # the chroma lane's two writes (a chroma plane; neighbouring groups of one line), in cycles in which the
                # writes above are luma or absent: often on the same group parity as a luma write of the cycle
                w3 = None; w4 = None; dut.we_c.value = 0; dut.we_d.value = 0
                if (w is None or w[0] == 0) and rng.random() < 0.5:
                    pl = rng.randrange(1, 3); g = base[pl] + (w[1] - base[0] if w and rng.random() < 0.5 else rng.randrange(XG)); y = rand_line(pl)
                    be = rng.randrange(1, 16)
                    data = [rng.randrange(1 << PW) for _ in range(4)]
                    dut.we_c.value = 1; dut.be_c.value = be; dut.wplane_c.value = pl; dut.wx_c.value = 4 * g; dut.wy_c.value = y
                    dut.wdata_c.value = sum(v << (PW * l) for l, v in enumerate(data))
                    w3 = (pl, g, y, be, data); stats["lane"] += 1; stats["lane_with_luma"] += 1 if w else 0
                    if rng.random() < 0.6:
                        data2 = [rng.randrange(1 << PW) for _ in range(4)]
                        dut.we_d.value = 1; dut.wx_d.value = 4 * (g + 1); dut.wdata_d.value = sum(v << (PW * l) for l, v in enumerate(data2))
                        w4 = (pl, g + 1, y, 15, data2)
                # a write of an aligned run of 16 (four groups, one enable a sample): luma beside the chroma lane, or a
                # chroma plane when the lane is idle; never with a 4-wide write to the same class
                wide = []; dut.we16.value = 0
                if w is None and rng.random() < 0.4:
                    pl = 0 if w3 is not None else rng.randrange(3); gb = base[pl] + 4 * rng.randrange(XG // 4); y = rand_line(pl)
                    be16 = rng.choice([0xFFFF, rng.randrange(1, 1 << 16), 0xF << (4 * rng.randrange(4)), 0x00FF, 0x0FF0])
                    d16 = [rng.randrange(1 << PW) for _ in range(16)]
                    dut.we16.value = 1; dut.be16.value = be16; dut.wplane16.value = pl; dut.wx16.value = 4 * gb + rng.randrange(16); dut.wy16.value = y
                    dut.wdata16.value = sum(v << (PW * l) for l, v in enumerate(d16))
                    wide = [(pl, gb + q, y, (be16 >> (4 * q)) & 15, d16[4 * q:4 * q + 4]) for q in range(4)]
                    stats["wide"] += 1; stats["wide_kept"] += 1 if is_last(pl, y, sb128, ssy) else 0
                asked = None; hit = 0
                if rng.random() < 0.7:
                    pl = rng.randrange(3); g = base[pl] + rng.randrange(XG); y = rand_line(pl); lane = rng.randrange(4)
                    dut.re.value = 1; dut.rplane.value = pl; dut.rx.value = 4 * g + lane; dut.ry.value = y
                    sel = 1 if is_last(pl, y, sb128, ssy) else 0
                    key = (par(pl, y, sb128, ssy), pl, g)
                    asked = key; exp4 = list(mem.get(key, [0, 0, 0, 0]))  # as before this cycle's write; the samples it writes are struck out below
                    pend.append((cyc + 2, sel, exp4, lane)); early = sel
                    stats["reads_sel" if sel else "reads_other"] += 1
                    if sel and any(x and is_last(x[0], x[2], sb128, ssy) and (par(x[0], x[2], sb128, ssy), x[0], x[1]) == key for x in (w, w3)):
                        stats["same_cycle"] += 1
                    if sel and last_par.get((pl, g)) not in (None, key[0]):
                        stats["cross_parity"] += 1           # the other parity was written last: its data must not show
                else:                                        # no request, and mostly the address of a last line
                    pl = rng.randrange(3); dut.re.value = 0; dut.rplane.value = pl; dut.rx.value = rng.getrandbits(FBX); y = rand_line(pl); dut.ry.value = y
                    pend.append((cyc + 2, 0, None, 0)); early = 0; stats["idle_last"] += is_last(pl, y, sb128, ssy)
                for wr in [w, w3, w4] + wide:
                    if wr is None or wr[3] == 0:
                        continue
                    pl, g, y, be, data = wr
                    if is_last(pl, y, sb128, ssy):
                        key = (par(pl, y, sb128, ssy), pl, g)
                        if pend[-1][0] == cyc + 2 and pend[-1][1] and asked == key:
                            for l in range(4):
                                if be >> l & 1: pend[-1][2][l] = None
                            hit |= be; stats["struck"] += 1
                        cur = mem.setdefault(key, [0, 0, 0, 0])
                        for l in range(4):
                            if be >> l & 1:
                                cur[l] = data[l]
                        last_par[(pl, g)] = key[0]
                        stats["writes_kept"] += 1
                    else:
                        stats["writes_dropped"] += 1
            assert not pend
    assert stats["wide_kept"] > 1000 and stats["reads_sel"] > 1000 and stats["same_cycle"] > 20 and stats["struck"] > 20 and stats["cross_parity"] > 100 and stats["writes_dropped"] > 100 and stats["lane_with_luma"] > 500 and stats["idle_last"] > 1000, stats
    dut._log.info(f"OK: {stats}")
