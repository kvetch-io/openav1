"""Starts that come while the work of an earlier one still runs, and headers this build does not decode (ERR bit 2). The streams of test_dec_host_inter with a host that
writes START.tile and START.load a second time beside a tile row, and START.load a second time beside a load or a projection: each is refused, what runs goes on undisturbed
(the pictures are compared as always) and no done comes early. Behind them on the same dec_host: 4:2:2 and 4:4:4, and superblocks of 128 where SB128=0. Frame, tile and load are
refused, and each answers at once."""
import collections
import os
import cocotb
from cocotb.triggers import ClockCycles

import axil
import host_regs as HR
import test_dec_host_inter as M

rd, wr = axil.AxiLite.read, axil.AxiLite.write
n = collections.Counter(tile_beside_tile=0, load_beside_tile=0, load_beside_load=0, formats=0)
HDR = range(HR.R_HDR, HR.R_HDR + 4 * HR.HDR_WORDS, 4)
words = {}
probed = [False]                                             # ERR bit 2 stands in this frame because of this test


async def read(self, addr, expect=None):
    v = await rd(self, addr, expect)
    if probed[0] and addr == HR.R_ERR:
        v &= ~4
    if probed[0] and addr == HR.R_STATUS and not await rd(self, HR.R_ERR) & HR.ERR_STATUS & ~4:
        v &= ~HR.ST_UNSUP                                    # (the OR of ERR's bits, and this one is mine)
    return v


async def write(self, addr, data, strb=0xF):
    if addr in HDR:
        words[addr] = data
    await wr(self, addr, data, strb)
    if addr != HR.R_START:
        return
    d = self.dut
    if data & HR.START_FRAME:
        probed[0] = False
    if data & HR.START_TILE:
        for wait in (0, 150):
            await ClockCycles(self.clk, 10 + wait)
            for what, name in ((HR.START_TILE, "tile_beside_tile"), (HR.START_LOAD, "load_beside_tile")):
                assert int(d.tile_row.value), "the tile row is over already: this stream proves nothing"
                await wr(self, HR.R_START, what)
                err, st = await rd(self, HR.R_ERR), await rd(self, HR.R_STATUS)
                assert int(d.tile_row.value), "the tile row is over already: this stream proves nothing"
                assert err & 4, f"{name}: not refused, ERR 0x{err:x}"
                assert not st & HR.ST_TILE_DONE, f"{name}: the tile row still runs, and STATUS says done"
                probed[0] = True; n[name] += 1
    elif data & HR.START_LOAD:
        await ClockCycles(self.clk, 10)
        busy = lambda: int(d.ld_busy.value) or int(d.pj_busy.value)
        if busy():
            await wr(self, HR.R_START, HR.START_LOAD)
            err = await rd(self, HR.R_ERR)
            if busy():
                assert err & 4, f"a load beside a load: not refused, ERR 0x{err:x}"
                n["load_beside_load"] += 1


@cocotb.test()
async def dec_host_starts(dut):
    axil.AxiLite.read, axil.AxiLite.write = read, write
    try:
        await M.decode_streams(dut)
    finally:
        axil.AxiLite.read, axil.AxiLite.write = rd, wr
    ax = axil.AxiLite(dut, dut.clk)
    at = {f[0]: HR.pack(HR.HDR_FIELDS, {g[0]: (1 << g[1]) - 1 if g[0] == f[0] else 0 for g in HR.HDR_FIELDS}) for f in HR.HDR_FIELDS}
    good = sum(words[a] << 32 * i for i, a in enumerate(HDR))
    cases = [dict(mono=0, ssx=1, ssy=0), dict(mono=0, ssx=0, ssy=0)] + ([dict(sb128=1)] if os.environ.get("SB128", "0") == "0" else [])
    for c in cases:
        v = good
        for k, x in c.items():
            v = v & ~at[k] | (at[k] if x else 0)
        for i, a in enumerate(HDR):
            await wr(ax, a, v >> 32 * i & 0xFFFFFFFF)
        for what, reg, done in ((HR.START_LOAD, HR.R_FS_STATUS, HR.FS_LD_DONE), (HR.START_FRAME, HR.R_STATUS, HR.ST_FRAME_DONE), (HR.START_TILE, HR.R_STATUS, HR.ST_TILE_DONE)):
            await wr(ax, HR.R_START, what)
            err, st = await rd(ax, HR.R_ERR), await rd(ax, reg)
            assert err & 4 and st & done, f"{c}, START 0x{what:x}: ERR 0x{err:x}, register 0x{reg:x} is 0x{st:x}"
            assert not int(dut.tile_row.value) and not int(dut.ld_busy.value) and not int(dut.frame_busy.value), f"{c}, START 0x{what:x}: it runs"
        n["formats"] += 1
        await HR.soft_reset(ax)
    dut._log.info(f"OK: {dict(n)}")
