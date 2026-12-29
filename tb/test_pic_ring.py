"""rtl/pic_ring.sv and the books of its slots, rtl/pic_slots.sv (K60-265, K60-266), against a plain picture. The bench plays the filter chain and
the flush, picture after picture: width, superblock size, bands, colour, super-resolution at random; reconstruction, filters and flush at random speeds.
  chain     bands of the lines pic_ring.sv names. CDEF starts a luma block column (two 4x4 columns) when `hold` allows it and shows it in cd_col when done;
            what a plane may send follows from the columns started; each plane at its own pace, column by column, some lines of each (always the
            first and the last)
  flush     takes a strip when `strip` has come, reads all that was written in it, in any order, and gives its slots back; in packed pictures (every
            other one) it leaves a strip's last slot to the next. Slot and line are the bench's own count
Every read is compared two clocks later, a clock without one must show noise. A write into a slot not free ends the simulation. Then:
  reset     segments and reads of the clocks around a reset are dropped, what was written before is still there
  clash     a slot read and written in one clock (rule broken on purpose, +ring_clash_go): the read must come back wrong. Without that
            plusarg the same clock must end the simulation (RING_FATAL=1, the suite pic_ring_fatal)
Env: PR_N pictures (default 60), PR_SEED, PR_SB128=0 superblocks of 64 only; FBX, FB2_SLOTS, FL_STRIP (tb/runner.py)."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer
from px import PW

FBX = int(os.environ.get("FBX", "11")); NS = int(os.environ.get("FB2_SLOTS", "11")); STRIP = int(os.environ.get("FL_STRIP", "512"))
G = 4 * PW


@cocotb.test()
async def pic_ring_vs_picture(dut):
    rng = random.Random(int(os.environ.get("PR_SEED", "1"))); cw = FBX - 2
    rtl = hasattr(dut, "n_rd")                               # the netlist of a fault run has no noise and no clash check
    st = dict(frames=0, bands=0, strips=0, reads=0, writes=0, both=0, same_plane=0, idle=0, held=0, twos=0, sr=0, mono=0, packed=0, full=0, clash=0)
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("start mono n_unit use_sr sr_denom band_go band_end band_twos band_first cd_col free in_valid in_line in_n4 in_col in_y rd_re rd_plane rd_slot rd_line rd_pair").split():
        getattr(dut, s).value = 0
    dut.rst.value = 1
    for _ in range(3): await RisingEdge(dut.clk)
    await Timer(1, "ns"); dut.rst.value = 0

    mem = {}                                                  # (plane, slot, line, group) -> samples, as the flush should find them
    pipe = [None]; last_idle = [None]

    def write(segs):
        """[(plane, line from the band's first, 4x4 column, samples)], a plane at most once"""
        v = line = n4 = col = y = 0
        for p, l, c, d in segs:
            v |= 1 << p; line |= d << (8 * PW * p); n4 |= (1 if p else 2) << (2 * p); col |= c << (cw * p); y |= (l & 0x1FF) << (9 * p)
        dut.in_valid.value = v; dut.in_line.value = line; dut.in_n4.value = n4; dut.in_col.value = col; dut.in_y.value = y

    def read(r):
        dut.rd_re.value = r is not None
        p, s, l, x = r if r else (rng.randrange(3), rng.randrange(NS), rng.randrange(64), rng.randrange(8))
        dut.rd_plane.value = p; dut.rd_slot.value = s; dut.rd_line.value = l; dut.rd_pair.value = x

    async def clock(segs, r):
        write(segs); read(r)
        exp = (r, mem[(*r[:3], 2 * r[3])] | mem[(*r[:3], 2 * r[3] + 1)] << G) if r else None
        st["reads"] += r is not None; st["writes"] += len(segs); st["both"] += bool(r and segs); st["same_plane"] += bool(r and any(s[0] == r[0] for s in segs))
        await RisingEdge(dut.clk); await ReadOnly()
        got, before = int(dut.rd_data.value), pipe.pop()
        assert int(dut.busy.value) == bool(segs), "busy is wrong"
        if before: assert got == before[1], f"plane, slot, line, pair {before[0]}: read {got:020x}, written {before[1]:020x}"
        else:
            assert not rtl or got != last_idle[0], "a clock without a read holds its data"
            last_idle[0] = got; st["idle"] += 1
        pipe.append(exp); out = int(dut.hold.value), int(dut.strip.value)
        await Timer(1, "ns"); return out

    for f in range(int(os.environ.get("PR_N", "60"))):
        # ---- the picture
        sb = 128 if os.environ.get("PR_SB128") != "0" and rng.random() < 0.6 else 64; mono = rng.random() < 0.15; pk = f % 2
        denom = rng.choice([8, 8, 8, 9, 13, 16]); W = 8 * rng.choice([rng.randint(1, 1 << FBX - 3), rng.randint(1, 40), 16 * rng.randint(1, 1 << FBX - 7)])
        ncol = 2 * -(-(W * 8 // denom) // 8); H = 8 * rng.choice([rng.randint(1, 60), 16 * rng.randint(1, 4) + rng.randint(12, 16)])
        nb = -(-H // sb); units = -(-W // 128); planes = 1 if mono else 3; ocol = 2 * -(-W // 8)
        rate = {k: rng.choice([1.0, 0.5, 0.05]) for k in ("cd", "seg", "rd")}
        dut.mono.value = mono; dut.n_unit.value = units; dut.use_sr.value = denom != 8; dut.sr_denom.value = denom; dut.start.value = 1
        hold, _ = await clock([], None); dut.start.value = 0
        st["frames"] += 1; st["sr"] += denom != 8; st["mono"] += mono; st["packed"] += pk
        up = lambda c: ocol if c >= ncol else c * denom // 16 * 2                    # output columns there may be with c columns through CDEF
        base = freed = given = got = 0; todo = []; want = []; reads = None; wait = None; most = 0
        for b in range(nb + 1):
            if b < nb:
                n = min(sb, H - b * sb); two = b > 0 and b == nb - 1 and n > 96; st["twos"] += two; st["bands"] += 1
                off = [(15 if p else 19) if b else 0 for p in range(3)]
                lines = [(n >> (p > 0)) + (off[p] if b == nb - 1 else -(15 if p else 19) + off[p]) for p in range(3)]
                step = max(STRIP // (2 if two else 1), 128) // 128
                for u in range(0, units, step):
                    e = min(units, u + step); todo.append((base + u * (1 + two), base + (e - (pk and e < units)) * (1 + two), base + e * (1 + two)))
                dut.band_first.value = b == 0; dut.band_twos.value = two; dut.band_go.value = 1
                started = shown = busy = 0; pos = [0] * 3; plan = [None] * 3; prev = [None] * 3; ends = {}
            t = 0
            while True:
                t += 1
                # ---- the chain
                segs = []; end = False
                if b < nb:
                    if busy: busy -= 1
                    if busy == 0:
                        shown = started
                        if t > 4 and started < ncol and rng.random() < rate["cd"]:
                            if hold: st["held"] += 1
                            else: started += 2; busy = rng.choice([4, 4, 9])
                    dut.cd_col.value = shown
                    for p in range(planes):
                        c = pos[p]; lim = up(started) if p == 0 else (up(shown) + 1) // 2
                        if c < (ocol if p == 0 else ocol // 2) and c + (0 if p else 1) < lim and rng.random() < rate["seg"]:
                            if plan[p] is None and p and c & 1: plan[p] = prev[p]           # the other half of the words of the column before
                            elif plan[p] is None: plan[p] = sorted({0, lines[p] - 1} | {rng.randrange(lines[p]) for _ in range(rng.randint(0, 6))}, reverse=True); prev[p] = list(plan[p])
                            l = plan[p].pop(); d = rng.getrandbits(G if p else 2 * G); segs.append((p, l - off[p], c, d))
                            un = c >> (4 if p else 5); at = base + un * (1 + two) + (l >> (6 if p else 7)); g = c & (15 if p else 31); ln = l & (63 if p else 127)
                            assert at < freed + NS; most = max(most, at - freed + 1)
                            for i in range(1 if p else 2): mem[p, at % NS, ln, g + i] = d >> G * i & (1 << G) - 1
                            if p == 0 or g & 1: ends.setdefault(at, []).append((p, at % NS, ln, g >> 1))
                            if not plan[p]: plan[p] = None; pos[p] += 1 if p else 2
                    end = all(pos[p] >= (ocol if p == 0 else ocol // 2) for p in range(planes)) and not segs
                # ---- the flush
                r = None
                if wait is None and got: got -= 1; wait = todo.pop(0); reads = None; idle = 6
                if wait is not None:
                    if idle: idle -= 1
                    else:
                        if reads is None: reads = [x for a in range(freed, wait[2]) for x in (ends.get(a) or want[0].get(a, []) if want else ends.get(a, []))]; rng.shuffle(reads)
                        if reads and rng.random() < rate["rd"]: r = reads.pop()
                        elif not reads: dut.free.value = wait[1] - freed; freed = wait[1]; wait = None; st["strips"] += 1
                last = b < nb and end and t > 3 and not int(dut.busy.value)
                if last: dut.band_end.value = 1
                h, s = await clock(segs, r); hold = h; got += s; given += s; dut.free.value = 0; dut.band_go.value = 0
                if last:
                    dut.band_end.value = 0; base += units * (1 + two); want = [{**(want[0] if want else {}), **ends}]
                    for _ in range(3):
                        h, s = await clock([], None); hold = h; got += s; given += s
                    assert int(dut.closed.value); break
                if b == nb and not todo and wait is None: break
                assert t < 400000, f"picture {f}, band {b}: stuck (started {started} of {ncol}, freed {freed}, base {base})"
        assert freed == base; st["full"] += most == NS
    for _ in range(3): await clock([], None)

    # ---- a reset: what is sent or asked for with it is dropped, the memories keep the rest
    dut.n_unit.value = 1 << FBX - 7; dut.mono.value = 0; dut.use_sr.value = 0; dut.band_first.value = 1; dut.start.value = 1; await clock([], None); dut.start.value = 0
    a, b = rng.getrandbits(2 * G), rng.getrandbits(2 * G)
    write([(0, 5, 2, a)]); read(None)
    await RisingEdge(dut.clk); await Timer(1, "ns"); write([]); await RisingEdge(dut.clk); await RisingEdge(dut.clk); await Timer(1, "ns")
    dut.rst.value = 1; write([(0, 5, 2, b)]); read((0, 0, 5, 1)); await RisingEdge(dut.clk); await Timer(1, "ns")
    write([(0, 5, 2, b)]); await RisingEdge(dut.clk); await Timer(1, "ns")
    assert not int(dut.busy.value), "busy in a reset"
    dut.rst.value = 0; write([]); read(None)
    for _ in range(3): await RisingEdge(dut.clk)
    await Timer(1, "ns"); read((0, 0, 5, 1)); await RisingEdge(dut.clk); await Timer(1, "ns")
    read(None); await RisingEdge(dut.clk); await ReadOnly()
    assert int(dut.rd_data.value) == a, "a segment sent during a reset was written, or an older one lost"
    await Timer(1, "ns")

    # ---- the rule broken: the segment is at its slot one clock after it was sent; then the read comes
    fatal = os.environ.get("RING_FATAL") == "1"
    for i in range(0 if not rtl else 1 if fatal else 60):
        p = i % 3; l = rng.randrange(64); g = 2 * rng.randrange(8); d = [rng.getrandbits(G) for _ in range(2)]
        for s in ([(p, l, g, d[0] | d[1] << G)] if p == 0 else [(p, l, g, d[0]), (p, l, g + 1, d[1])]):
            write([s]); await RisingEdge(dut.clk); await Timer(1, "ns")
        write([])
        for _ in range(3): await RisingEdge(dut.clk)
        await Timer(1, "ns")
        write([(p, rng.randrange(64), 0, rng.getrandbits(G))]); await RisingEdge(dut.clk); await Timer(1, "ns")
        write([]); read((p, 0, l, g >> 1))
        if fatal: dut._log.info("RING_FATAL: the clash comes now")
        await RisingEdge(dut.clk); await Timer(1, "ns")
        read(None); await RisingEdge(dut.clk); await ReadOnly()
        assert not fatal, "NO STOP: a clash went through"
        assert int(dut.rd_data.value) != d[0] | d[1] << G, f"plane {p}: a read that met a write in its slot came back right"
        st["clash"] += 1; await Timer(1, "ns")
        for _ in range(3): await RisingEdge(dut.clk)
        await Timer(1, "ns")
    dut._log.info(f"OK: {st}")
