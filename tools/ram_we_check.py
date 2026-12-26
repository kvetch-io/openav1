#!/usr/bin/env python3
"""Does every bit of itx2d's transpose memory have the write enable the RTL gives it? (AV1-20, WF-83)

    tools/ram_we_check.py <build dir | functional netlist .v>

rtl/itx2d.sv g_bank[b].mem holds 38 bits a word in two halves, 19:0 and 37:20, each with its own write enable. A byte-write
pattern that is no multiple of 8 or 9 bits draws Synth 8-7032 whether Vivado builds it right or wrong, so the warning alone
says nothing: this reads the built netlist. Each bank must have all 38 bits, one enable for the lower half, another for the
upper one. Exit 0 only if every bank does, and if any bank was found at all.
"""
import collections, glob, os, re, sys

LOW, WIDTH = 20, 38

def main():
    if len(sys.argv) != 2: sys.exit(__doc__)
    f = sys.argv[1]
    if os.path.isdir(f):
        g = sorted(glob.glob(os.path.join(f, "proj", "u200.gen", "sources_1", "bd", "sys", "ip", "sys_host_0", "*_sim_netlist.v")))
        if len(g) != 1: sys.exit("RAM_WE_CHECK_FAILED: %d netlists under %s" % (len(g), f))
        f = g[0]
    ram = collections.defaultdict(dict); mod = None; cell = None
    for line in open(f, errors="replace"):
        s = line.strip()
        if line.startswith("module "): mod = s.split()[1]
        if cell is None:
            m = re.match(r"RAM\w+\b", s)
            if not m: continue
            cell = [m.group(0), None, None]
        m = re.search(r"g_bank\[(\d+)\]\.mem_reg_\d+_\d+_(\d+)_(\d+)", s)
        if m and cell[1] is None: cell[1] = tuple(map(int, m.groups()))
        m = re.search(r"\.WE\(((?:[^()]|\([^()]*\))*)\)", s)
        if m: cell[2] = m.group(1).strip()
        if s.endswith(");"):
            if cell[1]:
                if cell[0] != "RAM32X1D": sys.exit("RAM_WE_CHECK_FAILED: %s in bank %d: this check knows RAM32X1D only" % (cell[0], cell[1][0]))
                ram[(mod, cell[1][0])][cell[1][1]] = cell[2]
            cell = None
    bad = 0
    for (m, b), r in sorted(ram.items()):
        lo = {r.get(i) for i in range(LOW)}; hi = {r.get(i) for i in range(LOW, WIDTH)}
        if len(r) != WIDTH or len(lo) != 1 or len(hi) != 1 or lo == hi or None in lo | hi:
            bad += 1; print("bank %d in %s: %d bits, enables %s / %s" % (b, m, len(r), sorted(map(str, lo)), sorted(map(str, hi))))
    ok = ram and not bad
    print("RAM_WE_CHECK%s: %d banks, %d wrong" % ("" if ok else "_FAILED", len(ram), bad)); sys.exit(0 if ok else 1)

if __name__ == "__main__": main()
