"""tile_fetch between a random memory and random engines (K60-121): TF_ROWS tile rows, each lane a tile at any byte address, of any
length: none, a few bytes, some hundred, across 4 KB, up to the last byte of the 40-bit space; refused ones too.
Checked every clock against the ranges alone:
  the bus    an offer stands still until taken; every beat that holds a byte of a tile is asked for once, in order, and no other;
             nothing begun after the row is done; `owed` whenever something is under way, and not for long when nothing is
  a lane     its bytes, each once, in order, still until taken, none in the first 8 clocks, none after the row is done (which may be at once); end of stream after the last, not before
  turns      a lane with room for a line waits for no more than a burst of each other lane and one
  asking     and once it has the bus, an offer comes within the clocks of a round of the lanes
  errors     a lane that ended with an error asks for nothing more. A read answered with an error ends the lane after the words before it; err_rd a clock later
  registers  three writes a lane in any order, some twice; a lane that lacks one, a length or a range too large, and a write while a row
             runs, are refused, each with err_reg in its clock, and change nothing
  window     (K60-282) some rows with the address window on, its first and last page those of tiles of the row or one off, some tiles ending or
             beginning at a page's edge to the byte: a tile with a byte outside is refused; any value on the pins while it is off;
             test `window`: every lane, each edge from both sides by one byte
  ends       a tile that takes only some of its bytes; a start with reads of the row before under way; soft resets (the memory then
             forgets its answers, as axi_rd_guard makes it look)
  reuse      as soon as the row is done and `owed` is low the bench fills the tiles' memory with junk: no later read may touch it
  directed   (test `corners`) every length of one bit in every lane; a register written in the clock of a row_done while no row runs is
             emptied with the rest; every lane alone: its bytes with a fixed gap between two words, and with an
             error at once; a row done with the whole queue
             unanswered; with TF_LONG=1 (test `long_tile`) tiles of 128 to 200 KB to their last read
  pace       a lane nobody takes bytes from fills its buffer to the last whole line
Env: TF_ROWS (default 300), TF_SEED, TF_NL, TF_BUFW (the build's). TF_CHK=1: the bench does not look at where the reads go, so that a
fault shows whether tb/tile_range_chk.sv does."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer

NL, BUFW = int(os.environ.get("TF_NL") or 8), int(os.environ.get("TF_BUFW") or 32)
LOOK = os.environ.get("TF_CHK") != "1"
TOP, LIMIT = 1 << 40, 1 << 26
GAP = 1                                                        # clocks without a byte between two words of the buffer
# P(arready), P(a beat), clocks to the answer
MEMS = [(1, 1, 1), (0.5, 0.5, 5), (1, 1, 120), (0.05, 0.9, 10), (0.9, 0.08, 3), (1, 1, 600)]


def word(a, junk):
    return ((a >> 3) * 0x9E3779B97F4A7C15 ^ (a >> 7) * 0xC2B2AE3D27D4EB4F ^ (0x5555555555555555 if junk else 0)) & (1 << 64) - 1


class Tile:
    def __init__(s, addr, n, take, lack=None):
        s.addr, s.n, s.take = addr, n, take                   # take: the bytes its engine wants
        s.lack = lack                                          # the register the host forgot
        s.bad = n >= LIMIT or addr + n > TOP or lack is not None
        s.lo = addr & ~7
        s.hi = s.lo if s.bad or n == 0 else (addr + n + 7) & ~7
        s.next, s.got, s.end, s.passed, s.idle, s.dead = s.lo, 0, 0 if s.bad else n, 0, 0, None      # next: the beat not asked for yet; end: bytes that will come; passed: bursts of others while this one had room for one


    def outside(s, win):
        return win is not None and s.n > 0 and (s.addr < win[0] << 12 or s.addr + s.n > win[1] + 1 << 12)


class Bench:
    def __init__(s, dut, seed):
        s.win = None                                           # (first page, last page) or off
        s.d, s.rng, s.t = dut, random.Random(seed), 0
        s.tiles, s.old = [None] * NL, []
        s.bus, s.offer, s.mem, s.p_bad = [], None, MEMS[0], 0.0
        s.done, s.free, s.reg_err, s.lanes = True, True, False, 0; s.quiet = s.since = 0
        s.hold = [None] * NL; s.p_take = [1.0] * NL
        s.bad_beat = False
        s.stat = dict(rows=0, corners=0, bytes=0, beats=0, refused=0, outside=0, writes_refused=0, bus_errors=0, late_beats=0, starts_owed=0, resets=0, junked=0, filled=0)

    def place(s, fill, corner=False):
        """fill: most of them longer than a buffer. corner: lengths of one bit, ends about the top address, forgotten registers. Ranges that share no beat, so that a read's address names its lane."""
        rng, out, used = s.rng, [None] * NL, []
        for l in range(NL):
            if rng.random() < 0.2: continue
            n = rng.choice([0, 1, rng.randint(1, 9), rng.randint(1, 70), rng.randint(60, 700), rng.randint(60, 700), rng.randint(700, 3000) if rng.random() < 0.3 else 64])
            if fill and rng.random() < 0.7: n = rng.randint(8 * BUFW, 12 * BUFW)
            r = rng.random(); top = 0.6 if corner else 0.93
            if not fill and rng.random() < (0.5 if corner else 0.1): n = 1 << rng.randrange(3, 26)                  # one bit of the length alone
            if r < 0.03: n = rng.choice([LIMIT, LIMIT + 5, 1 << 31, (1 << 32) - 1])
            while True:
                a = rng.choice([rng.randrange(TOP - 5000), (rng.randrange(1, TOP >> 12) << 12) - rng.randint(0, 200), rng.randrange(1 << 20) << 6 | rng.randrange(8)])
                if r > top and n < LIMIT: a = TOP - n + rng.choice([0, 0, 1, 7, 1 << rng.randrange(max(1, n.bit_length() - 1))])
                if 0.6 < r < 0.7 and n < LIMIT: a = max(0, (rng.randrange(1 << 14, TOP >> 12) << 12) - rng.choice([0, 1, n - 1, n, n + 1]))    # a page's edge
                a = min(a, TOP - 1)
                m = 8 if n >= LIMIT else n
                if all(a + m + 16 <= x or a >= y + 16 for x, y in used): break
                if r > top: r = 0.5
            used.append((a, a + m))
            out[l] = Tile(a, n, n + 50 if rng.random() < 0.5 and (n <= 12 * 8 * BUFW or n >= LIMIT) else rng.randint(0, min(n, 3000) if n < LIMIT else 0), rng.randrange(3) if rng.random() < (0.25 if corner else 0.03) else None)
        return out

    def window(s, tiles):
        """A window for a row, or none; the tiles it refuses become bad."""
        rng, ok = s.rng, [x for x in tiles if x and not x.bad and x.n]
        s.win = None
        if ok and rng.random() < 0.25:
            x, y = rng.choice(ok), rng.choice(ok)
            s.win = ((x.addr >> 12) + rng.choice([0, 0, 0, 1]), (y.addr + y.n - 1 >> 12) - rng.choice([0, 0, 0, 1]))
            if rng.random() < 0.3: s.win = rng.choice([(0, s.win[1]), (s.win[0], (1 << 28) - 1)])
            if min(s.win) < 0 or max(s.win) >> 28: s.win = None
        for x in tiles:
            if x and not x.bad and x.outside(s.win): x.bad, x.hi, x.next, x.end = True, x.lo, x.lo, 0; s.stat["outside"] += 1

    async def load(s, tiles):
        """The host writes the registers of a row."""
        rng = s.rng; w = []
        for l, x in enumerate(tiles):
            if x is None:
                if rng.random() < 0.2: w.append((l, rng.randrange(3), rng.getrandbits(32)))
                continue
            v = [(l, 0, x.addr & 0xFFFFFFFF), (l, 1, x.addr >> 32 | rng.getrandbits(24) << 8), (l, 2, x.n)]
            if x.lack is not None: del v[x.lack]
            rng.shuffle(v)
            if x.lack is None and rng.random() < 0.1: w.append((l, rng.randrange(3), rng.getrandbits(32)))      # written wrong, and then again
            w += v
        if rng.random() < 0.3:                                                                  # the lanes mixed, each one's order kept
            by = [[y for y in w if y[0] == l] for l in range(NL)]; w = []
            while any(by): w.append(rng.choice([q for q in by if q]).pop(0))
        for y in w:
            while rng.random() < 0.1: await s.clock()
            await s.clock(wr=y)

    async def clock(s, start=None, done=False, rst=False, wr=None):
        """One clock: drives, looks, checks."""
        d, rng = s.d, s.rng
        d.start.value = start is not None; d.row_done.value = done; d.rst.value = rst
        if start is not None: s.lanes = sum((x is not None) << l for l, x in enumerate(start))
        elif s.since > NL + 1: s.lanes = rng.getrandbits(NL)                                    # read only in the clocks after the start
        d.lane_en.value = s.lanes
        if wr is None and not rst and (start is not None or not s.done) and rng.random() < 0.02: wr = (rng.randrange(NL), rng.randrange(3), rng.getrandbits(32))
        d.w_en.value = wr is not None
        d.win_on.value = s.win is not None; d.win_lo.value, d.win_hi.value = s.win or (rng.getrandbits(28), rng.getrandbits(28))
        d.w_lane.value, d.w_word.value, d.w_data.value = wr or (rng.randrange(NL), rng.randrange(4), rng.getrandbits(32))
        refused = wr is not None and (start is not None or not s.done)
        s.stat["writes_refused"] += refused
        pa, pr, lat = s.mem
        ar = rng.random() < pa
        r = bool(s.bus) and s.bus[0][3] <= s.t and rng.random() < pr
        d.arready.value = ar; d.rvalid.value = r; d.rlast.value = rng.random() < 0.5; d.rdata.value = rng.getrandbits(64); d.rresp.value = rng.getrandbits(2)
        if r:
            burst = s.bus[0]; row, beat, left, _ = burst
            bad = rng.random() < s.p_bad
            d.rlast.value = left == 1; d.rresp.value = rng.choice([2, 3]) if bad else rng.choice([0, 0, 1]); d.rdata.value = word(beat, False)
        rdy = [rng.random() < s.p_take[l] and s.tiles[l] is not None and s.tiles[l].got < s.tiles[l].take for l in range(NL)]
        d.in_ready.value = sum(x << l for l, x in enumerate(rdy))
        await ReadOnly()
        if start is None: assert int(d.reg_ok.value) == s.done, "reg_ok"
        # the bus
        now = (int(d.araddr.value), int(d.arlen.value)) if int(d.arvalid.value) else None
        assert s.offer is None or now == s.offer, f"the offer {s.offer} became {now} before it was taken"
        if now and s.offer is None and LOOK:
            a, n = now[0], now[1] + 1
            assert not s.free, f"a read at {a:x} after the buffer was given back"
            assert not s.done, f"a read at {a:x} begun after the row was done"
            assert a % 8 == 0 and a >> 6 == (a + 8 * n - 1) >> 6, f"{n} beats at {a:x} leave their line"
            x = next((x for x in s.tiles if x and x.lo <= a < x.hi), None)
            assert x and a == x.next and a + 8 * n <= x.hi, f"a read of {n} beats at {a:x}, expected {[hex(x.next) for x in s.tiles if x and x.next < x.hi]}"
            assert a + 8 * n == x.hi or (a + 8 * n) % 64 == 0, "a burst that stops inside its line"
            for y in s.tiles:
                if y and y is not x and y.next < y.hi and y.end == y.n and (y.next - y.lo) // 8 - ((y.addr & 7) + y.got) // 8 <= BUFW - 8:
                    y.passed += 1
                    assert y.passed <= NL + 1, f"the lane at {y.lo:x} has room for a line, and {y.passed} bursts of others went first"
            assert x.dead is None or s.t - x.dead <= 3, f"a read at {a:x} for a lane that ended with an error"
            x.next += 8 * n; x.passed = 0
            room = BUFW + ((x.addr & 7) + x.got) // 8 + 1                                       # a word leaves the buffer when its first byte is offered
            assert (x.next - x.lo) // 8 <= room, f"{(x.next - x.lo) // 8} words asked for, room for {room}"
        if LOOK and not s.done and start is None:
            for l, y in enumerate(s.tiles):
                can = y and s.since > NL + 1 and not now and len(s.bus) < NL * BUFW // 8 - 1 and y.next < y.hi and y.end == y.n
                y_room = can and (y.next - y.lo) // 8 - ((y.addr & 7) + y.got) // 8 - (s.hold[l] is not None) <= BUFW - 8     # the word on offer has left the buffer
                if y: y.idle = y.idle + 1 if y_room else 0
                assert not y or y.idle <= 3 * NL + 6, f"the lane at {y.lo:x} has had room for a line for {y.idle} clocks of a free bus"
        under = len(s.bus) + (now is not None)
        owed = int(d.owed.value)
        assert owed or not under, "reads under way and owed is low"
        s.quiet = 0 if under or not owed else s.quiet + 1
        assert s.quiet < 3, "owed with nothing under way"
        # the lanes
        v, eos, data = int(d.in_valid.value), int(d.in_eos.value), int(d.in_data.value)
        for l, x in enumerate(s.tiles):
            if s.done: assert not (v | eos) >> l & 1, f"lane {l} gives something with no row running"
            elif not v >> l & 1:
                assert s.hold[l] is None, f"lane {l}: a byte withdrawn"
            elif x is None or start is not None: assert start is not None or x is not None, f"lane {l} has no tile and gives a byte"
            else:
                b = data >> 8 * l & 255
                assert s.since >= 8, "a byte in the first 8 clocks"
                assert x.got < x.end, f"lane {l}: more than its {x.end} bytes"
                a = x.addr + x.got
                assert b == word(a, False) >> 8 * (a & 7) & 255, f"lane {l}: byte {x.got} is {b:02x}"
                s.hold[l] = b
                if rdy[l]: x.got += 1; s.hold[l] = None; s.stat["bytes"] += 1
            if eos >> l & 1 and x is not None and s.since > 0:
                assert x.got == x.end and not v >> l & 1, f"lane {l}: end of stream after {x.got} of {x.end} bytes"
        assert int(d.err_rd.value) == s.bad_beat, f"err_rd {int(d.err_rd.value)}, a bad beat for a lane a clock ago: {s.bad_beat}"
        s.bad_beat = False
        x = s.tiles[s.since - 2] if 2 <= s.since < NL + 2 else None                             # the lanes are read one a clock
        due = s.reg_err or (x is not None and x.bad and not s.done)
        assert int(d.err_reg.value) == due, f"err_reg {int(d.err_reg.value)} in clock {s.since}"
        s.reg_err = refused and not rst
        # what this clock's edge does
        if r:
            x = next((x for x in s.tiles if x and row == s.stat["rows"] and x.lo <= beat < x.hi), None)
            if x is None: s.stat["late_beats"] += 1
            s.stat["beats"] += 1
            if bad and x is not None and x.end == x.n and start is None and not rst and not done and not s.done:
                x.end = max(0, beat - x.addr); x.n = -1; x.dead = s.t; s.bad_beat = True; s.stat["bus_errors"] += 1
            burst[1] += 8; burst[2] -= 1
            if burst[2] == 0: s.bus.pop(0)
        if now and s.offer is None: s.offer_row = s.stat["rows"]
        if now and ar: s.bus.append([s.offer_row, now[0], now[1] + 1, s.t + lat])
        s.offer = now if now and not ar else None
        s.since += 1
        if start is not None:
            s.stat["starts_owed"] += under > 0
            s.stat["rows"] += 1; s.tiles = start; s.done = s.free = False; s.since = 1; s.hold = [None] * NL
            s.stat["refused"] += sum(x is not None and x.bad for x in start)
            for x in s.bus: x[0] = -1                                                           # an old row's, whatever its address
            s.offer_row = -1
        if done:
            s.done = True
            s.hold = [None] * NL
            for x in s.tiles:
                if x: x.take += 1000                                                            # the arithmetic decoder goes on asking
        if s.done and not owed and start is None and not done and not s.free: s.free = True; s.stat["junked"] += 1
        if rst:
            s.bus, s.offer, s.tiles, s.hold, s.done, s.free = [], None, [None] * NL, [None] * NL, True, True; s.stat["resets"] += 1
        s.t += 1
        await RisingEdge(d.clk); await Timer(1, "ns")


