"""The top around dec_host (rtl/openav1_ip.sv, docs/chip-top.md, K60-315) with a stand-in for the decoder (tb/openav1_ip_stub.svh), whose five
address channels this bench drives. What dec_host itself does behind this top: tb/test_dec_host_inter.py with TS_IP=1.

ports     every port and parameter of dec_host is there, with its width, and the gated ones are all that can start something
power     aresetn low with clk standing: no valid, ready, irq or idle; also when aresetn rises before the first edge; nothing until the decoder had its reset
resets    aresetn falls at any moment, for any length (1 ns too): quiet at once, the decoder's reset comes and goes with clk, 16 edges at least; an access
          of the host that waits is done once. iso_n and test_mode
lite      reads and writes of the host at both register sets, the word before the address and after it, against a model (WIN = 1)
windows   random windows; bursts on every channel below, at, and above both edges, jobs that run across an edge; the memory takes beats first, addresses
          first, or stalls. Model: where each burst goes, its strobes, WIN_ERR, win_err in every clock
lock      every register locked, unlocked only by aresetn; a write while the decoder works is refused; byte strobes
off       WIN = 0: nothing is changed on any channel"""
import os
import random
import re
from pathlib import Path
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, Edge, FallingEdge, First, ReadOnly, RisingEdge, Timer
from cocotb.utils import get_sim_time

WIN = int(os.environ.get("IP_WIN", "1"))
ROOT = Path(__file__).resolve().parent.parent
PAGE = 4096
RD = ("m_rf_axi_", "m_rf2_axi_", "m_axi_")                   # the stub's t_arv, bit by bit
WR = ("m_axi_", "m_rf_axi_")                                 # its t_awv
SIZE, STRB = (8, 64), (0xA7, 0xFFFF_0000_1234_8001)
GATED = ["s_axi_awready", "s_axi_wready", "s_axi_bvalid", "s_axi_arready", "s_axi_rvalid", "irq", "idle", "win_err"] \
        + [p + "arvalid" for p in RD] + [p + c for p in WR for c in ("awvalid", "wvalid")]
R_LO, R_HI, W_LO, W_HI, CTL, ERR = (0x1000 + 4 * i for i in range(6))
OKAY, SLVERR = 0, 2


STATS = {}                                                   # of all tests, in the OK line of the last


def need(what, n, least):
    cocotb.log.info(f"{what}: {n}"); STATS[what.replace(" ", "_").replace(",", "")] = n
    assert n >= least, f"only {n} of {what}, {least} needed: this run shows nothing"


def still(dut):
    """every input at rest"""
    for n in ("s_axi_awvalid", "s_axi_wvalid", "s_axi_arvalid", "s_axi_bready", "s_axi_rready", "s_axi_awaddr", "s_axi_araddr", "s_axi_wdata", "s_axi_wstrb", "dbg_read_en"):
        getattr(dut, n).value = 0
    for p in WR:
        for n in ("awready", "wready", "bvalid", "bresp", "bid"):
            getattr(dut, p + n).value = 0
    for p in RD:
        for n in ("arready", "rvalid", "rdata", "rresp", "rlast", "rid"):
            getattr(dut, p + n).value = 0
    h = dut.u_host
    for n in ("t_busy", "t_awv", "t_wv", "t_wl", "t_awa", "t_awl", "t_id", "t_arv", "t_ara", "t_irq"):
        getattr(h, n).value = 0
    dut.iso_n.value = 1; dut.test_mode.value = 0


def loud(dut):
    return [n for n in GATED if str(getattr(dut, n).value) != "0"]


async def fresh(dut):
    """a clock, and a reset that is over"""
    still(dut)
    dut.aresetn.value = 1                                    # (a simulator clears on the fall alone, a flip-flop on the level)
    await Timer(1, "ns")
    dut.aresetn.value = 0
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await ClockCycles(dut.clk, 2)
    dut.aresetn.value = 1
    await ClockCycles(dut.clk, 60)


