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
SPEEDS = dict(fast=(1.0, 1.0, 1, 3), slow_w=(0.7, 0.12, 1, 20), slow_b=(0.9, 0.8, 30, 90),   # P(awready), P(wready), clocks to the answer
              wait=(0.8, 0.6, 1, 9), first=(0.9, 0.7, 2, 20))         # an address is taken only once its data is offered / once its burst's last beat is taken (AXI allows both)
SPEEDS = {k: v for k, v in SPEEDS.items() if k in os.environ.get("QUIT_SPEEDS", ",".join(SPEEDS)).split(",")}


class Port:
    """One write channel: the memory's side and the checks."""
    def __init__(self, dut, prefix, nb):
        self.s = lambda n: getattr(dut, prefix + n)
        self.dut, self.nb, self.pre = dut, nb, prefix
        self.speed = next(iter(SPEEDS.values()))
        self.rng = random.Random(1)
        self.n = self.ahead = 0
        self.clear()
        self.err = []
        self.on = False

    def clear(self):
        self.aws, self.wr, self.beat, self.answers, self.held_aw, self.held_w, self.last_b = [], [], 0, [], None, None, 0
        self.n_aw = 0; self.data = {}; self.ws = []           # ws: beats taken, not yet matched with their address

    def owed(self):
        return len(self.aws) + len(self.answers) + bool(self.ws)

    async def run(self):
        s = self.s
        while self.on:
            await RisingEdge(self.dut.clk)
            await Timer(1, "ns")
            self.n += 1
            pa, pw, b0, b1 = self.speed
            ar, wr = self.rng.random() < pa, self.rng.random() < pw
            if self.speed is SPEEDS.get("wait"):
                ar = ar and (self.held_w is not None or bool(self.ws))
            if self.speed is SPEEDS.get("first"):
                whole = any(x[3] for x in self.ws)
                ar, wr = ar and whole, wr and not whole
            s("awready").value = ar
            s("wready").value = wr
            b = bool(self.answers) and self.answers[0] <= self.n
            s("bvalid").value = b
            await Timer(1500, "ps")                          # behind the 2 ns at which a reset is set: what the RTL sees at the next edge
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
                if sum(x[3] for x in self.ws) >= len(self.aws) + (self.held_aw is not None):
                    self.err.append("a beat of a burst whose address is not even on offer")
                self.ws.append((self.n, *w)); self.ahead += not self.aws
            while self.aws and self.ws:
                t, data, strb, last = self.ws.pop(0)
                a, n = self.aws[0]
                if last != (self.beat == n):
                    self.err.append(f"wlast {last} on beat {self.beat} of {n + 1}")
                self.wr.append((t, a + self.nb * self.beat, strb)); self.data[a + self.nb * self.beat] = data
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
    WH = [(264, 3), (132, 2), (132, 2)]                      # luma 5 beats a line, chroma 3; bases near a 4 KB boundary: split bursts
    # the header says how many lines the flush has and how many MI rows the sideband: three lines for a short row job, 16 for the sideband's two rows
    head = {n: HR.words(TT.pack(HR.HDR_FIELDS, {**HR.hdr_vals(th), **HR.size_vals(WH[0][0], n)}), HR.HDR_WORDS) for n in (WH[0][1], 16)}
    for i, w in enumerate(head[16]):
        await ax.write(HR.R_HDR + 4 * i, w)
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

    def planes(b):
        return [(0x1000_0000 * (b + 1) + 0x10_0000 * p + 0xF80, 0x400) for p in range(3)]
    MV, SEG = (160, 2), (40, 4)                              # bytes a line, lines (16 picture lines)

    async def program(b, pk):
        for p, (base, stride) in enumerate(planes(b)):
            r = HR.R_DMA_PLANE + 0x10 * p
            await ax.write(r, base); await ax.write(r + 4, 0); await ax.write(r + 8, stride)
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
        await ax.write(HR.R_PERF_SEL, 0)                      # the decoder's clock runs: it must see what is put into its registers (K60-289)
        for i, w in enumerate(head[WH[0][1] if job.startswith("row") else 16]):
            dut.hdr_w[i].value = w
        await ax.write(HR.R_PERF_SEL, 0)                      # again, and the size has gone through dec_host's register
        for p, (base, _) in enumerate(planes(b)):
            fl.fl_addr[p].value = base; fl.fl_y[p].value = 0
        dut.fs_mv_cur.value = 0x4000_0000 * (b + 1) + 0xFC0; dut.fs_seg_cur.value = 0x4100_0000 * (b + 1) + 0xFC0
        fl.err.value = 0; dut.fs_err.value = 0
        if job.startswith("row"):
            TH.flush_job(dut, WH[0][0])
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
        if job == "save":                                    # and what it wrote are the store's rows
            base = 0x4200_0000 * (b + 1) + 0xFC0
            bad = [i for i, v in enumerate(store) if sum(port.data[base + 32 * i + 8 * k] << 64 * k for k in range(4)) != v]
            assert not bad, f"{what}: {len(bad)} rows of the save are not the store's, first {bad[:4]}"
        return n

    rng = random.Random(21)
    # the rows a save reads, put into engine 0's store
    store, cds = [], [u.u_ts.g_e[0].u_ts.u_cdf.u_mem for u in TH.decoders(dut)]
    for i in range(HR.M.ROWS):
        r = HR.M.RTL_ROW[i]; cnt = rng.getrandbits(6)
        n_e = 48 if r < 1024 else 16 if r < 1536 else 240
        v = rng.getrandbits(n_e)
        copies = len(cds[0].mem4) // HR.M.CLASS_ROWS[4]
        for cd in cds:
            (cd.mem4 if r < 1024 else cd.mem2 if r < 1536 else cd.mem16)[copies * (r & (1023 if r < 1024 else 511))].value = cnt << n_e | v
        store.append(cnt << 240 | v)
    total, seen, END = 0, {}, dict(side=7, save=11)           # dec_host's fsstate_t: FS_DONE, SV_DONE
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
            ks = range(0, length + 3) if job != "save" else [*range(180), *(range(length - 60, length + 3) if speed == next(iter(SPEEDS)) else ())]   # the save: 1,501 rows of the same
            b = 0
            ks = list(ks)
            for k in sorted({*ks[list(SPEEDS).index(speed)::STEP], *ks[-12:], *([length - 60] if job in END and speed == next(iter(SPEEDS)) else ())}):   # the last states, one clock each, always
                what = f"{job}, {speed} memory, reset after {k} clocks"
                port.clear(); port.rng = random.Random(1000 + k); d0 = dict(done)
                await begin(job, b)
                await ClockCycles(dut.clk, k + 1); await Timer(2, "ns")
                while job in END and k == length - 60 and int(dut.fss.value) != END[job]:   # its last state is one clock long: go there
                    await RisingEdge(dut.clk); await Timer(2, "ns")
                was = busy(job)
                at = (job, state(), int(port.s("awvalid").value), int(port.s("wvalid").value), bool(port.answers))
                seen[at] = seen.get(at, 0) + 1
                HR.put_ctrl(dut, 1)
                t0, hold = port.n, rng.choice((1, 2, 7))
                again = rng.randint(1, 40) if k % 3 == 2 else 0
                await ReadOnly()
                shown = int(port.s("awvalid").value)          # an address already on the channel may still be taken
                beat = int(port.s("wvalid").value)
                naw = port.n_aw                               # (this clock's address is counted later in it)
                await ClockCycles(dut.clk, hold); await Timer(2, "ns")
                HR.put_ctrl(dut, 0)
                n = 0
                while True:
                    await ReadOnly()
                    if not busy(job):
                        break
                    await RisingEdge(dut.clk); await Timer(2, "ns")
                    n += 1
                    HR.put_ctrl(dut, 1 if again and again <= n < again + 2 else 0)
                    assert n < 8000, f"{what}: never idle (state {state()}, {port.owed()} bursts owed)"
                assert not port.owed() and not port.err, f"{what}: idle with {port.owed()} bursts owed; {port.err[:3]}"
                assert port.n_aw <= naw + shown, f"{what}: {port.n_aw - naw - shown} new bursts after the reset"
                assert port.n - max(port.last_b, t0) <= IDLE + hold, f"{what}: idle only {port.n - port.last_b} clocks after the last answer"
                late = port.bytes(t0) if port is pic else []
                assert len(late) <= 64 * beat, f"{what}: {len(late)} bytes written after the reset"
                await RisingEdge(dut.clk)
                await Timer(2, "ns")
                HR.put_ctrl(dut, 0)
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
    need = dict(side=set(range(8)), save={0} | set(range(8, 12)))
    for j, want in need.items():
        if j not in JOBS:
            continue
        assert want <= set(states[j]), f"{j}: no reset in states {want - set(states[j])}"
    assert pic.ahead * ("row" in JOBS) + side.ahead * ("save" in JOBS) > 0 or not {"wait", "first"} & set(SPEEDS), "no beat was taken before its address"
    dut._log.info(f"OK: {{dec_host_quit: {total} resets in {len(seen)} situations, beats before their address: {pic.ahead} of pictures, {side.ahead} of the state}}")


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
    rows, parts = {}, {}                                     # what the loader writes: row -> bits

    async def loader():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.u_dec.def_we_i.value):
                i, g = HR.M.MAP_ROW[int(dut.u_dec.def_addr_i.value)], int(dut.u_dec.def_grp_i.value)
                parts.setdefault(i, {})[g] = int(dut.u_dec.def_data_i.value)
                if g == 3:                                   # the row's last group: cdf_gather has it now
                    rows[i] = HR.M.row_of_groups(i, [v for _, v in sorted(parts.pop(i).items())])
    cocotb.start_soon(loader())
    await write_depth(ax)                                    # the header before the load: without a good one the load is refused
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
            HR.put_ctrl(dut, 1)
            await ClockCycles(dut.clk, rng.choice((1, 3))); await Timer(2, "ns")
            HR.put_ctrl(dut, 0); st["old"] = st["owed"]
            if k % 2 == 0 or k == n_resets - 1:
                st["lat"] = 40
    for _ in range(4000):
        if await ax.read(HR.R_FS_STATUS) & HR.FS_LD_DONE:
            break
        await ClockCycles(dut.clk, 20)
    else:
        raise AssertionError("the load after the resets does not end")
    await ClockCycles(dut.clk, 4)
    room = lambda r: (1 << 48 if HR.M.RTL_ROW[r] < 1536 else 1 << 240) - 1   # a row's entries (the counter above them is zeroed by the loader)
    bad = [r for r in range(HR.M.ROWS) if rows.get(r, 0) != sum(word(base + 32 * r + 8 * i) << 64 * i for i in range(4)) & room(r)]
    assert not bad, f"{len(bad)} of {HR.M.ROWS} rows are not the last load's, first {bad[:4]}"
    assert over and st["late"], (over, st)
    dut._log.info(f"OK: {{dec_host_quit_load: {over} loads given up with bursts in flight, {st['late']} late beats}}")


