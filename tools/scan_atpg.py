#!/usr/bin/env python3
"""Test patterns for a mapped netlist with scan chains, and the share of stuck-at faults they find (docs/chip-test.md, K60-305).

  scan_atpg.py <netlist.v> <top> <cells.lib> <work dir> [--captures K] [--threads N] [--replay] [--sample N] [--conflicts N] [--seed N] [--share N]

The netlist is one of tools/chip_scan.py, before or after layout. Faults: every pin of every cell stuck at 0 and at 1, none merged. Those on the clock, on
scan_en and on nets that only join the chain are counted apart ("chain"): they stop the shifting or the capture. --replay runs the patterns through the
chain of the same netlist in Verilator, every bit compared; --share N: only N faults, drawn at random, stand for all (the figure is then an estimate). --sample N plants N found faults, N of the chain's and N / 15 untestable ones there (each of these
runs through all patterns): the first two kinds must show, the last must not. The ports count as reachable: in the decoder they are the neighbours' flip-flops or logic between.
Memories (csram_*, crom_*): "wall": what they give is unknown and what they take is not seen, as with nothing around them; "reach": both can be set and seen,
as with a register or a way round at every pin. --replay is for blocks without memories.
--fix PIN=V holds a port through the whole test, as scan_test=1 with the memories' self-test in the netlist (tools/chip_mbist.py, --memories wall: its collars are the way round them).
Faults on the self-test's own cells (mt_*) are then also given apart from those of the block's logic.
The engine is tools/scan_atpg.cpp, built into the work directory.
"""
import argparse, hashlib, os, random, re, subprocess, sys
from collections import Counter, defaultdict

ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument("netlist"); ap.add_argument("top"); ap.add_argument("lib"); ap.add_argument("work")
for o, d in (("captures", 1), ("threads", 2), ("sample", 0), ("conflicts", 200000), ("seed", 1), ("dump", 0), ("share", 0)): ap.add_argument("--" + o, type=int, default=d)
ap.add_argument("--fix", action="append", default=[], metavar="PIN=V"); ap.add_argument("--memories", choices=("wall", "reach"), default="wall"); ap.add_argument("--replay", action="store_true"); a = ap.parse_args(); os.makedirs(a.work, exist_ok=True); here = os.path.dirname(os.path.abspath(__file__))

# the library: pins, functions
L = open(a.lib).read(); L = re.sub(r"/\*.*?\*/", "", L, flags=re.S); lib = {}
def group(s, i):
    d = 0
    for m in re.compile(r"[{}]").finditer(s, i):
        d += 1 if m[0] == "{" else -1
        if d == 0: return m.end()
for m in re.finditer(r"\bcell ?\((\w+)\)\s*\{", L):
    b = L[m.end():group(L, m.end() - 1)]; pins = {}
    for q in re.finditer(r"\bpin ?\((\w+)\)\s*\{", b):
        g = b[q.end():group(b, q.end() - 1)]; f = re.search(r'\bfunction\s*:\s*"([^"]*)"', g)
        pins[q[1]] = (re.search(r"direction\s*:\s*(\w+)", g)[1], f[1] if f else None)
    lib[m[1]] = pins
def table(cell, out):
    ins = [p for p, (d, _) in lib[cell].items() if d == "input"]; f = lib[cell][out][1]
    e = compile(re.sub(r"\b([A-Z]\w*)\b", r"v['\1']", f).replace("!", "~").replace("*", "&").replace("+", "|").strip(), cell, "eval"); t = 0
    for i in range(1 << len(ins)): t |= (eval(e, {"v": {p: i >> k & 1 for k, p in enumerate(ins)}}) & 1) << i
    return ins, t

# the netlist
s = open(a.netlist).read(); NAME = r"(?:\\\S+ |[A-Za-z_][\w$]*(?=[\s(]))"; inst = {}; alias = {}
for m in re.finditer(rf"^\s*([A-Z][A-Z0-9]*_X\d+)\s+({NAME})\s*\((.*?)\)\s*;", s, re.S | re.M):
    if m[1].startswith(("FILL", "TAP", "ANTENNA")): continue
    inst[m[2].strip()] = (m[1], {k: v.strip() for k, v in re.findall(r"\.(\w+)\s*\(\s*((?:\\\S+ |[^()])*)\)", m[3]) if v.strip()})
