"""Fuzz the msac RTL against a spec-literal Python model of AV1 section 8.2.

Random tile bytes, random (monotone) CDFs, random request kinds. Independent of dav1d; the
dav1d trace replay in test_msac.py is the real oracle, this guards refactors and corner cases
(tile exhaustion / padding, N from 2..16, saturated counters).
A second test asks as fast as the core takes (the next request waits behind the one before), watches both valids in every
clock (an equiprobable bool's range comes with its symbol, and the next request may follow at once: K60-286), lets bytes come late, and with TPE=2 (tb/runner.py) goes from one tile to the other and back with `swap`.
Env: MSAC_FUZZ_TILES (default 40), MSAC_FUZZ_SEED (default 1), MSAC_FUZZ_SYMS (second test, default 12000 symbols), TPE.
"""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer, ClockCycles

EC_PROB_SHIFT = 6
EC_MIN_PROB = 4


class SpecDecoder:
    """Straight transcription of the spec's init_symbol / read_symbol, non-inverted CDFs."""

    def __init__(self, data, disable_cdf_update):
        self.data = data
        self.bitpos = 0
        self.disable_cdf_update = disable_cdf_update
        sz = len(data)
        num_bits = min(sz * 8, 15)
        buf = self.f(num_bits)
        padded = buf << (15 - num_bits)
        self.value = ((1 << 15) - 1) ^ padded
        self.range = 1 << 15
        self.max_bits = 8 * sz - 15

    def f(self, n):
        x = 0
        for _ in range(n):
            byte = self.data[self.bitpos >> 3]
            bit = (byte >> (7 - (self.bitpos & 7))) & 1
            x = (x << 1) | bit
            self.bitpos += 1
        return x

    def read_symbol(self, cdf):
        """cdf: list of N+1 ints, cdf[N-1] == 32768, cdf[N] = counter. Modified in place."""
        N = len(cdf) - 1
        cur = self.range
        symbol = -1
        while True:
            symbol += 1
            prev = cur
            fval = (1 << 15) - cdf[symbol]
            cur = ((self.range >> 8) * (fval >> EC_PROB_SHIFT)) >> (7 - EC_PROB_SHIFT)
            cur += EC_MIN_PROB * (N - symbol - 1)
            if not (self.value < cur):
                break
        self.range = prev - cur
        self.value -= cur
        bits = 15 - (self.range.bit_length() - 1)
        self.range <<= bits
        num_bits = min(bits, max(0, self.max_bits))
        new_data = self.f(num_bits)
        padded = new_data << (bits - num_bits)
        self.value = padded ^ (((self.value + 1) << bits) - 1)
        self.max_bits -= bits
        if not self.disable_cdf_update:
            rate = 3 + (cdf[N] > 15) + (cdf[N] > 31) + min(N.bit_length() - 1, 2)
            tmp = 0
            for i in range(N - 1):
                tmp = (1 << 15) if i == symbol else tmp
                if tmp < cdf[i]:
                    cdf[i] -= (cdf[i] - tmp) >> rate
                else:
                    cdf[i] += (tmp - cdf[i]) >> rate
            cdf[N] += 1 if cdf[N] < 32 else 0
        return symbol


def random_cdf(rng, N):
    """Random strictly-increasing CDF with N symbols; returns [cdf0..cdfN-1=32768, count]."""
    cuts = sorted(rng.sample(range(1, 32768), N - 1))
    return cuts + [32768, rng.choice([0, 0, 1, 5, 15, 16, 31, 32])]


def to_icdf(cdf):
    N = len(cdf) - 1
    return [32768 - c for c in cdf[:N - 1]]  # N-1 entries, the implicit last is 0


def pack(vals):
    v = 0
    for k, c in enumerate(vals):
        v |= (c & 0xFFFF) << (16 * k)
    return v


async def feed_bytes(dut, data):
    dut.in_eos.value = 0
    for b in data:
        dut.in_data.value = b
        dut.in_valid.value = 1
        while True:
            await ReadOnly()
            ok = int(dut.in_ready.value) == 1
            await RisingEdge(dut.clk)
            if ok:
                break
        await Timer(1, "ns")
    dut.in_valid.value = 0
    dut.in_eos.value = 1


