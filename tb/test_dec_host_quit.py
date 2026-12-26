"""dec_host's two DRAM writers under a soft reset at every clock of their work (docs/damaged-streams.md, AV1-21).
Four jobs: a picture row (8-bit and packed widths), a sideband row, a CDF save. Each is started on its own (its request is
deposited; no stream is decoded), CTRL bit 0 rises after k clocks, for k = 0, 1, 2 .. to the job's end, against a memory of
one of three speeds; one case in three is reset again while it is still giving up. Checked at every clock, on both ports:
an address, a beat and its strobes stand still until taken; each burst gets the beats it was promised, `last` on the last
one, and one answer; no address appears after the reset. Then: the status is busy until the last answer and idle within
IDLE clocks of it, no row or save is reported done, no byte is written by a flush after the reset but the beat already on
the channel, and the next job, started at once, writes every byte of its lines once, nothing else, and is reported done once.
QUIT_STEP=n: every nth clock only, from another one for each speed; QUIT_JOBS=row,side ..: these jobs."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer

import dec_host_tb as TH                                     # first: it puts tools/ on the path
import test_tile_syntax as TT
import host_regs as HR
import obu_parser as op
import gen_stream as G
from axil import AxiLite

STEP = int(os.environ.get("QUIT_STEP", "1"))
JOBS = os.environ.get("QUIT_JOBS", "row,row_pk,side,save").split(",")
IDLE = 12                                                    # clocks from the last answer to idle
SPEEDS = dict(fast=(1.0, 1.0, 1, 3), slow_w=(0.7, 0.12, 1, 20), slow_b=(0.9, 0.8, 30, 90))   # P(awready), P(wready), clocks to the answer


class Port:
    """One write channel: the memory's side and the checks."""
    def __init__(self, dut, prefix, nb):
        self.s = lambda n: getattr(dut, prefix + n)
        self.dut, self.nb, self.pre = dut, nb, prefix
        self.speed = SPEEDS["fast"]
        self.rng = random.Random(1)
        self.n = 0
        self.clear()
        self.err = []
        self.on = False

    def clear(self):
        self.aws, self.wr, self.beat, self.answers, self.held_aw, self.held_w, self.last_b = [], [], 0, [], None, None, 0
        self.n_aw = 0

    def owed(self):
        return len(self.aws) + len(self.answers)

    async def run(self):
        s = self.s
        while self.on:
            await RisingEdge(self.dut.clk)
            await Timer(1, "ns")
            self.n += 1
            pa, pw, b0, b1 = self.speed
            s("awready").value = self.rng.random() < pa
            s("wready").value = self.rng.random() < pw
            b = bool(self.answers) and self.answers[0] <= self.n
            s("bvalid").value = b
            await ReadOnly()
            v = lambda n: int(s(n).value)
            aw = (v("awaddr"), v("awlen")) if v("awvalid") else None
            if self.held_aw and aw != self.held_aw:
                self.err.append(f"address {self.held_aw} became {aw} before it was taken")
            self.held_aw = aw if aw and not v("awready") else None
            if aw and v("awready"):
                self.aws.append(aw); self.n_aw += 1
                if (aw[0] & 0xFFF) + (aw[1] + 1) * self.nb > 0x1000:
                    self.err.append(f"burst {aw} crosses 4 KB")
            w = (v("wdata"), v("wstrb"), v("wlast")) if v("wvalid") else None
            if self.held_w and w != self.held_w:
                self.err.append("a beat changed before it was taken")
            self.held_w = w if w and not v("wready") else None
            if w and v("wready"):
                if not self.aws:
                    self.err.append("a beat without an address")
                else:
                    a, n = self.aws[0]
                    if w[2] != (self.beat == n):
                        self.err.append(f"wlast {w[2]} on beat {self.beat} of {n + 1}")
                    self.wr.append((self.n, a + self.nb * self.beat, w[1]))
                    self.beat += 1
                    if self.beat == n + 1:
                        self.aws.pop(0); self.beat = 0
                        self.answers.append(max([self.n + self.rng.randint(b0, b1)] + self.answers[-1:]))
            if b:
                if not v("bready"):
                    self.err.append("an answer not taken")
                else:
                    self.answers.pop(0); self.last_b = self.n

    def bytes(self, t0=0):
        out = []
        for t, a, strb in self.wr:
            if t > t0:
                out += [a + i for i in range(self.nb) if strb >> i & 1]
        return out