async def write_depth(ax):
    """a frame header that says 8 bits a sample, 8x8 samples and nothing else: a START with a depth or a size the decoder does not take is refused (ERR bit 2)"""
    await TH.write_wide(ax, HR.R_HDR, TT.pack(HR.HDR_FIELDS, {**{n: 0 for n, _ in HR.HDR_FIELDS}, "bit_depth": 8, "ssx": 1, "ssy": 1, **HR.size_vals(8, 8)}), HR.HDR_WORDS)


@cocotb.test()
async def err_after_start(dut):
    """ERR read by a host at every clock after START's frame bit. A load of this frame failed (bit 5 by an answer with an error,
    bit 6 deposited) and a save of the frame before did (bit 9, deposited). The frame starts three clocks after
    the write is taken (docs/chip-registers.md) and a read waits until the write is through: it is done with the write or before it, or five
    clocks later or more, and then the first two stand and the third is gone."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    ax = AxiLite(dut, dut.clk)
    s = lambda n: getattr(dut, n)
    for p in ("m_axi_", "m_rf_axi_", "m_rf2_axi_"):
        for n in ("arready", "rvalid"):
            s(p + n).value = 0
    dut.aresetn.value = 0
    await ClockCycles(dut.clk, 4)
    dut.aresetn.value = 1
    now, wrote, regs = [0], [], {}

    async def watch():
        while True:
            await RisingEdge(dut.clk)                         # the values the flip-flops take at this edge
            now[0] += 1
            await ReadOnly()
            if int(dut.take.value) and int(dut.aw_a.value) == HR.R_START and int(dut.ax_d.value) == HR.START_FRAME:
                wrote.append(now[0])
            if int(dut.do_read.value) and int(dut.ar_a.value) == HR.R_ERR:
                regs["read"] = now[0]
    cocotb.start_soon(watch())

    async def memory():                                       # the loader's reads, every answer an error
        while True:
            await RisingEdge(dut.clk); await Timer(1, "ns")
            s("m_axi_arready").value = 1; s("m_axi_rvalid").value = 0
            await ReadOnly()
            if int(s("m_axi_arvalid").value):
                n = int(s("m_axi_arlen").value) + 1
                await RisingEdge(dut.clk); await Timer(1, "ns")
                s("m_axi_arready").value = 0
                for i in range(n):
                    s("m_axi_rvalid").value = 1; s("m_axi_rresp").value = 2; s("m_axi_rdata").value = 0; s("m_axi_rlast").value = i == n - 1
                    await RisingEdge(dut.clk); await Timer(1, "ns")
                s("m_axi_rvalid").value = 0
    cocotb.start_soon(memory())
    for a, v in ((HR.R_LD_CFG, 2), (HR.R_LD_CDF_HI, 0), (HR.R_LD_CDF_LO, 0x1000_0000)):
        await ax.write(a, v)
    await write_depth(ax)
    seen = {}
    for k in range(10):
        await ax.write(HR.R_START, HR.START_LOAD)
        for _ in range(4000):
            if await ax.read(HR.R_FS_STATUS) & HR.FS_LD_DONE:
                break
        else:
            raise AssertionError("the load does not end")
        dut.sv_err.value = 1
        for u in TH.decoders(dut):
            u.g_fsl.u_pj.mf_err.value = 1
        await ClockCycles(dut.clk, 3)
        assert await ax.read(HR.R_ERR) == 0x260, "before the start"

        async def rd():
            await ClockCycles(dut.clk, k); await Timer(1, "ns")
            s("s_axi_araddr").value = HR.R_ERR; s("s_axi_arvalid").value = 1; s("s_axi_rready").value = 1
            while True:
                await ReadOnly(); ok = int(s("s_axi_arready").value)
                await RisingEdge(dut.clk); await Timer(1, "ns")
                if ok:
                    break
            s("s_axi_arvalid").value = 0
            while True:
                await ReadOnly()
                if int(s("s_axi_rvalid").value):
                    v = int(s("s_axi_rdata").value)
                    await RisingEdge(dut.clk); await Timer(1, "ns")
                    return v
                await RisingEdge(dut.clk)
        t = cocotb.start_soon(rd())
        await ax.write(HR.R_START, HR.START_FRAME)
        v = await t
        seen[regs["read"] - wrote[-1]] = v
        HR.put_ctrl(dut, 1)
        await ClockCycles(dut.clk, 3); await Timer(2, "ns")
        HR.put_ctrl(dut, 0); dut.sv_err.value = 0
        await ClockCycles(dut.clk, 200)
    dut._log.info("ERR by clocks after the write of START: " + ", ".join(f"{c}: 0x{v:x}" for c, v in sorted(seen.items())))
    assert {0, 5, 6, 7} <= set(seen), seen
    assert not {1, 2, 3, 4} & set(seen), f"a read overtook the write on the register bus: {seen}"
    assert all(v == (0x60 if c >= 5 else 0x260) for c, v in seen.items()), seen
    dut._log.info(f"OK: {{err_after_start: {len(seen)} reads}}")


@cocotb.test()
async def read_windows(dut):
    """Which registers can be read back: all, or with REG_COPIES (CFG bit 23) not those that only the decoder's parts use (K60-277).
    The bits a register does not have read 0 in both; the reference table (0x400) and the projection's sources (0x740) read 0 in both."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    ax = AxiLite(dut, dut.clk)
    for p in ("m_axi_", "m_rf_axi_", "m_rf2_axi_"):
        for n in ("arready", "rvalid"):
            getattr(dut, p + n).value = 0
    dut.aresetn.value = 0
    await ClockCycles(dut.clk, 4)
    dut.aresetn.value = 1
    await ClockCycles(dut.clk, 4)
    cfg = await ax.read(HR.R_CFG); gone = os.environ.get("REG_COPIES", "0") != "0"
    p = {n: int(getattr(dut, n).value) for n in ("TPE", "TE", "FBX", "FBY", "ITX_LANES", "PK10", "SB128", "FRAME_URAM")}
    was = (1 << 31 | p["TPE"] - 1 << 28 | p["TE"] << 24 | p["FBX"] << 16 | p["FBY"] << 8 | p["ITX_LANES"] << 4 | (p["PK10"] != 0) << 3 | 1 << 2
           | (p["SB128"] & 1) << 1 | p["FRAME_URAM"] & 1)          # CFG as it was before bit 23: the card's build reads exactly this
    dut._log.info(f"CFG 0x{cfg:08x}, before K60-277 0x{was:08x}")
    assert cfg == was | gone << 23, "CFG"
    nl = int(dut.TE.value) * int(dut.TPE.value); col = 0x300 if int(dut.TPE.value) > 1 else 0x060
    parts = [0x080, 0x0C0, 0x100, 0x140, 0x200, 0x27C, 0x600, 0x604] + ([col, col + 4 * nl - 4] if nl > 1 else []) + ([0x340] if int(dut.TPE.value) > 1 else [])
    kept = [0x008, 0x180, 0x190, 0x1C4, 0x704, 0x728, 0x880]; never = [0x400, 0x434, 0x5C8, 0x740]
    v = 0x05050504                                           # (CTRL's reset bit stays 0)
    for r in parts + kept + never:
        await ax.write(r, v)
    got = {r: await ax.read(r) for r in parts + kept + never}
    dut._log.info(f"REG_COPIES {int(gone)}: " + ", ".join(f"0x{r:03x}: 0x{x:x}" for r, x in got.items()))
    assert all((got[r] == 0) == gone for r in parts), "the parts' registers"
    assert all(got[r] for r in kept) and not any(got[r] for r in never), "the registers that stay"
    dut._log.info(f"OK: {{'read_windows': {len(got)}, 'read_zero': {sum(not got[r] for r in parts)}}}")


