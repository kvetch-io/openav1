#!/usr/bin/env python3
"""The netlist with scan chains does what the one without did while scan_en is low (docs/chip-test.md, K60-305).

  chip_scan_same.py <before.v> <after.v> <top> <cells.lib> <work dir> [--free] [--all]

Both netlists are cut at every flip-flop and clock gate, by instance name: outputs become inputs, and what decides the next state (a flip-flop's next_state
as the library has it, its clock; a gate's enable, its clock; every input of a memory) becomes outputs. What is left is logic without memory. A solver (yosys sat) compares all of it at once.
Cells that stand in both netlists with the same name, kind and nets are set aside first, if every net of the one before has the same driver in the one after: their outputs are
then the same free inputs on both sides, and the solver only has what is left (itx2d: 278,000 cells; all at once did not get through yosys in 20 minutes). --all gives it everything.
A flip-flop that is missing on one side, or an output, is a difference. --free leaves scan_en free: then the two must differ.
"""
import os, re, subprocess, sys
free = "--free" in sys.argv; full = "--all" in sys.argv; before, after, top, lib, work = [x for x in sys.argv[1:] if x not in ("--free", "--all")]
os.makedirs(work, exist_ok=True); L = open(lib).read()
NAME = r"(?:\\\S+ |[A-Za-z_][\w$]*(?=[\s(]))"
nxt = {}
for c in ("DFF_X1", "DFF_X2", "SDFF_X1", "SDFF_X2"):
    b = L[re.search(rf"cell ?\({c}\)", L).end():]; nxt[c] = re.search(r'next_state\s*:\s*"([^"]*)"', b)[1]
def cut(path, name):
    s = open(path).read(); keys = []; head = []
    def one(m):
        cell, inst, body = m[1], m[2].strip(), m[3]; p = {k: v.strip() for k, v in re.findall(r"\.(\w+)\s*\(\s*((?:\\\S+ |[^()])*)\)", body)}
        i = len(keys); esc = lambda v: v + " " if v.startswith("\\") else v
        if "DFF" in cell:
            d = re.sub(r"\b(SE|SI|D)\b", lambda k: "(" + esc(p[k[1]]) + ")", nxt[cell]).replace("!", "~").replace("*", "&").replace("+", "|"); keys.append(("f", inst))
            r = f"assign @d[{i}] = {d};\nassign @c[{i}] = {esc(p['CK'])};\n" + (f"assign {esc(p['Q'])} = @q[{i}];\n" if p.get("Q") else "") + (f"assign {esc(p['QN'])} = ~@q[{i}];\n" if p.get("QN") else "")
        else:
            keys.append(("g", inst)); e = f"({esc(p['E'])})" + (f" | ({esc(p['SE'])})" if "TST" in cell else "")
            r = f"assign @d[{i}] = {e};\nassign @c[{i}] = {esc(p['CK'])};\nassign {esc(p['GCK'])} = @q[{i}];\n"
        return r
    s = re.sub(rf"\b(S?DFF_X\d|CLKGATE(?:TST)?_X\d)\s+({NAME})\s*\((.*?)\)\s*;", lambda m: one(m), s, flags=re.S)
    def mem(m):                                          # a memory: all its inputs are compared, its outputs are free
        r = ""
        for k, v in re.findall(r"\.(\w+)\s*\(\s*((?:\\\S+ |[^()])*)\)", m[3]):
            v = v.strip()
            for b, x in enumerate([v] if v[:1] != "{" else [x.strip() for x in v[1:-1].split(",")][::-1]):
                i = len(keys); keys.append(("m", m[2].strip(), k, b)); x += " " if x.startswith("\\") else ""
                r += f"assign {x} = @q[{i}];\nassign @d[{i}] = 1'b0;\n" if re.fullmatch(r"R\d+_Q", k) else f"assign @d[{i}] = {x};\n" if x.strip() else ""
                r += f"assign @c[{i}] = 1'b0;\n"
        return r
    s = re.sub(rf"\b(c(?:sram|rom)_\d+)\s+({NAME})\s*\((.*?)\)\s*;", mem, s, flags=re.S)
    if re.search(r"\b(c(?:sram|rom)_\d+|S?DFF\w*|DL[LH]_X\d|CLKGATE\w*)\s+" + NAME, s): sys.exit("chip_scan_same.py: a register of a kind it does not know")
    return s, keys
