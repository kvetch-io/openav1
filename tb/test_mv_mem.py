"""mv_mem (rtl/mv_mem.sv, the small motion stores, K60-252) against a map of the frame: position -> the block decoded there.
The bench walks tiles as a tile engine does: superblock rows, superblocks, random partitions down to 4x4, blocks of a tile
column pair in turn at the ends of superblock rows (TPE = 2). For every block it reads any positions of the window a block may
look at (docs/motion-stores.md) and compares entry and "written"; rows -3 / -5 and columns -3 / -5 in the fields the scans take.
Positions inside the block written last are not compared: blk_syntax answers them itself (last_ent). A block is written as
soon as `busy` allows, and the next block's reads begin right behind it, so most reads meet a running fill.
Directed walks (`big`): every superblock ends with its largest block and the next one is split into the smallest, so that
the fill of the one runs far into the other, also over the change of tile. The bench fails if those cases did not occur.
Every walk lies somewhere else in the 8192 rows and columns the ports can name (AV1-28).
`busy` is compared with the fill's length in every clock.
Env: MVM_SEEDS (default 60 walks, after the directed ones), MVM_ML2C (tb/runner.py; default 7)."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer
from host_regs import ENT_FIELDS

ML2C = int(os.environ.get("MVM_ML2C", "7"))
FAR = {"is_inter", "ref0", "ref1", "mv_row", "mv_col", "mv1_row", "mv1_col", "globalmv_fam", "bsize"}
MV = {"mv_row", "mv_col", "mv1_row", "mv1_col"}
EW = sum(w for _, w in ENT_FIELDS)


def far_mask():
    m = 0
    for n, w in ENT_FIELDS:
        m = (m << w) | (((1 << w) - 1) if n in FAR else 0)
    return m


FMASK = far_mask()


def rand_ent(rng):
    v = 0
    for n, w in ENT_FIELDS:
        x = rng.randrange(-(1 << 14) + 1, 1 << 14) if n in MV else rng.getrandbits(w)
        v = (v << w) | (x & ((1 << w) - 1))
    return v


def partition(rng, r, c, n, split, out, last_big):
    """Blocks (r, c, bw4, bh4) of the square n x n in decoding order."""
    if n == 1 or rng.random() > split:
        kind = rng.choice(["none", "none", "horz", "vert"]) if n > 1 else "none"
        h = n // 2
        out += {"none": [(r, c, n, n)], "horz": [(r, c, n, h), (r + h, c, n, h)], "vert": [(r, c, h, n), (r, c + h, h, n)]}[kind]
        return
    h = n // 2
    for i, (dr, dc) in enumerate(((0, 0), (0, h), (h, 0), (h, h))):
        partition(rng, r + dr, c + dc, h, split, out, last_big)


def blocks_of(rng, r, c, n, big, k):
    out = []
    if big:                         # in turn: one block (or a large last quarter), then the smallest ones
        if k % 2 == 0:
            if rng.random() < 0.5:
                return [(r, c, n, n)]
            h = n // 2
            return [(r, c, h, h), (r, c + h, h, h), (r + h, c, h, h), (r + h, c + h, h, h)]
        partition(rng, r, c, n, 0.97, out, False)
        return out
    partition(rng, r, c, n, rng.choice((0.3, 0.6, 0.85)), out, False)
    return out


def window(r, c, bw, bh, sb, tile, full):
    """[(row, col, far)] a block may read: spec 7.10.2 - 7.10.4, 7.11.3.9 (docs/motion-stores.md, section 1)."""
    r0, c0, r1, c1 = tile
    sr, sc = r & ~(sb - 1), c & ~(sb - 1)
    p = [(r - 1, c - 1, 0), (r - 1, c + bw, 0)] + [(r - 1, c + i, 0) for i in range(min(bw, 16))] + [(r + i, c - 1, 0) for i in range(min(bh, 16))]
    for d in (3, 5):
        p += [(r - d + (r & 1), (c + i) | 1, 1) for i in range(min(bw, 16))]
        p += [((r + i) | 1, c - d + (c & 1), 1) for i in range(min(bh, 16))]
    return [(y, x, f if (y < sr or x < sc) else 0) for y, x, f in p if r0 <= y < r1 and c0 <= x < c1 and y < sr + sb]


@cocotb.test()
async def mv_mem_vs_frame(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    ev = {k: 0 for k in ("blocks", "reads", "far reads", "unwritten", "reads while a fill runs", "fill of a superblock's last block runs into the next",
                         "the same over a change of tile", "the same over the end of a superblock row", "top-left at a superblock's left edge",
                         "unwritten top-right after such a fill")}
    for s in ("rst", "sb_new", "we", "sb128", "sb_r", "sb_c", "w_r", "w_c", "w_bw4", "w_bh4", "w_data", "rd", "rd_row", "rd_col"):
        getattr(dut, s).value = 0
    st = dict(left=0)                                            # the fill's clocks to go
    at = [0, 0]                                                  # where in the largest picture the walk's row 0, column 0 lies
    pipe = []                                                    # answers due: None or (row, col, far, entry or None, text)

    async def clock(we=None, sb_new=0, rd=None):
        dut.we.value = int(we is not None); dut.sb_new.value = sb_new
        if we is not None:
            dut.w_r.value, dut.w_c.value, dut.w_bw4.value, dut.w_bh4.value, dut.w_data.value = we[0] + at[0], we[1] + at[1], *we[2:]
        dut.rd_row.value, dut.rd_col.value = (rd[0] + at[0], rd[1] + at[1]) if rd else (rng.randrange(0, 1 << 13), rng.randrange(0, 1 << 13))
        dut.rd.value = int(rd is not None)                       # without it the answer is junk (rtl/mv_mem.sv), and nothing here looks at it
        pipe.append(rd)
        st["left"] = st["left"] - 1 if st["left"] else (we[2] * we[3] if we is not None else st["left"])
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        assert int(dut.busy.value) == int(st["left"] > 0), f"busy {int(dut.busy.value)}, fill {st}"
        if len(pipe) == 2:
            x = pipe.pop(0)
            if x:
                y, c, far, ent, text = x
                w, got = int(dut.rd_written.value), int(dut.rd_ent.value)
                assert w == int(ent is not None), f"{text}: read ({y}, {c}): written {w}, the frame {int(ent is not None)}"
                if ent is not None:
                    mask = FMASK if far else (1 << EW) - 1
                    assert (got ^ ent) & mask == 0, f"{text}: read ({y}, {c}) far {far}: entry {got & mask:x}, the frame {ent & mask:x}"

    seeds = int(os.environ.get("MVM_SEEDS", "60"))
    walks = [(sb, tpe, True, 1000 + i) for i in range(3) for sb in (16, 32) for tpe in (1, 2)] + [(None, None, False, s) for s in range(seeds)]
    for sb, tpe, big, seed in walks:
        rng = random.Random(seed)
        sb = sb or rng.choice((16, 32)); tpe = tpe or rng.choice((1, 2))
        # leftovers of the walk before stay in every store: no reset in half of the walks
        if seed % 2 == 0:
            dut.rst.value = 1; st.update(left=0)
            await RisingEdge(dut.clk); await Timer(1, "ns"); pipe.clear()
            dut.rst.value = 0
        frame = {}
        wsb = (1 << ML2C) // sb
        r0 = sb * rng.randrange(0, 4); rows = rng.randrange(2, 5) if sb == 16 else 2
        a = rng.randrange(0, max(1, wsb - 3)); n1 = rng.randrange(1, 3)
        cols = [(a * sb, (a + n1) * sb)] + ([((a + n1) * sb, min(wsb, a + n1 + rng.randrange(1, 3)) * sb)] if tpe == 2 else [])
        last = None                                              # the block written last
        at[:] = [sb * rng.randrange(0, (8192 - 256) // sb), sb * rng.randrange(0, (8192 - 256) // sb)]
        dut.sb128.value = int(sb == 32)
        k = 0
        for sr in range(r0, r0 + rows * sb, sb):
            for ti, (c0, c1) in enumerate(cols):
                tile = (r0, c0, r0 + rows * sb, c1)
                for sc in range(c0, c1, sb):
                    # the superblock starts three clocks after the last block was handed over, at the earliest
                    late = st["left"] > 40
                    if late:
                        ev["fill of a superblock's last block runs into the next"] += 1
                        ev["the same over a change of tile"] += int(tpe == 2 and sc == c0)
                        ev["the same over the end of a superblock row"] += int(sc == c0 and ti == 0)
                    dut.sb_r.value, dut.sb_c.value = sr + at[0], sc + at[1]
                    await clock(sb_new=1)
                    after = late
                    for (r, c, bw, bh) in blocks_of(rng, sr, sc, sb, big, k):
                        ev["blocks"] += 1
                        text = f"seed {seed} sb {sb} tpe {tpe} tile {tile} block ({r}, {c}) {bw}x{bh}"
                        w = window(r, c, bw, bh, sb, tile, True)
                        if len(w) > 24:
                            w = w[:2] + rng.sample(w[2:], 22)
                        rng.shuffle(w)
                        for (y, x, far) in w:
                            if last and last[0] <= y < last[0] + last[3] and last[1] <= x < last[1] + last[2]:
                                continue
                            e = frame.get((y, x))
                            ev["reads"] += 1; ev["far reads"] += far; ev["unwritten"] += int(e is None)
                            ev["reads while a fill runs"] += int(st["left"] > 0)
                            ev["top-left at a superblock's left edge"] += int((y, x) == (r - 1, c - 1) and c == sc and r == sr)
                            ev["unwritten top-right after such a fill"] += int(after and e is None)
                            await clock(rd=(y, x, far, e, text))
                        while st["left"]:
                            await clock()
                        ent = rand_ent(rng)
                        await clock(we=(r, c, bw, bh, ent))
                        for y in range(r, r + bh):
                            for x in range(c, c + bw):
                                frame[(y, x)] = ent
                        last = (r, c, bw, bh)
                        await clock(); await clock()
                    k += 1
    for _ in range(3):
        await clock()
    for k, v in ev.items():
        assert v > 0, f"the walks never produced: {k}"
    dut._log.info(f"OK: {len(walks)} walks, " + ", ".join(f"{k}: {v}" for k, v in ev.items()))
