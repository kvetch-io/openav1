"""pic_flush between a picture memory and an AXI write slave (K60-263): every byte of random pictures against a packing written from
docs/packed-ref.md; widths, heights, formats, plane counts and bases near 4 KB pages; memories that take addresses and beats late and answer
late; the picture memory refusing reads; writes answered with an error; soft resets at any clock. PF_N pictures, PF_RESETS resets.
On the bus an offer stands still until taken; a burst keeps to its 4 KB page and gets the beats it was promised, `last` on the last.
The reads are compared too, one by one, with an order written from the rule.
PF_STRIP=N (K60-266): the picture leaves by bands of the filter chain, in strips of N luma columns (half of it in a last band of more than 128
lines), each a token. A strip has the beats that lie whole left of its right edge, the last one all: nothing is read right of a strip's edge.
The bench keeps the slots' books by itself: slot and line of every read, no read of a slot given back, all given back in the end.
A `flat` picture (block copy, step E) has the superblock rows themselves as its bands, and every band answers one row; strip_done comes once a
strip, when all beats of the strips so far are answered.
PF_RATE=<width>: no checks of content; clocks of a 64-line row of that width in every memory of RATES (one line each)."""
import os
import random
import cocotb
from px import PMASK, PW
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer

E = os.environ
RLAT, OUTN = int(E.get("PF_RLAT", "2")), 1 << int(E.get("PF_OUTA", "4"))
STRIP = int(E.get("PF_STRIP", "0"))
NS = int(E.get("PF_NS", "11"))
# P(awready), P(wready), clocks to an answer (from, to), a stop of all of it every .. clocks for .. clocks. SHY: ready comes only once valid is up
FAST = (1.0, 1.0, 1, 3, 0, 0)
SPEEDS = [FAST, (0.7, 0.12, 1, 20, 0, 0), (0.9, 0.8, 30, 90, 0, 0), (0.05, 0.9, 5, 10, 0, 0), (1.0, 1.0, 200, 200, 0, 0), (0.5, 0.5, 1, 300, 400, 60)]
SHY = (0.8, 0.8, 2, 9, 0, 0); SPEEDS.append(SHY)
# WAIT: an address is taken only once its data is offered; FIRST: only once the burst's last beat is taken. A master may not wait for AWREADY with its data
WAIT = (0.8, 0.5, 1, 9, 0, 0); FIRST = (0.9, 0.7, 2, 9, 0, 0); SPEEDS += [WAIT, FIRST]
if E.get("PF_ONLY"): SPEEDS = [dict(wait=WAIT, first=FIRST)[E["PF_ONLY"]]]


def sample(p, y, x):
    return ((x * 0x9E37 + y * 0x79B9 + p * 0x1F123) * 0x5851F42D >> 11) & PMASK


