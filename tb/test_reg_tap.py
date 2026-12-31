"""reg_tap (rtl/reg_tap.sv, docs/chip-registers.md, K60-236): a block's copy of the frame registers against a model of
dec_host's registers written here from the register map, every output bit in every clock, two clocks behind dec_host's.
1. reg_tap_random: writes to every address with random data and byte enables, one every clock at the densest, with starts,
   soft resets and the chip's reset between them. Every word of every group must have been written, whole and in part.
2. reg_tap_two_frames: what the host writes for two frames (tb/host_regs.py's order), a soft reset between, the second frame
   without the registers the host leaves as they were (CDEF off, an intra frame: no reference table): the copies hold the first's.
3. reg_tap_catches: the comparison itself: a bus with one more register in it must fail it, at the start pulse as well.
Env: RT_KEEP (hex, default 1FF), NL, TPE (as tb/runner.py builds it), RT_SEED, RT_ITERS."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge

KEEP = int(os.environ.get("RT_KEEP") or "1FF", 16)
NL = int(os.environ.get("NL") or 8)
TPE = int(os.environ.get("TPE") or 2)
SEED = int(os.environ.get("RT_SEED", "1"))
ITERS = int(os.environ.get("RT_ITERS", "30000"))
MIW = 13

# the output struct, first field in the highest bits (rtl/reg_bus_pkg.sv reg_vals_t); None: a header's width, from the DUT
FIELDS = [("hdr", 0), ("ihdr", 1), ("rh", 2), ("lh", 3), ("ch", 4)] + \
         [("ref_planes", 5, 1728), ("ref_dims", 5, 256), ("ref_scales", 5, 256), ("ref_slot", 5, 21), ("ref_cfg", 5, 2),
          ("cur_planes", 6, 216), ("cur_cfg", 6, 2),
          ("mf_nsrc", 7, 3), ("mf_src_base", 7, 200), ("mf_src_rowb", 7, 80), ("mf_src_sign", 7, 5), ("mf_src_tocur", 7, 40),
          ("mf_src_off", 7, 280), ("mf_dst_dist", 7, 56),
          ("eng_mask", 8, 8), ("col_start", 8, 8 * MIW), ("col_end", 8, 8 * MIW), ("lane_order", 8, 32), ("n_tile_cols", 8, 6)]


class Model:
    """dec_host's registers as its map describes them: write() is one register write, whole words kept as words."""
    WIN = {"hdr": (0x080, 16), "rh": (0x0C0, 16), "lh": (0x100, 16), "ch": (0x140, 16), "ihdr": (0x200, 64)}

    def __init__(self, widths):
        self.widths = widths
        self.clear()

    def clear(self):
        self.w = {}
        for s in range(8):
            self.w[0x400 + 0x40 * s + 0x34] = 16384 << 16 | 16384
        self.start = 0

    def write(self, addr, data, be=0xF):
        """The registers whose top part is narrower than its word take the word without looking at the byte enables."""
        whole = addr in (0x038, 0x340, 0x72C) or addr in range(*((0x300, 0x320) if TPE > 1 else (0x060, 0x070)))
        if 0x400 <= addr < 0x600:
            whole = addr % 16 == 4 or addr % 64 >= 0x30
        if 0x190 <= addr < 0x1C0:
            whole = addr % 16 in (4, 12)
        if 0x740 <= addr < 0x7E0:
            whole = addr % 32 in (4, 8, 12, 20)
        m = 0xFFFFFFFF if whole else sum(0xFF << 8 * b for b in range(4) if be >> b & 1)
        self.w[addr] = self.w.get(addr, 0) & ~m | data & m

    def g(self, addr, bits=32, at=0):
        return self.w.get(addr, 0) >> at & (1 << bits) - 1

    def values(self):
        g, v = self.g, {}
        for n, (base, words) in self.WIN.items():
            v[n] = sum(g(base + 4 * i) << 32 * i for i in range(words)) & (1 << self.widths[n]) - 1
        # low bits of bases and strides are not kept: 6 of a picture's, 3 of a state area's (BUG-107)
        ref = lambda s, o, b=32: g(0x400 + 0x40 * s + o, b)
        v["ref_planes"] = sum((ref(s, 16 * p) & ~63 | ref(s, 16 * p + 4, 8) << 32 | (ref(s, 16 * p + 8) & ~63) << 40) << 72 * (3 * s + p) for s in range(8) for p in range(3))
        v["ref_dims"] = sum(ref(s, 0x30) << 32 * s for s in range(8))
        v["ref_scales"] = sum(ref(s, 0x34) << 32 * s for s in range(8))
        v["ref_slot"], v["ref_cfg"] = g(0x600, 21), g(0x604, 2)
        v["cur_planes"] = sum((g(0x190 + 16 * p) & ~63 | g(0x194 + 16 * p, 8) << 32 | (g(0x198 + 16 * p) & ~63) << 40) << 72 * p for p in range(3))
        v["cur_cfg"] = g(0x180, 2)
        src = lambda s, o, b=32, at=0: g(0x740 + 0x20 * s + o, b, at)
        v["mf_nsrc"] = min(g(0x724, 3), 5)                    # 6 and 7 count as 5 (K60-303)
        v["mf_src_base"] = sum((src(s, 0) & ~7 | src(s, 4, 8) << 32) << 40 * s for s in range(5))
        v["mf_src_rowb"] = sum((src(s, 8, 16) & ~7) << 16 * s for s in range(5))
        v["mf_src_sign"] = sum(src(s, 12, 1, 8) << s for s in range(5))
        v["mf_src_tocur"] = sum(src(s, 12, 8) << 8 * s for s in range(5))
        v["mf_src_off"] = sum((src(s, 16) | src(s, 20, 24) << 32) << 56 * s for s in range(5))
        v["mf_dst_dist"] = g(0x728) | g(0x72C, 24) << 32
        v["eng_mask"] = g(0x038, NL)
        col = (0x300 if TPE > 1 else 0x060)
        v["col_start"] = sum(g(col + 4 * l, MIW) << MIW * l for l in range(NL)) if NL > 1 else 0
        v["col_end"] = sum(g(col + 4 * l, MIW, 16) << MIW * l for l in range(NL)) if NL > 1 else 0
        v["lane_order"] = g(0x340) if TPE > 1 else 0
        v["n_tile_cols"] = g(0x008, 6, 16)
        return v

    def packed(self):
        x, v = 0, self.values()
        for f in FIELDS:
            n = f[0]
            x = x << self.widths[n] | (v[n] if KEEP >> f[1] & 1 else 0)
        return x


