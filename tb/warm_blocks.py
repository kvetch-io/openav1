"""Which blocks of the decoder are at work at a given clock (K60-303, for test_dec_host_warm): a block (an instance) is at work when one of its registers or
wires that say so has another value than right after the first reset. "Say so": the name says valid, busy, state or pending (tools/reset_check.py's rule), or
the variable has one of the RTL's enumerated state types. A memory or a block without such a name is not seen: report() lists those too."""
import re
from pathlib import Path

from cocotb.handle import HierarchyArrayObject, HierarchyObject
from cocotb.triggers import ReadOnly, RisingEdge

NAMES = re.compile(r"(valid|busy|state|pend|pending)(_?[a-z]?\d*|_[a-z]+)?$|_v\d*$|^v\d*$")


def states():
    """The variables of the enumerated types in rtl/."""
    out = set()
    for f in (Path(__file__).resolve().parent.parent / "rtl").glob("*.sv"):
        s = re.sub(r"//[^\n]*", "", f.read_text())
        for t in re.findall(r"typedef enum[^{]*\{[^}]*\}\s*(\w+)\s*;", s):
            for d in re.findall(rf"\b{t}\s+([\w\s,]+);", s):
                out |= {n.strip() for n in d.split(",")}
    return out


class Blocks:
    def __init__(self, dut):
        self.dut, self.idle, self.points, self.ran = dut, None, {}, set()
        st, self.sig, self.blind = states(), {}, []

        def walk(h, path):
            mine = {}
            for c in h:
                n = c._name
                if isinstance(c, HierarchyArrayObject):
                    for x in c:
                        walk(x, f"{path}.{x._name}")
                elif isinstance(c, HierarchyObject):
                    walk(c, f"{path}.{n}")
                elif NAMES.search(n) or n in st:
                    mine[n] = c
            if mine:
                self.sig[path] = mine
            else:
                self.blind.append(path)
        walk(dut, "dut")
        dut._log.info(f"warm_blocks: {len(self.sig)} scopes with {sum(map(len, self.sig.values()))} signals, {len(self.blind)} scopes without one")

    @staticmethod
    def val(h):
        try:
            return str(h.value)
        except Exception:
            return None

    def at_rest(self):
        self.idle = {p: {n: self.val(h) for n, h in m.items()} for p, m in self.sig.items()}

    def now(self):
        return {p: [n for n, h in m.items() if self.val(h) != self.idle[p][n]] for p, m in self.sig.items()}

    def point(self, name):
        self.points[name] = {p: w for p, w in self.now().items() if w}

    async def sample(self, every=199):
        while True:
            for _ in range(every):
                await RisingEdge(self.dut.clk)
            await ReadOnly()
            self.ran |= {p for p, w in self.now().items() if w}

    def report(self):
        log = self.dut._log.info
        for p in self.sig:
            hit = [k for k, w in self.points.items() if p in w]
            log(f"BLOCK {p}: {len(hit)} of {len(self.points)} points {','.join(hit)}{'' if hit or p in self.ran else ' (not at work in the last run either)'}; "
                f"{','.join(sorted({n for k in hit for n in self.points[k][p]})[:6])}")
        for p in self.blind:
            log(f"BLIND {p}")
