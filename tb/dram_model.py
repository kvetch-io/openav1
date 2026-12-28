"""One DRAM behind all AXI ports of the bench (K60-272, docs/chip-dram.md): what the decoder's memory looks like in clocks of
the chip, not of the card. Simulation only; off unless TS_DRAM is set.

TS_DRAM=<profile>[,key=value ...], times in ns and rates in bytes a ns, turned into decoder clocks by mhz:
  lp4x    LPDDR4X-4266 x32, two 16-bit channels, the decoder's own memory (330 MHz clock)
  shared  the same chips in an SoC: a longer way to the controller and other traffic at bg bytes a ns
  lp5     LPDDR5-6400 x32, two 16-bit channels, the decoder's own memory
  card    the FPGA card's DDR4 and shell at 90 MHz (check of the model against docs/reference-prefetch.md section 10)
  today   the bench's usual card-like memory (TS_AXI_LAT=32 TS_AXI_OUT=16) said in these terms
  ideal   no DRAM limits: a fixed latency only (fix), for sweeps

The model, per DRAM channel: a queue of 64-byte accesses, reads before writes with the writes drained in batches; of the first
`win` accesses the oldest whose row is open goes first; a row is opened for the oldest access of its bank, in several banks at once, inside tRRD / tFAW / tRC; a refresh of all banks every tREFI stops the channel for tRFC. fix is the way there and back
outside the DRAM (interconnect, clock crossings, controller, PHY), half before and half after the queue; jit adds 0 .. jit ns to a burst's.
cache: a what-if, not RTL: that many KB of 64-byte lines (least recently used goes first) in front of each 64-byte read port; a line in it, or on its
way, is not asked for again and is there chit ns after the request or with the line. ways=4 (8, ..): the organisation K60-281 proposes, sets of that
many lines, tree pseudo LRU, the address bits above a megabyte folded into the set; 0: one set (ideal).
grp, grps: the FPGA's controller only: it has one machine a bank group (address bits 7:6), which takes an access grp ns after the one
before it, or grps when that one was the 64 bytes before in the group (a run of addresses).
Not modelled: per-bank refresh, bank groups' longer CAS spacing on LPDDR5, command bus conflicts, low-power exits, ECC.

Each AXI port gets its answers in the order it asked (one ID). A write is answered when the controller has all its beats
(plus fix): from then on every later read sees it. A port's writes wait when wbuf accesses are in the controller already."""
import collections
import os
import random

PROFILES = {
    # LPDDR4X: Micron 200b x16/x32 LPDDR4/LPDDR4X datasheet: RL 36 x 0.469 ns + tDQSCK about 2 ns, tRCD 18, tRPpb 18, tRAS 42, tRRD 7.5,
    # tFAW 30, tWTR 10, tRFCab 280 (8 Gb a channel), tREFI 3904, 8 banks of 2 KB pages; WL 18
    "lp4x": dict(mhz=330, ch=2, rate=8.533, banks=8, page=2048, rl=18.9, wl=8.4, trcd=18, trp=18, tras=42, trrd=7.5, tfaw=30, twtr=10,
                 trfc=280, trefi=3904, fix=60, jit=0, bg=0, win=32, wbuf=32, grp=0),
    # LPDDR5: 16 banks of 2 KB and tRFCab 210 at 8 Gb a channel (Micron 315b tables 3, 4); RL 21.25, tRCD 18, tRP 18, tRAS 42, tRRD 5, tFAW 20,
    # tWTR 6.25 / 12 as gem5's LPDDR5_6400_1x16_BG_BL32 has them; WL assumed
    "lp5": dict(mhz=330, ch=2, rate=12.8, banks=16, page=2048, rl=21.3, wl=11.3, trcd=18, trp=18, tras=42, trrd=5, tfaw=20, twtr=10,
                trfc=210, trefi=3906, fix=60, jit=0, bg=0, win=32, wbuf=32, grp=0),
    # DDR4-2400 x64 (ECC beside it) behind the 300 MHz controller; grp and grps are fitted to the memory twin (docs/chip-dram.md)
    "card": dict(mhz=90, ch=1, rate=19.2, banks=16, page=8192, rl=14.2, wl=10, trcd=14.2, trp=14.2, tras=32, trrd=5, tfaw=20, twtr=7.5,
                 trfc=350, trefi=7800, fix=220, jit=0, bg=0, win=16, wbuf=64, grp=28.5, grps=13),
    "ideal": dict(mhz=330, ch=1, rate=1e6, banks=1 << 20, page=1 << 30, rl=0, wl=0, trcd=0, trp=0, tras=0, trrd=0, tfaw=0, twtr=0,
                  trfc=0, trefi=1e12, fix=150, jit=0, bg=0, win=64, wbuf=64, grp=0),
}
for _p in PROFILES.values():
    _p.setdefault("grps", _p["grp"])
    _p["cache"], _p["chit"], _p["ways"] = 0, 12, 0           # no cache; 4 clocks at 330 MHz; one set
    _p["out"] = 64                                           # read bursts a port takes ahead (64: the decoder's own limits count)