for m in re.finditer(r"^\s*assign\s+(\S+(?: \[\d+\])?)\s*=\s*(\S+(?: \[\d+\])?)\s*;", s, re.M): alias[m[1]] = m[2]
def net(n):
    while n in alias: n = alias[n]
    return n
mem_in, mem_out = [], []
for m in re.finditer(rf"\bc(?:sram|rom)_\d+\s+({NAME})\s*\((.*?)\)\s*;", s, re.S):
    for k, v in re.findall(r"\.(\w+)\s*\(\s*((?:\\\S+ |[^()])*)\)", m[2]):
        if k.endswith("_CLK"): continue
        v = v.strip(); (mem_out if re.fullmatch(r"R\d+_Q", k) else mem_in).extend(x.strip() for x in (v[1:-1].split(",") if v[:1] == "{" else [v]) if x.strip())
if a.replay and mem_out: sys.exit("scan_atpg: --replay is for blocks without memories")
ports = {}
for d, r, n in re.findall(r"^\s*(input|output)\s*(\[[^\]]*\])?\s*([^;]+);", s, re.M):
    for x in n.split(","):
        x = x.strip(); ports[x] = (d, 0 if not r else int(r[1:].split(":")[0]) + 1)
bits = lambda x: [x] if not ports[x][1] else [f"{x}[{i}]" for i in range(ports[x][1])]
drv = {}
for i, (c, p) in inst.items():
    for k, v in p.items():
        if lib[c][k][0] == "output": drv[net(v)] = (i, k)
ffs = [i for i, (c, _) in inst.items() if "DFF" in c]; gates = [i for i, (c, _) in inst.items() if c.startswith("CLKGATE")]
seq = set(ffs) | set(gates)
def clock_of(i):                                     # the gate a flip-flop's clock comes through, or None
    n = net(inst[i][1]["CK"])
    while n != "clk":
        d, _ = drv[n]; c, p = inst[d]
        if d in gates: return d
        if len([1 for x in lib[c].values() if x[0] == "input"]) != 1: sys.exit(f"{d}: logic in the clock")
        n = net(next(p[k] for k in p if lib[c][k][0] == "input"))
    return None
gate_of = {i: clock_of(i) for i in ffs}; odd = 0
for i in ffs:                                        # an inverting clock buffer pair would be two; one would turn the edge
    n = net(inst[i][1]["CK"])
    while n != "clk" and drv[n][0] not in gates: odd += inst[drv[n][0]][0].startswith(("INV", "CLKINV")); n = net(next(v for k, v in inst[drv[n][0]][1].items() if lib[inst[drv[n][0]][0]][k][0] == "input"))
clkinv = odd
scan = {i for i in ffs if inst[i][0].startswith("SDFF")}
# what decides a register or an output: everything upstream of D, E and the ports. The rest is clock, scan_en or chain
po = [b for x in ports if ports[x][0] == "output" and not x.startswith("scan_out") for b in bits(x)] + mem_in
work_ = [net(b) for b in po] + [net(inst[i][1]["D"]) for i in ffs] + [net(inst[i][1]["E"]) for i in gates]; used = set(work_)
while work_:
    n = work_.pop(); d = drv.get(n)
    if d and d[0] not in seq:
        for k, v in inst[d[0]][1].items():
            if lib[inst[d[0]][0]][k][0] == "input" and net(v) not in used: used.add(net(v)); work_.append(net(v))
for x in ("scan_en", "clk"):
    if x in used: sys.exit(f"{x} reaches logic")
