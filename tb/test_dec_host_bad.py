"""Damaged streams through dec_host (docs/damaged-streams.md): a bad frame, then a GOOD one that must still be bit-exact.

The host here is a recovering one: it never raises on a bad frame, it notes what the decoder said, soft-resets as the real
host does before every frame (CTRL bit 0, HostDecoder.reset) and goes on. Every wait has a limit in clocks: a wait that
runs out is a HANG. All AXI traffic is watched, byte by byte: a write outside the areas the host programmed for the
frame, or a read outside those and the live references, is a stray access.

Clips: BAD_SEEDS=n[,n] (tools/gen_stream.py, BAD_W x BAD_H, 8-bit 4:2:0, even seeds have tiles) and BAD_IVF=a[,b]
(.ivf or .obu), of which frames 0 .. BAD_LAST are played. The first pass of a clip is undamaged: a generated clip's is compared
with the Python model, a file's is the reference (its bit-exactness is the dec_host_inter suites' business). Then for every case: the clip
with frame BAD_FRAME's tile data damaged, then the clip undamaged, every picture compared with the first pass.
BAD_CASES=name[,name] picks cases (default: all of CASES). BAD_ABORT=n: the case "abort" (or "abort:n") gives the frame up n clocks after
its first tile start; "abortdma" gives it up as soon as a row flush is seen running, "abortowed:n" while the memory owes tile bytes, as soon as
it has answered n reads of that tile row (TS_TILE_LAT makes that memory slow). The cases of the tile registers and the bytes' reads (K60-121) are in HOST_ERR, each with the ERR bit it must bring;
"abortref:n" does the same for the reference reads: n clocks after the tile start, as soon as both reference memories (slow from then on) owe beats.
"abortibc:n" puts the soft reset on the very clock of the last read of the n-th block copy from the row store (rtl/ibc_fetch.sv), and it stays up until
the host's own before the next frame; "abortload:k" (BAD_LOADS=n: k = 0 .. n - 1, each followed by the good clip) resets in a clock in which the edge
loader holds one block that waits and is loading the next (K60-274), the k-th of n such clocks spread over the frame;
with BAD_LOADS_AT=end in a clock in which a block ends in the predictor beside the start of the next (recon_top o_end).
"abortheld:n" gives the frame up in the n-th clock in which a superblock waits for a place in the mode-info stores (SB_HOLD=2, +bk_slow=13; K60-266).
"rows", "nsrc:n" and "planes:n" are good frames with host values outside their range, which must change nothing (K60-303): DEF_ADDR writes, both
directions, for every row number from 1501 on; n in MF_NSRC, the sources behind the frame's own without an area; n in DMA_CFG [5:4]; "values:n" is all three at once, 3 for the planes.
"size:n" and "size:WxH[/WxH[/WxH]]" are good frames of a host that still writes the picture's size, right or wrong, where a register for it was until
2026-12-30: it reads 0 and nothing comes of it. "hdr:field=value[/field=value]" has header words that do not fit each other or the build: START must refuse the
frame (ERR bit 2, no byte written); behind every second such case there is no soft reset. "sizes:..." is the same where the decoder takes them (super-resolution): the frame
may end or not, nothing may be read or written elsewhere, and the next frame behind a soft reset is right (K60-266).
"onebyone" is a good frame whose tile columns the host starts one after another, which the filter chain's schedule by superblocks cannot take: ERR bit 2
must come during the first of them, and the host gives the frame up (K60-266).
"leak:n" plays one damaged frame after two different ones and compares the two pictures. BAD_CLEAN=0: do not wait for the
DRAM writers after the soft reset, as the host did until 2026-12-26 (abortdma failed
then, until dec_host ended its writers itself; the one beat on the channel at the reset still goes to the buffer given up).
BAD_NEED_ERR=mask: ERR bits some frame of the run must have shown, and each leak case. "cut:n": the last n bytes missing. For a damaged key frame ERR bit 12 must be what the syntax model says of its padding (K60-282). BAD_NEED_OWED=n: soft resets while tile bytes were owed. BAD_NEED_COPY=1: some frame with a refused block copy (ERR
bit 1) must also have used samples of allowed ones, so that dec_top's comparison with the row store ([nofb0]) has watched them. BAD_REFUSE=1: the files of BAD_IVF are one stream, all of it played twice
by a host that starts its 12-bit frames all the same: each must end at once with ERR bit 2 and no byte written, the others match dav1d's
pictures (refout/); the second time there is no soft reset behind a refused frame (K60-247). BAD_WSTALL=p: the picture flush's write channel stalls with probability p while the bad frame is on."""
import copy
import os
import random
import sys
from pathlib import Path
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge, Timer
from cocotb.utils import get_sim_time

import dec_host_tb as TH
import test_dec_top as TD
import test_tile_syntax as TT
import seq_model as sm
import cdf_map as M
import obu_parser as op
import host_regs as HR
import ref_pics
from axil import AxiLite
from axi_mem import AxiMem, Pages
import gen_stream as G

REGION, STRIDE = 0x80_0000_0000, 0x0100_0000                 # frame buffers: picture, then the state areas at + 0x80_0000
POOL = int(os.environ.get("BAD_POOL", "12"))                 # frame buffers in turn, whatever they hold: fewer, and a clip's second play writes over references of its first
DEF_BASE = 0x7F_F000_0000
TE, TPE = (int(os.environ.get(k) or 1) for k in ("TE", "TPE"))
FS_BLIND = os.environ.get("BAD_FS_BLIND") == "1"             # planted (tools/check_faults.sh): the host does not wait for FS_STATUS bit 0; dec_top's check must stop the run
LIMIT = int(os.environ.get("BAD_LIMIT", "150000"))          # clocks without an end = a hang
AT_END = os.environ.get("BAD_LOADS_AT", "") == "end"
NEED_COPY = os.environ.get("BAD_NEED_COPY", "0") == "1"


async def err_up(err):
    """Until any bit of dec_top's err is up."""
    while not int(err.value):
        await err.value_change


class Guard(Pages):
    """The memory's bytes, with the ranges the host allows the decoder to touch."""
    def __init__(self):
        super().__init__()
        self.wr, self.rd, self.on = [], [], False
        self.stray_w, self.stray_r = [], []

    def __setitem__(self, a, v):
        if self.on and not any(lo <= a < hi for lo, hi in self.wr):
            self.stray_w.append(a)
        super().__setitem__(a, v)

    def take(self, a, n):
        return None                                          # every byte read goes through _get, which checks its address


def runs(addrs):
    out = []
    for a in sorted(set(addrs)):
        if out and a == out[-1][1]:
            out[-1][1] = a + 1
        else:
            out.append([a, a + 1])
    return [f"0x{a:x}+{b - a}" for a, b in out[:6]] + ([f"... {len(out)} runs"] if len(out) > 6 else [])


