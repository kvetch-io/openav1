#!/usr/bin/env python3
"""The host's lanes for a tile row (tb/host_regs.py lanes_of, lane_regs, HostDecoder.run_tile_row; K60-227): random sizes,
1 to 8 columns, 1 to 4 engines of one or two columns, and the register traffic of run_tile_row against a register file that
keeps a FIFO a lane as rtl/dec_host.sv does. No simulator: python3 tools/host/test_lanes.py"""
import itertools
import random
import sys
from pathlib import Path
from types import SimpleNamespace
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tb"))
import host_regs as HR     # noqa: E402


def best(sizes, te):
    """The smallest possible load of the busiest engine, at most two columns each, by trying everything."""
    def go(left, free):
        if not left:
            return 0
        if len(left) > 2 * free:
            return float("inf")
        a, rest = left[0], left[1:]
        out = max(sizes[a], go(rest, free - 1))
        for i, b in enumerate(rest):
            out = min(out, max(sizes[a] + sizes[b], go(rest[:i] + rest[i + 1:], free - 1)))
        return out
    return go(tuple(range(len(sizes))), te)


def check_lanes(sizes, te, tpe):
    n = len(sizes)
    lanes = HR.lanes_of(sizes, te, tpe)
    assert len(lanes) == n and len(set(lanes)) == n and all(0 <= l < te * tpe for l in lanes), (sizes, te, tpe, lanes)
    if n <= te:
        assert lanes == [tpe * c for c in range(n)], (sizes, te, tpe, lanes)
        return lanes
    col = {l: c for c, l in enumerate(lanes)}
    for l in lanes:
        if l & 1:
            assert l - 1 in col and col[l - 1] < col[l], ("lane 2e must hold the lower column", sizes, lanes)
    load = [sum(sizes[col[l]] for l in (2 * e, 2 * e + 1) if l in col) for e in range(te)]
    assert all(2 * e in col for e in range(te)), ("an idle engine", sizes, lanes)
    assert max(load) == best(sizes, te), ("not the best pairing", sizes, te, lanes, load)
    if n == 2 * te:                                      # the rule itself, by size (equal sizes may swap)
        order = sorted(sizes)
        assert sorted(tuple(sorted((sizes[col[2 * e]], sizes[col[2 * e + 1]]))) for e in range(te)) == \
            sorted((order[i], order[-1 - i]) for i in range(te)), (sizes, lanes)
    return lanes