# the model
out = []; node = {}; names = []; faults = []; chain = 0; chain_nets = []
def new(line, name): out.append(line); names.append(name); return len(names) - 1
fix = dict(x.split("=") for x in a.fix)
free = [b for x in ports if ports[x][0] == "input" and x not in ("clk", "scan_en", "scan_in", *fix) for b in bits(x)]
for x, v in fix.items(): node[x] = new(f"G 0 {int(v)}", x)
for b in free: node[b] = new("I", b)
for b in sorted({net(x) for x in mem_out}): node[b] = new("I" if a.memories == "reach" else "S 0", "memory")
walls = [] if a.memories == "reach" else sorted({node[net(x)] for x in mem_out})
if "1'b0" in s or "1'b1" in s: node["1'b0"] = new("G 0 0", "0"); node["1'b1"] = new("G 0 1", "1")
state = {}
for i in ffs:
    p = inst[i][1]; state[i] = new(f"S {int(i in scan)}", "S:" + i)
    if "Q" in p: node[net(p["Q"])] = state[i]
    if i in scan or "Q" in p: pass
for i in ffs:
    p = inst[i][1]
    if "Q" in p and net(p["Q"]) in used: faults += [(state[i], -1, v, i + "/Q") for v in (0, 1)]
    elif "Q" in p: chain += 2; chain_nets.append(net(p["Q"]))
    if "QN" in p and net(p["QN"]) in used: node[net(p["QN"])] = n = new(f"G 1 {state[i]} 1", i + "/QN"); faults += [(n, -1, v, i + "/QN") for v in (0, 1)]
    chain += 2 * sum(k in p for k in ("CK", "SE", "SI"))
def build(target):
    st = [target]
    while st:
        n = st[-1]
        if n in node: st.pop(); continue
        if n not in drv: sys.exit(f"net {n} has no driver")
        i, o = drv[n]; c, p = inst[i]; ins, t = table(c, o); miss = [net(p[k]) for k in ins if net(p[k]) not in node]
        if miss: st += miss; continue
        node[n] = x = new(f"G {len(ins)} {' '.join(str(node[net(p[k])]) for k in ins)} {t:x}", f"{i}/{o}"); st.pop(); many = sum(lib[c][k][0] == "output" and k in p for k in lib[c]) > 1
        faults.extend((x, -1, v, f"{i}/{o}") for v in (0, 1)); faults.extend((x, q, v, f"{i}/{k}" + (f">{o}" if many else "")) for q, k in enumerate(ins) for v in (0, 1))
for n in sorted(used): build(n)
for i, (c, p) in inst.items():
    if i not in seq:
        for k, v in p.items():
            if (net(v) not in used) if lib[c][k][0] == "output" else not any(net(p[o]) in used for o in p if lib[c][o][0] == "output"): chain += 2; chain_nets.append(net(v))
en = {}
for i in gates: en[i] = n = new(f"G 1 {node[net(inst[i][1]['E'])]} 2", i + "/E"); faults += [(n, 0, v, i + "/E") for v in (0, 1)]; chain += 2 * sum(k in inst[i][1] for k in ("CK", "SE", "GCK")); chain_nets.append(net(inst[i][1]["GCK"]))
tail = []
for i in ffs:
    d = new(f"G 1 {node[net(inst[i][1]['D'])]} 2", i + "/D"); faults += [(d, 0, v, i + "/D") for v in (0, 1)]
    if gate_of[i]: d = new(f"G 3 {en[gate_of[i]]} {d} {state[i]} d8", i + "/next")       # E ? D : Q
    tail.append(f"N {state[i]} {d}")
