"""rtl/ibc_here.sv, every input (AV1-28): the row store holds the 256 luma lines that end with the superblock row the block
lies in, so the first line on the chip is that row's end less 256, or 0 at the top. IH_FRAME_WIN=0: a whole picture's store."""
import cocotb
from cocotb.triggers import Timer


@cocotb.test()
async def every_row(dut):
    win = int(dut.FRAME_WIN.value)
    n = 0; moved = 0
    for sb128 in (0, 1):
        dut.sb128.value = sb128
        for r in range(1 << len(dut.mi_row)):
            dut.mi_row.value = r
            await Timer(1, "ns")
            lines = 128 if sb128 else 64; end = (4 * r // lines + 1) * lines
            want = max(0, end - 256) if win else 0
            assert int(dut.first.value) == want, f"sb128 {sb128}, 4x4 row {r}: first {int(dut.first.value)}, the store begins at {want}"
            n += 1; moved += want > 0
    dut._log.info(f"OK: {{ibc_here: {n} rows, {moved} where the store no longer begins at line 0}}")
