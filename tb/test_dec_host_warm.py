"""The whole decoder reset in the middle of a frame, then the streams from the start, every picture compared (K60-293, BUG-103).
test_dec_host_inter's run is stopped where TS_WARM says, the reset given, and the same run started again from nothing, once for each point.
TS_WARM=<clocks>[p][e][r][w][s],..: that many clocks after the first frame's start, and from there on in the first clock in which all of these hold:
p: a run of samples is on its way through the residual add (recon_top's p_valid); e: it is the last run of its block (a p_valid left
standing there counted the blocks not written yet, ld_o, below zero, and the next decode hung: 27 of 13,500 resets on the card); r: the memory owes reads of reference samples; w: the picture
flush has a beat on the channel. s: a soft reset as the host gives it (HostDecoder.reset; the memories go on and answer what they owe) instead of
aresetn (the memories start afresh with it); with e the bench sets CTRL bit 0 itself, in that very clock, since a register write takes effect some clocks later. Everything else as test_dec_host_inter: TS_IVF, TS_FRAMES and the parameters.
r wants TS_AXI_LAT and TS_AXI_OUT, so that reads are still owed when the reset is over: that is checked."""
import os
import cocotb
from cocotb.triggers import ReadOnly, RisingEdge, Timer

import test_dec_host_inter as M
import host_regs as HR
from axil import AxiLite

LITE = ("s_axi_awvalid", "s_axi_wvalid", "s_axi_bvalid", "s_axi_arvalid", "s_axi_rvalid")


@cocotb.test()
async def dec_host_warm_reset(dut):
    points = os.environ["TS_WARM"].split(","); start = cocotb.start_soon; soft = False
    v = lambda s: int(s.value)
    guards = [dut.u_rg_ls, dut.u_rg_rf] + ([dut.u_rg_rf2] if hasattr(dut, "u_rg_rf2") else [])
    rc = dut.u_dec.u_rc
    last_run = lambda: v(rc.p_valid) and v(rc.pci) == v(rc.th_px) - 1 and rc.p_ro.value.to_signed() + 16 >= v(rc.tw_px)
    is_at = dict(p=lambda: v(rc.p_valid), e=last_run, r=lambda: any(v(g.owed) for g in guards[1:]), w=lambda: v(dut.m_rf_axi_wvalid),
                 s=lambda: not any(v(getattr(dut, s)) for s in LITE))
    bench, bus = [], []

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
        n = int(pt.rstrip("perws")); marks = pt[len(str(n)):]
        cocotb.start_soon = split
        run = start(M.decode_streams(dut, reset=not soft)); soft = "s" in marks
        await Timer(1, "ns"); seen = None; k = 0; adds = 0
        while True:
            await RisingEdge(dut.clk); await ReadOnly(); k += 1
            if run.done():
                run.result(); raise AssertionError(f"TS_WARM {pt}: the run was over before the reset")
            if seen is None:
                seen = k if v(dut.u_dec.frame_start) else None
            else:
                adds += v(rc.p_valid)
            if seen is not None and k - seen >= n and all(is_at[m]() for m in marks):
                break
        dut._log.info(f"TS_WARM {pt}: {'soft reset' if soft else 'aresetn'} {k - seen} clocks after the frame's start; p_valid {v(rc.p_valid)} (1 in {adds} of these clocks), recon_top in state {v(rc.rs)}, "
                      f"reads owed {[v(g.owed) for g in guards]}, flush beat {v(dut.m_rf_axi_wvalid)}")
        await Timer(1, "ns"); run.cancel(); cocotb.start_soon = start
        for s in ("s_axi_awvalid", "s_axi_wvalid", "s_axi_arvalid"):
            getattr(dut, s).value = 0
        if not soft:
            dut.aresetn.value = 0
            drop(bench); drop(bus)
            continue
        if "e" in marks:
            dut.ctrl.value = v(dut.ctrl) | HR.CTRL_RST
        ax = AxiLite(dut, dut.clk)
        await ax.write(HR.R_CTRL, HR.CTRL_RST); await ax.read(HR.R_CTRL); await ax.write(HR.R_CTRL, 0)
        owed = [v(g.owed) for g in guards]
        assert "r" not in marks or any(owed[1:]), f"TS_WARM {pt}: no read is owed any more when the reset is over: the point shows nothing (TS_AXI_LAT)"
        for reg, bit in ((HR.R_DMA_STATUS, HR.DMA_FLUSH_BUSY), (HR.R_FS_STATUS, 1), (HR.R_STATUS, HR.ST_TILE_OWED)):
            for _ in range(3000):
                if not await ax.read(reg) & bit:
                    break
            else:
                raise AssertionError(f"TS_WARM {pt}: register 0x{reg:x} does not come to rest")
        dut._log.info(f"TS_WARM {pt}: reads owed {owed} when CTRL bit 0 fell, {[v(g.owed) for g in guards]} when the host goes on")
        drop(bench)                                          # only now: the clock is one of them
    cocotb.start_soon = start
    dut._log.info(f"TS_WARM: {len(points)} resets; now the whole run")
    await M.decode_streams(dut, reset=not soft)