@cocotb.test()
async def fuzz_vs_spec_model(dut):
    ntiles = int(os.environ.get("MSAC_FUZZ_TILES", "40"))
    rng = random.Random(int(os.environ.get("MSAC_FUZZ_SEED", "1")))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.rst.value = 1
    dut.init.value = 0
    dut.in_valid.value = 0
    dut.in_eos.value = 0
    dut.req_valid.value = 0
    dut.req_lit.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)

    checked = 0
    for ti in range(ntiles):
        sz = rng.choice([0, 1, 2, 3, 5, 8, 16, 40, 200])
        data = bytes(rng.getrandbits(8) for _ in range(sz))
        disable = rng.random() < 0.3
        model = SpecDecoder(data, disable)
        # the model consumes at most 8*sz real bits; beyond that it pads. Ask for plenty of symbols.
        nreq = rng.randint(1, 2 * sz + 20)

        dut.cdf_update_en.value = 0 if disable else 1
        dut.init.value = 1
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        dut.init.value = 0
        feeder = cocotb.start_soon(feed_bytes(dut, data))

        for ri in range(nreq):
            kind = rng.choice([0, 0, 0, 1, 2])
            if kind == 0:
                N = rng.randint(2, 16)
                cdf = random_cdf(rng, N)
                icdf = to_icdf(cdf)
                cnt = cdf[N]
            elif kind == 1:
                N = 2
                fprob = rng.randint(1, 32767)          # inverted prob of symbol 0
                cdf = [32768 - fprob, 32768, 0]
                icdf = [fprob]
                cnt = 0
            else:
                N = 2
                cdf = [1 << 14, 1 << 15, 0]
                icdf = []
                cnt = 0
            cdf_before = list(cdf)
            exp_sym = model.read_symbol(cdf if kind == 0 else list(cdf))  # bool kinds: no update
            exp_rng = model.range
            exp_icdf = to_icdf(cdf) if kind == 0 and not disable else None
            exp_cnt = cdf[N] if kind == 0 and not disable else None

            dut.req_kind.value = kind
            dut.req_n.value = N - 1
            dut.req_cdf.value = pack(icdf)
            dut.req_cnt.value = cnt
            dut.req_valid.value = 1
            while True:
                await ReadOnly()
                ok = int(dut.req_ready.value) == 1
                await RisingEdge(dut.clk)
                if ok:
                    break
            await ReadOnly()
            where = f"tile {ti} (sz={sz}, dis={disable}) req {ri} kind={kind} N={N} cdf={cdf_before}"
            assert int(dut.resp_valid.value) == 1, where
            got_sym = int(dut.resp_sym.value)
            assert got_sym == exp_sym, f"{where}: sym {got_sym} != {exp_sym}"
            if kind != 2:                                # an equiprobable bool is done with its first clock (K60-286)
                await RisingEdge(dut.clk)                # the adapted row and the new range: the second stage
                await ReadOnly()
            assert int(dut.resp_wb_valid.value) == 1, f"{where}: no second-stage response"
            got_rng = int(dut.resp_rng.value)
            assert got_rng == exp_rng, f"{where}: rng {got_rng} != {exp_rng}"
            if exp_icdf is not None:
                got_cdf = int(dut.resp_cdf.value)
                got = [(got_cdf >> (16 * k)) & 0xFFFF for k in range(N - 1)]
                assert got == exp_icdf, f"{where}: icdf {got} != {exp_icdf}"
                assert int(dut.resp_cnt.value) == exp_cnt, f"{where}: cnt {int(dut.resp_cnt.value)} != {exp_cnt}"
            await Timer(1, "ns")
            dut.req_valid.value = 0
            checked += 1
        if not feeder.done():
            feeder.cancel()
        dut.in_valid.value = 0
        dut.in_eos.value = 0
        await ClockCycles(dut.clk, 2)
    dut._log.info(f"OK: {checked} symbols across {ntiles} random tiles match the spec model")


