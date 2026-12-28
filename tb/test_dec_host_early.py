"""A frame started before the one before it has left dec_host (K60-280, docs/picture-flush.md "A frame started too early").

The host here gives no soft reset between frames. Each frame of a clip is started once too early, in the way its case says, must be
refused (ERR bit 13, STATUS "done" with its error bit), and is started again when STATUS bit 3, DMA_STATUS bit 3 and FS_STATUS bit 0
are 0. Every picture is compared with that of a host that resets and waits, both the frame disturbed and the one started again: by the
md5 of dav1d's picture (PICS), or, for a clip that has none there and with EARLY_PASS=1, byte by byte with a first pass. A write outside the buffers of the frames under way is a stray one.

EARLY_IVF=clip, EARLY_CASES=case[,case..]: the clip's frames in turn, from the first again when they run out, one a case:
  plain      no early start
  owed       as rows:2, and the memory still owes reads of the tile's bytes (it has 2,000 too many): refused for the rows; once those
             are written it is taken, the reads still owed, and they do no harm (rtl/tile_fetch.sv throws them away)
  rows:n     with n superblock rows of the picture not yet in DRAM (their writes are stopped); from 4 on the filters still run
  last       with the answer to the picture's last burst alone owed
  side       with the picture written and the frame-state sideband not, a CDF save asked for behind it
  spin       START again and again from the last tile on, until one is taken; slow picture writes
  reset      as rows:2, then a soft reset while the start stands refused, and a START before the writer is idle;
             the clip starts again behind it
  berr       as rows:2; a write of the frame before was answered with an error, which must stay in ERR behind the refused start
  twice      START.frame again before the frame's first tile: refused with frame busy alone up, and the tile start behind it does nothing;
             a soft reset, and the clip starts again
  damaged    as rows:2; the frame before had damaged tiles, and the clip starts again behind it
  short      as damaged, by a tile of half its bytes, with the address window on (K60-282): its ERR bit 12 and the window stay as they were
             behind the refused start, and the start that is taken clears the bit
And behind a case: "+r" the next frame's loads and registers are written before the early start, and only START is given again;
"+b" the host does not look: it sends the refused frame's tiles and waits for the ends.
EARLY_FRAMES=n: the clip's first n frames only.
The second test, start_clock, has no stream: a picture row, a sideband row, two sideband rows one behind the other and a CDF save are put before the writers one at a time, and START comes at
every clock around their end, and around the gap between the two rows: refused up to the last busy clock and in the one behind it, taken from then on."""
import hashlib, os
from pathlib import Path
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, First, ReadOnly, RisingEdge, Timer

import ref_pics
import test_dec_host_bad as B
from test_dec_host_bad import HR, M, TD, TH, TT, op, sm
from axil import AxiLite
from axi_mem import AxiMem

EARLY, BUSY = 1 << 13, 1 << 3                                # ERR; STATUS and DMA_STATUS

# The md5 of each frame's picture, from dav1d and not from our RTL. To make them again (or for another clip whose frames are all shown, in order):
#   prefix-trace/bin/dav1d -q -i streams/inter/state_late_8bit.ivf --filmgrain 0 --limit 2 --muxer framemd5 -o 'build/f%n.md5'
# EARLY_PASS=1 holds the RTL's own undisturbed pass against them.
PICS = {"state_late_8bit": ("70d8b5231741382d36ba4f2231058e41", "1af2ed7207928e07c1e58738bb6aa042")}


class Frame:
    pass


