#!/usr/bin/env python3
"""Scan chains in a mapped Nangate45 netlist (docs/chip-test.md, K60-305).

  chip_scan.py insert <in.v> <out.v> <top> [--chains N] [--order FILE] [--skip REGEX] [--report FILE]
      every DFF_Xn becomes SDFF_Xn, every CLKGATE_Xn the same gate with a test pin (CLKGATETST_Xn); new ports scan_en, scan_in[N], scan_out[N].
      --order: the chains, one instance a line, a blank line between two (from `order`). Without it: as they stand in the file, N chains.
      --skip:  flip-flops whose output net matches stay as they are (partial scan).
  chip_scan.py order <places> <chains> --chains N
      places: lines "instance x y" (um). One short tour over all, cut into N chains of equal length. Prints the straight length of the chain.

With scan_en low every cell does what the one it replaced did. A chain leaves through a buffer of its own.
"""
import argparse, re, sys

NAME = r"(?:\\\S+ |[A-Za-z_][\w$]*(?=[\s(]))"
NET = r"((?:\\\S+ |[^()\\])+?)"


def cells(text, kind):
    return re.finditer(rf"\b{kind}_X(\d+)\s+({NAME})\s*\((.*?)\)\s*;", text, re.S)


def insert(a):
    s = open(a.inp).read(); ffs, skipped = {}, 0
    if s.count("\nmodule ") + s.startswith("module ") != 1: sys.exit("chip_scan.py: one flat module is expected")
    for m in cells(s, "DFF"):
        q = re.search(rf"\.Q\s*\(\s*{NET}\s*\)", m[3] + ")"); qn = re.search(rf"\.QN\s*\(\s*{NET}\s*\)", m[3] + ")")
        out = (q or qn)[1].strip()
        if a.skip and re.search(a.skip, out): skipped += 1; continue
        ffs[m[2].strip()] = out
    if a.order:
        chains = [c.split("\n") for c in open(a.order).read().strip().split("\n\n")]
        bare = {n.replace("\\", ""): n for n in ffs}; chains = [[bare.get(x.replace("\\", ""), x) for x in c] for c in chains]     # OpenROAD writes a / in a name as \\/
        if sorted(x for c in chains for x in c) != sorted(ffs): sys.exit("chip_scan.py: the order's flip-flops are not the netlist's")
    else:
        l = list(ffs); n = a.chains; chains = [l[len(l) * i // n:len(l) * (i + 1) // n] for i in range(n)]
    si = {}
    for i, c in enumerate(chains):
        for k, x in enumerate(c): si[x] = f"scan_in[{i}]" if k == 0 else ffs[c[k - 1]]
    esc = lambda n: n + " " if n.startswith("\\") else n
    def ff(m):
        x = m[2].strip()
        return m[0] if x not in si else f"SDFF_X{m[1]} {m[2]} (.SE(scan_en),\n    .SI({esc(si[x])}),\n    {m[3].lstrip()});"
    s = re.sub(rf"\bDFF_X(\d+)\s+({NAME})\s*\((.*?)\)\s*;", ff, s, flags=re.S)
    s, gates = re.subn(rf"\bCLKGATE_X(\d+)\s+({NAME})\s*\(", r"CLKGATETST_X\1 \2 (.SE(scan_en),\n    ", s)
    n = len(chains); s, k = re.subn(rf"\bmodule {a.top}\s*\(", f"module {a.top} (scan_en,\n    scan_in,\n    scan_out,\n    ", s); assert k == 1, "no such top"
    i = s.index(";", s.index(f"module {a.top}")) + 1
    s = s[:i] + f"\n input scan_en;\n input [{n - 1}:0] scan_in;\n output [{n - 1}:0] scan_out;" + s[i:]
    s = s.replace("endmodule", "".join(f" BUF_X1 scan_out_buf_{i} (.A({esc(ffs[c[-1]])}),\n    .Z(scan_out[{i}]));\n" for i, c in enumerate(chains)) + "endmodule")
    open(a.out, "w").write(s)
    r = f"scan: {len(si)} flip-flops in {n} chains, longest {max(map(len, chains))}; left out {skipped}; {gates} clock gates with a test pin"
    print(r)
    if a.report: open(a.report, "w").write(r + "\n")


def order(a):
    import math
    p = [(l.split()[0] if not l.startswith("\\") else l.rsplit(None, 2)[0], *map(float, l.split()[-2:])) for l in open(a.places) if l.strip()]
    w = max(x for _, x, _ in p) - min(x for _, x, _ in p); h = max(y for *_, y in p) - min(y for *_, y in p)
    d = lambda a, b: abs(a[1] - b[1]) + abs(a[2] - b[2])
    size = lambda t: sum(d(x, y) for x, y in zip(t, t[1:]))
    def snake(n):
        x0 = min(x for _, x, _ in p); c = {}
        for q in p: c.setdefault(min(n - 1, int((q[1] - x0) / (w / n))), []).append(q)
        return [q for i in sorted(c) for q in sorted(c[i], key=lambda q: q[2], reverse=i % 2 == 1)]
    t = min((snake(n) for n in range(1, 2 * int(math.sqrt(len(p))) + 2)), key=size); first = size(t)
    for _ in range(30):                                                      # turn a stretch round, or move one, where that is shorter
        b = size(t)
        for i in range(1, len(t) - 2):
            for j in range(i + 1, min(i + 200, len(t) - 1)):
                if d(t[i - 1], t[j]) + d(t[i], t[j + 1]) < d(t[i - 1], t[i]) + d(t[j], t[j + 1]) - 1e-9: t[i:j + 1] = t[i:j + 1][::-1]
            for j in range(max(1, i - 200), min(i + 200, len(t) - 1)):
                if j in (i - 1, i): continue
                g = d(t[i - 1], t[i]) + d(t[i], t[i + 1]) - d(t[i - 1], t[i + 1])
                if d(t[j], t[i]) + d(t[i], t[j + 1]) - d(t[j], t[j + 1]) < g - 1e-9: q = t.pop(i); t.insert(j + 1 if j < i else j, q); break
        if size(t) > b * 0.998: break
    n = a.chains; c = [t[len(t) * i // n:len(t) * (i + 1) // n] for i in range(n)]
    open(a.out, "w").write("\n\n".join("\n".join(q[0] for q in x) for x in c) + "\n")
    print(f"order: {len(p)} flip-flops, {n} chains, straight length {sum(map(size, c)):.0f} um ({sum(map(size, c)) / len(p):.2f} a flip-flop; in file order {size(p):.0f}, first tour {first:.0f})")


ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter); sp = ap.add_subparsers(dest="cmd", required=True)
x = sp.add_parser("insert"); x.add_argument("inp"); x.add_argument("out"); x.add_argument("top"); x.add_argument("--chains", type=int, default=1); x.add_argument("--order"); x.add_argument("--skip"); x.add_argument("--report")
x = sp.add_parser("order"); x.add_argument("places"); x.add_argument("out"); x.add_argument("--chains", type=int, default=1)
a = ap.parse_args(); {"insert": insert, "order": order}[a.cmd](a)