class Lite:
    """a host: the three parts of a write, and a read, each with its own delays; returns the answer's code"""
    def __init__(self, dut, rng=None):
        self.d, self.rng = dut, rng

    async def _pause(self):
        if self.rng and self.rng.random() < 0.5:
            await ClockCycles(self.d.clk, self.rng.randrange(1, 6))

    async def _offer(self, ch, **v):
        await self._pause()
        for k, x in v.items():
            getattr(self.d, "s_axi_" + k).value = x
        await self._until(ch + "valid", ch + "ready")

    async def _until(self, mine, its):
        getattr(self.d, "s_axi_" + mine).value = 1
        for _ in range(400):
            await FallingEdge(self.d.clk); ok = int(getattr(self.d, "s_axi_" + its).value)
            got = {n: int(getattr(self.d, "s_axi_" + n).value) for n in ("bresp", "rresp", "rdata")}
            await RisingEdge(self.d.clk); await Timer(1, "ns")
            if ok:
                getattr(self.d, "s_axi_" + mine).value = 0
                return got
        raise AssertionError(f"the register port does not answer: {its} stays 0")

    async def write(self, a, v, be=15):
        t = [cocotb.start_soon(self._offer("aw", awaddr=a)), cocotb.start_soon(self._offer("w", wdata=v, wstrb=be))]
        for x in t:
            await x
        await self._pause()
        return (await self._until("bready", "bvalid"))["bresp"]

    async def read(self, a):
        await self._offer("ar", araddr=a)
        await self._pause()
        g = await self._until("rready", "rvalid")
        assert g["rresp"] == OKAY
        return g["rdata"]


@cocotb.test()
async def ports(dut):
    def lists(f, mod):
        t = (ROOT / "rtl" / f).read_text()
        t = t[t.index(f"\nmodule {mod}"):]
        t = re.sub(r"//[^\n]*", "", t[:t.index("\n);")])
        return (dict(re.findall(r"parameter (?:int|logic \[2:0\]) (\w+)\s*=\s*([^,\s]+)", t)),
                {n: (d, w or "") for d, w, n in re.findall(r"(input|output)\s+logic\s*(\[[^\]]+\])?\s*(\w+)", t)})
    (hp, hi), (ip, io) = lists("dec_host.sv", "dec_host"), lists("openav1_ip.sv", "openav1_ip")
    ip = {k: v for k, v in ip.items() if k not in ("ID_W", "AXI_ID", "QOS_STATE", "QOS_REF", "QOS_PIC")}
    assert hp == ip, f"parameters or their defaults differ: {set(hp.items()) ^ set(ip.items())}"
    for n, v in hi.items():
        assert n in io, f"dec_host's port {n} is not on the top"
        assert io[n] == v or n in ("s_axi_awaddr", "s_axi_araddr"), f"{n}: {io[n]} on the top, {v} on dec_host"
    starts = {n for n, (d, _) in io.items() if d == "output" and (n.endswith("valid") or n.startswith("s_axi_") and n.endswith("ready") or n in ("irq", "idle", "win_err"))}
    assert starts == set(GATED), f"outputs without a gate, or not in this bench: {starts ^ set(GATED)}"
    assert not {"scan_en", "scan_in", "scan_out", "scan_test", "mt_run", "mt_done", "mt_fail"} & set(io), "a name the test tools add"
    cocotb.log.info(f"ports: {len(hp)} parameters and {len(hi)} ports of dec_host are there, {len(starts)} outputs are gated")


@cocotb.test()
async def power(dut):
    still(dut)
    dut.aresetn.value = 1
    await Timer(1, "ns")
    dut.aresetn.value = 0
    await Timer(1, "ns")
    if int(dut.u_host.junk.value):                           # once a simulation: the clock has not run yet
        for lvl in (0, 1):                                   # the second: aresetn is up before there is a clock
            dut.aresetn.value = lvl
            for _ in range(20):
                await Timer(3, "ns")
                assert not loud(dut), f"no clock yet, aresetn {lvl}: {loud(dut)}"
        assert int(dut.u_host.junk.value) and int(dut.u_host.m_axi_awvalid.value), "the stand-in is quiet by itself: nothing was shown"
    low = n = 0
    dut.u_host.t_arv.value = 7                               # and the decoder asks at once
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    while not int(dut.m_axi_arvalid.value):
        assert not loud(dut), f"clock {n}, the decoder's reset was low for {low} edges: {loud(dut)}"
        rst = int(dut.u_host.aresetn.value)
        await RisingEdge(dut.clk)
        low += not rst; n += 1
        await FallingEdge(dut.clk)
        assert n < 100, "the gates never open"
    assert low >= 16, f"the decoder's reset was low for {low} edges, 16 are needed"
    cocotb.log.info(f"power: quiet without a clock; open after {n} clocks, {low} of them with the decoder in reset")


