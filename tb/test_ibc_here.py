"""rtl/ibc_here.sv (AV1-28; by superblocks, K60-266 step E) against a list of the superblocks the store holds: the last HOLD of 128, or 4 HOLD of 64,
in raster order, the block's own the last. A source that begins in column x finds its lines on the chip from the block's superblock row upwards as long
as that column's superblock is in the list; one row above of 128 is looked at, three of 64. Every width in superblocks, every distance in columns, the
rows 0 .. 5, the last and three others; the 4x4 positions inside the superblocks at random. IH_FRAME_WIN=0: a whole picture's store."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer


@cocotb.test()
async def every_place(dut):
    cocotb.start_soon(Clock(dut.clk, 2, "ns").start())
    win = int(dut.FRAME_WIN.value); hold = int(dut.HOLD.value); rng = random.Random(1); st = dict(places=0, all=0, part=0, none=0)
    flat = "TS_NETLIST" in os.environ                # tools/fault_run.py: the netlist's port is one vector, cand[0] on top
    def cand(k): return int(dut.cand.value) >> 16 * (4 - k) & 0xffff if flat else int(dut.cand[k].value)
    for sb128 in (0, 1):
        dut.sb128.value = sb128; sb = 128 if sb128 else 64; m = sb // 4; n = hold if sb128 else 4 * hold; kup = 1 if sb128 else 3
        for cols in range(1, 4096 // sb + 1):
            for back in range(-cols + 1, cols):
                for r in {0, 1, 2, 3, 4, 5, 4096 // sb - 1, *(rng.randrange(4096 // sb) for _ in range(3))}:
                    c = rng.randint(max(0, back), min(cols - 1, cols - 1 + back)); src = c - back
                    dut.mi_cols.value = min(4 * 1024, rng.randint((cols - 1) * m + 1, cols * m)); dut.mi_row.value = r * m + rng.randrange(m)
                    dut.mi_col.value = c * m + rng.randrange(m); dut.src_x.value = rng.randrange(1 << 12)   # the column comes a clock after the block
                    for _ in range(1 + (r == 0)): await RisingEdge(dut.clk)                                 # the picture's width stands two clocks before
                    dut.src_x.value = src * sb + rng.randrange(sb); await Timer(1, "ns")
                    mine = r * cols + c; row = r + 1
                    while row > 0 and r - (row - 1) <= kup and mine - ((row - 1) * cols + src) < n: row -= 1
                    want = row * sb if win else 0; hit = int(dut.hit.value); assert hit and hit & (hit - 1) == 0, f"{hit:05b}"; got = cand(hit.bit_length() - 1)
                    assert got == want, f"superblocks of {sb}, {cols} a row, block in ({r}, {c}), source column {src}: first {got}, the store has it from line {want}"
                    st["places"] += 1; st["all" if want == 0 else "none" if row == r + 1 else "part"] += 1
    assert not win or st["none"] and st["part"]
    dut._log.info(f"OK: {{ibc_here: {st}}}")
