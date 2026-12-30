"""The whole decoder reset in the middle of a frame, then the streams from the start, every picture compared (K60-293, BUG-103).
test_dec_host_inter's run is stopped where TS_WARM says, the reset given, and the same run started again from nothing, once for each point.
TS_WARM=<clocks>[marks][s],..: that many clocks after the first frame's start, and from there on in the first clock in which all of these hold:
p: a run of samples is on its way through the residual add (recon_top's p_valid); e: it is the last run of its block (a p_valid left
standing there counted the blocks not written yet, ld_o, below zero, and the next decode hung: 27 of 13,500 resets on the card); r: the memory owes reads of reference samples; w: the picture
flush has a beat on the channel. Three for the motion-field projection (rtl/mf_project.sv; K60-303), which works before its frame starts: m: it is owed reads of a source;
c: a source's cell is about to be written into the band; b: it is between two sources (the second has asked for nothing yet, a band's first line). They want a frame with a source, b one with two:
frame 5 of mf_small_8bit, alone with TS_FRAMES=5 (the model makes its references), so that the first load after the reset projects too.
Of the in-loop filters, by what luma's stages hand on (rtl/fc_plane.sv), whatever stands behind them: f: a block leaves deblocking, a line leaves CDEF and a line leaves restoration, all in this clock;
g: a line leaves a plane's self-guided filter; u: a line leaves luma's super-resolution. l: three tile engines or more at work; k: an engine reads a palette. q: the second reference port (RCH2) is owed reads.
o, i, j: an address is on offer on m_axi, on m_rf_axi, on m_rf2_axi, and not taken at this clock's edge. a: not from the frame's start on but from the run's, so that the load before the first frame counts. s: a soft reset as the host gives it (HostDecoder.reset; the memories go on and answer what they owe) instead of
aresetn (the memories start afresh with it); with every mark but p, r and w the bench sets CTRL bit 0 itself, in that very clock, since a register write takes effect some clocks later. Everything else as test_dec_host_inter: TS_IVF, TS_FRAMES and the parameters.
r wants TS_AXI_LAT and TS_AXI_OUT, so that reads are still owed when the reset is over: that is checked, for m too.
At every soft reset each read port is watched until its guard (rtl/axi_rd_guard.sv) lets go: an address on offer stays as it is until it is taken, no other goes out, the engines get no beat, and all old bursts are answered.
TS_WARM_BLOCKS=1: at each point, and now and then in the last run, which blocks are at work (tb/warm_blocks.py): which ones no reset has met.
The OK line behind the bench's own counts the points, those with the projection at work, those at which each mark held, whether asked for or not, and what the guards did."""
import os
import re
import cocotb
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge, Timer

import test_dec_host_inter as M
import host_regs as HR
from axil import AxiLite
import warm_blocks

LITE = ("s_axi_awvalid", "s_axi_wvalid", "s_axi_bvalid", "s_axi_arvalid", "s_axi_rvalid")


NAMES = dict(m="mf_reads", c="mf_cells", b="mf_between", f="filters", g="self_guided", u="superres", l="lanes3", k="palette", q="rf2_reads", o="offer_ls", i="offer_rf", j="offer_rf2")   # mark -> counter