@cocotb.test()
async def resets(dut):
    await fresh(dut)
    rng = random.Random(5)
    h = dut.u_host
    edge = [0]

    async def steady():
        """the decoder's reset changes with an edge of clk and at no other moment"""
        while True:
            await Edge(h.aresetn)
            if not int(dut.test_mode.value):
                assert get_sim_time("ps") == edge[0], "the decoder's reset changed between two edges of clk"

    async def edges():
        while True:
            await RisingEdge(dut.clk); edge[0] = get_sim_time("ps")
    cocotb.start_soon(edges()); cocotb.start_soon(steady())
    short = 0
    ax = Lite(dut)
    for i in range(int(os.environ.get("IP_RESETS", "300"))):
        h.t_arv.value = 7; h.t_awv.value = 3; h.t_irq.value = 1
        await ClockCycles(dut.clk, rng.randrange(1, 4)); await Timer(rng.randrange(1, 10), "ns")
        assert set(loud(dut)) >= {"irq", "m_axi_arvalid", "m_rf_axi_arvalid", "m_rf2_axi_arvalid", "m_axi_awvalid", "m_rf_axi_awvalid"}, f"reset {i}: the block is not open: {loud(dut)}"
        dut.aresetn.value = 0
        await Timer(1, "ps")
        assert not loud(dut), f"reset {i}: aresetn is low and {loud(dut)} are up"
        t = rng.choice((1, 2, 7, 13, 40, 400)); short += t < 10
        await Timer(t, "ns")
        assert not loud(dut), f"reset {i}, after {t} ns: {loud(dut)}"
        dut.aresetn.value = 1
        h.t_arv.value = 0; h.t_awv.value = 0
        # a host that asks at once: its access waits, and is done once
        v = rng.getrandbits(32); job = cocotb.start_soon(ax.write(0x40 + 4 * (i % 8), v))
        low = most = n = 0
        while not int(dut.irq.value):
            assert not loud(dut), f"reset {i}: {loud(dut)} before irq"
            await FallingEdge(dut.clk)
            low = 0 if int(h.aresetn.value) else low + 1; most = max(most, low); n += 1
            assert n < 100, "the gates never open"
        assert most >= 16, f"reset {i} ({t} ns): the decoder's reset was low for {most} edges, 16 are needed"
        assert await job == OKAY
        assert int(h.writes.value) == 1 and await ax.read(0x40 + 4 * (i % 8)) == v, f"reset {i}: the host's write was done {int(h.writes.value)} times"
    need("resets shorter than a clock", short, 50)
    # isolation: quiet at once, and as it was afterwards
    h.t_arv.value = 7
    await Timer(3, "ns"); assert loud(dut)
    dut.iso_n.value = 0
    await Timer(1, "ps"); assert not loud(dut), f"iso_n is 0 and {loud(dut)} are up"
    await ClockCycles(dut.clk, 5); dut.iso_n.value = 1
    await Timer(1, "ps"); assert int(dut.m_rf2_axi_arvalid.value)
    # the factory: the pin itself is the reset
    dut.test_mode.value = 1
    for v in (0, 1, 0, 1):
        await Timer(1, "ns"); dut.aresetn.value = v; await Timer(1, "ps")
        assert int(h.aresetn.value) == v and bool(loud(dut)) == bool(v), f"test_mode: aresetn {v}, the decoder's reset {int(h.aresetn.value)}, up {loud(dut)}"
    cocotb.log.info("resets: OK")