def golomb(seed, w, h, zeros):
    """A generated stream in which one escape's Golomb length has this many zero bits, 19 or more, before its one (19 is
    the most the specification allows: 6.10.34, length 20)."""
    mk, enc = G.make_pick, G.me.encode_events
    state = dict(n=0, used=False)

    def make(rng, holder):
        inner = mk(rng, holder)

        def pick(cdf, N, name):
            if name == "golomb_length_bit" and not state["used"]:
                state["n"] += 1
                if state["n"] == 20:                         # the model takes no more: the encoder adds the rest
                    state["used"] = True
                    return 1
                return 0
            if not state["used"] and name == "sign_bit":
                return 1                                     # a one before the length's zeros, so that they can be counted
            if not state["used"] and name.startswith(("coeff_base", "coeff_br")):
                return N - 1                                 # the largest level: an escape follows
            return inner(cdf, N, name)
        return pick

    def encode(ev):
        z = 0
        ev = list(ev)
        for i, (kind, _, v, _) in enumerate(ev):
            if kind == "B" and v == 1 and z >= 19:
                ev[i:i] = [("B", None, 0, 1)] * (zeros - z)
                break
            z = z + 1 if kind == "B" and v == 0 else 0
        else:
            raise AssertionError("the stream has no escape")
        return enc(ev)
    G.make_pick, G.me.encode_events = make, encode
    try:
        data, _ = G.generate(seed, dict(fmt="420", bd=8, w=w, h=h, sb128=False, tiles=False, screen=False, lossless=False, frames=1))
    finally:
        G.make_pick, G.me.encode_events = mk, enc
    assert state["used"], "the stream has no escape"
    d = op.Decoder(); d.feed_ivf(data)
    return d


# what the host or the bus does wrong with the row's largest tile, its bytes being good (K60-121), and the ERR bit of it
HOST_ERR = {"rderr": 1 << 11,         # rderr:n: the read of the 8 bytes at n per cent of the tile is answered with an error
            "hugelen": 1 << 10,       # a length of 64 MB
            "pastend": 1 << 10,       # a tile that goes past the 40-bit address
            "unwritten": 1 << 10,     # no length written
            "strobe": 1 << 10,        # the length written by half a word
            "winlow": 1 << 10,        # the address window's first page is the one behind the tile's first byte (K60-282)
            "winhigh": 1 << 10,       # its last page is the one before the tile's last byte
            "winlock": 1 << 10,       # the window on the buffer and locked; then the host tries to move it: not taken, the picture is the good one
            "lanewrite": 0,           # planted (tools/check_faults.sh): a host that writes the lanes while a row runs; dec_host's check must stop the run
            "latewrite": 1 << 10}     # every lane's registers written again while the row runs: not taken, the picture is the good one


# host values outside their range (K60-303): limited where they are registered, so the picture is the good one and ERR stays 0
VALUES = ("rows", "nsrc", "planes", "values", "size")
WRONG = {}                                                   # header fields as the host of this frame has them wrong ("hdr", "sizes")


def runs_out(hdr, data):
    """Does the tile take more than the 14 bits of padding the specification allows? From the syntax model; None: it cannot say (an
    inter frame, whose tile needs the frame's state, or a damaged tile it gives up on)."""
    if not hdr.FrameIsIntra or hdr.primary_ref_frame != 7:
        return None
    try:
        t = TT.RecDecoder(copy.deepcopy(hdr), data)
        t.reconstruct_dequant = lambda *a: []
        t.decode_tile()
        return t.dec.max_bits < -14
    except Exception:
        return None