tail += [f"N {n} {n}" for n in walls]; pn = sorted({node[net(b)] for b in (po if a.memories == "reach" else po[:len(po) - len(mem_in)])}); tail += [f"O {n}" for n in pn]
if a.share: faults = sorted(faults, key=lambda q: hashlib.md5(f"{a.seed} {q[3]} {q[1]} {q[2]}".encode()).digest())[:a.share]      # by name: another netlist of the same block gets nearly the same ones
open(f"{a.work}/model", "w").write("\n".join(out + tail + [f"F {n} {p} {v} {x.replace(' ', '')}" for n, p, v, x in faults]) + "\n")
multi = sum(">" in x for *_, x in faults)
print(f"netlist: {len(inst)} cells, {len(mem_out)} bits out of memories and {len(mem_in)} into them ({a.memories}), {len(ffs)} flip-flops ({len(scan)} in the chain), {len(gates)} clock gates, {clkinv} inverters in clock paths; faults: {len(faults)} on the logic ({multi} of them on inputs of cells with two outputs, counted for each output), {chain} on clock, scan_en and chain", flush=True)
exe = f"{a.work}/scan_atpg"; subprocess.run(["g++", "-std=c++20", "-O3", "-march=native", "-fopenmp", "-o", exe, f"{here}/scan_atpg.cpp"], check=True)
r = subprocess.run([exe, f"{a.work}/model", f"{a.work}/p", "-k", str(a.captures), "-seed", str(a.seed), "-conflicts", str(a.conflicts), "-dump", str(a.dump)], env={**os.environ, "OMP_NUM_THREADS": str(a.threads)}, capture_output=True, text=True)
print(r.stdout, end=""); print(r.stderr, end="")
if r.returncode: sys.exit("scan_atpg: the engine failed")
q = dict(re.findall(r"(\w+) (\d+)", re.search(r"^result: (.*?)\(", r.stdout, re.M)[1])); f, d, u, g, np = (int(q[k]) for k in ("faults", "found", "untestable", "given_up", "patterns"))
print(f"SHARE: {100 * d / f:.2f} % of the {f} faults on the logic found; {100 * d / (f - u):.2f} % of those that can be found; {u} proven untestable, {g} given up; {np} patterns", flush=True)
by = Counter()
for l in open(f"{a.work}/p.faults"): n, v, r_ = l.split(); by[n.startswith("mt_"), r_] += 1
if by[True, "found"]:
    for m, t in ((False, "the block's own logic"), (True, "the self-test's cells")): q = sum(c for (x, _), c in by.items() if x == m); print(f"  {t}: {100 * by[m, 'found'] / q:.2f} % of {q} found; {q - by[m, 'found']} not ({', '.join(f'{c} {r_}' for (x, r_), c in sorted(by.items()) if x == m and r_ != 'found')})", flush=True)
if not a.replay: sys.exit(0)

# replay: chains as the netlist has them, followed from scan_in to scan_out
sin = {}
for i in scan: sin[i] = net(inst[i][1]["SI"])
def back(n):                                         # through the buffers between two flip-flops of a chain
    while n in drv and drv[n][0] not in seq: c, p = inst[drv[n][0]]; assert c.startswith(("BUF", "CLKBUF")), c; n = net(p["A"])
    return n
byq = {net(inst[i][1]["Q"]): i for i in scan if "Q" in inst[i][1]}; chains = []
for b in bits("scan_out"):
    c = []; n = back(net(b))
    while n in byq: c.append(byq[n]); n = back(sin[byq[n]])
    assert n.startswith("scan_in"), n; chains.append((int(re.search(r"\d+", n)[0]) if "[" in n else 0, c[::-1]))
assert sum(len(c) for _, c in chains) == len(scan), "the chains do not hold every flip-flop"
ln = max(len(c) for _, c in chains); nc = len(chains); pat = open(f"{a.work}/p.patterns").read().split("\n"); fi = [int(x) for x in pat[0].split()[1:]]; fo = [int(x) for x in pat[1].split()[1:]]
nxt = dict((int(t.split()[1]), int(t.split()[2])) for t in tail if t.startswith("N")); poi = [(b, node[net(b)]) for b in po]; rows = []
for l in pat[2:]:
    if not l: continue
    i, o = l.split(); v = dict(zip(fi, i)); e = dict(zip(fo, o)); load = []; un = []
    for k in range(ln):                              # clock k of ln: the bit that ends at place ln - 1 - k from the front
        load.append("".join(v[state[c[len(c) - 1 - (k - (ln - len(c)))]]] if k >= ln - len(c) else "0" for _, c in chains[::-1]))
        un.append("".join(e[nxt[state[c[len(c) - 1 - k]]]] if k < len(c) else "x" for _, c in chains[::-1]))
    rows.append((("".join(v[node[b]] for b in free))[::-1], ("".join(e[n] for _, n in poi))[::-1], load, un))
def table(name, v):                                  # expected bits, and which of them are known: Verilator has no unknown
    open(f"{a.work}/{name}.txt", "w").write("\n".join(v).replace("x", "0") + "\n"); open(f"{a.work}/{name}_known.txt", "w").write("\n".join(re.sub("[01]", "1", x).replace("x", "0") for x in v) + "\n")
