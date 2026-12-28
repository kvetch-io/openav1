#!/usr/bin/env python3
"""Does every bit of itx2d's transpose memory have the write enable the RTL gives it? (AV1-20, WF-83)

    tools/ram_we_check.py <build dir | functional netlist .v>
    tools/ram_we_check.py --log <vivado.log>

rtl/itx2d.sv g_bank[b].mem holds 34 bits a word in two parts, 17:0 (MA) and 33:18 (MB), each with its own write enable. A
byte-write pattern that is no multiple of 8 or 9 bits draws Synth 8-7032 whether Vivado builds it right or wrong, so the
warning alone says nothing: the first form reads the built netlist. Each bank must have all 34 bits, one enable for the lower
part, another for the upper one. An enable with a high fan-out has several LUTs of one function on the same nets: they count as one.
Exit 0 only if every bank is right, and if any bank was found at all.
--log is for right after the synthesis: exit 1 when a Synth 8-7032 names any other memory, or this one with another width. Nothing
reads the enables of such a memory, so bin/gate.sh and bin/blk_gate.sh stop there: write each bit's enable out in the RTL (as itx2d
does), then teach this check the memory, with a waiver in docs/warnings/waivers.txt.
"""
import collections, glob, os, re, sys

LOW, WIDTH = 18, 34     # MA and MA + MB of rtl/itx2d.sv

def log(f):
    if not os.path.isfile(f): sys.exit("RAM_WE_LOG_FAILED: no %s" % f)
    known, other = 0, []
    for line in open(f, errors="replace"):
        if "[Synth 8-7032]" not in line: continue
        if re.search(r'RAM "g_bank\[\d+\]\.mem_reg" .*data width \(%d\)' % WIDTH, line): known += 1
        else: other.append(line.strip())
    for l in other[:5]: print(l[:240])
    print("RAM_WE_LOG%s: %d Synth 8-7032 on itx2d's memory, %d on others" % ("_FAILED" if other else "", known, len(other)))
    sys.exit(1 if other else 0)

def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--log": log(sys.argv[2])
    if len(sys.argv) != 2: sys.exit(__doc__)
    f = sys.argv[1]
    if os.path.isdir(f):
        g = sorted(glob.glob(os.path.join(f, "proj", "u200.gen", "sources_1", "bd", "sys", "ip", "sys_host_0", "*_sim_netlist.v")))
        if len(g) != 1: sys.exit("RAM_WE_CHECK_FAILED: %d netlists under %s" % (len(g), f))
        f = g[0]
    if not os.path.isfile(f): sys.exit("RAM_WE_CHECK_FAILED: no %s" % f)
    banks = {}; ram = collections.defaultdict(dict); lut = {}; mod = cell = None
    for line in open(f, errors="replace"):
        s = line.strip()
        if line.startswith("module "): mod = s.split()[1]; ram.clear(); lut.clear()
        if line.startswith("endmodule"):
            for b, r in ram.items(): banks[(mod, b)] = {i: lut.get(we, we) for i, we in r.items()}      # an enable's LUT stands for its net
        if cell is None:
            m = re.match(r"(RAM\w+|LUT[1-6])\b", s)
            if not m: continue
            cell = [m.group(0), None, []]
        m = re.search(r"g_bank\[(\d+)\]\.mem_reg_\d+_\d+_(\d+)_(\d+)", s)
        if m and cell[1] is None: cell[1] = tuple(map(int, m.groups()))
        cell[2] += re.findall(r"\.(INIT|WE|O|I[0-5])\(((?:[^()]|\([^()]*\))*)\)", s)
        if s.endswith(");"):
            pin = {k: v.strip() for k, v in cell[2]}
            if cell[0].startswith("LUT"):
                if "O" in pin: o = pin.pop("O"); lut[o] = " ".join([cell[0]] + ["%s=%s" % kv for kv in sorted(pin.items())])
            elif cell[1]:
                if cell[0] != "RAM32X1D": sys.exit("RAM_WE_CHECK_FAILED: %s in bank %d: this check knows RAM32X1D only" % (cell[0], cell[1][0]))
                ram[cell[1][0]][cell[1][1]] = pin.get("WE")
            cell = None
    bad = 0
    for (m, b), r in sorted(banks.items()):
        lo = {r.get(i) for i in range(LOW)}; hi = {r.get(i) for i in range(LOW, WIDTH)}
        if len(r) != WIDTH or len(lo) != 1 or len(hi) != 1 or lo == hi or None in lo | hi:
            bad += 1; print("bank %d in %s: %d bits, enables %s / %s" % (b, m, len(r), sorted(map(str, lo)), sorted(map(str, hi))))
    ok = banks and not bad
    print("RAM_WE_CHECK%s: %d banks, %d wrong" % ("" if ok else "_FAILED", len(banks), bad)); sys.exit(0 if ok else 1)

if __name__ == "__main__": main()