def damage(case, tiles, rng):
    """[bytes per tile] -> [bytes per tile]."""
    t = [bytearray(x) for x in tiles]
    k = max(range(len(t)), key=lambda i: len(t[i]))          # the largest tile takes the damage
    kind, _, n = case.partition(":")
    n = 0 if kind in ("size", "hdr", "sizes") else int(n or 0)
    if kind == "trunc":                                      # n per cent of the tile's bytes arrive
        t[k] = t[k][:len(t[k]) * n // 100]
    elif kind == "cut":                                      # its last n bytes are missing
        t[k] = t[k][:max(0, len(t[k]) - n)]
    elif kind == "random":
        r = random.Random(n); t[k] = bytearray(r.randrange(256) for _ in t[k])
    elif kind == "tail":                                     # the first half is good, the rest random
        r = random.Random(n); h = len(t[k]) // 2; t[k][h:] = bytes(r.randrange(256) for _ in t[k][h:])
    elif kind == "fill":
        t[k] = bytearray([n]) * len(t[k])
    elif kind == "flip":                                     # one bit, in the first quarter
        r = random.Random(n); i = r.randrange(max(1, len(t[k]) // 4)); t[k][i] ^= 1 << r.randrange(8)
    elif kind == "long":                                     # the size field took in n bytes too many
        r = random.Random(n); t[k] += bytearray(r.randrange(256) for _ in range(n))
    elif kind == "swap":                                     # wrong size fields: every tile starts where another's bytes are
        joined = b"".join(t); r = random.Random(n)
        cuts = sorted(r.randrange(len(joined) + 1) for _ in range(len(t) - 1))
        t = [bytearray(joined[a:b]) for a, b in zip([0] + cuts, cuts + [len(joined)])]
    elif kind in ("abort", "abortdma", "abortowed", "abortref", "abortheld", "abortibc", "abortload", "missing", "onebyone", "noframe", "hdr", "sizes") + VALUES or kind in HOST_ERR:
        pass
    else:
        raise ValueError(case)
    return [bytes(x) for x in t]


CASES = ["trunc:0", "trunc:50", "random:1", "random:2", "fill:0", "fill:255", "flip:1", "flip:2", "flip:3", "long:4000", "swap:1", "missing"]


class Host:
    def __init__(self, dut, ax, guard, mem):
        self.dut, self.ax, self.g, self.mem = dut, ax, guard, mem
        self.defs = {}
        self.nbuf = 0; self.behind = False
        self.quit_dma = self.quit_owed = False; self.quit_ref = 0; self.owed_at_reset = 0
        self.buf = TH.TileBuffer(mem)
        self.quit_now = False                                # the reset is on, the host has still to notice
        self.copied = 0; self.seen_err = 0; self.watch_pad = False
        self.locked = None; self.tail = self.tails = self.owed_at_done = 0; self.late = 20000
        self.pads = [0, 0]                                   # damaged frames compared with the model's padding: enough bytes, too few
        self.resets_in_copy = 0; self.reads_a_row = [0, 0]   # such resets seen at the clock edge; in copies with one read a row, with more
        self.quit_held = self.resets_held = 0                # clocks with a held superblock until the reset; such resets
        self.rfs = []; self.refs_owed = 0                    # the reference memories; resets that came while they owed beats
        self.overlap = [0, 0]                                # BAD_CLEAN=0: resets behind which a writer was still at work when the host went on; its clocks from there
        self.values = 0                                      # host values outside their range that were written
        self.still = 0                                       # frames with sizes that do not fit ("sizes") that never ended
        self.refused, self.no_rst = 0, False                 # frames the decoder has refused; no soft reset behind one

    def now(self):
        return int(get_sim_time("ns") / 10)

    async def loads(self, at=None):
        """Counts the clocks with one loaded block waiting and another in the loader, or a block ending beside the next (self.nload); in the at-th of them the
        soft reset's register bit is set, then and there (a write over the bus would come many clocks later)."""
        rc = self.dut.u_dec.u_rc
        self.nload = 0
        while True:
            await RisingEdge(self.dut.clk)
            await Timer(1, "ns")                                                 # the state of the clock that begins: the reset is set in it
            if int(rc.o_end.value) if AT_END else int(rc.w_v.value) and int(rc.lst.value) == 2:     # L_RUN
                if self.nload == at:
                    HR.put_ctrl(self.dut, int(self.dut.ctrl.value) | HR.CTRL_RST)
                    self.quit_now = True
                    return
                self.nload += 1

    async def wait(self, reg, mask, value, what, limit=LIMIT):
        t0 = self.now()
        if FS_BLIND and reg == HR.R_FS_STATUS and mask == 1:
            return 0
        while True:
            v = await self.ax.read(reg)
            if self.quit_now or (self.quit_dma and int(self.dut.dma_busy.value)):
                raise InterruptedError("given up")
            if (v & mask) == value:
                return v
            if self.now() - t0 > limit:
                raise TimeoutError(f"{what}: 0x{v:08x} after {limit} clocks")
            await ClockCycles(self.dut.clk, 32)

    async def reset_in_copy(self, n):
        """The reset on the clock of the n-th copy's last read; held up against the host's writes to CTRL until its own reset."""
        ff, clk = self.dut.u_dec.u_rc.g_inter.u_ff, self.dut.clk
        while True:
            await FallingEdge(clk)
            if int(ff.act.value) and int(ff.req_end.value):
                n -= 1
                if n == 0:
                    break
        HR.put_ctrl(self.dut, 1); self.quit_now = True
        await Timer(1, "ns")                                 # what the next clock edge finds: the reset with the last read
        if int(ff.rst.value) and int(ff.act.value) and int(ff.req_end.value):
            two = int(ff.q_nr.value) > 0
            self.resets_in_copy += 1; self.reads_a_row[two] += 1
            self.dut._log.info(f"clock {self.now()}: reset on the last read of a block copy, row {int(ff.r.value)}, {1 + two} reads a row or more")
        while self.quit_now:
            HR.put_ctrl(self.dut, 1)
            await FallingEdge(clk)

    async def owed_at(self, tag):
        """The bursts each reference port owes in the clock the soft reset is first seen in: taken and not answered to the end, and the one on offer, which the port
        must not withdraw. Each is logged with the clock its address came. Memory answers them when the ranges may be the next frame's, so checked() lets
        exactly these through, the next read_bursts of the port, each once and only from the address noted here."""
        offer = [None] * len(self.rfs)                       # the clock in which the address on the wires was first there
        while True:
            await RisingEdge(self.dut.clk)                   # the values of the clock that ends here
            for i, r in enumerate(self.rfs):
                v = int(r.sig("arvalid").value)
                offer[i] = None if not v else offer[i] if offer[i] is not None else self.now() - 1
                if v and int(r.sig("arready").value) and not int(self.dut.ctrl.value) & HR.CTRL_RST: offer[i] = None      # taken: the next clock's is another
            if int(self.dut.ctrl.value) & HR.CTRL_RST:
                break
        now = self.now(); live = int(self.dut.rd_live.value) >> 1
        self.refs_owed += live == (1 << len(self.rfs)) - 1
        for i, r in enumerate(self.rfs):
            r.owed = ([(r.rnow, r.rend - r.rnow, now - (r.cycle - r.rt0))] if r.rnow is not None else []) + [(a, 64 * n, now - (r.cycle - c)) for a, n, c in r.rq]
            if offer[i] is not None:
                r.owed.append((int(r.sig("araddr").value), 64 * (int(r.sig("arlen").value) + 1), offer[i]))
            r.owed_from, r.owed_told = r.read_bursts, set()
            self.dut._log.info(f"{tag}: reset at clock {now}, {r.p} owes {len(r.owed)}: " + ", ".join(f"0x{a:x}+{n} asked at {c}" for a, n, c in r.owed))
            assert bool(r.owed) == bool(live >> i & 1), f"{tag}: {r.p} owes {len(r.owed)} bursts, rd_live says {live:02b}"
            assert all(c < now for _, _, c in r.owed), f"{tag}: an address that came with the reset or behind it"

    async def seq(self, s):
        for a, v in s:
            await self.ax.write(a, v)

    async def bad_rows(self, tag):
        """DEF_ADDR with every number that is no row's, both directions: no row is sent or fetched, DEF_DATA stays."""
        junk = [0x5A5A0000 | k * 0x0101 for k in range(8)]
        await self.seq((HR.R_DEF + 4 * k, v) for k, v in enumerate(junk))
        first, runs_seen = M.ROWS, 0
        for i in range(first, 2048):
            for up in (0, 1 << 31):
                await self.ax.write(HR.R_DEF_ADDR, i | up | (i & 1) << 11)
                for _ in range(3):
                    runs_seen += int(self.dut.hs_run.value)
                    await RisingEdge(self.dut.clk)
        got = [await self.ax.read(HR.R_DEF + 4 * k) for k in range(8)]
        if runs_seen or got != junk:
            self.found.append(("a row past the last one was taken", self.name, f"{tag}: {runs_seen} clocks, DEF_DATA {[hex(x) for x in got]}"))
        self.values += 2 * (2048 - first)

    async def kept(self, reg, want, tag):
        """A register's value after the frame: what the decoder made of the bad one."""
        got = await self.ax.read(reg)
        if got != want:
            self.found.append(("a bad value was kept", self.name, f"{tag}: register 0x{reg:03x} reads 0x{got:x}, not 0x{want:x}"))
        self.values += 1

    async def unlock(self):
        """Behind the good frames after "winlock", each of which began with a soft reset: the window is as it was locked. aresetn opens it."""
        got = [await self.ax.read(HR.R_TILE_WIN + 4 * a) for a in range(3)]
        assert got == self.locked, f"the locked window reads {got}, not {self.locked}"
        self.dut.aresetn.value = 0
        await ClockCycles(self.dut.clk, 8)
        self.dut.aresetn.value = 1
        await ClockCycles(self.dut.clk, 8)
        assert await self.ax.read(HR.R_TILE_WIN + 8) == 0, "aresetn left the window on"
        self.locked = None

    async def row(self, tiles, tag, case="", abort=0):
        """One tile row: the bytes into DRAM, headers, the lanes' registers, start, tile done. case: one of HOST_ERR."""
        ax = self.ax
        kind, _, pct = case.partition(":")
        th0 = tiles[0][0]
        spans = self.buf.put([d for _, d in tiles])
        big = max(range(len(tiles)), key=lambda i: len(tiles[i][1]))
        self.g.rd.append((TH.TILE_BASE, self.buf.hi))        # (tb/tile_range_chk.sv holds every read to its tile's own beats)
        await TH.write_wide(ax, HR.R_HDR, TT.pack(TT.HDR_FIELDS, TT.hdr_vals(th0, None, 0)), HR.HDR_WORDS)
        await TH.write_wide(ax, HR.R_RH, TT.pack(TD.REC_FIELDS, TD.rec_vals(th0)), HR.RH_WORDS)
        await TH.write_wide(ax, HR.R_IH, TT.pack(HR.IHDR_FIELDS, HR.ihdr_vals(th0)), HR.IH_WORDS)
        if len(tiles) > 1:
            lanes, seq = HR.tile_row_regs([(th.MiColStart, th.MiColEnd) for th, _ in tiles], spans, TE, TPE)
        else:
            assert kind != "onebyone", f"{tag}: one tile column only, the case proves nothing"
            lanes, seq = [0], [(HR.R_TILE_ENG, 0)] + HR.tile_regs([0], spans)
        if kind == "onebyone":
            lanes, seq = [0], [(HR.R_TILE_ENG, 0)] + HR.tile_regs([0], spans[:1])
        reg = HR.R_TILE_RD + 16 * lanes[big]
        bad = dict(seq)
        if kind == "hugelen":
            bad[reg + 8] = 1 << 26
        elif kind == "pastend":
            bad[reg], bad[reg + 4] = 0xFFFF_FFFF, 0xFF
        elif kind in ("unwritten", "strobe"):
            del bad[reg + 8]
        elif kind == "rderr":
            a = spans[big][0] + spans[big][1] * int(pct) // 100
            self.mem.bad_range = (a, a + 1); a_bad = a
        await self.seq(bad.items())
        if kind == "strobe":
            await ax.write(reg + 8, spans[big][1], strb=3)
        if kind in ("winlow", "winhigh", "winlock"):
            lo, hi = spans[big][0] >> 12, spans[big][0] + spans[big][1] - 1 >> 12
            win = dict(winlow=(lo + 1, HR.TILE_WIN_ALL[1]), winhigh=(0, hi - 1), winlock=(TH.TILE_BASE >> 12, TH.TILE_END - 1 >> 12))[kind]
            for a, v in zip(range(3), (*win, 3 if kind == "winlock" else 1)):
                await ax.write(HR.R_TILE_WIN + 4 * a, v)
            if kind == "winlock":
                await ax.write(HR.R_TILE_WIN, 1); await ax.write(HR.R_TILE_WIN + 4, 0); await ax.write(HR.R_TILE_WIN + 8, 0)
                self.locked = [*win, 3]
        r0, slow = self.mem.read_bursts, getattr(self.mem, "slow", None)
        if self.tail:                                        # the bytes too many of the largest tile come self.late clocks later, but for the first line's (msac reads on a little): some are owed at its end
            lo, hi = spans[big][0] + spans[big][1] - self.tail + 127 & ~63, spans[big][0] + spans[big][1]
            self.mem.slow = lambda a: (self.late if lo <= a < hi else 0) + (slow(a) if slow else 0)
        await ax.write(HR.R_START, HR.START_TILE)
        t0 = self.now()
        if kind == "onebyone":
            while not (e := await ax.read(HR.R_ERR)) & 4:
                assert self.now() - t0 < LIMIT, f"{tag}: no ERR bit 2"
            self.seen_err |= e; self.note["err"] = e
            raise InterruptedError("refused")
        if kind == "lanewrite":
            await ax.write(HR.R_TILE_ENG, 0)
        if kind == "latewrite":
            for k in range(40):
                await ClockCycles(self.dut.clk, 50)
                if (await ax.read(HR.R_STATUS)) & HR.ST_TILE_DONE:
                    break
                await ax.write(HR.R_TILE_RD + 16 * lanes[k % len(lanes)] + 4 * (k % 3), 0x5A5A5A5A)
        if self.quit_ref:
            await ClockCycles(self.dut.clk, self.quit_ref)
            for r in self.rfs: r.slow = lambda a: 1500
            while not all(r.in_flight or r.rq for r in self.rfs):
                assert self.now() - t0 < LIMIT, f"{tag}: the reference memories never owed beats together"
                await RisingEdge(self.dut.clk)
            watch = cocotb.start_soon(self.owed_at(tag))
            await ax.write(HR.R_CTRL, HR.CTRL_RST)
            await watch
            for r in self.rfs: r.slow = None
            raise InterruptedError("given up")
        held = self.dut.u_dec
        while self.quit_held:
            assert self.now() - t0 < LIMIT, f"{tag}: superblocks waited for a place in too few clocks, {self.quit_held} missing"
            self.quit_held -= int(held.mih_sb.value) or int(held.mih_nb.value)
            if not self.quit_held:
                await ax.write(HR.R_CTRL, HR.CTRL_RST)
                self.resets_held += 1
                raise InterruptedError("given up")
            await RisingEdge(self.dut.clk)
        while abort or self.quit_owed:
            if self.now() - t0 > abort and (not self.quit_owed or (self.mem.read_bursts - r0 >= self.quit_after and self.mem.reads_owed(TH.TILE_BASE, TH.TILE_END))):
                if self.quit_owed:                           # the reset at once: answers are on their way
                    await ax.write(HR.R_CTRL, HR.CTRL_RST)
                    self.owed_at_reset += self.mem.reads_owed(TH.TILE_BASE, TH.TILE_END) > 0
                raise InterruptedError("given up")
            assert self.now() - t0 < LIMIT, f"{tag}: the memory never owed tile bytes, {self.mem.read_bursts - r0} reads answered"
            await ClockCycles(self.dut.clk, 1 if self.quit_owed else 8)
        await self.wait(HR.R_STATUS, HR.ST_TILE_DONE, HR.ST_TILE_DONE, f"{tag}: tile done")
        if self.tail:
            self.owed_at_done += self.mem.reads_owed(TH.TILE_BASE, TH.TILE_END) > 0; self.tails += 1
        st = await self.wait(HR.R_STATUS, HR.ST_TILE_DONE | HR.ST_TILE_OWED, HR.ST_TILE_DONE, f"{tag}: tile reads owed")
        self.mem.slow = slow
        self.mem.bad_range = None
        self.buf.give_back()
        self.note["status"] |= st
        if self.watch_pad:
            for i, (th, data) in enumerate(tiles):           # the bytes that came
                if i == big and HOST_ERR.get(kind) and kind not in ("latewrite", "winlock"):
                    data = b"" if kind != "rderr" else data[:max(0, (a_bad & ~7) - spans[i][0])]
                self.note["short"].append(runs_out(th, data))
        if kind in ("winlow", "winhigh"):
            await ax.write(HR.R_TILE_WIN + 8, 0)
        return lanes

    async def play(self, d, last, bad=None, case=None, abort=0, clean=False, err=0):
        """Frames 0 .. last. Returns the pictures; a frame that did not end is None and the play stops there."""
        ax = self.ax
        cs = sm.CardSequenceState()
        store, pics = {}, []
        hdrs = iter(d.frame_headers)
        for fi, idx in enumerate(d.frames[:last + 1]):
            for ph in hdrs:
                if not ph.show_existing_frame:
                    break
                cs.show_existing(ph)
            tag = f"{case or 'good'} f{fi}"
            damaged = bad == fi
            self.quit_dma = self.quit_owed = False
            self.note = dict(status=0, err=0, short=[]); self.watch_pad = damaged
            th0 = d.tiles[idx[0]][0]
            base = REGION + (self.nbuf % POOL) * STRIDE; self.nbuf += 1
            old = getattr(self, "area", (0, 0))
            ld = cs.start_frame_load(ph)
            cdf = ld["cdf"]
            if cdf is None or isinstance(cdf, tuple):
                q = th0.base_q_idx if cdf is None else cdf[1]
                cdf = DEF_BASE + M.default_class(q) * HR.DEF_AREA_BYTES
                if cdf not in self.defs:
                    self.g.on = False; self.mem.load(cdf, HR.fs_pack_cdf(M.default_rows(q))); self.defs[cdf] = 1; self.g.on = True
            mf = HR.mf_table(ph, cs.slots, lambda s: getattr(s, "areas", {}).get("mv"), lambda a, b: sm.SequenceState.relative_dist(ph, a, b))
            dseq, layout, total = HR.dma_regs(th0, base, visible=not th0.allow_intrabc)
            kind, _, bad_n = case.partition(":") if damaged else ("", "", "")
            rows, nsrc, planes = kind in ("rows", "values"), int(bad_n) if kind in ("nsrc", "values") else 0, 3 if kind == "values" else int(bad_n) if kind == "planes" else 0
            if nsrc:
                assert mf is not None and 0 < len(mf["src"]) < nsrc, f"{tag}: the frame projects no motion field, the case proves nothing"
            if planes:
                cfg = dict(dseq)[HR.R_DMA_CFG]; good_cfg = cfg | HR.DMA_CFG_AUTO; assert cfg >> 4 & 3 == (planes & 2), f"{tag}: {cfg:#x}"
                dseq = [(a, v | planes << 4 if a == HR.R_DMA_CFG else v) for a, v in dseq]
            if kind == "size":                               # an old host: it writes the picture's size where SIZE was, right (n) or wrong; nothing may come of it
                v = [p[2:] for p in layout] if bad_n == "n" else [tuple(int(a) for a in w.split("x")) for w in bad_n.split("/")]
                dseq = dseq + [(HR.R_DMA_PLANE + 16 * p + 12, v[min(p, len(v) - 1)][1] << 16 | v[min(p, len(v) - 1)][0]) for p in range(3)]
            WRONG.clear()                                    # hdr: field=value/...: header words that do not fit each other; sizes: the same where the decoder takes them
            if kind in ("hdr", "sizes"):
                WRONG.update({k: int(v) for k, v in (x.split("=") for x in bad_n.split("/"))})
            self.area = (base, base + total)
            fseq, L = HR.fs_regs(th0, base + 0x80_0000)
            if not (self.no_rst and self.behind):
                self.quit_now = False; await HR.soft_reset(ax)
                await self.wait(HR.R_STATUS, HR.ST_TILE_OWED, 0, "tile reads owed")
                self.buf.free(); self.mem.bad_range = None
            self.behind = refuse = th0.BitDepth not in (8, 10) or kind == "hdr"
            if clean:                                        # as HostDecoder.reset: both writers idle before anything else
                await self.wait(HR.R_DMA_STATUS, HR.DMA_FLUSH_BUSY, 0, "flush idle")
                await self.wait(HR.R_FS_STATUS, 1, 0, "sideband idle")
            elif busy := [int(x.value) for x in (self.dut.dma_busy, self.dut.fs_busy)]:
                self.overlap[0] += any(busy)
                if any(busy):
                    async def still(t0=self.now()):
                        while int(self.dut.dma_busy.value) or int(self.dut.fs_busy.value):
                            await RisingEdge(self.dut.clk)
                        self.overlap[1] += self.now() - t0
                    cocotb.start_soon(still())
            self.g.wr = [(base, base + total), (L["mv_base"], L["mv_base"] + L["mv_bytes"]), (L["seg_base"], L["seg_base"] + L["seg_bytes"]),
                         (L["cdf_base"], L["cdf_base"] + HR.CDF_AREA_BYTES)]
            mine = list(self.g.wr)
            self.g.rd = mine + [(cdf, cdf + HR.CDF_AREA_BYTES)] + [r for e in store.values() for r in e["ranges"]]
            if refuse:
                self.g.wr = []                               # any write is a stray one
            self.g.on = True
            lseq = HR.load_seq(th0, seg=ld["seg"], cdf_base=cdf, zero_seg=(ld["seg"] is None and not ph.FrameIsIntra), mf=mf)
            if nsrc:
                lseq = [(HR.R_MF_SRC + 0x20 * s + 8, 0) for s in range(len(mf["src"]), 5)] + [(a, nsrc if a == HR.R_MF_NSRC else v) for a, v in lseq]
            await self.seq(lseq)
            try:
                await self.wait(HR.R_FS_STATUS, HR.FS_LD_DONE, HR.FS_LD_DONE, f"{tag}: load")
                if rows:
                    await self.bad_rows(tag)
                if not ph.FrameIsIntra:
                    await self.seq(HR.ref_seq(ph, store, th0.BitDepth > 8, pk10=HR.packed(th0)))
                await self.seq(fseq)
                cols = len({d.tiles[t][0].MiColStart for t in idx})
                self.dut._log.info(f"{tag}: before the frame: DMA_STATUS 0x{await ax.read(HR.R_DMA_STATUS):08x} FS_STATUS 0x{await ax.read(HR.R_FS_STATUS):08x}")
                await self.seq([(a, v | HR.DMA_CFG_AUTO if a == HR.R_DMA_CFG else v) for a, v in dseq])
                await TH.write_wide(ax, HR.R_LH, TT.pack(HR.LF_FIELDS, HR.lf_vals(th0)), HR.LH_WORDS)
                if HR.cdef_on(th0):
                    await TH.write_wide(ax, HR.R_CH, TT.pack(HR.CDEF_FIELDS, HR.cdef_vals(th0)), HR.CH_WORDS)
                await ax.write(HR.R_CTRL, HR.CTRL_PIPE | (cols << 16))
                if not (damaged and case == "noframe"):      # tiles without a frame (until K60-298 their motion vector rows went behind the area of the frame before)
                    await ax.write(HR.R_START, HR.START_FRAME)
                self.t0 = self.now(); self.uns = 0; saved = False
                if refuse:
                    st, e = await ax.read(HR.R_STATUS), await ax.read(HR.R_ERR)
                    if st & 0x1F != HR.ST_UNSUP | HR.ST_TILE_DONE | HR.ST_FRAME_DONE or e != 4:
                        assert kind != "hdr", f"not refused at the start: {self.name} {tag}: STATUS 0x{st:x} ERR 0x{e:x}"
                        self.found.append(("not refused at the start", self.name, f"{tag}: STATUS 0x{st:x} ERR 0x{e:x}"))
                datas = [d.tiles[t][1] for t in idx]
                if damaged:
                    datas = damage(case, datas, None)
                rows = sorted({d.tiles[t][0].MiRowStart for t in idx})
                self.quit_dma, self.quit_owed = damaged and case == "abortdma", damaged and case.startswith("abortowed")
                self.quit_after = int(case[10:] or 0) if self.quit_owed else 0
                self.quit_ref = int(case[9:]) if damaged and case.startswith("abortref") else 0
                self.quit_held = int(case[10:]) if damaged and case.startswith("abortheld") else 0
                if damaged and case.startswith("abortibc"):
                    cocotb.start_soon(self.reset_in_copy(int(case.partition(":")[2] or 1)))
                if damaged and case == "missing":            # the last tile row never comes (a tile group lost)
                    rows = rows[:-1] if len(rows) > 1 else rows
                big = max(range(len(datas)), key=lambda k: len(datas[k]))
                for r in rows:
                    self.tail = int(case[5:]) if damaged and case.startswith("long:") and d.tiles[idx[big]][0].MiRowStart == r else 0
                    ks = [k for k, t in enumerate(idx) if d.tiles[t][0].MiRowStart == r]
                    lanes = await self.row([(d.tiles[idx[k]][0], datas[k]) for k in ks], tag, case if damaged and (case == "onebyone" or case.partition(":")[0] in HOST_ERR) else "", abort if damaged else 0)
                    if ph.context_update_tile_id in ks and not ph.disable_frame_end_update_cdf:
                        await self.seq(HR.sv_regs(L["cdf_base"], lanes[ks.index(ph.context_update_tile_id)]))
                        await ax.write(HR.R_START, HR.START_SAVE); saved = True
                        await self.wait(HR.R_FS_STATUS, HR.FS_SV_DONE, HR.FS_SV_DONE, f"{tag}: CDF save")
                if damaged and case == "noframe":            # tiles without a frame: none starts, ERR bit 2 says so, STATUS says done (K60-298)
                    e = await ax.read(HR.R_ERR)
                    if e & 4 == 0:
                        self.found.append(("tiles without a frame, no error", self.name, f"{tag}: ERR 0x{e:x}"))
                    self.seen_err |= e; self.noframe = getattr(self, "noframe", 0) + 1
                    raise InterruptedError
                self.note["status"] |= await self.wait(HR.R_STATUS, HR.ST_FRAME_DONE, HR.ST_FRAME_DONE, f"{tag}: frame done")
                await self.wait(HR.R_DMA_STATUS, HR.DMA_FLUSH_BUSY, 0, f"{tag}: flush")
                await self.wait(HR.R_FS_STATUS, 1, 0, f"{tag}: sideband")
                self.note["err"] = await ax.read(HR.R_ERR); self.seen_err |= self.note["err"]
                if nsrc:
                    await self.kept(HR.R_MF_NSRC, 5, tag)
                if planes:
                    await self.kept(HR.R_DMA_CFG, good_cfg, tag)
                if kind == "size":
                    await self.kept(HR.R_DMA_PLANE + 12, 0, tag)
                if kind in VALUES and self.note["err"]:
                    self.found.append(("wrong ERR", self.name, f"{tag}: 0x{self.note['err']:x}, not 0"))
                if NEED_COPY and self.note["err"] & 2:
                    self.copied = max(self.copied, int(self.dut.u_dec.sh_smp[4].value))
                if refuse:                                   # a refused save is a failed one: bit 9
                    err = 4 | saved << 9; self.refused += 1
                    if self.now() - self.t0 > 20000:
                        self.found.append(("slow refusal", self.name, f"{tag}: {self.now() - self.t0} clocks"))
                if (refuse or not damaged) and self.note["err"] != err:
                    self.found.append(("wrong ERR", self.name, f"{tag}: 0x{self.note['err']:x}, not 0x{err:x}"))
                if damaged and kind != "sizes" and None not in self.note["short"]:
                    short = any(self.note["short"]); self.pads[short] += 1
                    if self.note["err"] >> 12 & 1 != short:
                        self.found.append(("ERR bit 12 is not the model's", self.name, f"{tag}: ERR 0x{self.note['err']:x}, the model's tiles {self.note['short']}"))
                if damaged and self.note["err"] & 0xC00 != HOST_ERR.get(case.partition(":")[0], 0):
                    self.found.append(("wrong ERR", self.name, f"{tag}: 0x{self.note['err']:x}"))
                if bool(self.note["err"] & HR.ERR_STATUS) != bool(await ax.read(HR.R_STATUS) & HR.ST_UNSUP):
                    self.found.append(("STATUS bit 2 is not ERR's", self.name, tag))
                await ax.write(HR.R_CTRL, 0)
                end = "ended"
            except TimeoutError as e:
                end = f"HANG ({e}) [{self.where()}]"
            except InterruptedError:
                self.quit_dma = self.quit_owed = False
                end = f"given up at DMA_STATUS 0x{await ax.read(HR.R_DMA_STATUS):08x} FS_STATUS 0x{await ax.read(HR.R_FS_STATUS):08x}"
            clocks = self.now() - getattr(self, "t0", 0)
            if damaged or end != "ended" or self.g.stray_w or self.g.stray_r:
                self.dut._log.info(f"BAD {self.name} {tag}: {end}, {clocks} clocks, host saw STATUS bit 2 {self.note['status'] >> 2 & 1}, ERR 0x{self.note['err']:x}, "
                                   f"`err` up {self.uns} clocks, stray writes {runs(self.g.stray_w)} reads {runs(self.g.stray_r)}")
            late = set(self.g.stray_w)                       # a host that does not wait: the beat that was on the channel at the reset
            if late and not self.g.stray_r and len(late) <= 64 and all(old[0] <= a < old[1] for a in late):
                self.dut._log.info(f"{tag}: {len(late)} bytes offered before the reset went to the buffer given up")
            else:
                self.found += [("stray", self.name, tag)] if self.g.stray_w or self.g.stray_r else []
            if end.startswith("HANG"):
                if kind == "sizes": self.still += 1
                else: self.found.append(("hang", self.name, tag))
            self.g.stray_w, self.g.stray_r = [], []
            if end != "ended":
                pics.append(None)
                break
            pics.append(None if refuse else HR.unpack_dma(th0, self.mem.read(base, total), layout)); err = 0 if refuse else err
            verb = ph.segmentation_enabled and not ph.segmentation_update_map
            prim = ld["prim"]
            seg_a = prim["seg"] if (verb and prim and ld["seg"] is not None) else (L["seg_base"], L["seg_rowb"])
            cdf_a = (prim["cdf"] if prim else ("defaults", th0.base_q_idx)) if ph.disable_frame_end_update_cdf else L["cdf_base"]
            cs.end_frame_load(ph, dict(seg=seg_a, cdf=cdf_a, mv=(L["mv_base"], L["mv_rowb"])))
            ent = dict(planes=[(b, s) for b, s, _, _ in layout], upscaled_width=ph.UpscaledWidth, frame_height=ph.FrameHeight, ranges=mine)
            for i in range(8):
                if ph.refresh_frame_flags >> i & 1:
                    store[i] = ent
        return pics

    def where(self):
        out = []
        for n in ("tile_busy", "frame_busy", "seq_active", "fc_next", "rel_next", "n_rows"):
            try:
                out.append(f"{n} {int(getattr(self.dut.u_dec, n).value)}")
            except Exception:
                pass
        return ", ".join(out)


def differ(a, b, hdr):
    out = []
    for p in range(hdr.NumPlanes):
        W, H = HR.plane_size(hdr, p, True)
        n = sum(1 for y in range(H) for x in range(W) if a[p][y][x] != b[p][y][x])
        if n:
            ys = [y for y in range(H) if list(a[p][y][:W]) != list(b[p][y][:W])]
            out.append(f"plane {p}: {n} of {W * H} samples, lines {ys[0]}..{ys[-1]}")
    return out


async def refuse_12bit(dut, host, mem, files):
    """The files one after the other as one stream (BAD_REFUSE)."""
    data, want = b"", []
    for f in files:                                          # what follows a file's IVF header is its frames: they go one behind the other
        raw = Path(f).read_bytes(); data += raw if not data else raw[32:]
        one = op.parse_file(f); n = len(one.frames)
        assert one.shown_frames() == list(range(n)), f"{f}: every frame is to be shown once, in order"
        yuv = (Path(__file__).resolve().parent.parent / "refout" / (Path(f).stem + ".yuv")).read_bytes()
        hdrs = [one.tiles[i[0]][0] for i in one.frames]; at = 0
        for h in hdrs:
            size = sum(w * v for w, v in (HR.plane_size(h, p, True) for p in range(h.NumPlanes))) * (1 if h.BitDepth == 8 else 2)
            want.append((h, yuv[at:at + size])); at += size
        assert at == len(yuv), f"{f}: {at} bytes of pictures, dav1d has {len(yuv)}"
    d = op.Decoder(); d.feed_ivf(data)
    depth = [h.BitDepth for h, _ in want]
    assert len(d.frames) == len(want) and set(depth) == {8, 10, 12} and depth[0] != 12 != depth[-1], f"bit depths {depth}"
    good = 0
    for host.no_rst in (False, True):
        pics = await host.play(d, len(want) - 1)
        assert len(pics) == len(want), f"{len(pics)} of {len(want)} frames: {host.found}"
        for fi, (p, (h, w)) in enumerate(zip(pics, want)):
            assert (p is None) == (h.BitDepth == 12), f"frame {fi}: {h.BitDepth} bits, picture {'none' if p is None else 'there'}"
            if p is not None:
                got = ref_pics.packed(h, p)
                assert got == w, f"no_rst {host.no_rst} frame {fi}: {sum(a != b for a, b in zip(got, w))} of {len(w)} bytes differ from dav1d's"
                good += 1
    assert not host.found, f"{len(host.found)} findings, first {host.found[0]}"
    assert not mem.errors, f"AXI protocol errors: {mem.errors[:4]}"
    dut._log.info(f"OK: {{'refused': {host.refused}, 'good': {good}, 'depths': {len(set(depth))}}}")


@cocotb.test()
async def bad_then_good(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    ax = AxiLite(dut, dut.clk)
    mem = AxiMem(dut, dut.clk, seed=1, stall=0.1)
    g = Guard(); mem.mem = g
    rfs = [mem.reader("m_rf_axi_")] + ([mem.reader("m_rf2_axi_", seed=4)] if int(os.environ.get("RCH2", "0")) else [])
    fw = mem.writer("m_rf_axi_")

    def checked(self):
        def get(a):
            if g.on and not any(lo & ~63 <= a < (hi + 63 & ~63) for lo, hi in g.rd):
                k = self.read_bursts - getattr(self, "owed_from", 0)         # the burst being answered is the k-th since the reset
                lo, n, c = self.owed[k] if k < len(getattr(self, "owed", ())) else (0, 0, 0)
                if not lo <= a < lo + n:
                    g.stray_r.append(a)
                elif k not in self.owed_told:
                    self.owed_told.add(k)
                    dut._log.info(f"{self.p} answers 0x{lo:x}+{n} at clock {int(get_sim_time('ns') / 10)}, outside this frame's ranges: asked at {c}, before the reset")
            return g.get(a, self.fill)
        return get
    for r in (mem, *rfs):
        r._get = checked(r)
    for c in (mem.run(), mem.run_read(), *(r.run_read() for r in rfs), fw.run()):
        cocotb.start_soon(c)
    dut.aresetn.value = 0
    await ClockCycles(dut.clk, 4)
    dut.aresetn.value = 1
    await ClockCycles(dut.clk, 2)
    host = Host(dut, ax, g, mem)
    host.uns, host.found, host.name = 0, [], ""; host.rfs = rfs
    for mod in (HR, TT):
        plain = getattr(mod.hdr_vals, "plain", mod.hdr_vals)
        mod.hdr_vals = lambda *a, _f=plain, **k: {**_f(*a, **k), **WRONG}
        mod.hdr_vals.plain = plain

    async def watch():
        while True:
            await err_up(dut.u_dec.err)
            while int(dut.u_dec.err.value):
                host.uns += 1
                await RisingEdge(dut.clk)
    cocotb.start_soon(watch())

    async def beat():
        while True:
            await ClockCycles(dut.clk, 20000)
            dut._log.info(f"clock {host.now()}: {host.where()}")
    if os.environ.get("BAD_BEAT"):
        cocotb.start_soon(beat())
    clips = []
    W, H = int(os.environ.get("BAD_W", "192")), int(os.environ.get("BAD_H", "128"))
    for s in [int(x) for x in os.environ.get("BAD_SEEDS", "").split(",") if x]:
        data, _ = G.generate(s, dict(fmt="420", bd=8, w=W, h=H, sb128=False, tiles=s % 2 == 0, screen=s % 3 == 0, lossless=False, frames=1))
        d = op.Decoder(); d.feed_ivf(data)
        clips.append((f"seed{s}", d, True))
    files = [x for x in os.environ.get("BAD_IVF", "").split(",") if x]
    if os.environ.get("BAD_REFUSE") == "1":
        return await refuse_12bit(dut, host, mem, files)
    for p in files:
        clips.append((Path(p).name, op.parse_file(p), False))
    if os.environ.get("BAD_GOLOMB"):
        for zeros in (19, 20, 33):
            clips.append((f"golomb{os.environ['BAD_GOLOMB']} with {zeros} zeros", golomb(int(os.environ["BAD_GOLOMB"]), W, H, zeros), zeros))
    assert clips, "BAD_SEEDS, BAD_IVF or BAD_GOLOMB"
    last, badf = int(os.environ.get("BAD_LAST", "0")), int(os.environ.get("BAD_FRAME", "0"))
    cases = [c for c in os.environ.get("BAD_CASES", "").split(",") if c] or CASES
    n_loads = int(os.environ.get("BAD_LOADS", "0"))
    if n_loads:
        cases = [f"abortload:{k}" for k in range(n_loads)]
    clean = os.environ.get("BAD_CLEAN", "1") == "1"
    good = 0
    for name, d, model in clips:
        host.name = name
        if model not in (True, False):                       # a stream with one long Golomb length: right, or an error the host sees
            pic = (await host.play(d, 0, err=int(model > 19)))[0]
            dut._log.info(f"BAD {name}: STATUS bit 2 {host.note['status'] >> 2 & 1}, ERR 0x{host.note['err']:x}, `err` up {host.uns} clocks")
            assert pic is not None, f"{name}: no end"
            if model > 19:
                continue
            model = True
        count = cocotb.start_soon(host.loads()) if n_loads else None
        ref = await host.play(d, last)
        if count is not None:
            count.cancel(); total = host.nload
            assert total >= n_loads, f"{name}: only {total} clocks in the state to be reset"
        assert all(p is not None for p in ref), f"{name}: the undamaged clip did not end"
        if model:
            frame, decs = {"refs": {}}, []
            for t in d.frames[0]:
                th, data = d.tiles[t]
                dec = TD.RecFrame(th, data, frame); dec.decode_tile(); decs.append(dec)
            want = TH.model_filters(d.tiles[d.frames[0][0]][0], decs, frame["planes"])
            bad = differ(ref[0], want, d.tiles[d.frames[0][0]][0])
            assert not bad, f"{name}: the undamaged frame differs from the model: {bad}"
            dut._log.info(f"{name}: undamaged picture identical to the model")
        for case in cases:
            if case.startswith("leak"):                      # the same damaged frame after two different ones: what is it made of?
                n = int(case.partition(":")[2] or 1)
                seen, host.seen_err = host.seen_err, 0
                one = (await host.play(d, badf, bad=badf, case=f"random:{n}"))[-1]
                need = int(os.environ.get("BAD_NEED_ERR", "0"), 0)       # each leak case must show it, not one of them (AV1-27)
                assert host.seen_err & need == need, f"{name} {case}: ERR bits 0x{need:x} should have been seen, 0x{host.seen_err:x} were"
                host.seen_err |= seen
                await host.play(d, badf, bad=badf, case=f"random:{n + 100}")
                two = (await host.play(d, badf, bad=badf, case=f"random:{n}"))[-1]
                diff = differ(one, two, d.tiles[d.frames[badf][0]][0]) if one and two else ["did not end"]
                dut._log.info(f"BAD {name} {case}: the damaged frame after a good one and after another damaged one: {diff or 'the same'}")
                if diff:
                    host.found.append(("picture depends on the frame before", name, f"{case}: {diff}"))
                continue
            if case.startswith("swap") and len(d.frames[badf]) < 2:
                continue
            if case == "missing" and len({d.tiles[t][0].MiRowStart for t in d.frames[badf]}) < 2:
                continue
            fw.stall = float(os.environ.get("BAD_WSTALL", "0.1"))
            trig = cocotb.start_soon(host.loads(total * (2 * int(case.partition(":")[2]) + 1) // (2 * n_loads))) if n_loads else None
            hurt = await host.play(d, last, bad=badf, case=case, abort=int(case[6:] or os.environ.get("BAD_ABORT", "3000")) if case.partition(":")[0] == "abort" else 0)
            assert not case.startswith("abort") or (len(hurt) > badf and hurt[badf] is None), f"{name} {case}: the frame ended before it could be given up"
            if trig is not None:
                trig.cancel()
            if len(hurt) > badf and hurt[badf] is not None:  # the damage must show, or the case proves nothing
                diff = differ(hurt[badf], ref[badf], d.tiles[d.frames[badf][0]][0])
                dut._log.info(f"BAD {name} {case}: the damaged frame against the good one: {diff or 'NO DIFFERENCE'}")
                assert diff or case not in ("hugelen", "pastend", "unwritten", "strobe", "winlow", "winhigh"), f"{name} {case}: a tile that must be refused was decoded"
                if (case in ("latewrite", "winlock") or case.partition(":")[0] in VALUES) and diff:
                    host.found.append(("a refused write changed the picture", name, f"{diff}"))
            assert case.partition(":")[0] not in VALUES or (len(hurt) > badf and hurt[badf] is not None), f"{name} {case}: the frame did not end"
            host.no_rst = case.startswith("hdr") and cases.index(case) % 2 == 1      # every second one: no soft reset behind the refusal
            again = await host.play(d, last, clean=clean)
            host.no_rst = False
            if host.locked:
                await host.unlock()
            fw.stall = 0.1
            for fi, (a, b) in enumerate(zip(again, ref)):
                bad = ["did not end"] if a is None else differ(a, b, d.tiles[d.frames[fi][0]][0])
                if bad:
                    host.found.append(("next good frame", name, f"{case} f{fi}: {bad}"))
                    dut._log.info(f"BAD {name} {case}: the good frame {fi} after it is WRONG: {bad}")
                else:
                    good += 1
            dut._log.info(f"{name} {case}: good frames after it compared")
    for f in host.found:
        dut._log.info(f"FOUND {f}")
    assert not mem.errors, f"AXI protocol errors: {mem.errors[:4]}"
    need = int(os.environ.get("BAD_NEED_ERR", "0"), 0)
    assert host.seen_err & need == need, f"ERR bits 0x{need:x} should have been seen, 0x{host.seen_err:x} were: the damage did not do what the case is for"
    need = int(os.environ.get("BAD_NEED_OWED", "0"))         # a last answer may end while the reset is being written
    assert host.owed_at_reset >= need, f"{host.owed_at_reset} soft resets came while the memory owed tile bytes, not {need}"
    assert host.owed_at_done == host.tails, f"{host.tails} rows had bytes too many, the memory owed some at the end of {host.owed_at_done}"
    if NEED_COPY:
        dut._log.info(f"a frame with a refused block copy used {host.copied} samples of allowed ones")
        assert host.copied, "no frame had both a refused and an allowed block copy: the comparison watched nothing"
    if n_loads:                                              # the decoder's own count: every reset found that state
        hit = int((dut.u_dec.u_rc.nn_rs if AT_END else dut.u_dec.u_rc.lx_r).value)
        dut._log.info(f"{hit} resets with {'a block ending beside the next' if AT_END else 'an edge set waiting and one half loaded'}, of {n_loads * len(clips)}")
        assert hit == n_loads * len(clips), f"{hit} resets met the state, not {n_loads * len(clips)}"
    assert host.resets_in_copy == sum(c.startswith("abortibc") for c in cases) * len(clips), f"{host.resets_in_copy} resets in a block copy"
    want = sum(c.startswith("abortref") for c in cases) * len(clips)
    assert host.refs_owed == want, f"{host.refs_owed} resets came while both reference memories owed beats, not {want}"
    assert clean or host.overlap[0], "a host that does not wait, and no writer was at work when it went on: nothing shown"
    assert host.resets_held == sum(c.startswith("abortheld") for c in cases) * len(clips), f"{host.resets_held} resets while a superblock was held"
    dut._log.info(f"SUMMARY: {good} good frames identical after damaged ones, {len(host.found)} findings")
    if os.environ.get("BAD_EXPECT", "none") == "none":
        assert not host.found, f"{len(host.found)} findings, first {host.found[0]}"
    hits = AxiMem.cache_hits
    assert hits or not int(os.environ.get("REF_CACHE") or 0), "REF_CACHE, and no line came from a cache: the clips have no inter frame"
    if host.resets_in_copy:                                  # the nightly's minimum (OK_NEED) reads these
        dut._log.info(f"OK: {dict(good=good, cache_hits=hits, resets_in_copy=host.resets_in_copy, one_read_a_row=host.reads_a_row[0], more_reads_a_row=host.reads_a_row[1])}")
        return
    dut._log.info(f"OK: {dict(frames=good, dec_host_bad=good, cache_hits=hits, pad_ok=host.pads[0], pad_short=host.pads[1], bad_values=host.values, bad_headers=host.refused, stood_still=host.still, refs_owed=host.refs_owed, overlap=host.overlap[0], overlap_clocks=host.overlap[1], noframe=getattr(host, 'noframe', 0))}")