class Bench:
    """Drives one write (or none) a clock as dec_host's do_write would, plays the register shell's bus register, and compares
    the DUT with the model as it was two clocks before. late: that many more registers in the bus, the fault."""

    def __init__(self, dut, late=0):
        self.dut, self.errs, self.compared, self.starts, self.late = dut, [], 0, 0, late
        self.pipe = [(0, 0, 0, 0, 0)] * (1 + late)
        self.widths = {f[0]: f[2] for f in FIELDS if len(f) > 2}
        self.m = None
        self.hist = []

    async def setup(self):
        d = self.dut
        cocotb.start_soon(Clock(d.clk, 10, "ns").start())
        for n, p in (("hdr", "HDR_W"), ("ihdr", "IH_W"), ("rh", "RH_W"), ("lh", "LH_W"), ("ch", "CH_W")):
            self.widths[n] = int(getattr(d, p).value)
        assert sum(self.widths.values()) == len(d.v), "the bench's list of fields is not the struct"
        self.m = Model(self.widths)
        self.soft = 0
        for _ in range(8):
            await self.clock(rstn=0, check=False)
        self.compared = 0

    async def clock(self, wr=None, rstn=1, check=True):
        """One clock: the write (addr, data, be) is taken in it. dec_host's registers have it after the edge."""
        a, d, be = wr or (0, 0, 0)
        self.pipe.append((rstn, 1 if wr else 0, a >> 2, be, d))
        b = self.pipe.pop(0)
        self.dut.bus.value = b[0] << 47 | b[1] << 46 | b[2] << 36 | b[3] << 32 | b[4]
        # the model after this clock's edge = dec_host's registers at t + 1
        m = self.m
        m.start = 0
        if not rstn:
            m.clear()
        elif wr:
            m.write(a, d, be)
            if a == 0x00C:
                m.start = d & 0xFF
        changed = not rstn or wr
        if changed or not self.hist:
            self.now = m.packed()
        self.hist.append((self.now, m.start, m.g(0x008, 1) if rstn else 1))
        await FallingEdge(self.dut.clk)
        # the bus register is this bench's list: at this falling edge v is what the registers of two calls ago were
        if check and len(self.hist) >= 3:
            v, s, r = self.hist[-3]
            got = int(self.dut.v.value), int(self.dut.start.value), int(self.dut.rst.value)
            self.compared += 1
            self.starts += s != 0
            if got != (v, s, r):
                x = got[0] ^ v
                self.errs.append((self.compared, "start" if got[1] != s else "rst" if got[2] != r else f"value bit {x.bit_length() - 1}"))
                assert self.late, f"clock {self.compared} differs: {self.errs[0][1]}"
        del self.hist[:-3]


ADDRS = [4 * i for i in range(1024)]


