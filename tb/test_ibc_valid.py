"""ibc_valid against is_mv_valid of the specification (6.10.25, written here line by line as printed there): random tiles,
blocks and vectors, most of them near a limit (the tile's edges, the wavefront, 4 blocks back, 2^14), tiles anywhere in 32768
lines and columns. IBC_N=n vectors."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer


def is_mv_valid(mv, r, c, bw, bh, has_chroma, ssx, ssy, tile, sb128):
    r0, r1, c0, c1 = tile
    if abs(mv[0]) >= 1 << 14 or abs(mv[1]) >= 1 << 14:
        return False
    if mv[0] & 7 or mv[1] & 7:
        return False
    top, left = r * 4 + (mv[0] >> 3), c * 4 + (mv[1] >> 3)
    bottom, right = top + bh, left + bw
    if has_chroma:
        if bw < 8 and ssx:
            left -= 4
        if bh < 8 and ssy:
            top -= 4
    if top < r0 * 4 or left < c0 * 4 or bottom > r1 * 4 or right > c1 * 4:
        return False
    sbh = 128 if sb128 else 64
    active_row, active_col = r * 4 // sbh, c * 4 >> 6
    src_row, src_col = (bottom - 1) // sbh, (right - 1) >> 6
    total = ((c1 - c0 - 1) >> 4) + 1
    if src_row * total + src_col >= active_row * total + active_col - 4:
        return False
    gradient = 1 + 4 + sb128
    if src_row > active_row or src_col >= active_col - 4 + gradient * (active_row - src_row):
        return False
    return True


@cocotb.test()
async def against_the_text(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    rng = random.Random(5)
    n = int(os.environ.get("IBC_N", "60000"))
    count = {False: 0, True: 0}; longest = right = 0
    for i in range(n):
        if i % 40 == 0:
            sb128 = rng.randint(0, 1); sb = 32 if sb128 else 16
            c0 = sb * rng.choice([rng.randint(0, 6), rng.randint(0, (7168 - 1) // sb)]); c1 = c0 + rng.choice([rng.randint(1, 3 * sb), rng.randint(1, 64 * 16)])
            r0 = sb * rng.choice([rng.randint(0, 6), rng.randint(0, 8000 // sb)]); r1 = r0 + min(8191 - r0, rng.choice([rng.randint(1, 540), rng.randint(1, 8191)]))
            if rng.random() < 0.15:                            # the last columns there are: a source past them passes 2^15 samples
                c1 = 8191; c0 = sb * rng.randint(7168 // sb, 8190 // sb)
            ssx = rng.randint(0, 1); ssy = ssx and rng.randint(0, 1)
            dut.mi_row_start.value, dut.mi_row_end.value, dut.mi_col_start.value, dut.mi_col_end.value = r0, r1, c0, c1
            dut.sb128.value, dut.ssx.value, dut.ssy.value = sb128, ssx, ssy
        bw4, bh4 = rng.choice([1, 1, 2, 4, 8, 16, 32]), rng.choice([1, 1, 2, 4, 8, 16, 32])
        r, c = rng.randint(r0, r1 - 1), rng.choice([rng.randint(c0, c1 - 1)] * 7 + [c1 - 1])
        near = lambda v: v + rng.choice([-9, -8, -5, -4, -1, 0, 0, 1, 4, 5, 8])
        # the source's bottom right corner: near a 64-sample line a few superblocks away, near the tile's edge, or anywhere
        sr = rng.choice([near((r // sb - rng.randint(-1, 4)) * sb * 4), near(r0 * 4 + bh4 * 4), near(r1 * 4), rng.randint(r0 * 4, r1 * 4)])
        m = min(-(-(c1 - c0) // 16), 5 + sb128); front = c // 16 - 4 + (r // sb - (sr - 1) // (4 * sb)) * m      # the wavefront's column in sr's row
        sc = rng.choice([near(front * 64), near((c // 16 + rng.randint(-8, 30)) * 64), near(c0 * 4 + bw4 * 4), near(c1 * 4), rng.randint(c0 * 4, c1 * 4)])
        mv = [(sr - bh4 * 4 - r * 4) * 8, (sc - bw4 * 4 - c * 4) * 8]
        mv = [max(-131072, min(131064, v)) for v in mv]        # what 18 bits hold
        if rng.random() < 0.06:
            k = rng.randint(0, 1); mv[k] = rng.choice([1, -1]) * (16384 + 8 * rng.choice([-1, 0, 1, rng.choice([-1, 1]) << rng.randint(0, 9)]))
            if rng.random() < 0.7:                            # where nothing but its length forbids it: 2048 samples or more up, or left in the same row
                room = min(16383, 4 * (c1 - 1 - c0 if k else r1 - 1 - r0))
                d = -abs(mv[k]) if room < 2048 or rng.random() < 0.6 else -8 * rng.randint(2048, room)
                mv = [0, d] if k else [d, 0]
                r, c = (r0, c1 - 1) if k else (r1 - 1, c0)
                if k and r1 - r0 > 9 * sb + 32 and c1 - c0 > 640 and rng.random() < 0.8:      # to the right: nine superblock rows up the wavefront is that far on
                    right += 1; r, c = r1 - 1, c0; mv = [-9 * sb * 32, rng.choice([16384, 16376, 16384 + (8 << rng.randint(0, 7))])]
        hc = rng.randint(0, 1)
        dut.r.value, dut.c.value, dut.bw4.value, dut.bh4.value, dut.has_chroma.value = r, c, bw4, bh4, hc
        dut.mv_row.value, dut.mv_col.value = mv[0], mv[1]
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        want = is_mv_valid(mv, r, c, bw4 * 4, bh4 * 4, hc, ssx, ssy, (r0, r1, c0, c1), sb128)
        got = not int(dut.bad.value)
        assert got == want, f"vector {i}: {mv} of a {bw4 * 4}x{bh4 * 4} block at mi {r}, {c}, tile {r0, r1, c0, c1}, sb128 {sb128}, ss {ssx}{ssy}, chroma {hc}: {'allowed' if got else 'refused'}, the text says {want}"
        count[want] += 1; longest = max(longest, *(abs(v) for v in mv)) if want else longest
    assert min(count.values()) > n // 20 and longest == 16376 and right, (count, longest, right)
    dut._log.info(f"OK: {{ibc_valid: {n} vectors, {count[True]} allowed, {right} far to the right}}")
