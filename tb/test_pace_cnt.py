"""pace_cnt (rtl/pace_cnt.sv, K60-230 / K60-232, docs/pace-counters.md): every counter against a model.
1. pace_cnt_random: random conditions, resets and tile-row starts against the rules of the module's header, clock by clock.
2. pace_cnt_two_stages: the conditions come from a small decoder in Python, TE engines with bounded stores before one
   reconstruction, run twice: with gaps in the bytes and without. late_r must be the difference of the two run
   times, and the most of own[] the run time with a reconstruction that costs nothing (at most that time where stores
   are small and engines wait for each other's turn).
Fails unless every condition and every branch of the rules was seen. Env: TE (default 4), PC_SEED, PC_ITERS."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge

TE = int(os.environ.get("TE") or 4)
SEED = int(os.environ.get("PC_SEED", "1"))
ITERS = int(os.environ.get("PC_ITERS", "20000"))


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    for s in (dut.start, dut.busy, dut.full, dut.hungry, dut.ext, dut.cur, dut.idle, dut.sel):
        s.value = 0
    dut.rst.value = 1
    for _ in range(3):
        await FallingEdge(dut.clk)
    dut.rst.value = 0
    await FallingEdge(dut.clk)


async def read(dut):
    """(late_r, own[], late[], ext[]) through sel / val, with every condition low (nothing counts)."""
    async def one(i):
        dut.sel.value = i
        await FallingEdge(dut.clk)
        return int(dut.val.value)
    for _ in range(2):
        await FallingEdge(dut.clk)
    assert await one(0) == (0xACE5 << 16 | TE)
    out = await one(1), [await one(8 + e) for e in range(TE)], [await one(16 + e) for e in range(TE)], [await one(24 + e) for e in range(TE)]
    for i in [2, 7, 8 + TE, 16 + TE] + [24 + TE] * (TE < 8):
        assert await one(i) == 0, f"index {i} is not zero"
    return out


def drive(dut, start, busy, full, hungry, cur, idle, ext=0):
    dut.start.value = start; dut.busy.value = busy; dut.full.value = full; dut.hungry.value = hungry
    dut.cur.value = cur; dut.idle.value = idle; dut.ext.value = ext


@cocotb.test()
async def pace_cnt_random(dut):
    rng = random.Random(SEED)
    await setup(dut)
    own, late, ext, lr = [0] * TE, [0] * TE, [0] * TE, 0
    seen = {}
    p = [0.5] * 4
    for k in range(ITERS):
        if k % 200 == 0:
            p = [rng.choice((0.05, 0.5, 0.95)) for _ in range(4)]
        if k and k % 2000 == 0:                       # compare; now and then a reset
            drive(dut, 0, 0, 0, 0, 0, 0)
            assert await read(dut) == (lr, own, late, ext), f"clock {k}: {await read(dut)} expected {(lr, own, late, ext)}"
            if k % 6000 == 0:
                dut.rst.value = 1; await FallingEdge(dut.clk); dut.rst.value = 0; await FallingEdge(dut.clk)
                own, late, ext, lr = [0] * TE, [0] * TE, [0] * TE, 0
                assert await read(dut) == (0, own, late, ext)
        bits = [[rng.random() < p[i] for _ in range(TE)] for i in range(3)]
        start, idle, cur = rng.random() < 0.003, rng.random() < p[3], rng.randrange(TE)
        w = [sum(b << e for e, b in enumerate(v)) for v in bits]
        x = w[1] & rng.getrandbits(TE)                 # a part of the waits for room
        drive(dut, int(start), w[0], w[1], w[2], cur, int(idle), x)
        await FallingEdge(dut.clk)
        old, olr = list(late), lr
        for e in range(TE):
            b, f, h = (v[e] for v in bits)
            own[e] += b and not f and not h; ext[e] += b and x >> e & 1
            if start: late[e] = olr
            elif b and not f and h: late[e] += 1
            elif b and f: late[e] = min(old[e] + 1, olr); seen["full<" if old[e] < olr else "full>="] = 1
        if idle and not start:
            lr = min(olr + 1, old[cur]); seen["idle<" if olr < old[cur] else "idle>" if olr > old[cur] else "idle="] = 1
        seen["start"] = seen.get("start", 0) + start
    assert len(seen) == 6 and seen["start"] > 5, f"not every rule was used: {seen}"
    dut._log.info(f"OK: {{pace_cnt random TE {TE} seed {SEED}: {ITERS} clocks, rules seen {sorted(seen)}, {seen['start']} starts}}")


def decoder(rng_seed, gaps, rec_cost, eng_cost, n_ev, depth, free=False):
    """One tile row, clock by clock: engine e makes its events (eng_cost clocks each, one byte asked for at the start of
    each) into a store of `depth`; reconstruction takes one of engine 0, one of engine 1, ... in turn, rec_cost clocks each.
    gaps: [(clock, length)] in which no byte is there. Yields the conditions of each clock."""
    r = random.Random(rng_seed)
    todo = [[max(1, int(r.expovariate(1 / eng_cost))) for _ in range(n_ev)] for _ in range(TE)]
    cost = [[0 if free else max(1, int(r.expovariate(1 / rec_cost))) for _ in range(n_ev)] for _ in range(TE)]
    k, left, store = [0] * TE, [0] * TE, [0] * TE     # events begun, clocks left of the event in work, events stored
    done, rec_left, turn, taken = [0] * TE, 0, 0, [0] * TE
    t = 0
    have = [False] * TE                               # an event in work or waiting for room
    while sum(taken) < TE * n_ev or rec_left:
        dry = any(a <= t < a + n for a, n in gaps)
        busy = full = hungry = 0
        put = []
        for e in range(TE):
            if done[e]: continue
            busy |= 1 << e
            if not have[e]:
                if dry: hungry |= 1 << e; continue
                have[e] = True; left[e] = todo[e][k[e]]
            if left[e] > 0: left[e] -= 1
            else:                                       # made, waiting for room (the clock it gets it included)
                full |= 1 << e
                if store[e] >= depth: continue
            if left[e] == 0 and store[e] < depth: put.append(e)
        idle = 0
        if rec_left: rec_left -= 1
        cur = turn
        if not rec_left and sum(taken) < TE * n_ev:
            if store[turn]:
                store[turn] -= 1; rec_left = cost[turn][taken[turn]]; taken[turn] += 1; turn = (turn + 1) % TE
            else: idle = 1
        for e in put:
            store[e] += 1; have[e] = False; k[e] += 1; done[e] = k[e] == n_ev
        yield busy, full, hungry, cur, idle
        t += 1


@cocotb.test()
async def pace_cnt_two_stages(dut):
    rng = random.Random(SEED)
    await setup(dut)
    worst = 0
    kinds = {"lost": 0, "nothing lost": 0, "part": 0}
    for case in range(40):
        n_ev = rng.choice((60, 150)); depth = rng.choice((2, 8, 1000)); seed = rng.random()
        ec = rng.choice((4, 12)) * TE; rc = rng.choice((2, 8, 30))
        base = len(list(decoder(seed, [], rc, ec, n_ev, depth)))
        free = len(list(decoder(seed, [], rc, ec, n_ev, depth, free=True)))
        gaps = [(rng.randrange(base), rng.choice((30, 300, 2000))) for _ in range(rng.choice((1, 3, 6)))]
        dut.rst.value = 1; await FallingEdge(dut.clk); dut.rst.value = 0
        drive(dut, 1, 0, 0, 0, 0, 0); await FallingEdge(dut.clk)
        T = asked = 0
        for busy, full, hungry, cur, idle in decoder(seed, gaps, rc, ec, n_ev, depth):
            drive(dut, 0, busy, full, hungry, cur, idle); await FallingEdge(dut.clk)
            T += 1; asked += bool(hungry)
        drive(dut, 0, 0, 0, 0, 0, 0)
        lr, own, late, _ = await read(dut)
        slack = 6 * TE + 0.02 * base                       # an event's grain at each change of the pacing side
        err = abs((T - base) - lr); worst = max(worst, err)
        kinds["nothing lost" if T - base < asked // 10 else "lost" if T - base > asked * 9 // 10 else "part"] += asked > 0
        assert err <= slack, f"case {case}: lost {T - base} clocks of {asked} without bytes, late_r {lr} (T {T}, without gaps {base}, engine {ec}, reconstruction {rc}, depth {depth}, gaps {gaps}, late {late})"
        # a free reconstruction: the engines' own time, or more where small stores let one engine wait for another's turn
        assert max(own) <= free + slack and (max(own) >= free - slack or (TE > 1 and depth < 1000)), f"case {case}: own {own}, with a free reconstruction {free}"
    assert all(kinds.values()), f"a kind of case was not met: {kinds}"
    dut._log.info(f"OK: {{pace_cnt two stages TE {TE} seed {SEED}: 40 cases {kinds}, late_r off by {worst} clocks at most}}")
