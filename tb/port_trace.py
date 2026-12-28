"""A digest of a module's ports, clock by clock: PortTrace(dut, names) samples the named signals after every rising
clock edge and hashes them (SHA-256 over the cycle's values in order). Two builds driven by the same stimulus that
print the same `cycles` and `digest` behaved the same on those ports in every clock: the proof that a parameter's
default leaves a module unchanged bit for bit and clock for clock (K60-153: HW8 = 0 against the tree before it).
With `view` (a function of {name: value} that returns what counts of it) the digest is of the ports under their valid.
The stimulus must be the same: set RANDOM_SEED (cocotb seeds Python's `random` from it) as well as the test's seed."""
import hashlib
import cocotb
from cocotb.triggers import RisingEdge, ReadOnly


class PortTrace:
    def __init__(self, dut, names, view=None):
        self.names, self.view = names, view
        self.sigs = [getattr(dut, n) for n in names]
        self.clk = dut.clk
        self.h = hashlib.sha256()
        self.cycles = 0
        self.task = cocotb.start_soon(self._run())

    async def _run(self):
        while True:
            await RisingEdge(self.clk)
            await ReadOnly()
            v = [int(s.value) for s in self.sigs]
            if self.view:
                v = self.view(dict(zip(self.names, v)))
            self.h.update((",".join(format(x, "x") for x in v) + "\n").encode())
            self.cycles += 1

    def line(self):
        return f"port trace: cycles {self.cycles} digest {self.h.hexdigest()[:32]}"
