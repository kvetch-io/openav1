"""A minimal AXI4 slave memory for cocotb: the write channels (INCR bursts of whole-bus beats with byte strobes: 8 bytes
on the 64-bit master, the frame state; 64 on reference fetch's, the picture flush; writer() makes the second channel) into
a byte store keyed by address (Pages), the read channels (run_read: INCR bursts of whole-bus beats out of the same store:
8 bytes on the 64-bit master, 64 on reference fetch's; reader() makes the second channel), and a read side for the testbench. Independent handshakes with random ready / valid gaps so
the masters' back-pressure handling is exercised; one write burst at a time, reads up to TS_AXI_OUT ahead with
TS_AXI_LAT cycles of latency (defaults 1 and 0). ReadRate (TS_AXI_RATE) models the memory controller behind one or
two 64-byte read channels as a shared rate of beats a clock (K60-162).
Two knobs for what this memory never did by itself (AV1-22), both off by default:
TS_AXI_HOLD="<prefix>:<ch>=<chance>/<clocks>[,<ch>=..][;<prefix>:..]": before an address or a beat is accepted, or a
response or a read beat given, channel ch (aw, w, b, ar, r) of the port with that prefix (m_axi_, m_rf_axi_, m_rf2_axi_)
stands still for 1 .. clocks clocks, with that chance: ready low for hundreds of clocks, responses in clumps.
TS_AXI_WOUT=n[,<clocks>]: up to n write bursts are taken before the first is answered (default 1: the next address waits
for the response); each is answered in order, at least that many clocks after its last beat, and its bytes are in memory
only from its response on, so a read that overtakes a write sees what was there before.
TS_AXI_AW=wait|first: a slave that looks at a burst's data before it takes its address, on every write port, as AXI allows (a master
may not wait for AWREADY before it raises WVALID): wait: awready stays low until wvalid is up; first: one beat, two or the whole burst is
taken before the address is. aw_late counts the addresses that were taken so.
TS_DRAM=<profile>[,key=value ..] (tb/dram_model.py, K60-272): one DRAM behind all ports in place of TS_AXI_LAT and TS_AXI_RATE, in
clocks of a chip at a given MHz; its out= takes the place of TS_AXI_OUT, and TS_AXI_WOUT defaults to 16."""
import collections
import os
import random
import cocotb
from cocotb.triggers import ReadOnly, RisingEdge, Timer
import dram_model