class Regs:
    """dec_host's lane registers and byte FIFOs: what run_tile_row must leave behind."""
    def __init__(self, te, tpe, rng):
        self.n, self.tpe, self.rng = te * tpe, tpe, rng
        self.cols, self.order, self.mask, self.ctrl = {}, 0, 0, 0
        self.started, self.bytes, self.eos = None, [bytearray() for _ in range(self.n)], [False] * self.n
        self.free = [0] * self.n
        self.col, self.fifo = (0x300, 0x320) if tpe > 1 else (0x060, 0x070)

    def wr(self, a, v):
        lane = self.ctrl >> 24 & 7
        if self.started and not all(self.eos[l] for l in range(self.n) if self.started["mask"] >> l & 1):
            assert not (a == 0x038 or a == 0x340 or self.col <= a < self.col + 4 * self.n), f"0x{a:03x} written while the row runs"
        if a == 0x008:
            self.ctrl = v
            if v & 0x100 and self.started: self.eos[v >> 24 & 7] = True
        elif a == 0x00C: self.started = dict(mask=self.mask, order=self.order, cols=dict(self.cols))
        elif a == 0x038: self.mask = v
        elif a == 0x340 and self.tpe > 1: self.order = v
        elif self.col <= a < self.col + 4 * self.n: self.cols[(a - self.col) // 4] = (v & 0x1FFF, v >> 16)
        elif a in (0x01C, 0x020):
            assert self.free[lane] > 0 and not self.eos[lane], f"lane {lane}: a push into a full or ended FIFO"
            self.free[lane] -= 1
            self.bytes[lane] += v.to_bytes(4, "little") if a == 0x020 else bytes([v])
        else: assert not 0x300 <= a < 0x400, f"0x{a:03x} written on a TPE = {self.tpe} build"

    def rd(self, a):
        if a == 0x008: return self.ctrl
        if a == 0x010: return 2
        assert self.fifo <= a < self.fifo + 4 * self.n, hex(a)
        l = (a - self.fifo) // 4
        self.free[l] = self.rng.choice((0, 1, 3, 200))
        return self.free[l] << 16


def check_row(sizes, te, tpe, rng):
    edges = sorted(rng.sample(range(1, 400), len(sizes) - 1))
    edges = [0] + edges + [400]
    tiles = [(SimpleNamespace(MiColStart=a, MiColEnd=b), rng.randbytes(n)) for a, b, n in zip(edges, edges[1:], sizes)]
    r = Regs(te, tpe, rng)
    h = HR.HostDecoder(r)
    h.geom = dict(te=te, tpe=tpe, eos_per_engine=True)
    lanes = h.run_tile_row(tiles, "row", rows=False)
    assert lanes == HR.lanes_of(sizes, te, tpe)
    st = r.started
    assert st["mask"] == sum(1 << l for l in lanes) and r.mask == 0
    for (th, data), l in zip(tiles, lanes):
        assert st["cols"][l] == (th.MiColStart, th.MiColEnd) and bytes(r.bytes[l]) == data and r.eos[l], (l, sizes)
    if tpe > 1:
        order = [st["order"] >> 4 * p & 0xF for p in range(te * tpe)]
        assert sorted(order) == list(range(te * tpe)) and [l for l in order if l in lanes] == lanes, (order, lanes)


def check_read_regs(te, tpe, rng):
    """tile_row_regs: every tile's address and length at the lane that has its columns, nothing written twice, bad ranges refused."""
    n = rng.randint(1, te * tpe)
    edges = sorted(rng.sample(range(1, 400), n + 1))
    cols = list(zip(edges, edges[1:]))
    spans = [(rng.choice((rng.getrandbits(40) - 5000, rng.randrange(9), (1 << 40) - 5000)) % (1 << 40), rng.choice((0, 1, rng.randint(1, 5000)))) for _ in range(n)]
    lanes, seq = HR.tile_row_regs(cols, spans, te, tpe)
    reg = dict(seq)
    assert len(reg) == len(seq) and lanes == HR.lanes_of([b for _, b in spans], te, tpe)
    base = 0x300 if tpe > 1 else 0x060
    for l, (s, e), (a, b) in zip(lanes, cols, spans):
        assert reg[base + 4 * l] == e << 16 | s
        assert (reg[0x804 + 16 * l] << 32 | reg[0x800 + 16 * l], reg[0x808 + 16 * l]) == (a, b), (l, a, b)
    assert reg[0x038] == sum(1 << l for l in lanes) and sum(0x800 <= a < 0x880 for a in reg) == 3 * n
    for bad in ((0, 1 << 26), ((1 << 40) - 3, 4), (-8, 4)):
        try: HR.tile_row_regs(cols[:1], [bad], te, tpe)
        except HR.HostError: continue
        raise AssertionError(f"a tile at {bad} was not refused")


def check_cfg():
    """identify() and window_ok by CFG alone: an image of four engines takes four columns with CFG[31:28] = 0, eight with 1."""
    hdr = SimpleNamespace(BitDepth=8, use_128x128_superblock=1, NumPlanes=3, subsampling_x=1, subsampling_y=1, allow_intrabc=0,
                          FrameWidth=3840, UpscaledWidth=3840, FrameHeight=2160)
    for cfg, most in ((0x040C0C2F, 4), (0x140C0C2F, 8)):         # as rtl/dec_host.sv gives them: TE 4, FBX = FBY = 12, sb128
        h = HR.HostDecoder(SimpleNamespace(rd=lambda a: {HR.R_ID: HR.ID_VALUE, HR.R_CFG: cfg}[a], wr=None))
        g = {k: v for k, v in h.identify().items() if k in ("fbx", "fby", "sb128", "te", "tpe")}
        took = [n for n in range(1, 17) if h.window_ok(hdr, n, **g)]
        assert took == list(range(1, most + 1)), (hex(cfg), took)


def check_state_wait():
    """frame_state_wait: busy, then idle; an error bit beside the idle one is a HostError, before it is not looked at."""
    for reads, bad in (((1, 1, 0), False), ((1, 3, 2), True), ((0x00080000,), False), ((0x00080002,), True)):
        left = list(reads)
        h = HR.HostDecoder(SimpleNamespace(rd=lambda a: left.pop(0) if a == HR.R_FS_STATUS else 0, wr=None))
        try:
            h.frame_state_wait("frame")
            assert not bad, ("a sideband write error went unnoticed", reads)
        except HR.HostError as e:
            assert bad and "write error" in str(e), (reads, e)
        assert not left, reads


def main():
    check_cfg()
    check_state_wait()
    rng = random.Random(227)
    # the header words are not the subject: run_tile_row packs them from the tile's header, here from nothing
    for f in ("hdr_vals", "rec_vals", "ihdr_vals"):
        setattr(HR, f, lambda *a, **k: {})
    HR.pack = lambda fields, vals: 0
    n_lanes = n_rows = 0
    for te, tpe in itertools.product((1, 2, 3, 4), (1, 2)):
        for _ in range(500): check_read_regs(te, tpe, rng)
    for te, tpe in itertools.product((1, 2, 3, 4), (1, 2)):
        for n in range(1, te * tpe + 1):
            for k in range(400):
                top = rng.choice((3, 50, 100_000))
                check_lanes([rng.randint(1, top) for _ in range(n)], te, tpe); n_lanes += 1
            for k in range(20 if n > 1 else 0):
                check_row([rng.randint(1, rng.choice((3, 5000))) for _ in range(n)], te, tpe, rng); n_rows += 1
        for bad in (te * tpe + 1, 9):
            try:
                HR.lanes_of([1] * bad, te, tpe)
            except HR.HostError:
                continue
            raise AssertionError(f"{bad} columns taken by {te} engines of {tpe}")
    print(f"OK: {{test_lanes: {n_lanes} pairings, {n_rows} tile rows}}")


if __name__ == "__main__":
    main()
