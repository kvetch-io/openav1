"""Bases and strides with wrong low bits (BUG-107, docs/datasheet.md "Host values with a limit"): the streams of test_dec_host_inter with
every base, stride and row size of the host's written with random low bits in it, 1 .. 63 for the pictures' and 1 .. 7 for the state areas'.
dec_host keeps none of them: every picture, state area and CDF row must be the good one, no AXI fault, no burst across 4 KB (dec_host's own
check). A register that can be read must give the value without them. Counted per kind: a kind nobody wrote fails the suite (OK_NEED)."""
import collections
import os
import random
import cocotb

import axil
import test_dec_host_inter as M

GROUPS = [("pic_base", 63, {0x190 + 16 * p for p in range(3)}), ("pic_stride", 63, {0x198 + 16 * p for p in range(3)}),
          ("ref_base", 63, {0x400 + 0x40 * s + 16 * p for s in range(8) for p in range(3)}), ("ref_stride", 63, {0x408 + 0x40 * s + 16 * p for s in range(8) for p in range(3)}),
          ("mv_base", 7, {0x1C4}), ("mv_rowb", 7, {0x1CC}), ("seg_base", 7, {0x1D0}), ("seg_rowb", 7, {0x1D8}),
          ("load_seg", 7, {0x704}), ("load_rowb", 7, {0x70C}), ("load_cdf", 7, {0x710}), ("save_cdf", 7, {0x718}),
          ("src_base", 7, {0x740 + 0x20 * s for s in range(5)}), ("src_rowb", 7, {0x748 + 0x20 * s for s in range(5)})]
LOW = {a: (n, m) for n, m, regs in GROUPS for a in regs}


@cocotb.test()
async def dec_host_align(dut):
    rng, n = random.Random(107), collections.Counter({g[0]: 0 for g in GROUPS} | {"read_back": 0})
    write = axil.AxiLite.write

    async def wrong(self, addr, data, strb=0xF):
        if addr not in LOW:
            return await write(self, addr, data, strb)
        kind, mask = LOW[addr]
        assert not data & mask, f"the bench itself writes 0x{data:x} to 0x{addr:x}"
        low = rng.randint(1, mask)
        await write(self, addr, data | low, strb)
        n[kind] += 1
        if os.environ.get("ALIGN_NO_READ") == "1":           # (the planted fault: it must be found on the bus)
            return
        if addr < 0x400 or 0x700 <= addr < 0x740:            # (the reference table and the projection's sources read 0)
            got = await self.read(addr)
            assert got == data, f"0x{addr:x}: 0x{data | low:x} written, 0x{got:x} read, not 0x{data:x}"
            n["read_back"] += 1

    axil.AxiLite.write = wrong
    try:
        await M.decode_streams(dut)
    finally:
        axil.AxiLite.write = write
    dut._log.info(f"OK: {dict(n)}")