open(f"{a.work}/pi.txt", "w").write("\n".join(r[0] for r in rows) + "\n"); table("po", [r[1] for r in rows])
order = [k for k, _ in chains[::-1]]; assert order == list(range(nc))[::-1], order
open(f"{a.work}/load.txt", "w").write("\n".join(x for r in rows for x in r[2]) + "\n"); table("unload", [x for r in rows for x in r[3]])
used_cells = sorted({c for c, _ in inst.values()}); mod = []
for c in used_cells:
    pi_ = [k for k, (d_, _) in lib[c].items()]; hd = f"module {c} ({', '.join(('input ' if lib[c][k][0] == 'input' else 'output ') + k for k in pi_)});\n"
    if "DFF" in c: b = "reg q; assign Q = q; assign QN = ~q; always @(posedge CK) q <= " + ("SE ? SI : D" if c.startswith("S") else "D") + ";\n"
    elif c.startswith("CLKGATE"): b = "reg l; always @(CK or E" + (" or SE" if "TST" in c else "") + ") if (!CK) l = E" + (" | SE" if "TST" in c else "") + "; assign GCK = CK & l;\n"
    else: b = "".join(f"assign {k} = {f.replace('!', '~').replace('*', '&').replace('+', '|')};\n" for k, (d_, f) in lib[c].items() if d_ == "output")
    mod.append(hd + b + "endmodule\n")