@cocotb.test()
async def rows(dut):
    s = Bench(dut, int(os.environ.get("TF_SEED", "1")))
    rng = s.rng
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await RisingEdge(dut.clk); await Timer(1, "ns")
    await s.clock(rst=True); await s.clock(rst=True)
    n = int(os.environ.get("TF_ROWS", "300"))
    while s.stat["rows"] < n:
        s.mem = rng.choice(MEMS); s.p_bad = rng.choice([0, 0, 0, 0.02, 0.3])
        s.p_take = [rng.choice([1, 0.3, 0.07, rng.uniform(0.05, 1)]) for _ in range(NL)]
        fill = rng.random() < 0.1
        if fill: s.p_take = [0] * NL; s.p_bad = 0; s.mem = MEMS[rng.choice([0, 2])]
        row = s.place(fill, corner := not fill and rng.random() < 0.8)
        if s.done: s.window(row); await s.load(row)
        else:                                                                                   # a start in the middle of a row: no register could be written
            for x in row:
                if x: x.lack, x.bad, x.hi, x.next, x.end = 3, True, x.lo, x.lo, 0
        await s.clock(start=row)
        if corner:                                                                              # a short row, often over before the last lane is looked at
            s.stat["rows"] -= 1; s.stat["corners"] += 1
            for _ in range(rng.choice([rng.randrange(NL + 2), rng.randrange(NL + 2, 60)])): await s.clock()
            r = rng.random()
            if r < 0.9: await s.clock(done=True)
            elif r < 0.95: await s.clock(rst=True)
            continue
        cut = rng.randrange(400) if rng.random() < 0.15 else None                              # a reset, or a start, in the middle of it
        t0 = s.t
        if fill:
            for _ in range(700): await s.clock()
            for l, x in enumerate(s.tiles):
                if x and LOOK: assert x.next == x.hi or (x.next - x.lo) >> 3 > BUFW - 8, f"lane {l}: {(x.next - x.lo) >> 3} of {BUFW} words asked for"
                if x: s.stat["filled"] += x.next < x.hi
            s.p_take = [1] * NL
        def ready(x): return x is None or x.got >= x.take or (x.got == x.end and x.eos)
        while True:
            for l, x in enumerate(s.tiles):
                if x: x.eos = False
            await s.clock()
            e = int(dut.in_eos.value)
            for l, x in enumerate(s.tiles):
                if x: x.eos = bool(e >> l & 1)
            if all(ready(x) for x in s.tiles): break
            if cut is not None and s.t - t0 > cut: break
            assert s.t - t0 < 200000, f"stuck: {[(x.got, x.end, x.take) for x in s.tiles if x]}"
        if cut is not None and s.t - t0 > cut:
            if rng.random() < 0.5: await s.clock(rst=True)
            continue
        await s.clock(); await s.clock()
        await s.clock(done=True)
        for _ in range(rng.choice([0, 0, 3, 50, 1000])):
            await s.clock()
            if s.free and rng.random() < 0.1: break
    st = s.stat
    assert all(st[k] > n // 50 for k in ("refused", "outside", "writes_refused", "bus_errors", "late_beats", "starts_owed", "resets", "junked", "filled")), st
    ok(dut, st)


COUNTS = {}


def ok(dut, n):
    """tb/features.py --ok reads the log's last OK line: it has the counts of the tests before it too."""
    COUNTS.update(n); dut._log.info(f"OK: {COUNTS}")


async def begin(dut):
    s = Bench(dut, 1); s.p_take = [0] * NL; s.mem = MEMS[0]
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.rst.value = 1; dut.start.value = dut.row_done.value = dut.w_en.value = dut.rvalid.value = 0      # the test before may have left a row running
    for _ in range(3): await RisingEdge(dut.clk)
    await Timer(1, "ns"); await s.clock(rst=True)
    return s


async def run(s, limit=20000):
    """To the last byte of every tile of the row."""
    t0 = s.t
    while any(x and x.got < x.end for x in s.tiles):
        await s.clock()
        assert s.t - t0 < limit, "stuck"


@cocotb.test(skip="TF_TRACE" in os.environ)
async def corners(dut):
    s = await begin(dut); n = dict(powers=0, emptied=0, alone=0, dead=0, queue=0)
    for k in range(3, 26):                                                                      # a length of one bit: not taken for none before its first read
        row = [Tile((l + 1) << 27, 1 << k, 0) for l in range(NL)]
        await s.load(row); await s.clock(start=row)
        for _ in range(4 * NL + 8): await s.clock()
        await s.clock(done=True); n["powers"] += 1
    for l in range(NL):                                                                         # written in the clock of a row_done: gone
        for w in range(3):
            x = Tile((l + 1) << 20, 40, 0); v = [x.addr & 0xFFFFFFFF, x.addr >> 32, x.n]
            await s.clock(done=True, wr=(l, w, v[w]))
            for q in range(3):
                if q != w: await s.clock(wr=(l, q, v[q]))
            x = Tile(x.addr, x.n, 0, w); row = [x if j == l else None for j in range(NL)]
            await s.clock(start=row)
            for _ in range(NL + 6): await s.clock()
            await s.clock(done=True); n["emptied"] += 1
    s.p_take = [1] * NL; gaps = set()
    for l in range(NL):                                                                         # alone, taken at once: 8 bytes in 9 clocks
        x = Tile((l + 1) << 20, 200, 1000); row = [x if j == l else None for j in range(NL)]
        await s.load(row); await s.clock(start=row)
        while x.got == 0: await s.clock()
        t0 = s.t; await run(s); gaps.add(s.t - t0 - 199)
        await s.clock(); await s.clock(done=True); n["alone"] += 1
    assert gaps == {24 * GAP}, f"clocks lost between the 25 words of a tile, by lane: {gaps}"
    for l in range(NL):                                                                         # its first beat is an error: no second line
        row = [Tile((l + 1) << 20, 16 * BUFW, 1000) if j == l else None for j in range(NL)]
        await s.load(row); s.p_bad = 1; await s.clock(start=row)
        for _ in range(3 * BUFW + 2 * NL + 20): await s.clock()
        s.p_bad = 0; await s.clock(done=True); n["dead"] += 1
    s.p_take = [0] * NL; s.mem = (1, 1, 3000)                                                   # nothing answered, all asked for
    row = [Tile((l + 1) << 20, 16 * BUFW, 0) for l in range(NL)]
    await s.load(row); await s.clock(start=row)
    for _ in range(4 * NL * BUFW // 8 + 2 * NL): await s.clock()
    assert len(s.bus) == NL * BUFW // 8, f"{len(s.bus)} bursts under way"
    await s.clock(done=True); s.mem = MEMS[0]; s.p_take = [1] * NL
    row = [Tile(((l + 1) << 20) + 4096, 300, 1000) for l in range(NL)]
    await s.load(row); await s.clock(start=row); await run(s); await s.clock(done=True); n["queue"] += 1
    ok(dut, n)


@cocotb.test(skip="TF_TRACE" in os.environ)
async def window(dut):
    s = await begin(dut); n = dict(edges=0, edges_refused=0); s.p_take = [1] * NL
    for l in range(NL):
        for lo, hi in ((0x12345, 0x12347), (1 << 27, 1 << 27), (0, 0), ((1 << 28) - 1, (1 << 28) - 1), (0x12347, 0x12345)):
            a, b = lo << 12, hi + 1 << 12
            for at, num in ((a, 9), (a - 1, 9), (a - 9, 9), (a - 1, 1), (a, 1), (b - 9, 9), (b - 8, 9), (b - 1, 1), (b, 1), (a, b - a), (a, b - a + 1), (b + 5, 0), (a - 5, 0)):
                if at < 0 or num < 0 or at >= TOP: continue
                x = Tile(at, num, 1 << 20); s.win = (lo, hi)
                if not x.bad and x.outside(s.win): x.bad, x.hi, x.next, x.end = True, x.lo, x.lo, 0
                row = [x if j == l else None for j in range(NL)]
                await s.load(row); await s.clock(start=row)
                for _ in range(NL + 6): await s.clock()
                await run(s, 40000); await s.clock(); await s.clock(done=True); n["edges"] += 1; n["edges_refused"] += x.bad
    s.win = None
    ok(dut, n)


@cocotb.test(skip=os.environ.get("TF_LONG") != "1")
async def long_tile(dut):
    s = await begin(dut); s.p_take = [1] * NL
    row = [Tile(((l + 1) << 24) + 5 * l, (1 << 17) + s.rng.randrange(70000), 1 << 20) for l in range(NL)]
    await s.load(row); await s.clock(start=row); await run(s, 400000)
    for _ in range(3): await s.clock()
    assert all(x.next == x.hi for x in s.tiles)
    await s.clock(done=True)
    ok(dut, dict(long_bytes=sum(x.n for x in row)))


@cocotb.test(skip="TF_TRACE" not in os.environ)
async def trace(dut):
    """TF_TRACE=<byte trace of tb/byte_probe.sv>,<bytes>: its first tile's bytes, each wanted at its clock or as late as the ones before
    it were, from a memory of TF_LAT clocks: the clocks lost, against tools/tile_bytes.py rtl's sum for the same."""
    import sys
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tools"))
    import tile_bytes
    f, n = os.environ["TF_TRACE"].split(",")
    t, lat, wb = tile_bytes.tiles(f)[0][:int(n)], int(os.environ.get("TF_LAT", "1000")), int(os.environ.get("TF_WORD", "8"))
    s = Bench(dut, 1); s.p_take = [0] * NL; s.mem = (1, 1, lat)
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await RisingEdge(dut.clk); await Timer(1, "ns")
    for _ in range(2): await s.clock(rst=True)
    x = Tile(1 << 20, len(t), len(t)); row = [x] + [None] * (NL - 1)
    await s.load(row); await s.clock(start=row)
    t0 = s.t; late = first = 0
    while x.got < x.n:
        i = x.got; s.p_take[0] = 1 if s.t - t0 >= t[i] + late else 0
        at = s.t - t0
        await s.clock()
        if x.got > i and at > t[i] + late:
            late = at - t[i]
            if i == 0: first = late
    want = tile_bytes.replay_rtl(t, lat, 8 * BUFW, wb)
    dut._log.info(f"OK: {{'trace_bytes': {x.n}, 'latency': {lat}, 'first': {first}, 'lost': {late - first}, 'model_first': {want[0]}, 'model_lost': {want[1]}}}")
    assert abs(late - first - want[1]) <= 20 + 0.02 * want[1], "the model of tools/tile_bytes.py is not this block"