class Host(B.Host):
    def __init__(self, dut, ax, g, mem, fw):
        super().__init__(dut, ax, g, mem)
        self.fw, self.fl = fw, dut.u_flush
        self.n = {k: 0 for k in ("refused", "good", "rows1", "rows2", "rows3", "filters", "last", "side", "blind", "ready", "spins", "reset", "damaged", "berr", "twice", "owed", "short")}
        self.leave = False                                   # a tile row's end does not wait for the reads owed
        self.was, self.gap = False, 0                        # gap: STARTs with nothing but fs_owed up
        self.starts, self.fell = [], 0                       # (taken, clocks since everything was idle, what was busy) a frame start
        self.pic_gate = self.side_gate = lambda ch: False
        for port, name in ((fw, "pic_gate"), (mem, "side_gate")):
            def make(port=port, name=name, held=port.held):
                async def h(ch):
                    await held(ch)
                    while getattr(self, name)(ch):
                        await RisingEdge(dut.clk)
                return h
            port.held = make()
        cocotb.start_soon(self.watch_idle()); cocotb.start_soon(self.watch_start())

    # ---- what the decoder itself shows, against which its answers are judged
    def live(self):
        d = self.dut
        return tuple(int(s.value) for s in (d.frame_busy, d.dma_pend, d.fs_busy))

    async def watch_idle(self):
        d = self.dut
        while True:
            await First(d.frame_busy.value_change, d.dma_pend.value_change, d.fs_busy.value_change)
            await ReadOnly()
            self.look()

    def look(self):
        now = any(self.live())
        if self.was and not now:
            self.fell = self.now()
        self.was = now

    async def watch_start(self):
        while True:
            await self.dut.start.value_change
            await ReadOnly()
            if int(self.dut.start.value) & HR.START_FRAME:
                self.look()                                  # (watch_idle may come second in this clock)
                b, idle = self.live(), self.now() - self.fell
                self.gap += b == (0, 0, 1) and not any(int(s.value) for s in (self.dut.fs_active, self.dut.fs_pend, self.dut.sv_pend))
                taken = bool(int(self.dut.go_frame.value))
                self.starts.append((taken, 0 if any(b) else idle, b))
                # it is decided where the write goes on the register bus, three clocks before its pulse, on a register of the three (K60-277):
                # exactly from the fourth clock of rest on it is taken. A host that has read rest in STATUS always comes later than that
                if taken != (not any(b) and idle >= 4):
                    self.bad(f"START {'taken' if taken else 'refused'} with frame, flush, sideband busy {b}, idle for {idle} clocks")

    def bad(self, what):
        self.dut._log.info(f"FOUND {self.tag}: {what}"); self.found.append(f"{self.tag}: {what}")

    # ---- a frame, step by step
    def plan(self, fi):
        d, f = self.d, Frame()
        if fi == 0:
            self.cs, self.store, self.hdrs = sm.CardSequenceState(), {}, iter(d.frame_headers)
        ph = next(self.hdrs)
        assert not ph.show_existing_frame, "a clip whose frames are all coded ones"
        f.fi, f.ph, f.idx, f.ld = fi, ph, d.frames[fi], self.cs.start_frame_load(ph)
        f.th = th = d.tiles[f.idx[0]][0]
        f.base = B.REGION + (self.nbuf % B.POOL) * B.STRIDE; self.nbuf += 1
        cdf = f.ld["cdf"]
        if cdf is None or isinstance(cdf, tuple):
            q = th.base_q_idx if cdf is None else cdf[1]
            cdf = B.DEF_BASE + M.default_class(q) * HR.DEF_AREA_BYTES
            if cdf not in self.defs:
                self.g.on = False; self.mem.load(cdf, HR.fs_pack_cdf(M.default_rows(q))); self.defs[cdf] = 1; self.g.on = True
        mf = HR.mf_table(ph, self.cs.slots, lambda s: getattr(s, "areas", {}).get("mv"), lambda a, b: sm.SequenceState.relative_dist(ph, a, b))
        f.dseq, f.layout, f.total = HR.dma_regs(th, f.base, visible=not th.allow_intrabc)
        f.fseq, L = HR.fs_regs(th, f.base + 0x80_0000)
        f.L = L
        f.lseq = HR.load_seq(th, seg=f.ld["seg"], cdf_base=cdf, zero_seg=(f.ld["seg"] is None and not ph.FrameIsIntra), mf=mf)
        f.rseq = [] if ph.FrameIsIntra else HR.ref_seq(ph, self.store, th.BitDepth > 8, pk10=HR.packed(th))
        f.mine = [(f.base, f.base + f.total), (L["mv_base"], L["mv_base"] + L["mv_bytes"]), (L["seg_base"], L["seg_base"] + L["seg_bytes"]),
                  (L["cdf_base"], L["cdf_base"] + HR.CDF_AREA_BYTES)]
        f.rd = f.mine + [(cdf, cdf + HR.CDF_AREA_BYTES)] + [r for e in self.store.values() for r in e["ranges"]]
        # what the slots hold once the frame is decoded
        verb, prim, keep = ph.segmentation_enabled and not ph.segmentation_update_map, f.ld["prim"], ph.disable_frame_end_update_cdf
        self.cs.end_frame_load(ph, dict(seg=prim["seg"] if (verb and prim and f.ld["seg"] is not None) else (L["seg_base"], L["seg_rowb"]),
                                        cdf=(prim["cdf"] if prim else ("defaults", th.base_q_idx)) if keep else L["cdf_base"], mv=(L["mv_base"], L["mv_rowb"])))
        ent = dict(planes=[(b, s) for b, s, _, _ in f.layout], upscaled_width=ph.UpscaledWidth, frame_height=ph.FrameHeight, ranges=f.mine)
        for i in range(8):
            if ph.refresh_frame_flags >> i & 1:
                self.store[i] = ent
        f.rows = -(-th.MiRows // (32 if th.use_128x128_superblock else 16))
        return f

    async def load(self, f):
        self.g.rd = self.g.rd + f.rd
        await self.seq(f.lseq)
        await self.wait(HR.R_FS_STATUS, HR.FS_LD_DONE, HR.FS_LD_DONE, f"{self.tag}: load")

    async def regs(self, f):
        ax, th = self.ax, f.th
        await self.seq(f.rseq + f.fseq)
        await self.seq([(a, v | HR.DMA_CFG_AUTO if a == HR.R_DMA_CFG else v) for a, v in f.dseq])
        await TH.write_wide(ax, HR.R_LH, TT.pack(HR.LF_FIELDS, HR.lf_vals(th)), HR.LH_WORDS)
        if HR.cdef_on(th):
            await TH.write_wide(ax, HR.R_CH, TT.pack(HR.CDEF_FIELDS, HR.cdef_vals(th)), HR.CH_WORDS)
        await ax.write(HR.R_CTRL, HR.CTRL_PIPE | (len({self.d.tiles[t][0].MiColStart for t in f.idx}) << 16))

    async def start(self, f):
        """START; was it taken, as the host sees it?"""
        n = len(self.starts)
        self.g.wr = self.g.wr + f.mine                       # (a decoder that takes it writes here)
        before = await self.ax.read(HR.R_ERR)
        await self.ax.write(HR.R_START, HR.START_FRAME)
        st, e = await self.ax.read(HR.R_STATUS), await self.ax.read(HR.R_ERR)
        taken, idle, busy = self.starts[n]
        if bool(e & EARLY) == taken:
            self.bad(f"START taken {taken}, ERR 0x{e:x}")
        if e & EARLY:
            self.n["refused"] += 1
            self.g.wr = [r for r in self.g.wr if r not in f.mine]
            if e & before != before:
                self.bad(f"the refused START took ERR 0x{before:x} to 0x{e:x}")
            if st & 0x16 != 0x16:
                self.bad(f"STATUS 0x{st:x} behind a refused START")
        else:
            if st & 0x1C != BUSY or e:
                self.bad(f"STATUS 0x{st:x} ERR 0x{e:x} behind a START that was taken")
        return not e & EARLY

    async def wait(self, reg, mask, value, what, limit=B.LIMIT):
        if self.leave and what.endswith("tile reads owed"):
            return await self.ax.read(reg)
        return await super().wait(reg, mask, value, what, limit)

    async def tiles(self, f, damaged=None, save=True, extra=0):
        data = [self.d.tiles[t][1] for t in f.idx]
        if extra:                                            # zeros, which is what the engine takes behind a tile's end anyway
            assert len(data) == 1
            data = [data[0] + bytes(extra)]
        if damaged:
            data = B.damage(damaged, data, None)
        self.note = dict(status=0, err=0)
        self.tail, self.late, self.leave = extra, 100000, bool(extra)
        back = self.buf.give_back
        if extra:
            self.buf.give_back = lambda: None
        for r in sorted({self.d.tiles[t][0].MiRowStart for t in f.idx}):
            ks = [k for k, t in enumerate(f.idx) if self.d.tiles[t][0].MiRowStart == r]
            lanes = await self.row([(self.d.tiles[f.idx[k]][0], data[k]) for k in ks], self.tag)
            if f.ph.context_update_tile_id in ks and not f.ph.disable_frame_end_update_cdf:
                await self.seq(HR.sv_regs(f.L["cdf_base"], lanes[ks.index(f.ph.context_update_tile_id)]))
                await self.ax.write(HR.R_START, HR.START_SAVE)
                if save:
                    await self.saved()
        self.tail, self.leave, self.buf.give_back = 0, False, back

    async def saved(self):
        await self.wait(HR.R_FS_STATUS, HR.FS_SV_DONE, HR.FS_SV_DONE, f"{self.tag}: CDF save")

    async def idle(self):
        """What docs/picture-flush.md asks of the host before START."""
        await self.wait(HR.R_STATUS, BUSY, 0, f"{self.tag}: frame busy")
        await self.wait(HR.R_DMA_STATUS, HR.DMA_FLUSH_BUSY, 0, f"{self.tag}: flush")
        await self.wait(HR.R_FS_STATUS, 1, 0, f"{self.tag}: sideband")

    async def reset(self):
        await self.ax.write(HR.R_CTRL, HR.CTRL_RST); await ClockCycles(self.dut.clk, 4); await self.ax.write(HR.R_CTRL, 0)

    @staticmethod
    def md5(f, got):
        """of a picture as dav1d writes it"""
        return hashlib.md5(ref_pics.packed(f.th, HR.unpack_dma(f.th, got, f.layout))).hexdigest()

    def check(self, f, what):
        got, want = self.mem.read(f.base, f.total), self.ref[f.fi]
        if got == want or self.md5(f, got) == want:
            self.n["good"] += 1
            return
        if isinstance(want, str):
            self.bad(f"{what}: frame {f.fi} is WRONG, md5 {self.md5(f, got)}, dav1d's {want} (EARLY_PASS=1 shows where)")
            return
        n = sum(a != b for a, b in zip(got, want))
        pl = B.differ(HR.unpack_dma(f.th, got, f.layout), HR.unpack_dma(f.th, want, f.layout), f.th)
        self.bad(f"{what}: frame {f.fi} is WRONG, {n} of {len(want)} bytes: {pl}")

    def strays(self):
        if self.g.stray_w or self.g.stray_r:
            self.bad(f"stray writes {B.runs(self.g.stray_w)} reads {B.runs(self.g.stray_r)}")
        self.g.stray_w, self.g.stray_r = [], []

    async def until(self, cond, what):
        t0 = self.now()
        while not cond():
            await ClockCycles(self.dut.clk, 8)
            if self.now() - t0 > B.LIMIT:
                raise TimeoutError(f"{self.tag}: {what}: {self.live()} {self.where()}")

    def rows_left(self, f):
        """Rows of the picture not in DRAM, by the flush's count."""
        return f.rows - int(self.fl.rows.value)

    def only_last_answer(self):
        fl, v = self.fl, lambda n: int(getattr(self.fl, n).value)
        return not int(self.dut.frame_busy.value) and v("rows_out") == 1 and v("fq_w") == v("fq_r") and not v("ws") and not v("s_act") \
            and v("aq_w") == v("aq_r") and not v("awvalid") and not v("wvalid") and v("b_out") == 1

    # ---- the cases
    async def boundary(self, f, nf, case):
        """Frame f's tiles are due; ends with frame nf started. True: f is to be compared."""
        kind, *opt = case.split("+")
        kind, _, arg = kind.partition(":")
        ready, blind = "r" in opt, "b" in opt
        assert not (ready and nf.fi == 0 and (nf.total, nf.rows) != (f.total, f.rows))
        good = True
        if kind == "twice":
            await self.until(lambda: self.live() == (1, 0, 0), "the frame alone")
            if not await self.start(nf):
                self.n["twice"] += 1
            await self.ax.write(HR.R_START, HR.START_TILE)
            if (st := await self.ax.read(HR.R_STATUS)) & 1:
                self.bad(f"twice: a tile started behind the refused START, STATUS 0x{st:x}")
            await self.reset(); await self.idle()
            self.strays(); self.g.wr = []
            await self.load(nf); await self.regs(nf)
            if not await self.start(nf):
                self.bad("twice: refused behind the reset")
            return False
        if kind in ("rows", "reset", "berr", "damaged", "owed", "short"):
            left = int(arg or 2)
            self.pic_gate = lambda ch: ch == "w" and int(self.fl.rows.value) >= f.rows - left
        if kind == "berr":
            self.fw.bad_write = f.base
        if kind == "last":
            self.pic_gate = lambda ch: ch == "b" and self.only_last_answer()
        if kind == "spin":
            self.fw.stall = 0.9
        if kind == "side":
            self.side_gate = lambda ch: ch == "aw" and bool(int(self.dut.tile_done_lvl.value))
        if kind == "short":
            win = [TH.TILE_BASE >> 12, TH.TILE_END - 1 >> 12, 1]
            await self.seq([(HR.R_TILE_WIN + 4 * i, v) for i, v in enumerate(win)])
        await self.tiles(f, damaged={"damaged": "tail:3", "short": "trunc:50"}.get(kind), save=kind != "side", extra=2000 * (kind == "owed"))
        if kind in ("damaged", "short"):
            good = False; self.n["damaged"] += kind == "damaged"
        # ---- the place of the early start
        if kind == "rows" and int(arg) >= 4:
            await self.until(lambda: self.rows_left(f) == int(arg), "the rows")
        elif kind in ("rows", "reset", "berr", "damaged", "owed", "short"):
            await self.until(lambda: self.rows_left(f) == int(arg or 2) and self.live() == (0, 1, 0), "the rows")
        elif kind == "last":
            await self.until(lambda: self.only_last_answer() and self.live() == (0, 1, 0), "the last answer")
        elif kind == "side":
            await self.until(lambda: self.live() == (0, 0, 1), "the sideband alone")
        if ready:
            await self.load(nf); await self.regs(nf)
        # ---- START
        taken = False
        if kind == "spin":
            while not taken:
                self.n["spins"] += 1
                # the registers of the next frame, once the filters and the sideband are done with this one's
                if not ready and self.live()[::2] == (0, 0):
                    await self.load(nf); await self.regs(nf); ready = True
                taken = await self.start(nf)
                if taken and not ready:                      # it became idle between the two
                    self.bad("spin: taken before the registers were written")
            self.fw.stall = 0.1
        elif kind != "plain":
            what, left = self.live(), self.rows_left(f)
            taken = await self.start(nf)
            if not taken:
                self.n["filters"] += what[0]; self.n["last"] += kind == "last"; self.n["side"] += what == (0, 0, 1); self.n["ready"] += ready; self.n["berr"] += kind == "berr"
                if what[1] and kind != "last" and not what[0]:
                    self.n[f"rows{min(left, 3)}"] += 1
        if blind and not taken:                              # the host goes on as if the frame ran
            self.g.wr = self.g.wr + nf.mine[3:]              # its CDF save is not refused: rows of no use, in the new frame's own place
            await self.tiles(nf, save=False)
            st = await self.wait(HR.R_STATUS, HR.ST_FRAME_DONE, HR.ST_FRAME_DONE, f"{self.tag}: the refused frame's end")
            if not st & HR.ST_UNSUP or not (await self.ax.read(HR.R_ERR)) & EARLY:
                self.bad(f"the refused frame ends with STATUS 0x{st:x}")
            self.n["blind"] += 1
        if kind == "berr" and not taken:
            e = await self.ax.read(HR.R_ERR)
            if e != EARLY | 1 << 7:
                self.bad(f"ERR 0x{e:x} behind a failed picture write and a refused START")
            self.fw.bad_write = None
        if kind == "short" and not taken:
            e, got = await self.ax.read(HR.R_ERR), [await self.ax.read(HR.R_TILE_WIN + 4 * i) for i in range(3)]
            if e & (EARLY | 1 << 12) != EARLY | 1 << 12:
                self.bad(f"ERR 0x{e:x} behind a tile with too few bytes and a refused START")
            if got != win:
                self.bad(f"the address window reads {got} behind a refused START, not {win}")
            self.n["short"] += 1
        if kind == "reset" and not taken:
            await self.reset()
            if (e := await self.ax.read(HR.R_ERR)):
                self.bad(f"ERR 0x{e:x} behind a soft reset")
            if self.live() != (0, 1, 0):
                self.bad(f"reset: the writer should still owe a burst: {self.live()}")
            if await self.start(nf):
                self.bad("a START on a writer that gives up was taken")
            self.n["reset"] += 1; good = False; ready = False
        self.pic_gate = self.side_gate = lambda ch: False
        if kind == "side":
            await self.saved()
        if not taken:
            await self.idle()
            self.strays(); self.g.wr = []                    # the frame before is complete: nothing may touch it from here on
            if good:
                self.check(f, "the frame before")
            if kind == "owed":                               # START before the loads: on the one read port they stand behind the reads owed
                await self.regs(nf)
                if not await self.start(nf):
                    self.bad("refused for the tile reads owed")
                if not (await self.ax.read(HR.R_STATUS)) & HR.ST_TILE_OWED:
                    self.bad("no tile reads were owed at the START")
                self.n["owed"] += 1
                await self.load(nf)
                return False
            if not ready:
                await self.load(nf); await self.regs(nf)
            if not await self.start(nf):
                self.bad("refused with everything idle")
            return False
        return good


async def bring_up(dut, stall=0.1):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    if hasattr(dut, "clk2x"):
        cocotb.start_soon(Clock(dut.clk2x, 5, unit="ns").start())

        async def phase():                                   # a quarter of a clock behind clk
            dut.phase.value = 0
            await Timer(2.5, "ns")
            await Clock(dut.phase, 10, unit="ns").start()
        cocotb.start_soon(phase())
    ax = AxiLite(dut, dut.clk)
    mem = AxiMem(dut, dut.clk, seed=1, stall=stall)
    g = B.Guard(); mem.mem = g
    rf, fw = mem.reader("m_rf_axi_"), mem.writer("m_rf_axi_")

    def checked(a):
        if g.on and not any(lo & ~63 <= a < (hi + 63 & ~63) for lo, hi in g.rd):
            g.stray_r.append(a)
        return g.get(a, mem.fill)
    mem._get = rf._get = checked
    dut.aresetn.value = 0
    await ClockCycles(dut.clk, 4)
    dut.aresetn.value = 1
    await ClockCycles(dut.clk, 2)
    host = Host(dut, ax, g, mem, fw)
    host.found, host.name, host.tag = [], "", ""
    for c in (mem.run(), mem.run_read(), rf.run_read(), fw.run()):
        cocotb.start_soon(c)
    return host, ax, mem, g


@cocotb.test()
async def early_start(dut):
    host, ax, mem, g = await bring_up(dut)
    file = os.environ["EARLY_IVF"]
    host.d, host.ref = op.parse_file(file), []
    nf = min(len(host.d.frames), int(os.environ.get("EARLY_FRAMES", "99")))
    name = Path(file).stem
    if name in PICS and nf <= len(PICS[name]) and not int(os.environ.get("EARLY_PASS", "0")):
        host.ref = list(PICS[name][:nf])
    for fi in range(0 if host.ref else nf):              # the first pass
        host.tag = f"{name} f{fi} first pass"
        f = host.plan(fi)
        await host.reset(); await host.idle()
        g.wr, g.rd, g.on = [], [], True
        await host.load(f); await host.regs(f)
        assert await host.start(f), f"{host.tag}: not started"
        await host.tiles(f); await host.idle()
        assert not await ax.read(HR.R_ERR), host.tag
        host.strays()
        host.ref.append(mem.read(f.base, f.total))
        m = host.md5(f, host.ref[-1])
        assert name not in PICS or m == PICS[name][fi], f"{host.tag}: md5 {m}, dav1d's is {PICS[name][fi]}"
        dut._log.info(f"{host.tag}: md5 {m}{', as dav1d' if name in PICS else ''}")
    assert not host.found, host.found[0]
    fi, prev = 0, None
    if not host.nbuf:
        await host.reset(); await host.idle()
    f = host.plan(0); g.wr = []; g.rd = []; g.on = True
    await host.load(f); await host.regs(f)
    assert await host.start(f)
    for case in os.environ["EARLY_CASES"].split(","):
        host.tag = f"{name} f{f.fi} {case}"
        t0 = host.now()
        fi = 0 if case in ("damaged", "short", "reset", "twice") else (f.fi + 1) % nf      # (its references are gone)
        g.rd = g.rd[-64:]
        nx = host.plan(fi)
        due = await host.boundary(f, nx, case)
        if prev:                                         # started too early and taken: the frames it hurt, now that all is over
            host.check(prev, "looked at a frame later")
        prev = f if due else None
        dut._log.info(f"{host.tag}: {host.now() - t0} clocks; START so far: {len(host.starts)}, refused {host.n['refused']}")
        f = nx
    await host.tiles(f); await host.idle()
    if prev:
        host.check(prev, "looked at a frame later")
    host.check(f, "the last frame"); host.strays()
    assert not await ax.read(HR.R_ERR)
    assert not mem.errors, f"AXI protocol errors: {mem.errors[:4]}"
    assert not host.found, f"{len(host.found)} findings, first: {host.found[0]}"
    dut._log.info(f"OK: {host.n}")


@cocotb.test()
async def start_clock(dut):
    host, ax, mem, g = await bring_up(dut, stall=0)          # no gaps: a job takes the same clocks each time
    d, fl = dut, dut.u_flush
    await TH.write_wide(ax, HR.R_HDR, TT.pack(HR.HDR_FIELDS, {n: dict(bit_depth=8, mi_rows=4, mi_cols=50).get(n, 0) for n, _ in HR.HDR_FIELDS}), HR.HDR_WORDS)
    PIC, MV, SEG, CDF = 0x1000_0F80, 0x4000_0FC0, 0x4100_0FC0, 0x4200_0FC0
    size = [(200, 16), (100, 8), (100, 8)]
    for p, (w, h) in enumerate(size):
        a = HR.R_DMA_PLANE + 0x10 * p
        await host.seq([(a, PIC + 0x10_0000 * p), (a + 4, 0), (a + 8, 0x400), (a + 12, w | h << 16)])
    await host.seq([(HR.R_DMA_CFG, HR.DMA_CFG_AUTO | 2 << 4), (0x1C4, MV), (0x1C8, 0), (0x1CC, 160), (0x1D0, SEG), (0x1D4, 0), (0x1D8, 40),
                    (HR.R_FS_CFG, 1), (0x718, CDF), (0x71C, 0)])
    span = lambda a, n: set(range(a, a + n))
    due = dict(row={x for p, (w, h) in enumerate(size) for y in range(h) for x in span(PIC + 0x10_0000 * p + 0x400 * y, w)},
               side=span(MV, 160 * 2) | span(SEG, 40 * 4), save=span(CDF, HR.CDF_AREA_BYTES))
    due["two"] = span(MV, 160 * 4) | span(SEG, 40 * 8)
    gap = []                                                 # clocks behind a job's beginning at which fs_owed alone was up

    async def over():                                        # no stream runs here to end the frame a START has begun
        d.u_dec.frame_busy.value = 0; d.u_dec.seq_active.value = 0
        await ClockCycles(d.clk, 4)

    async def job(kind, k):
        """One job; START's write begins k clocks behind its own beginning (None: no START). Its clocks, and was START taken."""
        await over()
        for p in range(3):
            fl.fl_addr[p].value = PIC + 0x10_0000 * p; fl.fl_y[p].value = 0
        d.fs_mv_cur.value = MV; d.fs_seg_cur.value = SEG
        g.clear(); n = len(host.starts)
        if kind == "row":
            fl.fq_w.value = (int(fl.fq_r.value) + 1) % 16
            d.u_dec.rel_next.value = int(d.u_dec.flushed_cnt.value) + 1   # the sequencer's count of released rows
        elif kind == "side":
            d.fs_row.value = 0; d.fs_pend.value = 1
        elif kind == "two":                                  # both row buffers of the sideband's writer full: it hands them over itself
            w = d.u_dec.g_fsw.u_fsw
            w.dma_buf.value = 0
            for b in range(2):
                w.pend_row[b].value = 0; w.pend[b].value = 1
        else:
            d.sv_pend.value = 1; d.sv_done_s.value = 0
        t0 = host.now()
        if k is not None:
            await ClockCycles(d.clk, k + 1)
            await ax.write(HR.R_START, HR.START_FRAME)
        else:
            await ClockCycles(d.clk, 2)
        while int(d.dma_pend.value) or int(d.fs_busy.value):
            if k is None and int(d.fs_owed.value) and not int(d.fs_active.value) and not int(d.fs_pend.value):
                gap.append(host.now() - t0)
            await RisingEdge(d.clk)
        await ClockCycles(d.clk, 3)
        if set(a for r in due.values() for a in r if a in g) != due[kind] or len(g) != len(due[kind]):
            host.bad(f"{len(g)} bytes written, not the {len(due[kind])} of the job")
        if k is None:
            return host.fell - t0
        if bool(await ax.read(HR.R_ERR) & EARLY) == host.starts[n][0]:
            host.bad(f"START taken {host.starts[n][0]}, ERR says otherwise")
        return host.starts[n][0]
    out = {}
    for kind in ("row", "side", "two", "save"):
        host.tag = f"{kind} alone"
        length = await job(kind, None)
        ks = [*(range(0, length - 6, 11) if kind != "save" else (0,)), *range(length - 6, length + 4)]
        if kind == "two":
            ks = sorted({*ks, *(k + o for k in gap for o in range(-8, 3) if k + o >= 0)})
        took = []
        for k in ks:
            host.tag = f"{kind}, START {k} clocks behind its beginning, {length} long"
            took.append(await job(kind, k))
        out[kind] = took.count(False)
        assert took == sorted(took) and took[0] is False and took[-1] is True, f"{kind}: taken {took}"
        dut._log.info(f"{kind}: {length} clocks, START refused {took.count(False)} times and then taken {took.count(True)} times")
    gaps = [i for t, i, b in host.starts if t]
    shut = [i for t, i, b in host.starts if not t and not any(b)]
    last = [shut.count(i) for i in range(4)]
    assert not mem.errors, f"AXI protocol errors: {mem.errors[:4]}"
    assert not host.found, f"{len(host.found)} findings, first: {host.found[0]}"
    assert min(last) >= 3 and gaps.count(4) >= 3, f"refused in the four clocks behind the last busy one: {last}, taken in the next: {gaps.count(4)}"
    assert host.gap >= 3, f"STARTs between two sideband rows: {host.gap}"
    dut._log.info(f"OK: {{start_clock: {out}, between two sideband rows {host.gap}, first four clocks refused {last}, next clock taken {gaps.count(4)}}}")