@cocotb.test()
async def quit_anywhere(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    ax = AxiLite(dut, dut.clk)
    for p in ("m_axi_", "m_rf_axi_", "m_rf2_axi_"):
        for n in ("arready", "rvalid"):
            getattr(dut, p + n).value = 0
    pic, side = Port(dut, "m_rf_axi_", 64), Port(dut, "m_axi_", 8)
    dut.aresetn.value = 0
    await ClockCycles(dut.clk, 4)
    dut.aresetn.value = 1
    for q in (pic, side):
        for n in ("awready", "wready", "bvalid", "bresp"):
            q.s(n).value = 0
    await ClockCycles(dut.clk, 4)
    data, _ = G.generate(1, dict(fmt="420", bd=8, w=64, h=16, sb128=False, tiles=False, screen=False, lossless=False, frames=1))
    d = op.Decoder(); d.feed_ivf(data)
    th = d.tiles[d.frames[0][0]][0]
    await TH.write_wide(ax, HR.R_HDR, TT.pack(HR.HDR_FIELDS, HR.hdr_vals(th)), HR.HDR_WORDS)
    await ax.write(HR.R_CTRL, 0)
    fl = dut.u_flush
    done = dict(row=0, side=0)

    async def count():
        while True:
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            done["row"] += int(dut.flush_done.value)
            done["side"] += int(dut.fs_done.value)
    cocotb.start_soon(count())
    # the lines of a job: two bases, so that the job after a reset never writes where the one before did
    WH = [(200, 3), (136, 2), (136, 2)]                      # luma 4 beats a line, chroma 3; bases near a 4 KB boundary: split bursts

    def planes(b):
        return [(0x1000_0000 * (b + 1) + 0x10_0000 * p + 0xF80, 0x400) for p in range(3)]
    MV, SEG = (160, 2), (40, 4)                              # bytes a line, lines (16 picture lines)

    async def program(b, pk):
        for p, (base, stride) in enumerate(planes(b)):
            r = HR.R_DMA_PLANE + 0x10 * p
            await ax.write(r, base); await ax.write(r + 4, 0); await ax.write(r + 8, stride)
            await ax.write(r + 12, WH[p][0] | WH[p][1] << 16)
        await ax.write(HR.R_DMA_CFG, HR.DMA_CFG_AUTO | 2 << 4 | (3 if pk else 0))
        for a, v in ((0x1C4, 0x4000_0000 * (b + 1) + 0xFC0), (0x1C8, 0), (0x1CC, MV[0]), (0x1D0, 0x4100_0000 * (b + 1) + 0xFC0), (0x1D4, 0),
                     (0x1D8, SEG[0]), (HR.R_FS_CFG, 1), (0x718, 0x4200_0000 * (b + 1) + 0xFC0), (0x71C, 0)):
            await ax.write(a, v)

    def expect(job, b, pk):
        out = []
        if job in ("row", "row_pk"):
            for (base, stride), (w, h) in zip(planes(b), WH):
                n = 64 * -(-w // 51) if pk else w
                out += [base + stride * y + i for y in range(h) for i in range(n)]
        elif job == "side":
            out += [0x4000_0000 * (b + 1) + 0xFC0 + i for i in range(MV[0] * MV[1])] + [0x4100_0000 * (b + 1) + 0xFC0 + i for i in range(SEG[0] * SEG[1])]
        else:
            out += [0x4200_0000 * (b + 1) + 0xFC0 + i for i in range(HR.CDF_AREA_BYTES)]
        return out

    async def begin(job, b):
        """The frame start's rewinding of the cursors and one request, by deposit."""
        for p, (base, _) in enumerate(planes(b)):
            fl.fl_addr[p].value = base; fl.fl_y[p].value = 0
        dut.fs_mv_cur.value = 0x4000_0000 * (b + 1) + 0xFC0; dut.fs_seg_cur.value = 0x4100_0000 * (b + 1) + 0xFC0
        fl.err.value = 0; dut.fs_err.value = 0
        if job.startswith("row"):
            fl.fq_w.value = (int(fl.fq_r.value) + 1) % (1 << len(fl.fq_r))
            dut.u_dec.rel_next.value = int(dut.u_dec.flushed_cnt.value) + 1   # the sequencer's count of released rows (dec_top checks the flush against it)
        elif job == "side":
            dut.fs_row.value = 0; dut.fs_pend.value = 1
        else:
            dut.sv_pend.value = 1; dut.sv_done_s.value = 0

    def busy(job):
        return int(fl.pending.value) if job.startswith("row") else int(dut.fs_busy.value)

    async def whole(job, b, pk, port, what):
        """A job that is let alone."""
        port.clear(); d0 = dict(done)
        await begin(job, b)
        n = 0
        await ClockCycles(dut.clk, 1); await Timer(2, "ns")
        while busy(job):
            await RisingEdge(dut.clk); await Timer(2, "ns")
            n += 1
            assert n < 60000, f"{what}: the next job does not end (walker {int(fl.ws.value)}, fss {int(dut.fss.value)})"
        await ClockCycles(dut.clk, 3); await Timer(2, "ns")
        got, want = port.bytes(), expect(job, b, pk)
        assert sorted(got) == sorted(want), (f"{what}: the next job wrote {len(got)} bytes, not {len(want)}; "
                                             f"{len(set(want) - set(got))} missing, {len(set(got) - set(want))} elsewhere, {len(got) - len(set(got))} twice")
        n_done = (done["row"] - d0["row"], done["side"] - d0["side"], int(dut.sv_done_s.value) if job == "save" else 0)
        assert n_done == dict(row=(1, 0, 0), side=(0, 1, 0), save=(0, 0, 1))[job[:4].rstrip("_")], f"{what}: the next job's done {n_done}"
        assert not port.owed(), f"{what}: idle with {port.owed()} bursts owed"
        return n

    rng = random.Random(21)
    total, seen = 0, {}
    for job in JOBS:
        pk = job == "row_pk" and int(dut.PK10.value) != 0
        if job == "row_pk" and not pk:
            continue
        port = pic if job.startswith("row") else side
        state = (lambda: sum(int(x.value != 0) << i for i, x in enumerate((fl.ws, fl.r_act, fl.s_act, fl.w_act, fl.bready)))) if job.startswith("row") else (lambda: int(dut.fss.value))
        await program(0, pk)
        port.on = True
        cocotb.start_soon(port.run())
        for speed in SPEEDS:
            port.speed = SPEEDS[speed]; port.rng = random.Random(7)
            length = await whole(job, 0, pk, port, f"{job} {speed}: alone")
            ks = range(0, length + 3) if job != "save" else [*range(180), *(range(length - 60, length + 3) if speed == "fast" else ())]   # the save: 1,501 rows of the same
            b = 0
            ks = list(ks)
            for k in sorted({*ks[list(SPEEDS).index(speed)::STEP], *ks[-12:]}):   # the last states, one clock each, always
                what = f"{job}, {speed} memory, reset after {k} clocks"
                port.clear(); port.rng = random.Random(1000 + k); d0 = dict(done)
                await begin(job, b)
                await ClockCycles(dut.clk, k + 1); await Timer(2, "ns")
                was = busy(job)
                at = (job, state(), int(port.s("awvalid").value), int(port.s("wvalid").value), bool(port.answers))
                seen[at] = seen.get(at, 0) + 1
                dut.ctrl.value = 1
                t0, hold = port.n, rng.choice((1, 2, 7))
                again = rng.randint(1, 40) if k % 3 == 2 else 0
                await ReadOnly()
                shown = int(port.s("awvalid").value)          # an address already on the channel may still be taken
                beat = int(port.s("wvalid").value)
                naw = port.n_aw - (1 if shown and int(port.s("awready").value) else 0)
                await ClockCycles(dut.clk, hold); await Timer(2, "ns")
                dut.ctrl.value = 0
                n = 0
                while True:
                    await ReadOnly()
                    if not busy(job):
                        break
                    await RisingEdge(dut.clk); await Timer(2, "ns")
                    n += 1
                    dut.ctrl.value = 1 if again and again <= n < again + 2 else 0
                    assert n < 8000, f"{what}: never idle (state {state()}, {port.owed()} bursts owed)"
                assert not port.owed() and not port.err, f"{what}: idle with {port.owed()} bursts owed; {port.err[:3]}"
                assert port.n_aw <= naw + shown, f"{what}: {port.n_aw - naw - shown} new bursts after the reset"
                assert port.n - max(port.last_b, t0) <= IDLE + hold, f"{what}: idle only {port.n - port.last_b} clocks after the last answer"
                late = port.bytes(t0) if port is pic else []
                assert len(late) <= 64 * beat, f"{what}: {len(late)} bytes written after the reset"
                await RisingEdge(dut.clk)
                await Timer(2, "ns")
                dut.ctrl.value = 0
                assert dict(done) == d0 or not was, f"{what}: reported done"
                if job == "save" and was:
                    assert not int(dut.sv_done_s.value), f"{what}: save reported done"
                total += 1
                if total % (64 if job == "save" else 2) == 0:
                    await whole(job, b, pk, port, what)
            assert not port.err, f"{job} {speed}: {port.err[:3]}"
            dut._log.info(f"{job}, {speed}: {length} clocks alone, {total} resets so far")
        port.on = False
        await ClockCycles(dut.clk, 3)
    states = {j: sorted({s for jj, s, *_ in seen if jj == j}) for j in {x[0] for x in seen}}
    dut._log.info(f"states seen at a reset: {states}")
    # rows: which of the flush's parts were at work, a bit each (walker, reader, sender's addresses, its beats, answers owed): every part
    # caught at work and idle with something else going on, and the answers alone
    parts = {s for j, s, *_ in seen if j == "row"}
    assert "row" not in JOBS or (16 in parts and all({bool(s >> i & 1) for s in parts if s} == {False, True} for i in range(5))), f"row: parts seen at a reset {sorted(parts)}"
    need = dict(side=set(range(9)), save={0} | set(range(9, 16)))
    for j, want in need.items():
        if j not in JOBS:
            continue
        assert want <= set(states[j]), f"{j}: no reset in states {want - set(states[j])}"
    dut._log.info(f"OK: {{dec_host_quit: {total} resets in {len(seen)} situations}}")


@cocotb.test()
async def load_after_load(dut):
    """The CDF load given up by a soft reset with bursts in flight, and the next one started before their answers come: it
    must hold its own rows, not the late beats of the first. QUIT_LOADS=n resets."""
    n_resets = int(os.environ.get("QUIT_LOADS", "6"))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    ax = AxiLite(dut, dut.clk)
    s = lambda n: getattr(dut, "m_axi_" + n)
    for p in ("m_axi_", "m_rf_axi_", "m_rf2_axi_"):
        for n in ("arready", "rvalid"):
            getattr(dut, p + n).value = 0
    dut.aresetn.value = 0
    await ClockCycles(dut.clk, 4)
    dut.aresetn.value = 1
    word = lambda a: (a * 0x9E3779B97F4A7C15 ^ a >> 7) & (1 << 64) - 1   # what memory holds at an address
    rng, st = random.Random(9), dict(owed=0, late=0, old=0)

    async def memory():
        q, t = [], 0                                          # bursts: [address, beats left, first clock]
        while True:
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            t += 1
            ar = rng.random() < 0.3
            r = bool(q) and q[0][2] <= t and rng.random() < 0.9
            s("arready").value = ar; s("rvalid").value = r; s("rresp").value = 0
            if r:
                s("rdata").value = word(q[0][0]); s("rlast").value = q[0][1] == 0
            await ReadOnly()
            if r:
                st["late"] += st["old"] > 0
                q[0][0] += 8; q[0][1] -= 1
                if q[0][1] < 0:
                    q.pop(0); st["old"] = max(0, st["old"] - 1)
            if ar and int(s("arvalid").value):
                q.append([int(s("araddr").value), int(s("arlen").value), t + st["lat"]])
            st["owed"] = len(q)
    st["lat"] = 40
    cocotb.start_soon(memory())
    rows = {}                                                # what the loader writes: row -> bits

    async def loader():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.u_dec.def_we_i.value):
                rows[int(dut.u_dec.def_addr_i.value)] = int(dut.u_dec.def_data_i.value)
    cocotb.start_soon(loader())
    for a, v in ((HR.R_LD_CFG, 2), (HR.R_LD_CDF_HI, 0)):
        await ax.write(a, v)
    over = 0
    for k in range(n_resets + 1):
        base = 0x1000_0000 * (k + 1)
        await ax.write(HR.R_LD_CDF_LO, base)
        rows.clear()
        await ax.write(HR.R_START, HR.START_LOAD)
        if k < n_resets:
            st["lat"] = 1500                                  # longer than the host needs to start the next load
            await ClockCycles(dut.clk, rng.randint(20, 400))
            over += st["owed"] > 0
            dut.ctrl.value = 1
            await ClockCycles(dut.clk, rng.choice((1, 3))); await Timer(2, "ns")
            dut.ctrl.value = 0; st["old"] = st["owed"]
            if k % 2 == 0 or k == n_resets - 1:
                st["lat"] = 40
    for _ in range(4000):
        if await ax.read(HR.R_FS_STATUS) & HR.FS_LD_DONE:
            break
        await ClockCycles(dut.clk, 20)
    else:
        raise AssertionError("the load after the resets does not end")
    await ClockCycles(dut.clk, 4)
    mask = (1 << 240) - 1                                    # (the counter field above is zeroed by the loader)
    bad = [r for r in range(HR.M.ROWS) if rows.get(r, 0) != sum(word(base + 32 * r + 8 * i) << 64 * i for i in range(4)) & mask]
    assert not bad, f"{len(bad)} of {HR.M.ROWS} rows are not the last load's, first {bad[:4]}"
    assert over and st["late"], (over, st)
    dut._log.info(f"OK: {{dec_host_quit_load: {over} loads given up with bursts in flight, {st['late']} late beats}}")