g, kg = cut(before, "gold"); r, kr = cut(after, "gate")
if sorted(kg) != sorted(kr): print("DIFFERENT: the flip-flops or gates are not the same ones", len(kg), len(kr)); sys.exit(1)
at = {k: i for i, k in enumerate(kg)}; n = len(kg)
outs = {}                                               # kind of cell -> its output pins
for m in re.finditer(r"\bcell ?\((\w+)\)(.*?)(?=\bcell ?\(|\Z)", L, re.S): outs[m[1]] = set(re.findall(r"\bpin ?\((\w+)\)\s*\{(?:(?!\bpin ?\().)*?direction\s*:\s*\"?output", m[2], re.S))
CELL = rf"^[ \t]*(\w+_X\d+)\s+({NAME})\s*\(([^;]*?)\)\s*;"
def parts(s, keys):                                     # cells as (kind, name, pins), and who drives each net
    c, drive = {}, {}
    for m in re.finditer(CELL, s, re.M | re.S):
        pins = tuple(sorted((k, v.strip()) for k, v in re.findall(r"\.(\w+)\s*\(\s*((?:\\\S+ |[^()])*)\)", m[3]))); c[m[2].strip()] = (m[1], pins)
        for k, v in pins:
            if k in outs[m[1]] and v: drive[v] = ("cell", m[2].strip(), k)
    for m in re.finditer(r"^assign (.*?) = (~?)@q\[(\d+)\];", s, re.M): drive[m[1].strip()] = ("cut", keys[int(m[3])], m[2])
    return c, drive
aside = []
if not full:
    (cg, dg), (cr, dr) = parts(g, kg), parts(r, kr)
    if all(cr.get(k) == v for k, v in cg.items()) and all(dr.get(k) == v for k, v in dg.items()) and re.findall(r"^\s*assign (?!.*@).*$", g, re.M) == [x for x in re.findall(r"^\s*assign (?!.*@).*$", r, re.M) if "scan_" not in x]:
        aside = [n for n, d in dg.items() if d[0] == "cell"]
        strip = lambda s: re.sub(CELL, lambda m: "" if m[2].strip() in cg else m[0], s, flags=re.M | re.S).replace("\n\n", "\n")
        g, r = strip(g), strip(r); free_in = "".join(f"assign {n}{' ' if n[0] == chr(92) else ''} = @n[{i}];\n" for i, n in enumerate(aside))
        g, r = (x[:x.rindex("endmodule")] + free_in + x[x.rindex("endmodule"):] for x in (g, r))
print(f"set aside: {len(aside)} nets of cells that are the same in both" if aside else "nothing set aside, the solver has all of it", flush=True)
for name, s, m in (("gold", g, list(range(n))), ("gate", r, [at[k] for k in kr])):
    s = re.sub(r"@([dcq])\[(\d+)\]", lambda x: f"cut_{x[1]}[{m[int(x[2])]}]", s)
    s = re.sub(r"@n\[(\d+)\]", r"cut_n[\1]", s); s = re.sub(rf"\bmodule {top}\s*\(", f"module {name} (cut_n, cut_d, cut_c, cut_q, ", s); i = s.index(";", s.index("module " + name)) + 1
    s = s[:i] + f"\noutput [{n-1}:0] cut_d, cut_c;\ninput [{n-1}:0] cut_q;\ninput [{max(len(aside), 1) - 1}:0] cut_n;" + s[i:]; open(f"{work}/{name}.v", "w").write(s)
# scan_en is tied (or not) in a shell round the netlist, which also hides the chain's ends
s = open(f"{work}/gate.v").read(); w = re.search(r"input \[(\d+):0\] scan_in;", s); w = int(w[1]); EN = "free_en" if free else "1'b0"
pl = [x for x in re.findall(r"^[ \t]*(input|output)\s*(\[[^\]]*\])?\s*([^;]+);", open(f"{work}/gold.v").read(), re.M)]
decl = "".join(f"{a} {b} {x.strip()};\n" for a, b, c in pl for x in c.split(",")); names = [x.strip() for _, _, c in pl for x in c.split(",")]
more = "input free_en;\n" if free else ""
shell = lambda name, inner, extra: f"module {name} ({', '.join(names)}{', free_en' if free else ''});\n{decl}{more}{inner} u ({', '.join(f'.{x}({x})' for x in names)}{extra});\nendmodule\n"
open(f"{work}/shell.v", "w").write(shell("a", "gold", "") + shell("b", "gate", f", .scan_en({EN}), .scan_in({w + 1}'b0), .scan_out()"))
open(f"{work}/run.ys", "w").write(f"""read_liberty -ignore_miss_func {lib}
read_verilog {work}/gold.v {work}/gate.v {work}/shell.v
proc
hierarchy -check
flatten a b
miter -equiv -flatten a b m
hierarchy -top m
{'clean' if aside else 'techmap; opt -full'}
sat -verify -timeout 1500 -prove trigger 0 -set-def-inputs m
""")
p = subprocess.run(["yosys", "-l", f"{work}/yosys.log", "-q", f"{work}/run.ys"], capture_output=True, text=True); t = open(f"{work}/yosys.log").read()
if "SAT proof finished - no model found: SUCCESS!" in t and p.returncode == 0: print(f"SAME: {sum(k[0] != 'm' for k in kg)} flip-flops and gates, {sum(k[0] == 'm' for k in kg)} pins of memories, {len(names) - 4} ports, scan_en {'free' if free else '0'}"); sys.exit(0)
print("DIFFERENT" if "model found: FAIL" in t else "NOT SHOWN: " + (p.stderr.strip().split("\n") or [""])[-1][:300]); sys.exit(1)
