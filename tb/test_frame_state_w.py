"""frame_state_w (rtl/frame_state_w.sv): the frame-state sideband writer against a Python picture. Random block events
in decode order go in as reconstruction pops them (never while fs_hold is high); a model of dec_host's sideband DMA
takes every finished superblock row, after a wait of its own (the write channel may be slow, or busy with a CDF save),
reads it through the read port and answers fs_done. Every MV word and every segment id must be the last block's.
What the decoder's suites do not create: a DMA that is hundreds or thousands of clocks behind, so that the block queue
fills, with superblock rows of a few blocks (the row marker and a block go in together), and frames of several tile
rows, each ended by a tile_done as soon as two clocks after its last block (a marker that no hold can stop). The queue
must never hold more than its 8 entries, and must reach 8 over the run, or the bench has not tested the bound.
fs_owed (FS_STATUS bit 0, what the host waits for before it resets for the next frame) must be high in every clock from
the last tile_done to the last row's fs_done, the clocks between two rows included, and low two clocks after it.
Env: FSW_ITERS frames (default 60), FSW_SEED, FSW_WAIT=n: the DMA's longest wait before a row (default 6000)."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, ReadOnly, Timer
import av1_tables as T
from test_tile_syntax import BLK_FIELDS, HDR_FIELDS, IHDR_FIELDS, pack

SB128 = int(os.environ.get("SB128") or 0)
WAIT = int(os.environ.get("FSW_WAIT", "6000"))
# square sizes by width in 4x4 units: bsize index
SQ = {1: 0, 2: 3, 4: 6, 8: 9, 16: 12, 32: 15}


def split(rng, r, c, n, small, rows, cols, out):
    if r >= rows or c >= cols:
        return
    if n > small and (n > 16 and not SB128 or rng.random() < 0.6):
        h = n // 2
        for dr, dc in ((0, 0), (0, h), (h, 0), (h, h)):
            split(rng, r + dr, c + dc, h, small, rows, cols, out)
    else:
        out.append((r, c, n))


@cocotb.test()
async def fsw_vs_picture(dut):
    seed = int(os.environ.get("FSW_SEED", "1"))
    rng = random.Random(seed)
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    zero = {n: 0 for n, _ in HDR_FIELDS}
    bz = {n: 0 for n, _ in BLK_FIELDS}
    for s in (dut.hdr, dut.ihdr, dut.frame_start, dut.tile_done, dut.ev_pop, dut.ev_kind, dut.ev_blk, dut.fs_done,
              dut.fs_rd_sel, dut.fs_rd_line, dut.fs_rd_beat, dut.fs_rd_buf):
        s.value = 0
    dut.rst.value = 1
    stats = dict(frames=0, rows=0, blocks=0, held=0, tiles=0, q_max=0)

    async def tick():
        await RisingEdge(dut.clk)
        await Timer(1, "ns")

    q_n = [0]                             # the queue's true occupancy, counted from its pushes and pops

    async def occupancy():
        while True:
            await FallingEdge(dut.clk)    # the inputs change 1 ns after the rising edge: everything stands here
            if int(dut.rst.value) or int(dut.frame_start.value):
                d = -q_n[0]
            else:
                d = int(dut.push_end.value) + int(dut.push_blk.value) - int(int(dut.fs.value) == 0 and int(dut.q_empty.value) == 0)
            q_n[0] += d
            stats["q_max"] = max(stats["q_max"], q_n[0])
    cocotb.start_soon(occupancy())

    for fr in range(int(os.environ.get("FSW_ITERS", "60"))):
        sb = 32 if SB128 and rng.random() < 0.7 else 16
        cols = 2 * rng.choice((1, 7, 8, 9, 16, 17, 33, 48, 56, 64, 100))
        rows = 2 * rng.randint(1, 5 * sb // 2)
        dneg = rng.getrandbits(7)
        small = rng.choice((sb, sb, sb, sb // 2, 4, 2))
        narrow = rng.random() < 0.4       # one superblock wide, most rows one block: what brings the queue to its bound
        if narrow:
            cols, rows = 2 * rng.randint(1, sb // 2), 2 * rng.randint(2 * sb, 5 * sb)
        blocks = []
        for r in range(0, rows, sb):
            for c in range(0, cols, sb):
                if narrow:                # 64- or 128-wide blocks here and there cut in four
                    h = sb // 2
                    if rng.random() < 0.3:
                        blocks += [(r + dr, c + dc, h) for dr, dc in ((0, 0), (0, h), (h, 0), (h, h)) if r + dr < rows and c + dc < cols]
                    else:
                        blocks.append((r, c, sb))
                else:
                    split(rng, r, c, sb, small, rows, cols, blocks)
        await tick()
        dut.rst.value = 1
        dut.hdr.value = pack(HDR_FIELDS, {**zero, "mi_rows": rows, "mi_cols": cols, "sb128": int(sb == 32)})
        dut.ihdr.value = pack(IHDR_FIELDS, {**{n: 0 for n, _ in IHDR_FIELDS}, "ref_dist_neg": dneg})
        for _ in range(3):
            await tick()
        dut.rst.value = 0
        dut.frame_start.value = 1
        await tick()
        dut.frame_start.value = 0
        mv, seg = {}, {}                  # the picture: (y8, x8) -> word, (r, c) -> id
        n_rows = -(-rows // sb)
        wait_max = rng.choice((200, WAIT)) if narrow else rng.choice((0, 0, 200, WAIT))
        got_rows = []
        bad = []

        async def dma():
            while len(got_rows) < n_rows:
                while True:
                    await ReadOnly()
                    if int(dut.fs_row_ready.value):
                        row = int(dut.fs_row_idx.value)
                        break
                    await RisingEdge(dut.clk)
                await tick()
                for _ in range(rng.randint(0, wait_max)):
                    await RisingEdge(dut.clk)
                await tick()
                for sel, per in ((0, sb // 2), (1, sb)):
                    total = rows if sel else rows // 2
                    for ln in range(max(0, min(per, total - row * per))):
                        for bt in range((cols + 7) // 8 if sel else (cols // 2 + 1) // 2):
                            dut.fs_rd_sel.value = sel; dut.fs_rd_line.value = ln; dut.fs_rd_beat.value = bt; dut.fs_rd_buf.value = row & 1
                            await tick()
                            d = int(dut.fs_rd_data.value)
                            if sel:
                                for k in range(8):
                                    if bt * 8 + k < cols and (d >> (8 * k)) & 0xFF != seg[(row * sb + ln, bt * 8 + k)]:
                                        bad.append(("seg", row, ln, bt * 8 + k, (d >> (8 * k)) & 0xFF, seg[(row * sb + ln, bt * 8 + k)]))
                            else:
                                for k in range(2):
                                    if bt * 2 + k < cols // 2 and (d >> (32 * k)) & 0xFFFFFFFF != mv[(row * per + ln, bt * 2 + k)]:
                                        bad.append(("mv", row, ln, bt * 2 + k, hex((d >> (32 * k)) & 0xFFFFFFFF), hex(mv[(row * per + ln, bt * 2 + k)])))
                got_rows.append(row)
                dut.fs_done.value = 1
                await tick()
                dut.fs_done.value = 0

        # the picture is known before the events go in: a row is compared when the DMA reads it
        recs = []
        for r, c, n in blocks:
            ref = rng.choice((0, 1, 3, 7)); a, b = rng.randint(-4200, 4200), rng.randint(-4200, 4200); sg = rng.randint(0, 7)
            recs.append((r, c, n, ref, a, b, sg))
            ok = ref and (dneg >> (ref - 1)) & 1 and abs(a) <= 4095 and abs(b) <= 4095
            w = ((a & 0x1FFF) << 16 | (b & 0x1FFF) << 3 | ref) if ok else 0
            for y in range(r, min(r + n, rows)):
                for x in range(c, min(c + n, cols)):
                    seg[(y, x)] = sg
                    if y & 1 and x & 1:
                        mv[(y >> 1, x >> 1)] = w
        task = cocotb.start_soon(dma())
        gap = rng.choice((0, 0, 20)) if narrow else rng.choice((0, 0, 20, 150))
        # the tile rows: superblock rows at which one ends (the last always)
        cuts = {x for x in range(1, n_rows) if rng.random() < 0.4} if rng.random() < 0.6 else set()

        async def tile_end():
            for _ in range(rng.choice((1, 1, 2, 5, 40))):
                await tick()
            dut.tile_done.value = 1
            await tick()
            dut.tile_done.value = 0
            stats["tiles"] += 1
        last = 0
        for r, c, n, ref, a, b, sg in recs:
            if r // sb != last:
                last = r // sb
                if last in cuts:
                    await tile_end()
            for _ in range(rng.randint(0, gap)):
                await tick()
            while int(dut.fs_hold.value):
                stats["held"] += 1
                await tick()
            dut.ev_blk.value = pack(BLK_FIELDS, {**bz, "r": r, "c": c, "bsize": SQ[n], "seg": sg, "is_inter": int(ref != 0), "ref0": ref, "ref1": 15, "mv_row": a, "mv_col": b})
            dut.ev_kind.value = 1; dut.ev_pop.value = 1
            await tick()
            dut.ev_pop.value = 0
            stats["blocks"] += 1
        await tile_end()
        tag = f"frame {fr}: {cols * 4}x{rows * 4} sb{sb * 4}, {len(blocks)} blocks, {len(cuts) + 1} tile rows, wait {wait_max}, gap {gap}"
        idle = []                         # clocks after the last tile_done that read "nothing owed" with rows to come
        for clk in range(100000 + n_rows * WAIT):
            if task.done():
                break
            if len(got_rows) < n_rows and not int(dut.fs_owed.value):
                idle.append((clk, len(got_rows)))
            await RisingEdge(dut.clk)
        else:
            raise AssertionError(f"{tag}: {len(got_rows)} of {n_rows} rows reached the DMA: {got_rows}")
        assert stats["q_max"] <= 8, f"{tag}: the block queue held {stats['q_max']} entries of 8"
        assert got_rows == list(range(n_rows)), f"{tag}: rows {got_rows}"
        assert not bad, f"{tag}: {len(bad)} words differ, first (area, row, line, unit, got, expected) {bad[:4]}"
        assert not idle, f"{tag}: fs_owed low in {len(idle)} clocks with rows still to be written, first (clock after the last tile_done, rows written) {idle[:4]}"
        for k in range(12):
            await tick()
            assert k < 1 or not int(dut.fs_owed.value), f"{tag}: fs_owed high {k + 1} clocks after the last row was written"
        stats["frames"] += 1; stats["rows"] += n_rows
    assert stats["held"] > 0 and stats["q_max"] == 8, f"the block queue never filled: {stats}"
    dut._log.info(f"frame_state_w OK: seed {seed} {stats}")