@cocotb.test()
async def reg_tap_random(dut):
    rng = random.Random(SEED)
    b = Bench(dut)
    await b.setup()
    full, part = set(), set()
    dens, resets, softs = 1.0, 0, 0
    order = []
    for k in range(ITERS):
        if k % 500 == 0:
            dens = rng.choice((1.0, 1.0, 0.5, 0.1))
        if k % 4000 == 3999:
            resets += 1
            for _ in range(rng.choice((1, 1, 2, 5))):
                await b.clock(((rng.choice(ADDRS)), rng.getrandbits(32), 15) if rng.random() < 0.5 else None, rstn=0)
            continue
        if rng.random() >= dens:
            await b.clock()
            continue
        if not order:
            order = ADDRS[:]
            rng.shuffle(order)
        a = rng.choice((0x008, 0x00C)) if rng.random() < 0.05 else order.pop()
        be = 15 if rng.random() < 0.5 else rng.getrandbits(4)
        (full if be == 15 else part).add(a)
        softs += a == 8 and be & 1
        await b.clock((a, rng.getrandbits(32), be))
    for n in range(16):                                      # MF_NSRC's eight values: the random writes above need not meet 6 and 7 (K60-303)
        await b.clock((0x724, rng.getrandbits(29) << 3 | n % 8, 15 if n < 8 else 14))
    for _ in range(4):
        await b.clock()
    dut._log.info(f"{b.compared} clocks compared, {b.starts} starts, {resets} chip resets, {softs} writes to CTRL bit 0, KEEP {KEEP:03X} NL {NL} TPE {TPE}")
    assert len(full) == len(part) == 1024, "an address was not written whole and in part"
    assert b.starts > 100 and resets and softs
    dut._log.info(f"OK: {{reg_tap_random: {b.compared} clocks}}")


def frame(rng, inter, cdef):
    """A frame's register writes in host_regs' order, with random contents: reset, reference table, header, loader, START load,
    planes, LH, CH, CTRL, START frame, header, RH, inter header, lanes, START tile."""
    r = lambda lo, n: [(lo + 4 * i, rng.getrandbits(32) | 1) for i in range(n)]
    seq = [(0x008, 1), (0x008, 0)]
    if inter:
        seq += r(0x400, 128) + [(0x600, rng.getrandbits(21) | 1), (0x604, 1)]
    seq += r(0x080, 16) + r(0x200, 64)
    if inter:
        seq += r(0x724, 3) + r(0x740, 40)
    seq += [(0x00C, 0x40)] + r(0x190, 12) + [(0x180, 0x101)] + r(0x100, 16)
    if cdef:
        seq += r(0x140, 16)
    seq += [(0x008, 4 << 16), (0x00C, 2)] + r(0x080, 16) + r(0x0C0, 16) + r(0x200, 64)
    seq += r(0x300 if TPE > 1 else 0x060, NL if NL > 1 else 0) + ([(0x340, rng.getrandbits(32) | 1)] if TPE > 1 else []) + [(0x038, 1)]
    return seq + [(0x00C, 1)]


@cocotb.test()
async def reg_tap_two_frames(dut):
    rng = random.Random(SEED + 1)
    b = Bench(dut)
    await b.setup()

    async def play(seq):
        for a, d in seq:                     # two clocks a write, as dec_host's response makes it at the least
            await b.clock((a, d, 15))
            await b.clock()
        for _ in range(6):
            await b.clock()
        return int(dut.v.value)
    await play(frame(rng, True, True))
    one = b.m.values()
    v = await play(frame(rng, False, False))
    two = b.m.values()
    kept = ["ch", "ref_planes", "ref_dims", "ref_scales", "ref_slot", "ref_cfg", "mf_src_base", "mf_src_off", "mf_dst_dist"]
    assert all(one[n] == two[n] and one[n] != 0 for n in kept), "the sequence writes what it should leave"
    assert all(one[n] != two[n] for n in ("hdr", "ihdr", "rh", "lh", "cur_planes"))
    assert v == b.m.packed(), "after the second frame's writes"
    dut._log.info(f"OK: {{two_frames: {b.compared} clocks, {b.starts} starts, {len(kept)} groups kept over the soft reset}}")


@cocotb.test()
async def reg_tap_catches(dut):
    b = Bench(dut, late=1)
    await b.setup()
    rng = random.Random(SEED + 2)
    for a, d in frame(rng, True, True):
        await b.clock((a, d, 15))
        await b.clock()
    for _ in range(6):
        await b.clock()
    kinds = {e[1].split(" ")[0] for e in b.errs}
    assert "start" in kinds and "value" in kinds, f"one more register in the bus was not seen: {kinds}"
    dut._log.info(f"OK: {{catches: {len(b.errs)} clocks differ with one more register in the bus}}")
