#!/usr/bin/env python3
"""HostDecoder.reset (tb/host_regs.py) against a register file whose DRAM writers and tile-byte reads outlast the soft reset (AV1-21, K60-121): nothing is
written before both are idle, and a writer that never ends is a HostError after the time limit. No simulator:
python3 tools/host/test_reset.py"""
import sys
import time
from pathlib import Path
from types import SimpleNamespace
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tb"))
import host_regs as HR     # noqa: E402


class Regs:
    """dma, fs, owed: how many reads of DMA_STATUS / FS_STATUS / STATUS still find it busy (None: for ever)."""
    def __init__(self, dma, fs, owed):
        self.left = {HR.R_DMA_STATUS: dma, HR.R_FS_STATUS: fs, HR.R_STATUS: owed}
        self.bit = {HR.R_DMA_STATUS: HR.DMA_FLUSH_BUSY, HR.R_FS_STATUS: 1, HR.R_STATUS: HR.ST_TILE_OWED}
        self.log = []

    def wr(self, a, v):
        self.log.append(("w", a, v))

    def rd(self, a):
        self.log.append(("r", a))
        n = self.left.get(a, 0)
        if n is None:
            return self.bit[a]
        if a in self.left:
            self.left[a] = max(0, n - 1)
        return self.bit[a] if n else 0

    def poll(self, a, mask, value, timeout):             # the bulk backend's (tools/host/hostlib.py): None at the limit
        t0 = time.monotonic()
        while time.monotonic() - t0 <= timeout:
            v = self.rd(a)
            if v & mask == value:
                return v
        return None


def main():
    for fast in (False, True):
        for dma, fs, owed in ((0, 0, 0), (5, 0, 0), (0, 5, 0), (3, 7, 0), (0, 0, 4), (2, 3, 1)):
            r = Regs(dma, fs, owed)
            HR.HostDecoder(r, poll_timeout=5, fast=SimpleNamespace(poll=r.poll) if fast else None).reset()
            assert [e for e in r.log if e[0] == "w"] == [("w", HR.R_CTRL, HR.CTRL_RST), ("w", HR.R_CTRL, 0)], r.log
            n = len(r.log[1:r.log.index(("w", HR.R_CTRL, 0))])
            assert n * HR.RST_READ_CLOCKS >= HR.RST_CLOCKS, f"{n} reads hold the reset for {n * HR.RST_READ_CLOCKS} clocks, {HR.RST_CLOCKS} are asked for"
            done = r.log.index(("w", HR.R_CTRL, 0))
            assert not any(r.left.values()), "went on with one of them busy"
            assert {e[1] for e in r.log[done + 1:]} == {HR.R_DMA_STATUS, HR.R_FS_STATUS, HR.R_STATUS}, r.log
        for dma, fs, owed, what in ((None, 0, 0, "picture flush"), (0, None, 0, "frame-state writer"), (0, 0, None, "tile bytes")):
            r = Regs(dma, fs, owed)
            t0 = time.monotonic()
            try:
                HR.HostDecoder(r, poll_timeout=0.2, fast=SimpleNamespace(poll=r.poll) if fast else None).reset()
            except HR.HostError as e:
                assert what in str(e) and "timeout" in str(e), e
            else:
                raise AssertionError(f"{what}: no error")
            assert 0.2 <= time.monotonic() - t0 < 2, "the time limit"
    print("OK: {test_reset: 18 resets}")


if __name__ == "__main__":
    main()