class Pages:
    """The memory: bytes by address, in pages, with a flag a byte for "written" (2026-12-27, K60-272). It was a dict of single bytes until
    then, about 100 bytes of host memory for each: a 4K simulation with its references took 12 to 14 GB. The dict's operations that the
    benches use are here with the same meaning: a byte nobody wrote is not `in` it, get() gives the default for it, [] raises KeyError.
    put() and take() move whole runs. A subclass that watches single bytes (test_dec_host_bad.py's Guard) overrides them."""
    N = 4096

    def __init__(self):
        self.p = {}                                          # page number -> (bytes, written flags)

    def _page(self, a):
        k = a // self.N
        if k not in self.p:
            self.p[k] = (bytearray(self.N), bytearray(self.N))
        return self.p[k]

    def __contains__(self, a):
        q = self.p.get(a // self.N)
        return q is not None and q[1][a % self.N] != 0

    def get(self, a, d=None):
        q = self.p.get(a // self.N)
        return q[0][a % self.N] if q is not None and q[1][a % self.N] else d

    def __getitem__(self, a):
        v = self.get(a)
        if v is None:
            raise KeyError(a)
        return v

    def __setitem__(self, a, v):
        b, w = self._page(a)
        b[a % self.N], w[a % self.N] = v, 1

    def update(self, d):
        for a, v in d.items():
            self[a] = v

    def put(self, a, data):
        i = 0
        while i < len(data):
            o = (a + i) % self.N
            n = min(self.N - o, len(data) - i)
            b, w = self._page(a + i)
            b[o:o + n], w[o:o + n] = data[i:i + n], b"\1" * n
            i += n

    def take(self, a, n):
        """n bytes inside one page as a little-endian number, or None where a byte was never written (or the run leaves the page)."""
        q, o = self.p.get(a // self.N), a % self.N
        if q is None or o + n > self.N or q[1].find(0, o, o + n) >= 0:
            return None
        return int.from_bytes(q[0][o:o + n], "little")

    def clear(self):
        self.p.clear()

    def __len__(self):
        return sum(w.count(1) for _, w in self.p.values())


class ReadRate:
    """The memory controller behind the 64-byte read channel(s), as a rate (K60-162): the bursts of every channel given
    to it are served in the order their addresses were accepted (the controller answers one AXI ID in order), at no more
    than `rate` beats a clock for all channels together (a token bucket that holds two beats at most); a served beat
    goes to its channel, which hands it to the decoder as before, one beat a clock at most. The controller starts on a
    burst TS_AXI_LAT - 3 clocks after its address (the channel still delivers no sooner than TS_AXI_LAT after it), so
    with one channel and a rate of 1 or more the controller is always ahead of the delivery and the channel behaves
    clock for clock as without this model (rate_waits stays 0: the proof, printed by the benches). Measured rates of
    two channels on the memory twin (docs/reference-prefetch.md section 10.2): 1.38 beats a decoder clock at 80 MHz,
    1.23 at 90; 2.0 = both channels at their own limit, no controller limit."""
    def __init__(self, clk, rate, lat):
        self.clk = clk
        self.rate = float(rate)
        self.lead = max(0, lat - 3)
        self.order = collections.deque()    # [channel, beats left, first cycle it may be served]
        self.tokens = 0.0
        self.cycle = 0
        self.served = 0

    def accept(self, chan, length):
        self.order.append([chan, length, self.cycle + self.lead])

    async def run(self):
        while True:
            await RisingEdge(self.clk)
            self.cycle += 1
            self.tokens = min(2.0, self.tokens + self.rate)
            while self.tokens >= 1.0 and self.order and self.cycle >= self.order[0][2]:
                e = self.order[0]
                e[0].issued += 1
                e[1] -= 1
                self.tokens -= 1.0
                self.served += 1
                if e[1] == 0:
                    self.order.popleft()

    @staticmethod
    def share(readers):
        """With TS_AXI_RATE=<beats a clock> set: one controller for these read channels (start before their
        run_read()); returns it, or None without the variable (the channels then run as they always did)."""
        if not os.environ.get("TS_AXI_RATE"):
            return None
        ctl = ReadRate(readers[0].clk, float(os.environ["TS_AXI_RATE"]), int(os.environ.get("TS_AXI_LAT", "0")))
        for r in readers:
            r.ctl = ctl
        cocotb.start_soon(ctl.run())
        return ctl


class AxiMem:
    PROT = "010"                                             # non-secure, unprivileged, data: dec_host's AXI_PROT
    fold_hits = 0                                            # of these, with the caches' second index
    aw_late = 0                                              # addresses taken only after their data was seen (TS_AXI_AW), all ports
    cache_hits = 0                                           # lines the reference caches delivered and watch_cache found right
    import os as _os
    fill = int(_os.environ.get("TS_MEM_FILL", "0"), 0) & 0xFF   # unwritten bytes read as this (TS_MEM_FILL=0x5a: poison, 2026-10-31)
    def __init__(self, dut, clk, prefix="m_axi_", seed=1, stall=0.3):
        self.dut = dut
        self.clk = clk
        self.p = prefix
        self.mem = Pages()                  # byte address -> value
        self.bursts = 0
        self.beats = 0
        self.errors = []
        self.rng = random.Random(seed)
        self.stall = stall
        self.ctl = None                     # ReadRate: the controller's rate shared with the other 64-byte read channel
        self.issued = 0                     # read beats the controller has served this channel (ReadRate)
        self.read_beats = 0
        self.read_bursts = 0
        self.hold = {}                      # TS_AXI_HOLD: channel -> (chance, clocks) for this port
        self.holds = 0
        self.aw_mode = os.environ.get("TS_AXI_AW", "")
        assert self.aw_mode in ("", "wait", "first"), f"TS_AXI_AW={self.aw_mode}: wait or first"
        self.bad_write = None               # an address: the write burst that covers it is answered SLVERR
        self.bad_writes = 0
        self.bad_reads = False              # every read beat is answered SLVERR, with the right data
        self.bad_range = None               # (first, past the last) address: the read beats that touch it are answered SLVERR
        self.rq, self.rnow = (), None       # run_read: bursts taken and waiting; the address of the one being answered
        for part in filter(None, os.environ.get("TS_AXI_HOLD", "").split(";")):
            port, _, chans = part.partition(":")
            if port == prefix:
                for c in chans.split(","):
                    ch, _, v = c.partition("=")
                    assert ch in ("aw", "w", "b", "ar", "r"), f"TS_AXI_HOLD: no channel {ch}"
                    self.hold[ch] = (float(v.split("/")[0]), int(v.split("/")[1]))
        self.hrng = random.Random(1000 * seed + int(os.environ.get("TS_AXI_HOLD_SEED", "0")))   # its own: the stalls above stay as they were
        self.dram = None                    # dram_model.Dram shared by the ports (TS_DRAM)
        self.rate_waits = 0                 # clocks a beat waited for the controller's rate (ReadRate)
        # a master may have only the write or only the read channels (ref_fetch: read only)
        for name in ("awready", "wready", "bvalid", "bresp", "arready", "rvalid", "rdata", "rresp", "rlast"):
            try:
                self.sig(name).value = 0
            except AttributeError:
                pass

    @staticmethod
    def dram_behind(ports, log):
        """With TS_DRAM set: one DRAM for these ports (before their run() / run_read()); returns it, or None without the variable."""
        d = dram_model.from_env(log)
        if d is None:
            return None
        assert not os.environ.get("TS_AXI_RATE") and not int(os.environ.get("TS_AXI_LAT", "0")), "TS_DRAM has the latency and the rate: no TS_AXI_LAT or TS_AXI_RATE beside it"
        for m in ports:
            m.dram = d

        async def ticks():
            while True:
                await RisingEdge(ports[0].clk)
                d.tick()
        cocotb.start_soon(ticks())
        return d

    def reader(self, prefix, seed=2):
        """A second read channel on the same memory (reference fetch's 64-byte one beside the 64-bit master): its own
        handshakes and stalls, the same bytes, errors and slow() rule. Start its run_read()."""
        r = AxiMem(self.dut, self.clk, prefix=prefix, seed=seed, stall=self.stall)
        r.mem = self.mem
        r.errors = self.errors
        r.slow = lambda a: (self.slow(a) if getattr(self, "slow", None) else 0)
        return r

    def writer(self, prefix, seed=3):
        """A second write channel on the same memory (the picture flush's 64-byte one beside the 64-bit master's):
        its own handshakes and stalls, the same bytes and errors. Start its run()."""
        w = AxiMem(self.dut, self.clk, prefix=prefix, seed=seed, stall=self.stall)
        w.mem = self.mem
        w.errors = self.errors
        return w

    def sig(self, name):
        return getattr(self.dut, self.p + name)

    def check_prot(self, ch, addr):
        """dec_host's AxPROT on this burst: PROT on every port (AV1-32). The modules inside it have no such ports."""
        if not hasattr(self.dut, "s_axi_awaddr"):
            return
        v = str(self.sig(ch + "prot").value)
        if v != self.PROT:
            self.errors.append(f"{self.p}{ch}prot {v} at 0x{addr:x}, not {self.PROT}")

    async def held(self, ch):
        """TS_AXI_HOLD: the pause of channel ch, if this one is held."""
        if ch in self.hold and self.hrng.random() < self.hold[ch][0]:
            self.holds += 1
            for _ in range(self.hrng.randint(1, self.hold[ch][1])):
                await RisingEdge(self.clk)

    async def answer(self, q):
        """The write responses of TS_AXI_WOUT > 1: in order, each burst's bytes into memory with its response."""
        s = self.sig
        while True:
            while not q or self.wcycle < q[0][0]:
                await RisingEdge(self.clk)
            while self.rng.random() < self.stall:
                await RisingEdge(self.clk)
            await self.held("b")
            await Timer(1, "ns")
            self.mem.update(q[0][1])
            s("bvalid").value = 1
            s("bresp").value = q[0][2]
            while True:
                await ReadOnly()
                if int(s("bready").value) == 1:
                    break
                await RisingEdge(self.clk)
            await RisingEdge(self.clk)
            await Timer(1, "ns")
            s("bvalid").value = 0
            q.popleft()
            self.bursts += 1

    async def beat(self):
        """One write beat, taken: (data, strobes, last)."""
        s = self.sig
        while self.rng.random() < self.stall:
            await RisingEdge(self.clk)
        await self.held("w")
        while self.dram and not self.dram.write_room():
            self.dram.port(self.p + "w")["wwait"] += 1
            await RisingEdge(self.clk)
        s("wready").value = 1
        while True:
            await ReadOnly()
            if int(s("wvalid").value) == 1:
                got = int(s("wdata").value), int(s("wstrb").value), int(s("wlast").value)
                break
            await RisingEdge(self.clk)
        await RisingEdge(self.clk)
        await Timer(1, "ns")
        s("wready").value = 0
        return got

    async def data_first(self):
        """TS_AXI_AW: with awready low, until the next burst's first beat is offered (wait), or until some of its beats are taken: these."""
        early = []
        if self.aw_mode == "wait":
            while True:
                await ReadOnly()
                if int(self.sig("wvalid").value) == 1:
                    break
                await RisingEdge(self.clk)
            await RisingEdge(self.clk)
            await Timer(1, "ns")
        else:
            n = self.hrng.choice((1, 2, 256))
            while len(early) < n and not (early and early[-1][2]):
                early.append(await self.beat())
        AxiMem.aw_late += 1
        return early

    async def run(self):
        s = self.sig
        wout, _, wlat = os.environ.get("TS_AXI_WOUT", "16" if self.dram else "1").partition(",")
        wout, wlat = int(wout), int(wlat or 0)
        q = collections.deque()             # TS_AXI_WOUT: [cycle of the earliest response, bytes]
        self.wcycle = 0
        self.wout_max = 0
        if wout > 1:
            async def ticks():
                while True:
                    await RisingEdge(self.clk)
                    self.wcycle += 1
            cocotb.start_soon(ticks())
            cocotb.start_soon(self.answer(q))
        nb = len(s("wdata")) // 8            # bytes a beat = the write data bus
        wsize = nb.bit_length() - 1
        while True:
            # address
            while self.rng.random() < self.stall or len(q) >= wout:
                await RisingEdge(self.clk)
            await self.held("aw")
            early = await self.data_first() if self.aw_mode else []
            s("awready").value = 1
            while True:
                await ReadOnly()
                if int(s("awvalid").value) == 1:
                    addr = int(s("awaddr").value)
                    length = int(s("awlen").value) + 1
                    size = int(s("awsize").value)
                    burst = int(s("awburst").value)
                    self.check_prot("aw", addr)
                    break
                await RisingEdge(self.clk)
            await RisingEdge(self.clk)
            await Timer(1, "ns")
            s("awready").value = 0
            if size != wsize or burst != 1:
                self.errors.append(f"burst at 0x{addr:x}: size {size} burst {burst}")
            if addr & (nb - 1):
                self.errors.append(f"write burst at 0x{addr:x}: not aligned to its {nb}-byte beats")
            if (addr & 0xFFF) + nb * length > 0x1000:
                self.errors.append(f"burst at 0x{addr:x} of {length} beats crosses 4 KB")
            # data
            a = addr & ~(nb - 1)
            into = self.mem if wout == 1 else {}
            for i in range(length):
                data, strb, last = early[i] if i < len(early) else await self.beat()
                if last != (1 if i == length - 1 else 0):
                    self.errors.append(f"burst at 0x{addr:x}: wlast on beat {i} of {length}")
                for b in range(nb):
                    if strb >> b & 1:
                        into[a + b] = (data >> (8 * b)) & 0xFF
                a += nb
                self.beats += 1
                if self.dram and (a % dram_model.G == 0 or i == length - 1):
                    a0 = max((a - 1) // dram_model.G * dram_model.G, addr & ~(nb - 1))
                    self.dram.write(self.p + "w", a0, a - a0)
            if len(early) > length:
                self.errors.append(f"burst at 0x{addr:x}: {len(early)} beats came before its address, it has {length}")
            # response
            resp = 2 if self.bad_write is not None and addr <= self.bad_write < a else 0
            self.bad_writes += resp >> 1
            if wout > 1:
                if self.dram:                                # the controller answers when it has the burst
                    wlat = int(self.dram.p["fix"] / self.dram.tck)
                q.append((self.wcycle + wlat, into, resp))
                self.wout_max = max(self.wout_max, len(q))
                continue
            await self.held("b")
            while self.rng.random() < self.stall:
                await RisingEdge(self.clk)
            s("bvalid").value = 1
            s("bresp").value = resp
            while True:
                await ReadOnly()
                if int(s("bready").value) == 1:
                    break
                await RisingEdge(self.clk)
            await RisingEdge(self.clk)
            await Timer(1, "ns")
            s("bvalid").value = 0
            self.bursts += 1

    async def run_read(self):
        """Serve the read channels: INCR bursts of whole-bus beats from self.mem (unwritten bytes read fill). Up to
        TS_AXI_OUT bursts are accepted ahead (default 1: one at a time, as before 2026-11-03) and each is answered
        TS_AXI_LAT cycles (default 0) after its address was accepted, in order (one ID). TS_AXI_ARGAP=n (default 0):
        on a 64-byte port (reference fetch's) an address is accepted no sooner than n cycles after the one before, as
        the U200's smartconnect does with n = 4 (measured on the memory twin, 2026-11-27, K60-110). TS_AXI_LAT=48 TS_AXI_OUT=16
        is the U200's XDMA / DDR4 path as measured on 2026-11-02 (docs/reference-prefetch.md): the configuration that
        shows what the pipelined ref_fetch buys; the default keeps the quick answers the suites always had."""
        lat = int(os.environ.get("TS_AXI_LAT", "0"))
        out = max(1, int(os.environ.get("TS_AXI_OUT", "1")))
        s = self.sig
        nb = len(s("rdata")) // 8            # bytes a beat = the read data bus (8: the 64-bit master; 64: reference fetch's)
        argap = int(os.environ.get("TS_AXI_ARGAP", "0")) if nb == 64 else 0
        last_ar = -argap
        self.rsize = nb.bit_length() - 1
        q = self.rq = collections.deque()
        toks = collections.deque()           # TS_DRAM: the bursts' tokens, as q
        self.cycle = 0
        self.in_flight = 0

        async def ticks():
            while True:
                await RisingEdge(self.clk)
                self.cycle += 1

        async def ar_side():
            nonlocal last_ar
            while True:
                while len(q) + self.in_flight >= (self.dram.p["out"] if self.dram else out) or self.cycle < last_ar + argap - 1 or self.rng.random() < self.stall:
                    await RisingEdge(self.clk)
                await self.held("ar")
                s("arready").value = 1
                while True:
                    await ReadOnly()
                    if int(s("arvalid").value) == 1:
                        addr = int(s("araddr").value)
                        length = int(s("arlen").value) + 1
                        size = int(s("arsize").value)
                        burst = int(s("arburst").value)
                        self.check_prot("ar", addr)
                        break
                    await RisingEdge(self.clk)
                await RisingEdge(self.clk)
                await Timer(1, "ns")
                s("arready").value = 0
                if size != self.rsize or burst != 1:
                    self.errors.append(f"read burst at 0x{addr:x}: size {size} burst {burst}")
                if addr & (nb - 1):
                    self.errors.append(f"read burst at 0x{addr:x}: unaligned")
                if (addr & 0xFFF) + nb * length > 0x1000:
                    self.errors.append(f"read burst at 0x{addr:x} of {length} beats crosses 4 KB")
                q.append((addr & ~(nb - 1), length, self.cycle))
                if self.dram:
                    toks.append(self.dram.read(self.p + "r", addr & ~(nb - 1), length, nb))
                last_ar = self.cycle
                if self.ctl:
                    self.ctl.accept(self, length)

        cocotb.start_soon(ticks())
        cocotb.start_soon(ar_side())
        cache = getattr(getattr(self.dut, "g_rcache", None), {"m_rf_axi_": "u_rf", "m_rf2_axi_": "u_rf2"}.get(self.p, "-"), None)
        if cache is not None:
            cocotb.start_soon(self.watch_cache(cache.u_shadow))
        while True:
            while not q:
                await RisingEdge(self.clk)
            a, length, t0 = q.popleft()
            self.in_flight = 1; self.rnow = a; self.rend, self.rt0 = a + nb * length, t0
            slow = getattr(self, "slow", None)               # slow(address) -> extra cycles for that burst (a test's choice)
            while self.cycle < t0 + lat + (slow(a) if slow else 0):
                await RisingEdge(self.clk)
            for i in range(length):
                while self.dram and not self.dram.ready(toks[0], i):
                    self.rate_waits += 1
                    await RisingEdge(self.clk)
                while self.ctl and self.issued <= self.read_beats:   # the controller has not served this beat yet
                    self.rate_waits += 1
                    await RisingEdge(self.clk)
                while self.rng.random() < self.stall:
                    await RisingEdge(self.clk)
                await self.held("r")
                data = self.mem.take(a, nb)
                if data is None:                             # a byte nobody wrote, or a watched memory: byte by byte
                    data = 0
                    for b in range(nb):
                        data |= self._get(a + b) << (8 * b)
                s("rvalid").value = 1
                s("rdata").value = data
                s("rresp").value = 2 if self.bad_reads or (self.bad_range and self.bad_range[0] < a + nb and a < self.bad_range[1]) else 0
                s("rlast").value = 1 if i == length - 1 else 0
                while True:
                    await ReadOnly()
                    if int(s("rready").value) == 1:
                        break
                    await RisingEdge(self.clk)
                await RisingEdge(self.clk)
                await Timer(1, "ns")
                s("rvalid").value = 0
                s("rlast").value = 0
                a += nb
                self.read_beats += 1
            if self.dram:
                self.dram.finish(self.p + "r", toks.popleft())
            self.in_flight = 0; self.rnow = None
            self.read_bursts += 1

    async def watch_cache(self, sh):
        """The reference cache's hits against memory (K60-281, tb/ref_cache_shadow.sv): the data the decoder got from a cached line must be what
        memory holds now, so a line kept too long fails here, whatever the picture makes of it."""
        n = 0
        while True:
            await RisingEdge(sh.hit_v)
            while True:
                await ReadOnly()
                if int(sh.hit_v.value) == 0:
                    break
                a, d = int(sh.hit_a.value), int(sh.hit_d.value)
                now = self.mem.take(a, 64)
                if now is None:
                    now = sum(self._get(a + b) << (8 * b) for b in range(64))
                assert d == now, f"ref_cache: stale line at 0x{a:x} ({self.p}, hit {n}): {d:0128x}, memory has {now:0128x}"
                n += 1; AxiMem.cache_hits += 1; AxiMem.fold_hits += int(sh.fold_q.value)
                await Timer(1, "ps")
                sh.seen.value = n
                await RisingEdge(self.clk)

    def reads_owed(self, lo, hi):
        """Read bursts from [lo, hi) taken and not answered to the end."""
        return sum(lo <= e[0] < hi for e in self.rq) + (self.rnow is not None and lo <= self.rnow < hi)

    def _get(self, a):
        """A byte for the read channel; with TS_MEM_FILL set, a read of a byte nobody wrote is logged (the first 24,
        then counted): the decoder reading memory the stream never produced (2026-10-31, test5466 after test5366)."""
        if a in self.mem:
            return self.mem[a]
        if self.fill:
            self.unwritten = getattr(self, "unwritten", 0) + 1
            if self.unwritten <= 24:
                print(f"[axi] UNWRITTEN read at 0x{a:010x} (#{self.unwritten})", flush=True)
            elif self.unwritten == 25:
                print("[axi] UNWRITTEN reads: more (counting only)", flush=True)
        return self.fill

    def read(self, addr, n):
        return bytes(self.mem.get(addr + i, self.fill) for i in range(n))

    def load(self, addr, data):
        """Place bytes in memory (the testbench's reference pictures)."""
        self.mem.put(addr, data)

    def written(self):
        return len(self.mem)