class Bench:
    def __init__(s, dut, seed):
        s.dut, s.rng = dut, random.Random(seed)
        s.speed, s.p_rd, s.n = FAST, 1.0, 0
        s.pipe, s.aws, s.beat, s.answers, s.mem, s.log = [None] * RLAT, [], 0, [], {}, []; s.ws = []; s.ahead = 0   # beats taken, not yet matched with their address
        s.held_aw = s.held_w = s.held_rd = None
        s.n_w = s.n_aw = s.done = s.most = s.deep = s.p_err = s.errs = s.late = 0
        s.flat = False; s.sdone = s.b_ans = 0; s.check = True; s.order = None; s.edges = 0; s.row = None; s.quiet = None

    async def start(s):
        d = s.dut
        for n in ("aresetn quit frame_start row_final en sb128 flat fmt16 pk10 plane_n base stride width height rd_rdy rd_data awready wready bvalid berr").split():
            getattr(d, n).value = 0
        cocotb.start_soon(Clock(d.clk, 10, unit="ns").start())
        for _ in range(3): await RisingEdge(d.clk)
        await Timer(1, "ns"); d.aresetn.value = 1
        cocotb.start_soon(s.run())

    async def run(s):
        d, rng = s.dut, s.rng
        while True:
            await RisingEdge(d.clk); await Timer(1, "ns")
            s.n += 1
            pa, pw, b0, b1, every, length = s.speed
            stopped = every and s.n % every < length
            ar, wr = not stopped and rng.random() < pa, not stopped and rng.random() < pw
            if s.speed is SHY: ar, wr = ar and s.held_aw is not None, wr and s.held_w is not None
            if s.speed is WAIT: ar = ar and s.held_aw is not None and (s.held_w is not None or bool(s.ws))
            if s.speed is FIRST: whole = any(x[2] for x in s.ws); ar, wr = ar and whole, wr and not whole
            b = bool(s.answers) and s.answers[0][0] <= s.n and not stopped
            bad = b and s.answers[0][1]
            rr = rng.random() < s.p_rd
            d.awready.value = ar; d.wready.value = wr; d.bvalid.value = b; d.berr.value = bad; d.rd_rdy.value = rr
            q = s.pipe.pop(0)
            if q is None: d.rd_data.value = rng.getrandbits(8 * PW)
            else:
                p, y, x = q; v = s.line(p, y)
                d.rd_data.value = (v >> PW * x) & (1 << 8 * PW) - 1
            await ReadOnly()
            s.done += int(d.done.value)
            if int(d.strip_done.value):
                s.sdone += 1; assert STRIP, "strip_done without strips"
                if s.quiet is None:
                    assert s.sdone <= len(s.beats) and s.b_ans >= sum(s.beats[:s.sdone]), f"strip {s.sdone} said to be in DRAM with {s.b_ans} beats answered of {sum(s.beats[:s.sdone])}"
                    if s.flat: assert int(d.done.value) == (s.sdone in s.ends), f"strip {s.sdone}: done {int(d.done.value)}, rows end with the strips {s.ends}"
            rd = (int(d.rd_plane.value), int(d.rd_y.value), int(d.rd_x.value)) if int(d.rd_re.value) else None
            assert s.held_rd is None or rd == s.held_rd or s.quiet is not None, f"the read {s.held_rd} became {rd} before it was taken"   # (a soft reset withdraws it)
            s.held_rd = rd if rd and not rr else None
            s.freed += int(d.free.value) if s.quiet is None else 0
            if rd and rr:
                x = int(d.rd_x.value); assert x % 8 == 0
                if STRIP and s.quiet is None:
                    rd += (int(d.rd_slot.value), int(d.rd_line.value))
                if s.order is not None:
                    want = next(s.order, None)
                    if STRIP and want: *want, a = want; want = tuple(want) if s.quiet is None else tuple(want[:3]); assert a >= s.freed, f"read {rd} from slot {a} (in all), {s.freed} are given back"
                    assert rd == want, f"{s.w, s.h, s.sb, s.fmt} read (plane, line, sample{', slot, line' if STRIP else ''}) {rd}, {want} was next"
                s.pipe.append((int(d.rd_plane.value), int(d.rd_y.value), x))
            else: s.pipe.append(None)
            aw = (int(d.awaddr.value), int(d.awlen.value)) if int(d.awvalid.value) else None
            assert s.held_aw is None or aw == s.held_aw, f"address {s.held_aw} became {aw} before it was taken"
            s.held_aw = aw if aw and not ar else None
            if aw and ar:
                assert (aw[0] & 0xFFF) + 64 * (aw[1] + 1) <= 0x1000 and aw[0] % 64 == 0, f"burst {aw} leaves its page"
                s.aws.append(aw); s.n_aw += 1
                s.deep = max(s.deep, len(s.aws))
                s.most = max(s.most, len(s.aws) + len(s.answers)); assert len(s.aws) + len(s.answers) <= OUTN
            w = None
            if int(d.wvalid.value):
                w = (int(d.wdata.value) if s.check else 0, int(d.wstrb.value), int(d.wlast.value))
            assert s.held_w is None or w == s.held_w, "a beat changed before it was taken"
            s.held_w = w if w and not wr else None
            if w and wr:
                assert sum(x[2] for x in s.ws) < len(s.aws) + (s.held_aw is not None), "a beat of a burst whose address is not even on offer"
                s.ws.append(w); s.n_w += 1; s.ahead += not s.aws
                if s.check and w[1] and s.quiet is not None and s.n > s.quiet: s.late += 1
            while s.aws and s.ws:
                w = s.ws.pop(0); a, n = s.aws[0]
                assert w[2] == (s.beat == n), f"wlast {w[2]} on beat {s.beat} of {n + 1}"
                if s.check and w[1]:
                    raw = w[0].to_bytes(64, "little"); a += 64 * s.beat
                    for i in range(64):
                        if w[1] >> i & 1:
                            assert a + i not in s.mem, f"byte {a + i:x} written twice"
                            s.mem[a + i] = raw[i]
                s.beat += 1
                if s.beat == n + 1:
                    s.aws.pop(0); s.beat = 0
                    e = rng.random() < s.p_err; s.errs += e
                    s.answers.append((max([s.n + rng.randint(b0, b1)] + [x[0] for x in s.answers[-1:]]), e, n + 1))
            if b:
                assert int(d.bready.value), "an answer not taken"
                s.b_ans += s.answers.pop(0)[2]

    flat_as = {"0": False, "1": True}.get(os.environ.get("PF_FLAT"))      # flat or not: at random, unless PF_FLAT or a test says so
    lines = {}
    def line(s, p, y):
        k = (p, y)
        if k not in s.lines:
            if len(s.lines) > 400: s.lines.clear()
            v = 0
            for x in reversed(range(s.w[p] + 15 & ~7)): v = v << PW | sample(p, y, x)
            s.lines[k] = v
        return s.lines[k]

    async def tick(s, n=1):
        for _ in range(n): await RisingEdge(s.dut.clk)
        await Timer(2, "ns")

    async def picture(s, w, h, fmt, planes, sb, base, stride):
        d = s.dut; s.w, s.h, s.fmt, s.planes, s.sb, s.base, s.stride = w, h, fmt, planes, sb, base, stride
        s.lines.clear(); s.mem.clear(); s.done = s.sdone = s.b_ans = 0; s.freed = 0; s.flat = bool(STRIP) and s.rng.random() < 0.4 if s.flat_as is None else s.flat_as; d.flat.value = s.flat; s.tok = s.tokens()
        flat = lambda v, n: sum(x << n * i for i, x in enumerate(v))
        d.base.value = flat(base, 40); d.stride.value = flat(stride, 32); d.width.value = flat(w, 16); d.height.value = flat(h, 16)
        d.fmt16.value = fmt != "8"; d.pk10.value = fmt == "10"; d.plane_n.value = planes - 1; d.sb128.value = sb == 128; d.en.value = 1
        s.order = s.reads() if s.check else None
        d.frame_start.value = 1; await s.tick(); d.frame_start.value = 0

    async def release(s):
        s.dut.row_final.value = 1; await s.tick(); s.dut.row_final.value = 0

    def may(s, out):
        """may one more token be given: a row while fewer than 8 wait; a strip when its slots are free"""
        return out < len(s.tok) and s.tok[out] - s.freed <= NS if STRIP else out - s.done < 8

    async def rows(s, n, gaps):
        """n superblock rows, all of the picture with strips"""
        out = 0; tokens = len(s.tok) if STRIP else n; w0 = s.n_w
        while s.done < n or int(s.dut.pending.value) or out < tokens:
            if out < tokens and s.may(out) and s.rng.random() < gaps: await s.release(); out += 1
            else: await s.tick()
            if STRIP: assert int(s.dut.pending.value) or s.n_w - w0 == sum(s.beats[:out]), f"idle after {s.n_w - w0} beats, {out} strips have {sum(s.beats[:out])}"
            else: assert int(s.dut.pending.value) == (out > s.done), f"pending {int(s.dut.pending.value)}, {out} rows released, {s.done} done"
            assert int(s.dut.busy.value) or not (s.aws or s.answers or s.ws), "not busy with bursts unanswered"
            t = s.n if not hasattr(s, "_t") or s._t[0] != s.done else s._t[1]; s._t = (s.done, t)
            assert s.n - t < 400000, f"stuck: {s.done} of {n} rows done, {out} released"
        if STRIP: assert s.sdone == len(s.tok), f"{s.sdone} strips answered of {len(s.tok)}"
        if STRIP: assert s.freed == s.tok[-1], f"{s.freed} slots given back of {s.tok[-1]}"

    def expect(s, rows=None):
        """address -> byte of the first `rows` superblock rows"""
        out = {}
        for p in range(s.planes):
            n = min(s.h[p], (s.sb >> (p > 0)) * rows) if rows is not None else s.h[p]
            for y in range(n):
                v = [sample(p, y, x) for x in range(s.w[p])]; a = s.base[p] + y * s.stride[p]
                if s.fmt == "8": b = bytes(x & 255 for x in v)
                elif s.fmt == "16": b = b"".join(x.to_bytes(2, "little") for x in v)
                else: b = b"".join(sum((x & 1023) << 10 * i for i, x in enumerate(v[k:k + 51])).to_bytes(64, "little") for k in range(0, len(v), 51))
                out.update(enumerate(b, a))
        return out

    def bands(s):
        """for every strip: [(first beat, beat past the last, first line, line past the last) a plane], slots before its band, slots a unit, its
        first unit and the units it frees, whether samples of the strip before are its first, the band's first line a plane"""
        a = {"8": 64, "16": 32, "10": 51}[s.fmt]; slots = 0; H = s.h[0]; nb = -(-H // s.sb); units = -(-s.w[0] // 128)
        for r in range(nb):
            if not STRIP: yield [(0, -(-s.w[p] // a), (s.sb >> (p > 0)) * r, min((s.sb >> (p > 0)) * (r + 1), s.h[p])) for p in range(s.planes)], 0, 1, 0, 0, False, [0] * 3; continue
            y0 = [(s.sb >> (p > 0)) * r - (0 if s.flat else 15 if p else 19) if r else 0 for p in range(3)]
            y1 = [s.h[p] if r == nb - 1 else (s.sb >> (p > 0)) * (r + 1) - (0 if s.flat else 15 if p else 19) for p in range(3)]
            two = 1 + (not s.flat and r > 0 and r == nb - 1 and H - s.sb * r > 96); step = max(STRIP // two, 128); n = -(-s.w[0] // step)
            for k in range(n):
                cut = [((k * step >> (p > 0)) // a, -(-s.w[p] // a) if k == n - 1 else ((k + 1) * step >> (p > 0)) // a, y0[p], y1[p]) for p in range(s.planes)]
                end = units if k == n - 1 else (k + 1) * step // 128 - (s.fmt == "10")          # packed: the last unit goes with the next strip
                yield cut, slots, two, k * step // 128, end * two, k > 0 and s.fmt == "10", y0
            slots += units * two

    def tokens(s):
        """slots given out up to and with each strip; and s.beats, its beats"""
        out = []; units = -(-s.w[0] // 128); s.beats = []; s.ends = set()
        for cut, slots, two, u, _, _, _ in s.bands():
            s.beats.append(sum((b1 - b0) * (y1 - y0) for b0, b1, y0, y1 in cut))
            out.append(slots + min(units, u + max(STRIP // two, 128) // 128) * two)
            if u + max(STRIP // two, 128) // 128 >= units: s.ends.add(len(out))
        return out

    def reads(s):
        """every read of the picture in its order: rows (bands), strips, planes, lines, pairs"""
        a = {"8": 64, "16": 32, "10": 51}[s.fmt]
        for cut, slots, two, _, _, carry, top in s.bands():
            s.edges += carry
            for p, (b0, b1, y0, y1) in enumerate(cut):
                for y in range(y0, y1):
                    for x in range(b0 * a & ~7, min(b1 * a, s.w[p]), 8):
                        l = y - top[p]; at = slots + x // (128 >> (p > 0)) * two + l // (128 >> (p > 0))
                        yield (p, y, x, at % NS, l % (128 >> (p > 0)), at) if STRIP else (p, y, x)

    def bursts(s):
        """as few as can be: the beats of a strip's line, cut at the 4 KB pages"""
        n = 0
        for cut, *_ in s.bands():
            for p, (b0, b1, y0, y1) in enumerate(cut):
                for y in range(y0, y1):
                    a = s.base[p] + y * s.stride[p]; n += (a + 64 * b1 - 1 >> 12) - (a + 64 * b0 >> 12) + 1
        return n

    def compare(s, want, what):
        if s.mem != want:
            miss = [a for a in want if a not in s.mem]; more = [a for a in s.mem if a not in want]; diff = [a for a in want if a in s.mem and s.mem[a] != want[a]]
            raise AssertionError(f"{what}: {len(miss)} bytes missing, {len(more)} elsewhere, {len(diff)} wrong; first {[hex(x[0]) for x in (miss, more, diff) if x]}")

    def shape(s, k, fmts, size=None):
        r = s.rng; fmt = fmts[k % len(fmts)]; planes = 1 if r.random() < 0.15 else 3; sb = 128 if int(E.get("PF_SB128", "0")) and r.random() < 0.5 else 64
        W = r.choice([r.randint(1, 40), r.randint(1, 420), 51 * r.randint(1, 8) + r.randint(-2, 2), 64 * r.randint(1, 6) + r.randint(-1, 1)]); H = r.choice([r.randint(1, 8), r.randint(1, 150), r.randint(1, 150)])
        if STRIP and size is None and r.random() < 0.5: W = max(1, min(4096, STRIP * r.randint(1, 4) + r.choice([-9, -2, -1, 0, 1, 2, 3, 8, 14, 50, 51, 52, r.randint(0, STRIP)]))); H = r.randint(1, 20)
        if STRIP and size is None and W < 200 and r.random() < 0.5: H = r.randint(130, 400)         # bands in the middle; a last band of up to 147 lines
        if size == "wide": W, H = r.randint(2048, 4096), r.randint(1, 3)
        if size == "tall": W, H = r.randint(1, 16), r.randint(2049, 4096)
        ss = STRIP or r.random() < 0.85                                # 4:2:0, or three full planes with chroma's lines half as many a row
        w = [W] + [(W + 1) // 2 if ss else W] * 2; h = [H] + [(H + 1) // 2] * 2
        st = [-(-(x if fmt == "8" else 2 * x if fmt == "16" else 64 * -(-x // 51)) // 64) * 64 + 64 * r.choice([r.randint(0, 5), r.randint(0, 5), r.getrandbits(15)]) for x in w]
        far = r.sample(range(16), 3)                          # the planes far apart, every other address bit at random
        if r.random() < 0.15 and H <= 150: st = [64 * r.getrandbits(18) + x for x in st]                       # a stride may be any multiple of 64
        base = [(far[p] << 36) + 64 * r.getrandbits(29) for p in range(3)]
        return (w, h, fmt, planes, sb, base, st), -(-H // sb)


def formats(dut):
    return ["8", "16"] + (["10", "10"] if int(dut.PK10.value) else [])


@cocotb.test(skip=bool(E.get("PF_RATE")))
async def widths(dut):
    """every length of a line's last beat, in every format"""
    s = Bench(dut, 3); await s.start()
    for fmt in formats(dut)[:3]:
        for k in range(1, 65):
            w = [k, k + 64, k + 21]; base = [(p + 1 << 36) + 64 * s.rng.getrandbits(29) for p in range(3)]
            await s.picture(w, [2, 1, 1], fmt, 3, 64, base, [448] * 3); await s.rows(1, 1.0); await s.tick(2)
            s.compare(s.expect(), f"{fmt} bit, widths {w}")
    dut._log.info("OK: {pic_flush_widths}")


@cocotb.test(skip=bool(E.get("PF_RATE")) or not STRIP)
async def strips(dut):
    """a strip's edge inside a beat, alone: every width of a last strip and of its beats, at every edge of the widest picture, in every format"""
    s = Bench(dut, 4); await s.start(); n = 0; heads = set()
    for fmt in formats(dut)[:3]:
        ws = sorted({STRIP * k + d for k in range(1, 4096 // STRIP + 1) for d in (-2, -1, 0, 1, 2, 7, 8, 9, 16, 37, 50, 51, 52) if STRIP * k + d <= 4096}
                    | {STRIP + d for d in range(1, min(STRIP, 2 * 64) + 1)} | {3840, 1920, 1026, 514, 520})
        for w in ws:
            sb = 128 if int(dut.SB128.value) and n % 2 else 64; c = (w + 1) // 2
            st = [64 * (-(-x // (51 if fmt == "10" else 32 if fmt == "16" else 64)) + s.rng.randint(0, 3)) for x in (w, c, c)]
            await s.picture([w, c, c], [2, 1, 1], fmt, 3, sb, [(p + 1 << 36) + 64 * s.rng.getrandbits(29) for p in range(3)], st)
            await s.rows(1, 1.0); await s.tick(2); s.compare(s.expect(), f"{fmt} bit, width {w}")
            assert next(s.order, None) is None, f"{fmt} bit, width {w}: reads missing"
            if fmt == "10": heads |= {b[0] * 51 % 8 for x in s.bands() if x[5] for b in x[0]}
            n += 1
    dut._log.info(f"OK: {{pic_flush_strips: {n} pictures, {s.edges} strips of packed pictures that begin behind an edge, in place {sorted(heads)} of a pair}}")


@cocotb.test(skip=bool(E.get("PF_RATE")))
async def corners(dut):
    """what random pictures do not reach (fault run, K60-266): a last beat of its own while the beat buffer is full; addresses as far ahead of the
    beats as they may be; a soft reset between the two rows a last strip answers for; the widest picture with a last band in half strips"""
    s = Bench(dut, 5); await s.start(); pk = bool(int(dut.PK10.value)); far = lambda: [(p + 1 << 36) + 64 * s.rng.getrandbits(29) for p in range(3)]
    s.speed = (1.0, 0.08, 1, 20, 0, 0); s.flat_as = False
    for w in range(48, 58):
        await s.picture([w, w, w], [12, 6, 6], "10" if pk else "8", 3, 64, far(), [448] * 3); await s.rows(1, 1.0); await s.tick(2); s.compare(s.expect(), f"slow beats, width {w}")
    assert s.deep >= 5, f"{s.deep} addresses ahead of the beats at most: four queued and one at work are allowed"
    s.speed = FAST
    if STRIP:
        await s.picture([64, 32, 32], [80, 40, 40], "8", 3, 64, far(), [448] * 3)
        for _ in s.tok: await s.release()
        while not s.done: await s.tick()
        assert int(dut.done.value) and s.done == 1, "the last strip answers for two rows, in two clocks"
        dut.quit.value = 1; await s.tick(); assert not int(dut.done.value), "a row done in a soft reset"; dut.quit.value = 0; await s.tick(20)
        assert s.done == 1 and not int(dut.pending.value)
        if int(dut.SB128.value):
            # 97 lines are left for the last band: half strips from here on; from 110 its units need their second slot
            for fmt, w, h in zip(formats(dut)[:3], (4096, 4096, 3900), (225, 370, 250)):
                c, d = (w + 1) // 2, (h + 1) // 2
                await s.picture([w, c, c], [h, d, d], fmt, 3, 128, far(), [64 * (-(-x // (51 if fmt == "10" else 32 if fmt == "16" else 64)) + 1) for x in (w, c, c)])
                s.n_w = 0; await s.rows(-(-h // 128), 1.0); await s.tick(2); s.compare(s.expect(), f"{fmt} bit, {w}x{h}, half strips")
                assert int(dut.beats.value) == s.n_w and next(s.order, None) is None
    dut._log.info(f"OK: {{pic_flush_corners: {s.deep} addresses ahead of the beats}}")


@cocotb.test(skip=bool(E.get("PF_RATE")))
async def pictures(dut):
    s = Bench(dut, 1); await s.start(); F = formats(dut); n = int(E.get("PF_N", "300")); by = 0
    for k in range(n):
        s.speed = SPEEDS[k % len(SPEEDS)]; s.p_rd = s.rng.choice([1.0, 1.0, 0.5])
        s.p_err = 0.02 if k % 7 == 3 else 0.0; s.errs = 0
        size = {4: "wide", 7: "wide", 12: "tall"}.get(k % 20)
        if size == "tall": s.speed = FAST
        a, rows = s.shape(k, F, size); await s.picture(*a); s.n_w = s.n_aw = 0
        extra = 1 if k % 3 == 2 and not STRIP else 0                        # one row released past the picture's end: done at once, nothing written
        await s.rows(rows + extra, s.rng.choice([1.0, 0.01]))
        await s.tick(3)
        assert s.done == rows + extra and int(dut.rows.value) == rows + extra, f"{s.done} rows done, {int(dut.rows.value)} counted, of {rows + extra}"
        assert not int(dut.busy.value) and not s.aws and not s.answers
        s.compare(s.expect(), f"picture {k} {a}, memory {s.speed}"); assert next(s.order, None) is None, f"picture {k}: reads missing"
        assert int(dut.beats.value) == s.n_w, f"picture {k}: {int(dut.beats.value)} beats counted, {s.n_w} on the bus"
        assert s.n_aw == s.bursts(), f"picture {k} {a}: {s.n_aw} bursts, {s.bursts()} would do"
        assert int(dut.err.value) == (s.errs > 0), f"picture {k}: err {int(dut.err.value)} after {s.errs} bad answers"
        by += len(s.mem)
    dut._log.info(f"OK: {{pic_flush: {n} pictures, {by} bytes, at most {s.most} bursts unanswered, {s.ahead} beats taken before their address}}"); assert s.ahead


@cocotb.test(skip=bool(E.get("PF_RATE")))
async def resets(dut):
    s = Bench(dut, 2); await s.start(); F = formats(dut); n = int(E.get("PF_RESETS", "1500")); caught = late = 0
    for k in range(n):
        s.speed = SPEEDS[k % len(SPEEDS)]; s.p_rd = s.rng.choice([1.0, 0.5])
        a, rows = s.shape(k, F); a[1][0] = min(a[1][0], 70); a[1][1] = a[1][2] = (a[1][0] + 1) // 2; rows = -(-a[1][0] // a[4])
        await s.picture(*a)
        k0 = 0
        while k0 < (len(s.tok) if STRIP else rows) and s.may(k0): await s.release(); k0 += 1
        await s.tick(s.rng.choice([s.rng.randint(0, 30), s.rng.randint(0, 600)]))
        was, d0 = int(dut.pending.value), s.done
        dut.quit.value = 1; await ReadOnly()
        naw = s.n_aw - (1 if int(dut.awvalid.value) and int(dut.awready.value) else 0) + int(dut.awvalid.value); s.quiet = s.n; s.late = 0
        await s.tick(s.rng.choice([1, 1, 3, 20])); dut.quit.value = 0
        dut.width.value = s.rng.getrandbits(48); dut.stride.value = s.rng.getrandbits(96); dut.fmt16.value = s.rng.random() < 0.5   # a host that does not wait
        i = 0
        while int(dut.pending.value):
            owed = s.aws or s.answers or s.ws or s.held_aw            # an address on the channel and not taken yet is still to be served
            assert owed or i < 12, f"reset {k}: busy with nothing owed"
            i = 0 if owed else i + 1; await s.tick()
        assert not s.aws and not s.answers and not s.ws and not s.held_aw and not s.held_w, f"reset {k}: idle with bursts owed"
        assert s.n_aw <= naw, f"reset {k}: a new address after the reset"
        assert s.late <= 1, f"reset {k}: {s.late} beats with bytes after the reset"
        assert s.done - d0 <= (2 if STRIP else 1)
        caught += was; late += s.late; s.quiet = None
        want = s.expect(); assert all(want.get(x) == v for x, v in s.mem.items()), f"reset {k}: a wrong byte before it"
        if k % 2 == 0:                                        # the next picture, at once
            a, rows = s.shape(k + 1, F); a[1][0] = min(a[1][0], 70); a[1][1] = a[1][2] = (a[1][0] + 1) // 2; rows = -(-a[1][0] // a[4])
            await s.picture(*a); await s.rows(rows, 1.0); await s.tick(2); s.compare(s.expect(), f"after reset {k}")
            assert s.done == rows and not int(dut.err.value)
    assert caught > n // 3 and late and s.ahead
    dut._log.info(f"OK: {{pic_flush_resets: {n} resets, {caught} with rows in hand, {late} beats already offered}}")


@cocotb.test(skip=not E.get("PF_RATE"))
async def rate(dut):
    s = Bench(dut, 3); await s.start(); s.check = False
    s.line = lambda p, y: 0
    W = int(E["PF_RATE"]); w = [W, (W + 1) // 2, (W + 1) // 2]
    RATES = dict(ideal=FAST, answer60=(1.0, 1.0, 60, 60, 0, 0), answer200=(1.0, 1.0, 200, 200, 0, 0), answer400=(1.0, 1.0, 400, 400, 0, 0), wready50=(1.0, 0.5, 30, 60, 0, 0),
                 aw_late=(0.1, 1.0, 60, 60, 0, 0), refresh=(1.0, 1.0, 60, 60, 700, 32), stop100=(1.0, 1.0, 200, 200, 1000, 100))
    for fmt in formats(dut)[:3]:
        out = []
        for nm, sp in RATES.items():
            s.speed = sp; s.lines.clear()
            st = [64 * -(-x // 51) if fmt == "10" else -(-x * (1 if fmt == "8" else 2) // 64) * 64 for x in w]; st = [x + (64 - x) % 256 for x in st]
            await s.picture(w, [384, 192, 192], fmt, 3, 64, [0x1000_0000, 0x2000_0000, 0x3000_0000], st)
            k = 0; t = None                                   # rows 1 .. 3 (with strips: bands 2 .. 4, 64 lines each too)
            while s.done < 4:
                if k < (len(s.tok) if STRIP else 6) and s.may(k): await s.release(); k += 1
                else: await s.tick()
                if t is None and s.done == 1: t = s.n
            c = (s.n - t) / 3; out.append(f"{nm} {c:.0f} ({(c - (w[0] * 64 + 2 * w[1] * 32) / 8) / 128:+.2f})")
            while int(dut.pending.value) or k < (len(s.tok) if STRIP else 6):
                if k < (len(s.tok) if STRIP else 6) and s.may(k): await s.release(); k += 1
                else: await s.tick()
            await s.tick(3)
        dut._log.info(f"RATE {W} {fmt} buf {E.get('PF_BUFN', '2')} group {E.get('PF_GROUP', '1')} out {OUTN}: clocks a row (lost a line): " + ", ".join(out))
