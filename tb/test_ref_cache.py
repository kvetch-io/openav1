"""ref_cache (K60-281) between a random reference fetch and a random memory, RC_EPOCHS epochs (default 60).

The memory's words change only where the decoder allows it: at a clear with nothing on its way, and at a reset, which may come at any clock.
Every handshake stalls at random, and what a channel shows without its valid is noise. Checked in every clock: the beats come in the order asked,
with the right data and last; until something fails the misses are exactly those of a model of the organisation (folded index, tree pseudo
LRU); an address on offer to the memory stands until it is taken. A third of the epochs has failed beats inside bursts (random data with
rresp 1, 2 or 3): the beat is handed on with its rresp, a hit behind it answers SLVERR, and a line asked for after it is read from memory again,
the failed one and all others, until the next clear. Each clear and reset picks one of the two indexes (fold), which is noise between them. The addresses are blocks of a few pictures, some again from the epoch before (a line kept through
a clear or a reset would hit), and lines that share a set and differ in one bit of the tag. With nothing in the way a line leaves every clock, hits
and misses alike up to a latency of 50; at 300 the queue fills up. Bursts of up to 256 lines."""
import collections
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer

MASK = (1 << 34) - 1


class Model:
    def __init__(self, kb, ways):
        self.ways, self.sb = ways, (kb * 16 // ways).bit_length() - 1
        self.pl = [[0] * ways for _ in range(1 << self.sb)]
        self.clear(0)

    def clear(self, mode):
        self.mode = mode                                     # which of the two indexes holds until the next clear
        self.t = [[None] * self.ways for _ in range(1 << self.sb)]

    def set_of(self, a):
        shifts = (5, 2 * self.sb, 3 * self.sb, 4 * self.sb) if self.mode else (14, 14 + self.sb, 14 + 2 * self.sb)
        x = a
        for n in shifts:
            x ^= a >> n
        return x & (1 << self.sb) - 1

    def twin(self, a, k):
        """The line of a's set whose tag differs in bit k."""
        b = a ^ 1 << self.sb + k
        b = b >> self.sb << self.sb
        t = low = self.set_of(a) ^ self.set_of(b)            # what the low bits must bring to the set: themselves, and folded their own upper ones
        while self.mode and low ^ low >> 5 != t:
            low = t ^ low >> 5
        return b | low

    def look(self, a):
        s = self.set_of(a)
        t, p = self.t[s], self.pl[s]
        hit = a in t
        if hit:
            w = t.index(a)
        elif None in t:
            w = t.index(None)
        else:
            n = 1
            while n < self.ways:
                n = 2 * n + p[n]
            w = n - self.ways
        t[w] = a
        n = w + self.ways
        while n > 1:
            p[n >> 1] = 1 - (n & 1)
            n >>= 1
        return hit


EARLY = os.environ.get("RC_EARLY") == "1"                    # planted (tools/check_faults.sh): a frame starts with reads on their way; the cache's own check must stop it


@cocotb.test()
async def fuzz(dut):
    rng = random.Random(int(os.environ.get("RC_SEED", "1")))
    kb, ways = int(os.environ.get("RC_KB") or 16), int(os.environ.get("RC_WAYS") or 4)
    epochs = int(os.environ.get("RC_EPOCHS", "60"))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    m = Model(kb, ways)
    ver, seen_ver = 0, {}
    noise = [rng.getrandbits(512) for _ in range(64)]

    def word(a):
        x = noise[(a ^ a >> 6 ^ ver) & 63]
        return (x ^ x << (a & 255) ^ a << 300 ^ ver << 340 ^ a * 0x9E3779B97F4A7C15) & (1 << 512) - 1

    for s in ("clear", "s_arvalid", "m_arready", "m_rvalid", "m_rresp", "s_araddr", "s_arlen", "m_rdata"):
        getattr(dut, s).value = 0
    dut.rst.value = 1
    for _ in range(3):
        dut.fold.value = 0
        await RisingEdge(dut.clk)
    await Timer(1, "ns")
    dut.rst.value = 0
    c = collections.Counter()
    old = []
    for ep in range(epochs):
        kind = ("plain", "reset", "error")[ep % 3]
        fast = ep % 12 == 0                                  # nothing stalls
        deep = {3: 50, 6: 300}.get(ep % 12)                  # nor here: misses only, the memory answers after so many clocks
        # ---- the bursts
        bases = [rng.getrandbits(34) for _ in range(3)]
        stride = rng.choice([77, 77, 41, 49, 101, 64, 8])
        reqs = old[-40:]                                     # first the last lines before the clear or the reset
        size = 1200 if fast else rng.choice([60, 500, 1100])
        while len(reqs) < size:
            if old and rng.random() < 0.3:
                k = rng.randrange(len(old))
                reqs += old[k:k + rng.randrange(1, 60)]
            elif rng.random() < 0.25:
                a = rng.choice(reqs)[0] if reqs else bases[0]
                for _ in range(rng.randrange(1, 7)):
                    reqs += [(m.twin(a, rng.randrange(34 - m.sb)), 1), (a, 1)]
            else:
                b, y, x, n = rng.choice(bases), rng.randrange(60), rng.randrange(6), rng.randrange(1, 5)
                top = rng.choice([0, 0, 0, 5])               # rows above the picture are its first row again
                reqs += [((b + max(0, y + k - top) * stride + x) & MASK, n) for k in range(rng.choice([4, 11, 23, 71]))]
        if kind != "reset":                                  # a long burst too, early enough to come before most failed beats
            reqs.insert(rng.randrange(30), (bases[0], (256, 40, 16, 200)[ep // 3 % 4]))
            reqs[5:5] = [(bases[0] + 64 * k, n) for k, n in enumerate(rng.sample(range(5, 17), 4))]      # any length reference fetch sends (up to 16)
        if fast:                                             # a block again and again: all hits but its first round
            reqs = [(bases[0] + k * 77 & MASK, 2) for k in range(40)] * 15
        if kind == "error":                                  # hits right behind the beat that may fail
            reqs = [q for q in reqs for _ in range(rng.choice([1, 1, 2]))]
        if deep:
            reqs = [(bases[0] + k * 4 & MASK, 4) for k in range(300)]
        want = [((a + i) & MASK, i == n - 1) for a, n in reqs for i in range(n)]
        quits = rng.randrange(len(want)) if kind == "reset" else None          # a reset once so many beats are out
        p_err = rng.choice([0.002, 0.05]) if kind == "error" else 0
        P = [1] * 4 if fast or deep else [rng.choice([1, .9, .5, .1]) for _ in range(4)]
        lat = [2] if fast else [deep] if deep else rng.choice([[1], [3, 30, 100], [40]])
        # ---- the clocks
        ar, taken = collections.deque(reqs), []              # taken: the clock the cache took each line's burst
        mem, look = collections.deque(), 0                   # look: lines the model has looked up
        misses = collections.deque()                         # lines the memory was asked for
        exp = collections.deque()                            # the model's misses not asked for yet
        out, offer, beat, first, last_out = 0, None, None, None, 0
        failed = None                                        # the clock of the epoch's first failed beat
        deliver = None                                       # the beat taken in the clock before: (line, data, rresp), or None
        cyc = idle = most = 0
        s_off = None
        while out < len(want) and not (quits is not None and out >= quits):
            if s_off is None and ar and rng.random() < P[0]:
                s_off = ar.popleft()
            dut.s_arvalid.value = s_off is not None
            dut.s_araddr.value = (s_off[0] if s_off else rng.getrandbits(34)) << 6
            dut.s_arlen.value = s_off[1] - 1 if s_off else rng.getrandbits(8)
            ardy = rng.random() < P[1]
            dut.m_arready.value = ardy
            dut.fold.value = rng.getrandbits(1)
            if beat is None and mem and mem[0][0] <= cyc and rng.random() < P[2]:
                a = mem.popleft()[1]
                bad = rng.random() < p_err
                beat = (a, noise[rng.randrange(64)] ^ rng.getrandbits(64) if bad else word(a), rng.choice([1, 2, 2, 3]) if bad else 0)
            dut.m_rvalid.value = beat is not None
            dut.m_rdata.value = beat[1] if beat else noise[cyc & 63]
            dut.m_rresp.value = beat[2] if beat else cyc >> 1 & 3
            await ReadOnly()
            # delivery
            if int(dut.s_rvalid.value):
                a, last = want[out]
                d, resp = int(dut.s_rdata.value), int(dut.s_rresp.value)
                if deliver:
                    assert deliver[0] == a, f"epoch {ep}, beat {out}: the memory's beat for {deliver[0]:x} where line {a:x} is due"
                    assert (d, resp) == deliver[1:], f"epoch {ep}, beat {out}: a missed line's beat handed on wrong"
                    c["misses"] += 1
                else:
                    assert failed is None or taken[out] <= failed + 1, f"epoch {ep}, beat {out}: line {a:x}, asked for after a failed beat, was not read again"
                    assert resp == (0 if failed is None else 2), f"epoch {ep}, beat {out}: a hit with rresp {resp}"
                    if resp == 0:
                        assert d == word(a), f"epoch {ep}, beat {out}: a hit on {a:x} with wrong data"
                        c["hits"] += 1
                    else:
                        c["hits refused"] += 1
                assert int(dut.s_rlast.value) == last, f"epoch {ep}, beat {out}: rlast"
                out += 1; idle = 0; last_out = cyc
                first = cyc if first is None else first
            else:
                assert deliver is None, "a beat of the memory was not handed on"
                idle += 1
                assert idle < 6000, f"epoch {ep}: nothing for 6000 clocks, {out} of {len(want)} beats out"
            # the memory's channels
            now = int(dut.m_araddr.value) if int(dut.m_arvalid.value) else None
            assert offer is None or now == offer, "an address on offer changed"
            if now is not None:
                assert now & 63 == 0 and int(dut.m_arlen.value) == 0
                if ardy:
                    if failed is None:
                        assert exp and exp[0] == now >> 6, f"epoch {ep}: asked for {now >> 6:x}, the model's next miss is {exp[0] if exp else 0:x}"
                        exp.popleft()
                    mem.append((cyc + rng.choice(lat), now >> 6)); c["asked"] += 1
            offer = now if now is not None and not ardy else None
            most = max(most, len(mem))
            deliver = None
            if beat and int(dut.m_rready.value):
                deliver = beat
                if beat[2] and failed is None:
                    failed = cyc
                c["failed"] += beat[2] != 0
                beat = None
            elif beat:
                c["beat waits"] += 1
            if s_off and int(dut.s_arready.value):
                for i in range(s_off[1]):
                    a = (s_off[0] + i) & MASK
                    taken.append(cyc)
                    if failed is None and not m.look(a):
                        exp.append(a)
                s_off = None
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            cyc += 1
        old = reqs[:len(reqs) - len(ar)][-400:]              # asked, not only planned
        if fast:
            assert last_out - first < len(want) + 20, f"{len(want)} beats took {last_out - first} clocks with nothing in the way"
            c["fast"] += 1
        if deep == 50:                                       # the queue holds the misses of 50 clocks: still a line a clock
            assert last_out - first < len(want) + 20, f"{len(want)} misses took {last_out - first} clocks with a latency of 50"
        if deep == 300:
            assert most >= 60, f"only {most} lines were on their way at once"
        c["deep"] += bool(deep)
        # ---- the end: a reset in the middle of it all, or a clear with nothing on its way
        mode = rng.getrandbits(1); dut.fold.value = mode
        for s in ("s_arvalid", "m_rvalid"):
            getattr(dut, s).value = 0
        if quits is not None:
            c["resets"] += 1; c["reset with reads out"] += bool(mem or beat)
            end = dut.clear if EARLY and (mem or beat) else dut.rst
            end.value = 1
            for _ in range(rng.randrange(1, 4)):
                await RisingEdge(dut.clk)
            await Timer(1, "ns")
            end.value = 0
        else:
            assert not mem and beat is None and s_off is None
            if failed is None:
                assert not exp, "a miss was not asked for"
            for _ in range(rng.randrange(1, 4)):
                await RisingEdge(dut.clk)
            await Timer(1, "ns")
            await ReadOnly()
            assert not int(dut.s_rvalid.value) and not int(dut.m_arvalid.value) and int(dut.s_arready.value)
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            dut.clear.value = 1
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            dut.clear.value = 0
            c["clears"] += 1
        dut.fold.value = 1 - mode
        ver += 1
        m.clear(mode); c["folded"] += mode
    assert min(c[k] for k in ("hits", "misses", "hits refused", "failed", "beat waits", "reset with reads out", "clears", "fast", "deep", "folded")) > 0, c
    dut._log.info("OK: {ref_cache: %d KB, %d ways, %s}" % (kb, ways, ", ".join(f"{v} {k}" for k, v in c.items())))