@cocotb.test()
async def in_turn_vs_spec_model(dut):
    rng = random.Random(int(os.environ.get("MSAC_FUZZ_SEED", "1")) + 100)
    total = int(os.environ.get("MSAC_FUZZ_SYMS", "12000")); tpe = int(dut.TPE.value)
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("init", "swap", "in_valid", "in_data", "in_eos", "req_valid", "req_lit", "req_kind", "req_n", "req_cdf", "req_cnt"):
        getattr(dut, s).value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3); await Timer(1, "ns")
    dut.rst.value = 0
    lanes = [None] * tpe; cur = 0                    # a lane: its bytes, the next one, the model
    pads, over = [], 0                               # clocks at which past_end is due; pulses seen
    now = 0
    due = [None, None]                               # the answers owed: accepted one clock ago, two clocks ago
    n = dict(close=0, symbols=0, tiles=0, swaps=0, two_clocks=0, unchanged=0, past_end=0, too_far=0, just_14=0, swap_in_pad=0, late_bytes=0,
             one_clock=0, row_behind_bit=0, bit_by_0=0, bit_by_1=0, bit_by_2=0, swap_behind_bit=0, narrow_at_end=0)
    since, padded, bit_last = 99, False, False

    async def clock(req=None, init=0, swap=0):
        """One clock with req = (kind, N, row, count) on offer; True if it was taken."""
        nonlocal since, now, padded, bit_last
        now += 1
        t = lanes[cur]; more = t is not None and not init and t["pos"] < len(t["data"])
        give = more and rng.random() < t["rate"]; n["late_bytes"] += more and not give
        dut.init.value, dut.swap.value = init, swap
        dut.in_valid.value = int(give); dut.in_data.value = t["data"][t["pos"]] if give else rng.getrandbits(8)
        dut.in_eos.value = int(t is not None and not init and not more)
        lit = req is not None and req[0] == 2 and rng.random() < 0.7        # over its own wire; req_kind may then say anything
        dut.req_valid.value = int(req is not None and not lit); dut.req_lit.value = int(lit)
        if req:
            kind, N, cdf = req
            dut.req_kind.value = rng.randrange(3) if lit else kind; dut.req_n.value = N - 1 if kind == 0 else rng.randrange(16)
            dut.req_cdf.value = pack(to_icdf(cdf)) if kind < 2 else rng.getrandbits(240); dut.req_cnt.value = cdf[N] if kind == 0 else rng.randrange(33)
        await ReadOnly()
        assert int(dut.past_end.value) == (now in pads), f"past_end {int(dut.past_end.value)} in clock {now}, due {pads[-3:]}"
        one, two = due
        if two and two["bit"]: two = None                # its range came with its symbol
        if one and one["bit"]: assert two is None; two = one
        assert int(dut.resp_valid.value) == (one is not None), f"resp_valid {int(dut.resp_valid.value)}, a symbol is due: {one}"
        assert int(dut.resp_wb_valid.value) == (two is not None), f"resp_wb_valid {int(dut.resp_wb_valid.value)}, a row is due: {two}"
        if one:
            assert int(dut.resp_sym.value) == one["sym"], f"symbol {int(dut.resp_sym.value)}: {one}"
        if two:
            assert int(dut.resp_rng.value) == two["rng"], f"range {int(dut.resp_rng.value)}: {two}"
            if two["row"]:
                v = int(dut.resp_cdf.value); got = [v >> 16 * k & 0xFFFF for k in range(len(two["row"]))]
                assert got == two["row"] and int(dut.resp_cnt.value) == two["cnt"], f"row {got}, count {int(dut.resp_cnt.value)}: {two}"
        ready = int(dut.req_ready.value)
        assert not (ready and one and not one["bit"]), "a request taken while the symbol before is in its second stage"
        if one and one["bit"]:
            u = dut.u_msac if hasattr(dut, "u_msac") else dut
            assert ready == (int(u.wcnt.value) >= 15 or int(u.eos.value)), "no request taken behind an equiprobable bool, the bits being there"
        assert not (swap and int(dut.in_ready.value)), "a byte taken in the clock of a swap"
        if give and int(dut.in_ready.value):
            t["pos"] += 1
        took = None
        if req and ready:
            kind, N, cdf = req; before = list(cdf); m = t["model"]
            n["past_end"] += m.max_bits < 0
            was, r0 = m.max_bits, m.range
            sym = m.read_symbol(cdf)
            padded = m.max_bits < min(was, 0)            # this symbol took padding
            n["just_14"] += was > -14 and m.max_bits == -14
            if was >= -14 > m.max_bits: pads.append(now + (2 if kind == 2 else 3)); n["too_far"] += 1
            if kind == 2:                                # by how much the bit's range was shifted
                half = (r0 >> 8 << 7) + 4; n["bit_by_%d" % (16 - (half if sym else r0 - half).bit_length())] += 1
            n["one_clock"] += since == 0 and kind == 2; n["row_behind_bit"] += since == 0 and kind < 2; bit_last = kind == 2
            took = dict(bit=kind == 2, sym=sym, rng=m.range, row=to_icdf(cdf) if kind == 0 else None, cnt=cdf[N], what=(kind, N, before, m.disable_cdf_update))
            n["symbols"] += 1; n["two_clocks"] += since == 1; n["unchanged"] += kind == 0 and m.disable_cdf_update; since = -1
        since += 1
        due[:] = [took, one]
        await RisingEdge(dut.clk); await Timer(1, "ns")
        return took is not None

    def close(cdf, N):
        """Puts one boundary within 4 of the value the decoder holds now, or on it: the comparison's last bits decide."""
        m = lanes[cur]["model"]; r8 = m.range >> 8; at = []
        for k in range(N - 1):
            low = 4 * (N - k - 1); q = max(0, m.value - low) * 2 // r8
            at += [(k, f) for f in (q, q + 1) if 0 < f < 512 and abs((r8 * f >> 1) + low - m.value) <= 4]
        if not at:
            return False
        k, f = rng.choice(at); c = 32768 - (f << 6 | rng.getrandbits(6))
        if c <= k + 1 or 32767 - c < N - 1 - k:
            return False
        cdf[:N - 1] = sorted(rng.sample(range(1, c), k)) + [c] + sorted(rng.sample(range(c + 1, 32768), N - 2 - k))
        return True

    def narrow(cdf, N):
        """The value the decoder holds now lies in a symbol so narrow that it takes 8 or 9 bits."""
        m = lanes[cur]["model"]; r8 = m.range >> 8; at = []
        for k in range(1, N - 1):
            low = 4 * (N - k - 1); f = (m.value - low) * 2 // r8
            at += [(k, g) for g in (f - 1, f) if 0 < g < 511 and (r8 * g >> 1) + low <= m.value < (r8 * (g + 1) >> 1) + low + 4]
        if not at:
            return False
        k, f = rng.choice(at); c, b = 32768 - (f << 6 | rng.getrandbits(6)), 32768 - (f + 1 << 6 | rng.getrandbits(6))    # the symbol's upper and lower end
        if b < k or b >= c or 32767 - c < N - 2 - k:
            return False
        cdf[:N - 1] = sorted(rng.sample(range(1, b), k - 1)) + [b, c] + sorted(rng.sample(range(c + 1, 32768), N - 2 - k))
        return True

    def request():
        t = lanes[cur]
        if t["pos"] == len(t["data"]) and 9 <= t["model"].max_bits <= 12 and rng.random() < 0.8:      # as many bits as the tile has left, or a few less
            for _ in range(20):
                N = rng.randint(3, 16); cdf = random_cdf(rng, N)
                if narrow(cdf, N):
                    n["narrow_at_end"] += 1
                    return 0, N, cdf
        kind = 2 if bit_last and rng.random() < 0.5 else rng.choice([0, 0, 0, 0, 1, 2])      # bits come in runs, as signs do
        if kind == 2:
            return 2, 2, [1 << 14, 1 << 15, 0]
        N = rng.randint(2, 16) if kind == 0 else 2
        cdf = random_cdf(rng, N)
        if rng.random() < 0.2:                           # the symbols crowd at one end: ranges down to the least there is
            lo = rng.choice([1, 32767 - 40]); cdf[:N - 1] = sorted(rng.sample(range(lo, lo + 40), N - 1))
        elif rng.random() < 0.3 and close(cdf, N):
            n["close"] += 1
        if kind == 1:
            cdf[N] = 0
        return kind, N, cdf

    async def ask(count):
        for _ in range(count):
            req = request()
            for i in range(400):
                if await clock(req):
                    break
            else:
                raise AssertionError("a request never taken")
            if tpe > 1 and rng.random() < 0.3 and -14 <= lanes[cur]["model"].max_bits < 0:
                break                                    # the other tile's turn while this one is within its padding
            if rng.random() < 0.1:
                await clock()

    async def fresh(sizes=(0, 1, 2, 3, 5, 40, 200, 200), count=1):
        for _ in range(2):                               # the core is idle: no symbol under way
            await clock()
        data = bytes(rng.getrandbits(8) for _ in range(rng.choice(sizes)))
        lanes[cur] = dict(data=data, pos=0, rate=rng.choice([1.0, 1.0, 0.3]), model=SpecDecoder(data, rng.random() < 0.3))
        dut.cdf_update_en.value = int(not lanes[cur]["model"].disable_cdf_update)
        await clock(init=1); n["tiles"] += 1
        if not data:                                     # the 15 bits of the start are all padding
            pads.append(now + 3); n["too_far"] += 1
        await ask(count)

    while n["symbols"] < total:
        t = lanes[cur]
        if t is None or (t["pos"] == len(t["data"]) and rng.random() < 0.4) or rng.random() < 0.12:
            await fresh()
        await ask(rng.randint(1, 60))
        if tpe > 1 and rng.random() < 0.6:
            if since or not bit_last:
                await clock()                            # the second stage of the last symbol; none behind an equiprobable bool
            else:
                n["swap_behind_bit"] += 1
            wait = rng.choice([0, 0, 3])
            for _ in range(wait):
                await clock()
            n["swap_in_pad"] += not wait and padded and lanes[cur]["model"].max_bits >= -14
            cur ^= 1; await clock(swap=1); n["swaps"] += 1
            if lanes[cur]:
                dut.cdf_update_en.value = int(not lanes[cur]["model"].disable_cdf_update)
            else:
                await fresh()
    for _ in range(60):                                  # short tiles, each through its end
        await fresh((3, 4, 5, 6), 20)
    for _ in range(3):
        await clock()
    low = dict(narrow_at_end=25, too_far=20, just_14=3, bit_by_0=4, bit_by_2=4, swaps=50 * (tpe > 1), swap_in_pad=8 * (tpe > 1), swap_behind_bit=20 * (tpe > 1))  # tiles that took a 15th bit of padding; symbols that took exactly the 14th; swaps right behind a symbol that took padding
    assert all(v >= low.get(k, 50) for k, v in n.items()), str(n)
    dut._log.info(f"OK: {n}")
