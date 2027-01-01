#!/usr/bin/env python3
"""The netlist with scan chains does what the one without did while scan_en is low (docs/chip-test.md, K60-305).

  chip_scan_same.py <before.v> <after.v> <top> <cells.lib> <work dir> [--free] [--free-mode] [--all] [--table T]

Both netlists are cut at every flip-flop and clock gate, by instance name: outputs become inputs, and what decides the next state (a flip-flop's next_state
as the library has it, its clock; a gate's enable, its clock; every input of a memory) becomes outputs. What is left is logic without memory. A solver (yosys sat) compares all of it at once.
Cells that stand in both netlists with the same name, kind and nets are set aside first, if every net of the one before has the same driver in the one after: their outputs are
then the same free inputs on both sides, and the solver only has what is left (itx2d: 278,000 cells; all at once did not get through yosys in 20 minutes). --all gives it everything.
With the memories' self-test in the one after (tools/chip_mbist.py): mt_run and scan_test are 0 too, its own registers (mt_*) hold whatever they like, and nets that it now drives (the
memories' outputs behind its multiplexers) are compared one by one. --table: the memories are those of that table; a memory's own test pins are then not looked at, but the pin that chooses them is.
A flip-flop that is missing on one side, or an output, is a difference. --free leaves scan_en free, --free-mode test_mode (where chip_scan.py --root made one; 0 otherwise): then the two must differ.
"""
import os, re, subprocess, sys
TAB = {}
if "--table" in sys.argv:
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); from chip_mbist import table; i = sys.argv.index("--table"); TAB = table(sys.argv[i + 1]); del sys.argv[i:i + 2]
MEM = "|".join([r"c(?:sram|rom)_\d+", *map(re.escape, TAB)])
quiet = {c: {q for _, p in t["ports"] for f, (q, _) in p.items() if f[0] == "t" and f != "tsel"} for c, t in TAB.items()}; gives = {c: {p["q"][0] for _, p in t["ports"] if "q" in p} for c, t in TAB.items()}
free = "--free" in sys.argv; full = "--all" in sys.argv; before, after, top, lib, work = [x for x in sys.argv[1:] if x not in ("--free", "--free-mode", "--all")]; mode = "--free-mode" in sys.argv; root = re.search(r"\binput [^;]*\btest_mode\b", open(after).read())
if mode and not root: sys.exit("chip_scan_same.py: --free-mode, and there is no test_mode")
os.makedirs(work, exist_ok=True); L = open(lib).read()
YOSYS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../toolchain/oss-cad-suite/bin/yosys")      # not the system's
NAME = r"(?:\\\S+ |[A-Za-z_][\w$]*(?=[\s(]))"
nxt = {}
for c in ("DFF_X1", "DFF_X2", "SDFF_X1", "SDFF_X2"):
    b = L[re.search(rf"cell ?\({c}\)", L).end():]; nxt[c] = re.search(r'next_state\s*:\s*"([^"]*)"', b)[1]
def cut(path, name):
    s = open(path).read(); keys = []
    def one(m):
        cell, inst, body = m[1], m[2].strip(), m[3]; p = {k: v.strip() for k, v in re.findall(r"\.(\w+)\s*\(\s*((?:\\\S+ |[^()])*)\)", body)}
        i = len(keys); esc = lambda v: v + " " if v.startswith("\\") else v
        if "DFF" in cell:
            d = re.sub(r"\b(SE|SI|D)\b", lambda k: "(" + esc(p[k[1]]) + ")", nxt[cell]).replace("!", "~").replace("*", "&").replace("+", "|")
            if inst.startswith("mt_"): own.append(inst); o = len(own) - 1; return (f"assign {esc(p['Q'])} = @o[{o}];\n" if p.get("Q") else "") + (f"assign {esc(p['QN'])} = ~@o[{o}];\n" if p.get("QN") else "")
            keys.append(("f", inst))
            r = f"assign @d[{i}] = {d};\nassign @c[{i}] = {esc(p['CK'])};\n" + (f"assign {esc(p['Q'])} = @q[{i}];\n" if p.get("Q") else "") + (f"assign {esc(p['QN'])} = ~@q[{i}];\n" if p.get("QN") else "")
        elif inst.startswith("mt_"): own.append(inst); return f"assign {esc(p['GCK'])} = @o[{len(own) - 1}];\n"
        else:
            keys.append(("g", inst)); e = f"({esc(p['E'])})" + (f" | ({esc(p['SE'])})" if "TST" in cell else "")
            r = f"assign @d[{i}] = {e};\nassign @c[{i}] = {esc(p['CK'])};\nassign {esc(p['GCK'])} = @q[{i}];\n"
        return r
    s = re.sub(rf"\b(S?DFF_X\d|CLKGATE(?:TST)?_X\d)\s+({NAME})\s*\((.*?)\)\s*;", lambda m: one(m), s, flags=re.S)
    def mem(m):                                          # a memory: all its inputs are compared, its outputs are free
        r = ""
        for k, v in re.findall(r"\.(\w+)\s*\(\s*((?:\\\S+ |[^()])*)\)", m[3]):
            v = v.strip()
            if k in quiet.get(m[1], ()): continue
            for b, x in enumerate([v] if v[:1] != "{" else [x.strip() for x in v[1:-1].split(",")][::-1]):
                i = len(keys); keys.append(("m", m[2].strip(), k, b)); x += " " if x.startswith("\\") else ""
                r += f"assign {x} = @q[{i}];\nassign @d[{i}] = 1'b0;\n" if (k in gives[m[1]] if m[1] in gives else re.fullmatch(r"R\d+_Q", k)) else f"assign @d[{i}] = {x};\n" if x.strip() else ""
                r += f"assign @c[{i}] = 1'b0;\n"
        return r
    s = re.sub(rf"\b({MEM})\s+({NAME})\s*\((.*?)\)\s*;", mem, s, flags=re.S)
    if re.search(r"\b(c(?:sram|rom)_\d+|S?DFF\w*|DL[LH]_X\d|CLKGATE\w*)\s+" + NAME, s): sys.exit("chip_scan_same.py: a register of a kind it does not know")
    return s, keys