@cocotb.test()
async def err_twice(dut):
    """The same error in two frames without a soft reset between: ERR shows it for each. An inter feature reconstruction does
    not have (bit 3, its register deposited; no legal stream has one), and a tile register written by a part of a word (bit 10,
    through the bus). An access before the START belongs to the frame that starts, and to that one only."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    ax = AxiLite(dut, dut.clk)
    for p in ("m_axi_", "m_rf_axi_", "m_rf2_axi_"):
        for n in ("arready", "rvalid"):
            getattr(dut, p + n).value = 0
    got = []

    async def fresh():
        dut.aresetn.value = 0
        await ClockCycles(dut.clk, 4)
        dut.aresetn.value = 1
        await ClockCycles(dut.clk, 4)
        await write_depth(ax)

    async def look(what, want):
        await ClockCycles(dut.clk, 6)
        e, st, fst = await ax.read(HR.R_ERR), await ax.read(HR.R_STATUS), await ax.read(HR.R_FS_STATUS)
        got.append((what, e == want))
        dut._log.info(f"{what}: ERR 0x{e:x}, due 0x{want:x}; STATUS bit 2 {st >> 2 & 1}; FS_STATUS bit 8 {fst >> 8 & 1}")

    async def feature():
        for u in TH.decoders(dut):
            u.u_rc.mc_unsup.value = 1

    async def strobe():
        await ax.write(HR.R_TILE_RD + 8, 0x1234, strb=3)

    async def start():
        """The frame before is over (no stream runs here to end it): on one that is not, the start would be refused (K60-280)."""
        for u in TH.decoders(dut):
            u.frame_busy.value = 0; u.seq_active.value = 0
        await ClockCycles(dut.clk, 3)
        await ax.write(HR.R_START, HR.START_FRAME)
    for name, bit, make in (("feature", 0x8, feature), ("strobe", 0x400, strobe)):
        await fresh()
        for k in range(3):
            await start(); await look(f"{name}, frame {k} started", 0)
            if k < 2:
                await make(); await look(f"{name}, frame {k} with it", bit)
        if name != "feature":
            await fresh()
            await make(); await look(f"{name} before a start", bit)
            await start(); await look(f"{name}, the frame then started", bit)
            await start(); await look(f"{name}, the next one", 0)
    assert all(ok for _, ok in got), f"ERR is not what is due: {[w for w, ok in got if not ok]}"
    dut._log.info(f"OK: {{err_twice: {len(got)} readings}}")