for c in sorted(set(re.findall(r"^\s*((?:FILLCELL|TAPCELL|ANTENNA)_X\d+)\s", s, re.M))): mod.append(f"module {c}" + (" (input A)" if c.startswith("ANT") else "") + "; endmodule\n")
open(f"{a.work}/cells.v", "w").write("".join(mod))
rng = random.Random(a.seed); res = defaultdict(list)
for l in open(f"{a.work}/p.faults"): n, v, r_ = l.split(); (res[r_].append((n, int(v[2]))) if n.split("/")[-1] in ("Z", "ZN", "Q", "QN", "S", "CO") else None)
pick = [("found", x) for x in rng.sample(res["found"], min(a.sample, len(res["found"])))] + [("untestable", x) for x in rng.sample(res["untestable"], min((a.sample + 14) // 15, len(res["untestable"])))]
cn = sorted({n for n in chain_nets if not n.startswith("scan_out")} | {net(inst[i][1][k]) for i in ffs for k in ("CK", "SE", "SI") if k in inst[i][1]}); pick += [("chain", (n, rng.randrange(2))) for n in rng.sample(cn, min(a.sample, len(cn)))]
esc = lambda n: n + " " if n.startswith("\\") else n
def where(k, x): n = x if k == "chain" else net(inst[x.rsplit("/", 1)[0]][1][x.rsplit("/", 1)[1]]); return n if n in ports or n.split("[")[0] in ports and "[" in n else "dut." + esc(n)
force = "".join(f"      {i + 1}: force {'dut.' if not where(k, x).startswith('dut.') else ''}{where(k, x)} = 1'b{v};\n" for i, (k, (x, v)) in enumerate(pick))
pl = [x for x in ports if x not in ("clk", "scan_en", "scan_in", "scan_out")]; I = [x for x in pl if ports[x][0] == "input"]; O = [x for x in pl if ports[x][0] == "output"]; w = lambda x: f"[{ports[x][1]-1}:0] " if ports[x][1] else ""
tb = f"""`timescale 1ns/1ps
module tb; localparam NP = {len(rows)}, LN = {ln}, NC = {nc}, K = {a.captures};
reg clk = 0, scan_en = 1; reg [NC-1:0] scan_in = 0; wire [NC-1:0] scan_out;
{"".join(f"wire {w(x)}{x};{chr(10)}" for x in pl)}reg [{len(free)-1}:0] pi, pis [0:NP-1]; wire [{len(po)-1}:0] po = {{{", ".join(O[::-1])}}}; reg [{len(po)-1}:0] pos [0:NP-1], pok [0:NP-1];
assign {{{", ".join(I[::-1])}}} = pi; reg [NC-1:0] ld [0:NP*LN-1], un [0:NP*LN-1], uk [0:NP*LN-1];
{a.top} dut (.clk(clk), .scan_en(scan_en), .scan_in(scan_in), .scan_out(scan_out){"".join(f", .{x}({x})" for x in pl)});
integer p, k, i, bad = 0, seen = 0, flt = 0; reg [NC-1:0] e;
task tick; begin #5 clk = 1; #5 clk = 0; end endtask
task miss(input integer what, input integer at); begin bad = bad + 1; if (bad <= 3) $display("differs: %0d (0 flush, 1 port, 2 chain) at pattern %0d place %0d", what, p, at); if (flt != 0) begin $display("RESULT fault %0d shows, pattern %0d", flt, p); $finish; end end endtask
initial begin $readmemb("pi.txt", pis); $readmemb("po.txt", pos); $readmemb("po_known.txt", pok); $readmemb("load.txt", ld); $readmemb("unload.txt", un); $readmemb("unload_known.txt", uk); if (!$value$plusargs("fault=%d", flt)) flt = 0; pi = 0;
  #1; case (flt)
{force}      default: ;
  endcase
  p = -1; for (k = 0; k < 2 * LN + 8; k = k + 1) begin scan_in = {{NC{{k[1]}}}}; #1; if (k >= LN) for (i = 0; i < NC; i = i + 1) begin seen = seen + 1; if (k - len(i) >= 0 && scan_out[i] !== (((k - len(i)) >> 1) & 1'b1)) miss(0, k); end tick; end
  for (p = 0; p <= NP; p = p + 1) begin
    scan_en = 1; for (k = 0; k < LN; k = k + 1) begin scan_in = p < NP ? ld[p*LN+k] : 0; #1; if (p > 0) begin e = un[(p-1)*LN+k]; for (i = 0; i < NC; i = i + 1) if (uk[(p-1)*LN+k][i]) begin seen = seen + 1; if (scan_out[i] !== e[i]) miss(2, k); end end tick; end
    if (p < NP) begin scan_en = 0; pi = pis[p]; #1; for (k = 0; k < K; k = k + 1) begin if (k == K - 1) begin #1; for (i = 0; i < {len(po)}; i = i + 1) if (pok[p][i]) begin seen = seen + 1; if (po[i] !== pos[p][i]) miss(1, i); end end tick; end end
  end
  $display("RESULT %0d patterns, %0d bits compared, %0d differ", NP, seen, bad); $finish; end
function integer len(input integer c); case (c) {" ".join(f"{k}: len = {len(c)};" for k, c in chains)} default: len = 0; endcase endfunction
endmodule
"""
open(f"{a.work}/tb.v", "w").write(tb); b = subprocess.run(["verilator", "--binary", "--timing", "-O3", "-Wno-fatal", "-Wno-lint", "-Wno-style", "-Wno-MULTIDRIVEN", "-Wno-UNOPTFLAT", "-Wno-LATCH", "--top-module", "tb", "-j", str(a.threads), "-Mdir", "replay", "-o", "replay", "tb.v", "cells.v", os.path.abspath(a.netlist)], cwd=a.work, capture_output=True, text=True)
if b.returncode: sys.exit("scan_atpg: verilator: " + (b.stderr + b.stdout)[-1500:])
def run(n): return subprocess.run(["replay/replay", f"+fault={n}"], cwd=a.work, capture_output=True, text=True).stdout
o = run(0); print("REPLAY:", re.search(r"RESULT (.*)", o)[1], flush=True); ok = " 0 differ" in o
if not ok: print(o[:600]); sys.exit(1)
from concurrent.futures import ThreadPoolExecutor
with ThreadPoolExecutor(a.threads) as ex: rs = list(ex.map(run, range(1, len(pick) + 1)))
c = Counter(); wrong = []
for (k, x), o in zip(pick, rs): sh = "shows" in o; c[k, sh] += 1; (wrong.append((k, x)) if sh != (k != "untestable") else None)
print("PLANTED in the netlist:", ", ".join(f"{k} {c[k, True]} show, {c[k, False]} do not" for k in ("found", "untestable", "chain")))
if wrong: print("not as predicted:", wrong[:12]); sys.exit(1)