PROFILES["today"] = dict(PROFILES["ideal"], fix=97, out=16)  # the bench's card-like memory: 32 clocks, 16 reads in flight, no rate
PROFILES["shared"] = dict(PROFILES["lp4x"], fix=105, jit=20, bg=5.1)
G = 64                                                       # bytes an access


class Acc:
    __slots__ = ("arr", "bank", "row", "wr", "tok", "i", "port", "at", "when", "also")

    def __init__(self, arr, bank, row, wr, tok, i, port, at=0):
        self.arr, self.bank, self.row, self.wr, self.tok, self.i, self.port, self.at = arr, bank, row, wr, tok, i, port, at
        self.when, self.also = None, []                      # when the data is back; (token, index) of later reads of the same line


class Tok:
    """A read burst: done[i] = when its i-th access is back at the port (None: not served yet)."""
    __slots__ = ("addr", "beats", "nb", "done", "t0", "first")

    def __init__(self, addr, beats, nb, n, t0):
        self.addr, self.beats, self.nb, self.done, self.t0, self.first = addr, beats, nb, [None] * n, t0, addr // G


class Chan:
    def __init__(self, p, k):
        self.p, self.k = p, k
        self.rq, self.wq = collections.deque(), collections.deque()
        self.open = {}                                       # bank -> row
        self.ready = {}                                      # bank -> when its open row takes a column command
        self.act = {}                                        # bank -> last activate
        self.used = {}                                       # bank -> end of its last data
        self.acts = collections.deque([-1e9] * 4, maxlen=4)
        self.free = 0.0                                      # data bus
        self.block = 0.0
        self.ref = p["trefi"] * (0.5 + 0.5 * k)
        self.drain = False
        self.last_wr = False
        self.grp = [(-1e9, -1)] * 4                           # bank group -> start and address of its last access
        self.busy = 0.0
        self.acc = self.acts_n = self.refs = 0

    def group_at(self, a):
        """When the machine of the access's bank group takes it."""
        t, at = self.grp[a.at & 3]
        return t + self.p["grps" if a.at == at + 4 else "grp"]

    def serve(self, t, t1, done):
        p = self.p
        if t >= self.ref and self.free < t1:                 # the bus is free: refresh now (owed since self.ref)
            self.block = max(t, self.free) + p["trfc"]          # (precharge time left out)
            self.ref += p["trefi"]
            self.open.clear()
            self.refs += 1
        if self.block > t:
            if self.block >= t1:
                return
            t = self.block
        while self.free < t1:
            nw = len(self.wq)
            if self.drain:
                self.drain = nw > 0 and (nw > p["wbuf"] // 8 or not self.rq)
            elif nw >= p["wbuf"] // 2 or (nw and not self.rq):
                self.drain = True
            q = self.wq if self.drain else self.rq
            if not q:
                return
            n = min(len(q), p["win"])
            best, bi, claimed = None, -1, set()
            for i in range(n):
                a = q[i]
                b = a.bank
                if p["grp"] and self.group_at(a) >= t1:       # its group's machine is busy; the others go on
                    continue
                if self.open.get(b) == a.row:
                    if self.ready[b] < t1 and best is None:
                        best, bi = a, i
                    claimed.add(b)
                elif b not in claimed:                       # nobody older wants the row that is open there: open this one's
                    claimed.add(b)
                    ta = max(t, self.acts[-1] + p["trrd"], self.acts[0] + p["tfaw"])
                    was = b in self.open
                    if was:
                        ta = max(ta, self.act[b] + p["tras"] + p["trp"], self.used.get(b, 0) + p["trp"])
                    if ta < t1:
                        self.acts.append(ta)
                        self.acts_n += 1
                        self.act[b] = ta
                        self.open[b] = a.row
                        self.ready[b] = ta + p["trcd"]
                        if self.ready[b] < t1 and best is None:
                            best, bi = a, i
            if best is None:
                return
            start = max(self.free, self.ready[best.bank], t)
            if best.wr != self.last_wr:                      # bus turnaround: write to read, or read to write
                gap = p["wl"] + p["twtr"] if self.last_wr else max(0.0, p["rl"] - p["wl"] + 2)   # between column commands
                start = max(start, self.free + gap)
                self.last_wr = best.wr
            if p["grp"]:
                start = max(start, self.group_at(best))
                self.grp[best.at & 3] = (start, best.at)
            end = start + G / p["rate"]
            self.free = end
            self.used[best.bank] = end
            self.busy += G / p["rate"]
            self.acc += 1
            del q[bi]
            done(best, end)


class Lines:
    """The lines a port's cache holds, line -> the access that brought it. tools/cache_replay.cpp's idx=hi14 repl=plru; ways 0: one set, true LRU."""

    def __init__(self, kb, ways):
        self.n, self.ways, self.d = kb * 1024 // G, ways, collections.OrderedDict()
        if ways:
            self.sets = self.n // ways
            self.sb = self.sets.bit_length() - 1
            assert self.sets == 1 << self.sb and ways & (ways - 1) == 0, "cache: sets and ways are powers of two"
            self.way = [[None] * ways for _ in range(self.sets)]
            self.tree = [[0] * ways for _ in range(self.sets)]    # node n's bit: the half to replace next

    def set_of(self, line):
        return (line ^ line >> 14 ^ line >> 14 + self.sb ^ line >> 14 + 2 * self.sb) & self.sets - 1

    def touch(self, s, w):
        n = w + self.ways
        while n > 1:
            self.tree[s][n >> 1] = 1 - (n & 1)
            n >>= 1

    def get(self, line):
        a = self.d.get(line)
        if a is not None:
            if self.ways:
                s = self.set_of(line)
                self.touch(s, self.way[s].index(line))
            else:
                self.d.move_to_end(line)
        return a

    def put(self, line, a):
        self.d[line] = a
        if not self.ways:
            if len(self.d) > self.n:
                self.d.popitem(last=False)
            return
        s = self.set_of(line)
        if None in self.way[s]:
            w = self.way[s].index(None)
        else:
            n = 1
            while n < self.ways:
                n = 2 * n + self.tree[s][n]
            w = n - self.ways
            del self.d[self.way[s][w]]
        self.way[s][w] = line
        self.touch(s, w)

    def drop(self, line):
        if self.d.pop(line, None) is not None and self.ways:
            s = self.set_of(line)
            self.way[s][self.way[s].index(line)] = None


class Dram:
    def __init__(self, spec, log=print):
        name, *kv = spec.split(",")
        self.name, self.p = name, dict(PROFILES[name])
        for s in kv:
            k, _, v = s.partition("=")
            assert k in self.p, f"TS_DRAM: no parameter {k}"
            self.p[k] = int(v) if k in ("ch", "banks", "page", "win", "wbuf", "out", "cache", "ways") else float(v)
        self.tck = 1000.0 / self.p["mhz"]
        self.t = 0.0
        self.rng = random.Random(272)
        self.ch = [Chan(self.p, k) for k in range(self.p["ch"])]
        self.inq = collections.deque()                       # accesses on their way to the queues (in time order a port; one fix for all)
        self.lines = {}                                      # port -> its cache: line -> the access that brought it
        self.hits = self.looks = 0
        self.bg_owed = 0.0
        self.bg_out = 0
        self.wout = 0                                        # the ports' write accesses inside
        self.log = log
        self.tot = collections.Counter()                     # what the stretches before the last start() had
        self.ports = None
        self.start()

    def start(self):
        """The counters from here on."""
        if self.ports is not None:
            self.tot = self.totals()
        self.t_start = self.t
        self.ports = {}                                      # name -> dict(reads, rbytes, wbytes, lat, occ, max, wwait)
        self.pend = {} if not hasattr(self, "pend") else self.pend
        self.bg_bytes = 0
        self.hits = self.looks = 0
        for c in self.ch:
            c.busy, c.acc, c.acts_n, c.refs = 0.0, 0, 0, 0

    def totals(self):
        """The whole run's counts for a bench's OK line (OK_NEED: a suite with TS_DRAM must show that the memory was modelled)."""
        n = collections.Counter(self.tot)
        n["dram_refreshes"] += sum(c.refs for c in self.ch)
        n["dram_opened"] += sum(c.acts_n for c in self.ch)       # rows opened, and accesses served (the others' too)
        n["dram_served"] += sum(c.acc for c in self.ch)
        for name, q in self.ports.items():
            if name.startswith("m_rf"):                          # reference fetch's ports: lines asked of the memory, clocks they took
                n["ref_lines"] += q["rbytes"] // G
                n["ref_reads"] += q["reads"]
                n["ref_clocks"] += int(q["lat"] / self.tck)
        return n

    def port(self, name):
        if name not in self.ports:
            self.ports[name] = dict(reads=0, rbytes=0, wbytes=0, lat=0.0, lmax=0.0, occ=0, busy=0, max=0, wwait=0)
        return self.ports[name]

    def place(self, addr):
        n = self.p["ch"]
        if n == 2:
            k = (addr >> 8 ^ addr >> 13) & 1                 # 256 bytes a channel, then the other
            a = (addr >> 9) << 8 | (addr & 255)
        else:
            k, a = 0, addr
        pg = a // self.p["page"]
        nb = self.p["banks"]
        return k, (pg ^ pg // nb) % nb, pg // nb

    def add(self, addr, nbytes, wr, tok, port):
        arr = self.t + self.p["fix"] / 2 + (self.rng.random() * self.p["jit"] if self.p["jit"] else 0)
        if self.inq and self.inq[-1][0] > arr:
            arr = self.inq[-1][0]                            # the way in keeps the order
        for i in range((addr % G + nbytes + G - 1) // G):
            k, b, r = self.place(addr + i * G)
            a, line = Acc(arr, b, r, wr, tok, i, port, addr // G + i), addr // G + i
            if self.p["cache"]:
                if wr:
                    for c in self.lines.values():
                        c.drop(line)
                elif tok.nb == G:
                    c = self.lines.get(port) or self.lines.setdefault(port, Lines(self.p["cache"], self.p["ways"]))
                    self.looks += 1
                    old = c.get(line)
                    if old:
                        self.hits += 1
                        if old.when is None:
                            old.also.append((tok, i))
                        else:
                            tok.done[i] = max(self.t + self.p["chit"], old.when)
                        continue
                    c.put(line, a)
            self.inq.append((arr, k, a))

    def read(self, port, addr, beats, nb):
        n = (addr % G + beats * nb + G - 1) // G
        tok = Tok(addr, beats, nb, n, self.t)
        self.add(addr, beats * nb, False, tok, port)
        q = self.port(port)
        q["reads"] += 1
        q["rbytes"] += beats * nb
        self.pend[port] = self.pend.get(port, 0) + 1
        return tok

    def ready(self, tok, i):
        """Is beat i of the burst back?"""
        d = tok.done[(tok.addr + i * tok.nb) // G - tok.first]
        return d is not None and d <= self.t

    def finish(self, port, tok):
        """The burst's last beat was given to the decoder."""
        q = self.port(port)
        lat = max(tok.done) - tok.t0
        q["lat"] += lat
        q["lmax"] = max(q["lmax"], lat)
        self.pend[port] -= 1

    def write_room(self):
        return self.wout < self.p["wbuf"] * self.p["ch"]

    def write(self, port, addr, nbytes):
        self.add(addr, nbytes, True, None, port)
        self.wout += 1
        self.port(port)["wbytes"] += nbytes

    def back(self, a, end):
        if a.wr:
            if a.port is None:
                self.bg_out -= 1
            else:
                self.wout -= 1
            return
        if a.port is None:
            self.bg_out -= 1
            return
        a.when = a.tok.done[a.i] = end + self.p["rl"] + self.p["fix"] / 2
        for tok, i in a.also:
            tok.done[i] = a.when
        a.also = []

    def tick(self):
        """One decoder clock."""
        t, p = self.t, self.p
        t1 = t + self.tck
        if p["bg"]:                                          # the others in the SoC: bursts of 256 bytes at random places, two reads a write
            self.bg_owed = min(self.bg_owed + p["bg"] * self.tck, 4096)
            while self.bg_owed >= 256 and self.bg_out < 64:
                self.bg_owed -= 256
                self.bg_bytes += 256
                a, wr = 0x2_0000_0000 + 256 * self.rng.randrange(1 << 22), self.rng.random() < 1 / 3
                for i in range(4):
                    k, b, r = self.place(a + 64 * i)
                    (self.ch[k].wq if wr else self.ch[k].rq).append(Acc(t, b, r, wr, None, i, None))
                    self.bg_out += 1
        while self.inq and self.inq[0][0] < t1:
            _, k, a = self.inq.popleft()
            (self.ch[k].wq if a.wr else self.ch[k].rq).append(a)
        for c in self.ch:
            if c.rq or c.wq or t >= c.ref:
                c.serve(t, t1, self.back)
        for n, k in self.pend.items():
            if k:
                q = self.port(n)
                q["occ"] += k
                q["busy"] += 1
                if k > q["max"]:
                    q["max"] = k
        self.t = t1

    def report(self, tag):
        clk = max(1.0, (self.t - self.t_start) / self.tck)
        tot = sum(q["rbytes"] + q["wbytes"] for q in self.ports.values())
        busy = sum(c.busy for c in self.ch) / len(self.ch) / (self.t - self.t_start or 1)
        self.log(f"[dram] {tag}: {self.name} {clk:.0f} clocks, decoder {tot} bytes = {tot / clk:.1f} a clock, others {self.bg_bytes / clk:.1f}; "
                 f"data buses busy {100 * busy:.1f} %, accesses an activate {sum(c.acc for c in self.ch) / max(1, sum(c.acts_n for c in self.ch)):.2f}, refreshes {sum(c.refs for c in self.ch)}")
        if self.p["cache"]:
            self.log(f"[dram] {tag}: cache {self.p['cache']} KB a port{', %d ways' % self.p['ways'] if self.p['ways'] else ''}: {self.hits} of {self.looks} beats not asked for")
        for n in sorted(self.ports):
            q = self.ports[n]
            r = max(1, q["reads"])
            self.log(f"[dram] {tag}: port {n} reads {q['reads']} bytes {q['rbytes']} latency {q['lat'] / r / self.tck:.1f} clocks (max {q['lmax'] / self.tck:.0f}), "
                     f"in flight {q['occ'] / max(1, q['busy']):.1f} over {q['busy']} clocks (max {q['max']}); written {q['wbytes']} bytes, beats held back {q['wwait']} clocks")


def from_env(log=print):
    s = os.environ.get("TS_DRAM")
    return Dram(s, log) if s else None