own = []; g, kg = cut(before, "gold"); r, kr = cut(after, "gate")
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
aside, turned = [], []
if not full:
    (cg, dg), (cr, dr) = parts(g, kg), parts(r, kr)
    turned = [k for k, v in dg.items() if v[0] == "cut" and v[1][0] == "m" and (dr.get(k) or ("", "", ""))[1][:3] == "mt_"]
    if all(cr.get(k) == v for k, v in cg.items()) and all(dr.get(k) == v for k, v in dg.items() if k not in turned) and re.findall(r"^\s*assign (?!.*@).*$", g, re.M) == [x for x in re.findall(r"^\s*assign (?!.*@).*$", r, re.M) if "scan_" not in x]:
        aside = [n for n, d in dg.items() if d[0] == "cell"]
        strip = lambda s: re.sub(CELL, lambda m: "" if m[2].strip() in cg else m[0], s, flags=re.M | re.S).replace("\n\n", "\n")
        g, r = strip(g), strip(r); free_in = "".join(f"assign {n}{' ' if n[0] == chr(92) else ''} = @n[{i}];\n" for i, n in enumerate(aside))
        free_in += "".join(f"assign cut_t[{i}] = {n}{' ' if n[0] == chr(92) else ''};\n" for i, n in enumerate(turned))
        g, r = (x[:x.rindex("endmodule")] + free_in + x[x.rindex("endmodule"):] for x in (g, r))
print(f"set aside: {len(aside)} nets of cells that are the same in both" if aside else "nothing set aside, the solver has all of it", flush=True)
for name, s, m in (("gold", g, list(range(n))), ("gate", r, [at[k] for k in kr])):
    s = re.sub(r"@([dcq])\[(\d+)\]", lambda x: f"cut_{x[1]}[{m[int(x[2])]}]", s)
    s = re.sub(r"@([no])\[(\d+)\]", r"cut_\1[\2]", s); s = re.sub(rf"\bmodule {top}\s*\(", f"module {name} (cut_n, cut_o, cut_t, cut_d, cut_c, cut_q, ", s); i = s.index(";", s.index("module " + name)) + 1
    s = s[:i] + f"\noutput [{n-1}:0] cut_d, cut_c;\ninput [{n-1}:0] cut_q;\ninput [{max(len(aside), 1) - 1}:0] cut_n;\ninput [{max(len(own), 1) - 1}:0] cut_o;\noutput [{max(len(turned), 1) - 1}:0] cut_t;" + s[i:]; open(f"{work}/{name}.v", "w").write(s)
# scan_en is tied (or not) in a shell round the netlist, which also hides the chain's ends
s = open(f"{work}/gate.v").read(); w = re.search(r"input \[(\d+):0\] scan_in;", s); w = int(w[1]) if w else None; bist = "scan_test" in re.findall(r"^\s*input mt_run, (scan_test);", s, re.M); EN = "free_en" if free else "1'b0"
pl = [x for x in re.findall(r"^[ \t]*(input|output)\s*(\[[^\]]*\])?\s*([^;]+);", open(f"{work}/gold.v").read(), re.M)]
decl = "".join(f"{a} {b} {x.strip()};\n" for a, b, c in pl for x in c.split(",")); names = [x.strip() for _, _, c in pl for x in c.split(",")]
more = "input free_en;\n" if free or mode else ""
shell = lambda name, inner, extra: f"module {name} ({', '.join(names)}{', free_en' if free or mode else ''});\n{decl}{more}{inner} u ({', '.join(f'.{x}({x})' for x in names)}{extra});\nendmodule\n"
open(f"{work}/shell.v", "w").write(shell("a", "gold", "") + shell("b", "gate", ("" if w is None else f", .scan_en({EN}), .scan_in({w + 1}'b0), .scan_out()") + (f", .test_mode({'free_en' if mode else chr(49) + chr(39) + 'b0'})" if root else "") + (", .mt_run(1'b0), .scan_test(1'b0), .mt_done(), .mt_fail()" if bist else "")))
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
p = subprocess.run([YOSYS, "-l", f"{work}/yosys.log", "-q", f"{work}/run.ys"], capture_output=True, text=True); t = open(f"{work}/yosys.log").read()
if "SAT proof finished - no model found: SUCCESS!" in t and p.returncode == 0: print(f"SAME: {sum(k[0] != 'm' for k in kg)} flip-flops and gates, {sum(k[0] == 'm' for k in kg)} pins of memories, {len(names) - 6} ports" + ('' if w is None else f", scan_en {'free' if free else '0'}") + (f", test_mode {'free' if mode else '0'}" if root else "") + (f", mt_run and scan_test 0, {len(own)} registers and gates of the self-test free, {len(turned)} nets behind its multiplexers compared" if bist else "")); sys.exit(0)
print("DIFFERENT" if "model found: FAIL" in t else "NOT SHOWN: " + (p.stderr.strip().split("\n") or [""])[-1][:300]); sys.exit(1)