@cocotb.test()
async def dec_host_warm_reset(dut):
    points = os.environ["TS_WARM"].split(","); start = cocotb.start_soon; soft = False
    v = lambda s: int(s.value)
    guards = [dut.u_rg_ls, dut.u_rg_rf] + ([dut.u_rg_rf2] if hasattr(dut, "u_rg_rf2") else [])
    rc = dut.u_dec.u_rc
    last_run = lambda: v(rc.p_valid) and v(rc.pci) == v(rc.th_px) - 1 and rc.p_ro.value.to_signed() + 16 >= v(rc.tw_px)
    pj, pj_top = dut.u_dec.g_fsl.u_pj, dut.u_dec
    AS = "IDLE BGO CLEAR WAIT SRC LINE LEN AR DRAIN DONE".split()          # its astate_t
    between = lambda: (AS[v(getattr(pj, "as"))] in ("SRC", "LINE", "LEN", "AR") and 0 < v(pj.s) < v(pj.mf_nsrc)
                       and (v(getattr(pj, "as")) == AS.index("SRC") or (v(pj.line) == v(pj.b_y0) and v(pj.bx8) == 0)))
    planes = [dut.u_dec.u_fc.g_p[p].u_pl for p in range(3)]; luma = planes[0]
    engines = [dut.u_dec.u_ts.g_e[i] for i in range(len(dut.u_dec.u_ts.e_busy))]
    offer = lambda port: lambda: v(getattr(dut, port + "arvalid")) and not v(getattr(dut, port + "arready"))
    is_at = dict(a=lambda: True, m=lambda: v(pj_top.rd_own_pj) and v(pj.inflight), c=lambda: v(pj.v5), b=between, p=lambda: v(rc.p_valid), e=last_run, r=lambda: any(v(g.owed) for g in guards[1:]), w=lambda: v(dut.m_rf_axi_wvalid),
                 f=lambda: v(luma.lo_valid) and v(luma.co_valid) and v(luma.out_valid), g=lambda: any(v(p.u_lr.u_sg.out_v) for p in planes), u=lambda: v(luma.u_sra.use_sr) and v(luma.su_valid),
                 l=lambda: v(dut.u_dec.u_ts.e_busy).bit_count() > 2, k=lambda: any(v(e.u_ts.u_blk.u_pal.st) for e in engines), q=lambda: len(guards) > 2 and v(guards[2].owed),
                 o=offer("m_axi_"), i=offer("m_rf_axi_"), j=offer("m_rf2_axi_"), s=lambda: not any(v(getattr(dut, s)) for s in LITE))
    bench, bus = [], []
    blocks = warm_blocks.Blocks(dut) if os.environ.get("TS_WARM_BLOCKS") == "1" else None
    hits = dict(warm_points=len(points), mf_at_work=0, **dict.fromkeys(NAMES.values(), 0), offers_held=0, bursts_dropped=0)

    async def watch(pt, port, g):
        """a read port from the soft reset's edge until its guard lets go; at a falling edge: what the next rising edge takes"""
        sig = lambda n: v(getattr(dut, port + n)); held = None; k = dropped = 0
        while not v(dut.ctrl) & 1:                           # (a register write is on its way)
            await FallingEdge(dut.clk)
        old = v(g.owed); at_edge = True
        while at_edge or v(g.drain) or v(dut.ctrl) & 1:
            what = (sig("araddr"), sig("arlen"))
            if at_edge:
                held = what if sig("arvalid") and not sig("arready") else None
                first = f"{old} bursts owed, " + (f"0x{what[0]:x} on offer, {'taken at the edge' if sig('arready') else 'not taken'}" if sig("arvalid") else "nothing on offer")
                old += sig("arvalid"); hits["offers_held"] += held is not None
            else:
                assert bool(sig("arvalid")) == (held is not None) and (held is None or held == what), f"TS_WARM {pt}: {port} {k} clocks after the reset: offer {sig('arvalid')} 0x{what[0]:x} {what[1]}, held {held}"
                assert not v(g.e_rvalid), f"TS_WARM {pt}: {port}: the engines get an old beat"
                if held and sig("arready"):
                    held = None; first += f", taken after {k} clocks"
            if sig("rvalid") and v(g.m_rready) and sig("rlast"):
                old -= 1; dropped += 1
            at_edge = False; k += 1; await FallingEdge(dut.clk)
            assert k < 20000, f"TS_WARM {pt}: {port}: the guard does not let go"
        assert held is None and old == 0, f"TS_WARM {pt}: {port}: the guard lets go with {old} old bursts not answered, held {held}"
        hits["bursts_dropped"] += dropped
        dut._log.info(f"TS_WARM {pt}: {port}: {first}; {dropped} old bursts answered and dropped, the guard let go after {k} clocks")

    def split(c):                                            # the memories' tasks apart from the bench's
        t = start(c)
        (bus if getattr(c, "__qualname__", "").startswith("AxiMem") else bench).append(t)
        return t

    def drop(tasks):
        for t in tasks:
            if not t.done():
                t.cancel()
        tasks.clear()
    for pt in points:
        n, marks = re.fullmatch(r"(\d+)([a-z]*)", pt).groups(); n = int(n)
        cocotb.start_soon = split
        run = start(M.decode_streams(dut, reset=not soft)); soft = "s" in marks
        await Timer(1, "ns"); seen = None; k = 0; adds = 0
        while True:
            await RisingEdge(dut.clk); await ReadOnly(); k += 1
            if blocks and blocks.idle is None and k > 1 and v(dut.aresetn):
                blocks.at_rest()
            if run.done():
                run.result(); raise AssertionError(f"TS_WARM {pt}: the run was over before the reset")
            if seen is None:
                seen = k if v(dut.u_dec.frame_start) or "a" in marks and v(dut.aresetn) else None
            else:
                adds += v(rc.p_valid)
            if seen is not None and k - seen >= n and all(is_at[m]() for m in marks):
                break
        dut._log.info(f"TS_WARM {pt}: {'soft reset' if soft else 'aresetn'} {k - seen} clocks after the frame's start; p_valid {v(rc.p_valid)} (1 in {adds} of these clocks), recon_top in state {v(rc.rs)}, "
                      f"reads owed {[v(g.owed) for g in guards]}, flush beat {v(dut.m_rf_axi_wvalid)}")
        at = AS[v(getattr(pj, "as"))]; hits["mf_at_work"] += at != "IDLE"      # what the reset, given half a clock before the next edge, meets
        met = [m_ for m_ in NAMES if is_at[m_]()]
        for m_ in met:
            hits[NAMES[m_]] += 1
        dut._log.info(f"TS_WARM {pt}: the projection in A_{at}, source {v(pj.s)} of {v(pj.mf_nsrc)}, line {v(pj.line)}, {v(pj.inflight)} bursts owed, {v(pj.bq_n)} beats waiting, cells in its pipeline {int(v(pj.pipe_v))}; at work: {', '.join(NAMES[m_] for m_ in met)}")
        if blocks:
            blocks.point(pt)
        await Timer(1, "ns"); run.cancel(); cocotb.start_soon = start
        for s in ("s_axi_awvalid", "s_axi_wvalid", "s_axi_arvalid"):
            getattr(dut, s).value = 0
        if not soft:
            dut.aresetn.value = 0
            drop(bus)                                        # and no memory at the first clocks of the reset: an address still on offer there would be
            for _ in range(2):                               # taken by the next run's memory, which then answers one burst too many (seen at 0m of the frames 1 to 5)
                await RisingEdge(dut.clk)
            await Timer(1, "ns"); drop(bench)                # only now: the clock is one of them
            continue
        watched = [start(watch(pt, port, g)) for port, g in zip(("m_axi_", "m_rf_axi_", "m_rf2_axi_"), guards)]
        if set(marks) - set("aprws"):
            dut.ctrl.value = v(dut.ctrl) | HR.CTRL_RST
        ax = AxiLite(dut, dut.clk)
        await ax.write(HR.R_CTRL, HR.CTRL_RST); await ax.read(HR.R_CTRL); await ax.write(HR.R_CTRL, 0)
        owed = [v(g.owed) for g in guards]
        assert ("r" not in marks or any(owed[1:])) and ("m" not in marks or owed[0]), f"TS_WARM {pt}: no read is owed any more when the reset is over: the point shows nothing (TS_AXI_LAT)"
        for reg, bit in ((HR.R_DMA_STATUS, HR.DMA_FLUSH_BUSY), (HR.R_FS_STATUS, 1), (HR.R_STATUS, HR.ST_TILE_OWED)):
            for _ in range(3000):
                if not await ax.read(reg) & bit:
                    break
            else:
                raise AssertionError(f"TS_WARM {pt}: register 0x{reg:x} does not come to rest")
        dut._log.info(f"TS_WARM {pt}: reads owed {owed} when CTRL bit 0 fell, {[v(g.owed) for g in guards]} when the host goes on")
        for w in watched:
            await w
        drop(bench)                                          # only now: the clock is one of them
    cocotb.start_soon = start
    dut._log.info(f"TS_WARM: {len(points)} resets; now the whole run")
    if blocks:
        cocotb.start_soon(blocks.sample())
    await M.decode_streams(dut, reset=not soft)
    if blocks:
        blocks.report()
    dut._log.info(f"OK: {hits}")