@cocotb.test(skip=not WIN)
async def lite(dut):
    await fresh(dut)
    rng = random.Random(6)
    ax, mem, win, n = Lite(dut, rng), {}, [0] * 4, dict(host=0, own=0, both=0)

    async def writer():
        for i in range(400):
            be = rng.choice((15, 15, rng.randrange(16))); v = rng.getrandbits(32)
            if rng.random() < 0.5:
                k = rng.randrange(4); ok = be == 15
                r = await ax.write(R_LO + 4 * k, v, be)
                assert r == (OKAY if ok else SLVERR), f"window register {k}, strobes {be:04b}: answer {r}"
                if ok: win[k] = v & 0xFFFFFFF
                assert await ax.read(R_LO + 4 * k) == win[k]; n["own"] += 1
            else:
                a = 4 * rng.randrange(1024); assert await ax.write(a, v, be) == OKAY
                old = mem.get(a, 0) if a in mem else int(dut.u_host.regs[a // 4].value) & 0
                if a not in mem and be != 15: assert await ax.write(a, v) == OKAY; be = 15
                mem[a] = sum(((v if be >> b & 1 else old) >> 8 * b & 255) << 8 * b for b in range(4))
                assert await ax.read(a) == mem[a], f"register 0x{a:03x}"; n["host"] += 1
    await writer()
    for a in (0x1018, 0x101C, 0x1100, 0x1FFC):
        assert await ax.read(a) == 0 and await ax.write(a, 1) == SLVERR, f"0x{a:x} does not exist"
    assert not await ax.read(CTL) and not await ax.read(ERR)
    need("accesses of the decoder's registers", n["host"], 150); need("of the windows'", n["own"], 150)


class Traffic:
    """random bursts on all five channels for one setting of the windows; every clock against the model. win: ((lo, hi, on) reads, writes), pages"""
    def __init__(self, dut, rng, win, seen):
        self.d, self.h, self.rng, self.win, self.seen = dut, dut.u_host, rng, win, seen
        self.err = [0, 0]

    def where(self, k, page):
        lo, hi, on = self.win[k]
        if not on: return False
        return page < lo or page > hi

    def goes(self, k, a):
        return (self.win[k][0] * PAGE + a % PAGE) if self.where(k, a // PAGE) else a

    def job(self, k, size):
        """bursts of one job, addresses going up and cut at 4 KB, as the decoder does it; most near an edge of the window"""
        lo, hi, _ = self.win[k]; r = self.rng
        if r.random() < 0.25:                                # across an edge
            e = r.choice((lo, hi + 1)) * PAGE
            a = max(0, e - size * r.randrange(1, 40)); beats = (e - a) // size + r.randrange(1, 40); self.seen["across"] += 1
        else:
            p = r.choice((lo - 1, lo, hi, hi + 1, r.randrange(1 << 28))); a = min(max(p, 0), (1 << 28) - 1) * PAGE
            a += r.choice((0, PAGE - size, size * r.randrange(PAGE // size))); beats = r.randrange(1, 9)
        out = []
        while beats and a < 1 << 40:
            n = min(beats, 16, (PAGE - a % PAGE) // size); out.append((a, n)); a += n * size; beats -= n
        return out

    def count(self, ch, k, a):
        lo, hi, on = self.win[k]; p = a // PAGE
        if on:
            self.seen[ch, "below" if p < lo else "above" if p > hi else "first" if p == lo else "last" if p == hi else "inside"] += 1

    async def run(self, jobs):
        d, h, r = self.d, self.h, self.rng
        ar = [None] * 3; arq = [[] for _ in RD]; left = [jobs] * 3
        # a write channel: its jobs' bursts; aw the next to offer, w the next whose beats go; `first` beats go ahead of their address
        bursts = [[b for _ in range(jobs) for b in self.job(1, SIZE[i])] for i in range(2)]
        aw, w, beat, mw, maw = [0, 0], [0, 0], [0, 0], [0, 0], [0, 0]
        awv, wv = [0, 0], [0, 0]
        ahead = [r.random() < 0.4 for _ in range(2)]; greedy = [r.random() < 0.5 for _ in range(2)]
        p_a, p_w, p_r = (r.choice((1, 0.5, 0.1)) for _ in range(3))
        quiet = 0
        while any(left) or any(arq) or any(ar) or any(w[i] < len(bursts[i]) or maw[i] < len(bursts[i]) for i in range(2)):
            await FallingEdge(d.clk)
            # ---- the decoder's side
            for i in range(3):
                if ar[i] is None and not arq[i] and left[i]: arq[i] = self.job(0, 64 if i < 2 else 8); left[i] -= 1
                if ar[i] is None and arq[i] and r.random() < 0.6:
                    ar[i] = arq[i].pop(0)[0]; self.count(RD[i], 0, ar[i])
            for i in range(2):
                n = len(bursts[i])
                if not awv[i] and aw[i] < n and r.random() < 0.6: awv[i] = 1; self.count(WR[i] + "w", 1, bursts[i][aw[i]][0])
                if not wv[i] and w[i] < n and r.random() < 0.7 and (ahead[i] or w[i] < aw[i]): wv[i] = 1
            h.t_arv.value = sum((ar[i] is not None) << i for i in range(3)); h.t_ara.value = sum((ar[i] or 0) << 40 * i for i in range(3))
            h.t_awv.value = awv[0] | awv[1] << 1; h.t_wv.value = wv[0] | wv[1] << 1
            h.t_awa.value = sum((bursts[i][aw[i]][0] if awv[i] else 0) << 40 * i for i in range(2)); h.t_awl.value = sum((bursts[i][aw[i]][1] - 1 if awv[i] else 0) << 8 * i for i in range(2))
            h.t_wl.value = sum((wv[i] and beat[i] == bursts[i][w[i]][1] - 1) << i for i in range(2)); h.t_id.value = sum((w[i] & 255) << 8 * i for i in range(2))
            # ---- the memory's: `greedy` takes an address only when all its beats are in
            arr = [r.random() < p_r for _ in RD]; wr = [r.random() < p_w for _ in WR]
            awr = [(mw[i] > maw[i]) if greedy[i] and ahead[i] else r.random() < p_a for i in range(2)]
            for i, p in enumerate(RD): getattr(d, p + "arready").value = int(arr[i])
            for i, p in enumerate(WR): getattr(d, p + "awready").value = int(awr[i]); getattr(d, p + "wready").value = int(wr[i])
            pin = int(d.win_err.value); assert pin == (self.err[0] | self.err[1]), f"win_err is {pin}, turned away so far: reads {self.err[0]}, writes {self.err[1]}"
            await ReadOnly()
            quiet += 1
            for i, p in enumerate(RD):
                v = int(getattr(d, p + "arvalid").value); assert v == (ar[i] is not None), f"{p}arvalid is {v}"
                if v:
                    a = int(getattr(d, p + "araddr").value); assert a == self.goes(0, ar[i]), f"{p}: a read of 0x{ar[i]:x} goes to 0x{a:x}, not 0x{self.goes(0, ar[i]):x}; window {self.win[0]}"
                    self.err[0] |= self.where(0, ar[i] // PAGE)
                    if arr[i]: ar[i] = None; quiet = 0
            for i, p in enumerate(WR):
                v, wv_m = int(getattr(d, p + "awvalid").value), int(getattr(d, p + "wvalid").value)
                hr, hw = int(getattr(h, p + "awready").value), int(getattr(h, p + "wready").value)
                assert v <= awv[i] and wv_m <= wv[i], f"{p}: an offer the decoder does not make"
                assert (v and awr[i]) == (awv[i] and hr) and (wv_m and wr[i]) == (wv[i] and hw), f"{p}: one side has a handshake, the other has not"
                if awv[i]: self.err[1] |= self.where(1, bursts[i][aw[i]][0] // PAGE)
                if v:
                    a = bursts[i][aw[i]][0]; o = int(getattr(d, p + "awaddr").value); assert o == self.goes(1, a), f"{p}: a write of 0x{a:x} goes to 0x{o:x}, not 0x{self.goes(1, a):x}; window {self.win[1]}"
                took_aw = v and awr[i]
                if wv_m:
                    a, n = bursts[i][w[i]]; bad = self.where(1, a // PAGE); s = int(getattr(d, p + "wstrb").value)
                    assert s == (0 if bad else STRB[i]), f"{p}: burst {w[i]} to 0x{a:x}, turned away {bad}: strobes {s:x}"
                    if w[i] >= aw[i] + took_aw and wr[i]: self.seen["beat first"] += 1
                    if wr[i]:
                        quiet = 0; wv[i] = 0; beat[i] += 1
                        if beat[i] == n: beat[i] = 0; w[i] += 1; mw[i] += 1
                if took_aw: awv[i] = 0; aw[i] += 1; maw[i] += 1; quiet = 0
                self.seen["most ahead"] = max(self.seen["most ahead"], aw[i] - w[i])
            assert quiet < 2000, f"nothing moves: addresses {aw}, bursts {w} of {[len(b) for b in bursts]}"
        await FallingEdge(d.clk)
        h.t_arv.value = h.t_awv.value = h.t_wv.value = 0


class Count(dict):
    def __missing__(self, k): return 0


@cocotb.test(skip=not WIN)
async def windows(dut):
    await fresh(dut)
    rng, seen, ax = random.Random(7), Count(), Lite(dut)
    need_n = int(os.environ.get("IP_ROUNDS", "120")); errs = Count()
    for i in range(need_n):
        win = []
        for k in range(2):
            lo = rng.choice((0, 1, rng.randrange(1 << 28), (1 << 28) - 1)); hi = rng.choice((lo, min(lo + rng.randrange(1, 4), (1 << 28) - 1), (1 << 28) - 1))
            win.append((lo, hi, int(rng.random() < 0.9)))
        for a, v in ((R_LO, win[0][0]), (R_HI, win[0][1]), (W_LO, win[1][0]), (W_HI, win[1][1]), (CTL, win[0][2] | win[1][2] << 1)):
            assert await ax.write(a, v) == OKAY
        t = Traffic(dut, rng, win, seen)
        await t.run(6)
        await ClockCycles(dut.clk, 2)
        got = await ax.read(ERR); assert got == t.err[0] | t.err[1] << 1, f"round {i}: WIN_ERR {got:02b}, turned away: reads {t.err[0]}, writes {t.err[1]}"
        errs[got] += 1
        for bit in (1, 2):                                   # each by itself
            assert await ax.write(ERR, bit) == OKAY
            got &= ~bit; assert await ax.read(ERR) == got and int(dut.win_err.value) == (got != 0), f"round {i}: WIN_ERR after clearing {bit}"
    for ch in (*RD, *(p + "w" for p in WR)):
        for at in ("below", "first", "last", "above"):
            need(f"bursts of {ch} {at}", seen[ch, at], 20)
    need("jobs across an edge", seen["across"], 200); need("beats taken before their address", seen["beat first"], 100)
    need("addresses ahead of their beats, at most", seen["most ahead"], 4)
    for e in range(4): need(f"rounds that ended with WIN_ERR {e}", errs[e], 2)


@cocotb.test(skip=not WIN)
async def full(dut):
    """more than eight addresses ahead of the beats: the ninth waits, none is lost"""
    await fresh(dut)
    ax, h = Lite(dut), dut.u_host
    for a, v in ((W_LO, 5), (W_HI, 5), (CTL, 2)):
        assert await ax.write(a, v) == OKAY
    for i, p in enumerate(WR):
        getattr(dut, p + "awready").value = 1; getattr(dut, p + "wready").value = 1
        n = aws = 0
        for _ in range(30):                                  # odd bursts are outside
            await FallingEdge(dut.clk)
            h.t_awv.value = 1 << i; h.t_awa.value = (5 + (n & 1)) * PAGE << 40 * i
            await ReadOnly(); ok = int(getattr(h, p + "awready").value); n += ok; aws += int(getattr(dut, p + "awvalid").value)
        assert n == aws == 8, f"{p}: {n} addresses went ahead, 8 have a place"
        for b in range(8):
            await FallingEdge(dut.clk)
            h.t_awv.value = 0; h.t_wv.value = 1 << i; h.t_wl.value = 1 << i
            await ReadOnly(); s = int(getattr(dut, p + "wstrb").value)
            assert int(getattr(dut, p + "wvalid").value) and s == (0 if b & 1 else STRB[i]), f"{p}: beat {b}: strobes {s:x}"
        await FallingEdge(dut.clk); h.t_wv.value = 0
    cocotb.log.info("full: eight ahead on each port")


@cocotb.test(skip=not WIN)
async def lock(dut):
    await fresh(dut)
    ax, h = Lite(dut), dut.u_host
    vals = {R_LO: 0x1234567, R_HI: 0x2345678, W_LO: 0x3456789, W_HI: 0x456789A}
    for a, v in vals.items(): assert await ax.write(a, v) == OKAY

    async def same(ctl, what):
        for a, v in {**vals, CTL: ctl}.items():
            got = await ax.read(a); assert got == v, f"{what}: 0x{a:x} reads 0x{got:x}, not 0x{v:x}"
    # while the decoder works: refused after a short wait, never changed, never stuck
    h.t_busy.value = 1; await ClockCycles(dut.clk, 3)
    for a in (*vals, CTL): assert await ax.write(a, 7) == SLVERR, f"0x{a:x} was written while the decoder works"
    await same(0, "a write while the decoder works")
    h.t_busy.value = 0
    for a in (*vals, CTL): assert await ax.write(a, 7, 0b0111) == SLVERR, f"0x{a:x}: three strobes"
    await same(0, "a write with three strobes")
    assert await ax.write(CTL, 0b111) == OKAY
    for a in (*vals, CTL):
        for v in (0, 0xFFFFFFFF): assert await ax.write(a, v) == SLVERR, f"0x{a:x} was written behind the lock"
    await same(7, "behind the lock")
    assert await ax.write(0x008, 1) == OKAY and await ax.write(0x008, 0) == OKAY      # a soft reset of the decoder
    await same(7, "after a soft reset")
    await FallingEdge(dut.clk); h.t_arv.value = 1; await FallingEdge(dut.clk); h.t_arv.value = 0
    await ClockCycles(dut.clk, 3)
    assert await ax.read(ERR) == 1 and await ax.write(ERR, 1) == OKAY and await ax.read(ERR) == 0, "WIN_ERR must still clear behind the lock"
    dut.aresetn.value = 0; await ClockCycles(dut.clk, 2); dut.aresetn.value = 1; await ClockCycles(dut.clk, 50)
    vals = dict.fromkeys(vals, 0)
    await same(0, "after aresetn")
    assert await ax.write(R_LO, 9) == OKAY and await ax.read(R_LO) == 9, "aresetn does not unlock"
    cocotb.log.info("lock: OK")


@cocotb.test(skip=bool(WIN))
async def off(dut):
    await fresh(dut)
    rng, seen = random.Random(8), Count()
    for _ in range(40):
        lo = rng.randrange(1 << 28)
        t = Traffic(dut, rng, ((lo, lo, 0), (lo, lo, 0)), seen); await t.run(6)
        assert not int(dut.win_err.value)
    need("beats taken before their address", seen["beat first"], 20)
    assert await Lite(dut).write(0x40, 5) == OKAY and await Lite(dut).read(0x40) == 5


@cocotb.test()
async def constants(dut):
    """identifiers and quality of service"""
    await fresh(dut)
    got = {n: int(getattr(dut, n).value) for p in ("m_axi_", "m_rf_axi_", "m_rf2_axi_") for n in (p + "arid", p + "arqos", p + "awid", p + "awqos") if hasattr(dut, n)}
    want = {"m_axi_awqos": 3, "m_axi_arqos": 3, "m_rf_axi_awqos": 9, "m_rf_axi_arqos": 6, "m_rf2_axi_arqos": 6} | {n: 5 for n in got if n.endswith("id")}
    assert got == want and len(got) == 10, f"{got}, not {want}"
    cocotb.log.info(f"OK: {STATS}")
