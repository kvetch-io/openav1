#!/usr/bin/env python3
"""Does the self-test of the memories (tools/chip_mbist.py) find what it should? (docs/chip-test.md, K60-305)

  chip_mbist_check.py <netlist.v> <block> <table> <cells.lib> <work dir> [--each 2] [--gates 200] [--jobs 2] [--seed 1] [--left FILE] [--whole] [--models a.v,b.v]

The block's mapped netlist with the engine in it, in Verilator, with memories made from the table. First with good memories that start with random content: the test must pass.
The block's own cells are left out, their nets are 0: they cannot act while the test runs (--whole keeps them, to show that).
Then one fault at a time: --each of every kind in every memory that can have it, and --gates stuck-at faults on pins of the engine's own cells, the multiplexers' among them.
--models: the memories are the vendor's own Verilog instead of what the table says; only whether good ones pass.
Every fault in a memory must be found (mt_fail, or the test does not end). Of the engine's own faults the share is reported: scan finds the others. --left FILE: the p.faults that tools/scan_atpg.py leaves for the same netlist with scan chains; the engine's faults are
then drawn from those that scan does not find."""
import argparse, collections, os, random, re, subprocess, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chip_mbist as B

KINDS = {1: "cell stuck at 0", 2: "cell stuck at 1", 3: "cell does not rise", 4: "cell does not fall", 5: "address line stuck, reading and writing", 6: "address line stuck, reading only",
         7: "a write also reaches a second word", 8: "coupling: rising cell sets another", 9: "coupling: changing cell inverts another", 10: "coupling: a cell at 1 holds another at 0",
         11: "two neighbouring bits joined", 12: "write enable stuck on", 13: "write enable stuck off", 14: "output bit stuck", 15: "read enable stuck off", 16: "ROM: one bit wrong", 17: "ROM: address line stuck"}


def model(name, t):
    """a memory of the table; with fault fk its cell fx/fb, its other cell fy/fc"""
    n, w = t["words"], t["bits"]; pl, wr, rd = [], [], []; aw = max(1, (n - 1).bit_length())
    act = lambda p, fn: None if fn not in p else ("~" if p[fn][1] else "") + p[fn][0]
    for i, (kind, p) in enumerate(t["ports"]):
        for fn, (pin, _) in p.items():
            if fn in ("tsel", "byp", "ten", "twe", "tre", "tclk"): d = f"input {pin}"
            elif fn in ("a", "ta"): d = f"input [{aw-1}:0] {pin}"
            elif fn in ("d", "td"): d = f"input [{w-1}:0] {pin}"
            elif fn == "q": d = f"output [{w-1}:0] {pin}"
            elif fn in ("mask", "tmask"): d = f"input [MW-1:0] {pin}"
            else: d = f"input {pin}"
            if d not in pl: pl.append(d)
        T = lambda fn: (f"({act(p, 'tsel')} ? {act(p, 't' + fn)} : {act(p, fn)})" if "tsel" in p else act(p, fn)) if fn in p else None
        en = T("en") or "1'b1"; a = T("a"); ck = p["clk"][0]; en += " & " + T("re") if "re" in p and kind == "R" else ""
        if "W" in kind:
            m = T("mask"); we = T("we"); full = f"{{{w}{{1'b1}}}}"
            if m: wr.append(f"wire [MW-1:0] mk{i}r = {m}; wire [MW-1:0] mk{i} = on && fk == 12 ? mk{i}r | ({{MW{{|mk{i}r}}}} & (MW'(1) << fb)) : on && fk == 13 ? mk{i}r & ~(MW'(1) << fb) : mk{i}r;")
            wr.append(f"wire [{w-1}:0] we{i} = ({en} {'& ' + we if we else ''}) ? " + (f"{{{', '.join(f'mk{i}[{j * 0 + (j // PER(w, t))}]' for j in reversed(range(w)))}}}" if m else full) + f" : {w}'d0;")
            wr.append(f"always @(posedge {ck}) if (|we{i}) begin put(at({a}, 0), {T('d')}, we{i}); if (on && fk == 7 && at({a}, 0) == fx) put(fy, {T('d')}, we{i}); end")
        if "R" in kind:
            g = f"{en}" + (f" & {T('re')}" if "re" in p and kind == "RW" else "") + (f" & ~({T('we')})" if "we" in p else ""); q = p["q"][0]
            rd.append(f"reg [{w-1}:0] q{i}, q{i}b; always @(posedge {ck}) begin if (({g}) && !(on && fk == 15)) q{i} <= get(at({a}, 1)); q{i}b <= q{i}; end")
            out = f"q{i}{'b' if t['lat'] == 2 else ''}"; bad = f"(on && fk == 14 ? ({out} & ~({w}'(1) << fb)) | ({w}'(fv) << fb) : {out})"
            rd.append(f"assign {q} = " + (f"{act(p, 'byp')} ? {{{w}{{^{T('a')}}}}} : " if "byp" in p else "") + bad + ";")
    known = {q for _, p in t["ports"] for q, _ in p.values()}; pl += [f"input [{n_ - 1}:0] {q}" for q, n_ in t.get("pins", {}).items() if q not in known]
    mw = next((len_mask(t) for _ in [0]), 1)
    init = f'$readmemh("{t["content"]}", m)' if t["kind"] == "rom" else f"for (int i = 0; i < {n}; i++) m[i] = {w}'({{{', '.join(['$urandom'] * ((w + 31) // 32))}}})"
    return f"""module {name} #(parameter MW = {mw}) ({', '.join(pl)});
  reg [{w-1}:0] m [0:{n-1}]; int id; initial begin id = mt_f::n; mt_f::n = mt_f::n + 1; $display("ID %0d {name} %m", id); end
  wire on = mt_f::who == id; wire [31:0] fk = mt_f::kind, fx = mt_f::x, fb = mt_f::b, fy = mt_f::y, fc = mt_f::c, fv = mt_f::v;
  always @(mt_f::fresh) begin {init if t['kind'] == 'ram' else init}; if (mt_f::who == id && mt_f::kind == 16) m[mt_f::x][mt_f::b] = ~m[mt_f::x][mt_f::b]; if (mt_f::who == id) hold(); end
  function automatic int at(input [{aw-1}:0] a, input r); reg [{aw-1}:0] z; z = a; if (on && (fk == 5 || fk == 17 || (fk == 6 && r))) z[fb] = fv[0]; return int'(z) % {n}; endfunction
  function automatic void hold(); if (mt_f::kind == 1) m[mt_f::x][mt_f::b] = 0; if (mt_f::kind == 2) m[mt_f::x][mt_f::b] = 1; if (mt_f::kind == 10 && m[mt_f::x][mt_f::b]) m[mt_f::y][mt_f::c] = 0; endfunction
  function automatic void put(input int a, input [{w-1}:0] d, input [{w-1}:0] e); reg [{w-1}:0] o, z; reg wo, wn;
    o = m[a]; z = (o & ~e) | (d & e); wo = m[fx][fb];
    if (on && a == fx) begin if (fk == 3 && !o[fb]) z[fb] = 0; if (fk == 4 && o[fb]) z[fb] = 1; end
    if (on && fk == 11 && |e) begin z[fb] = z[fb] & z[fc]; z[fc] = z[fb]; end
    m[a] = z; wn = m[fx][fb];
    if (on && fk == 8 && !wo && wn) m[fy][fc] = 1; if (on && fk == 9 && wo != wn) m[fy][fc] = ~m[fy][fc]; if (on) hold(); endfunction
  function automatic [{w-1}:0] get(input int a); return m[a]; endfunction
  {chr(10).join('  ' + x for x in wr + rd)}
endmodule
"""


def len_mask(t):
    p = next((p for k, p in t["ports"] if "mask" in p), None); return t.get("maskpins", 1) if p else 1
def PER(w, t): return max(1, w // len_mask(t))


def cell_models(lib, yosys, work):
    subprocess.run([yosys, "-q", "-p", f"read_liberty -ignore_miss_func -ignore_miss_data_latch -setattr keep_me {lib}; delete CLKGATE* DLL* DLH* TBUF* TLAT*; proc; write_verilog -noattr {work}/cells.v"], check=True, capture_output=True)
    s = open(f"{work}/cells.v").read()
    for x in (1, 2, 4, 8):
        s += f"module CLKGATE_X{x} (input CK, E, output GCK); reg l; always @(CK or E) if (!CK) l = E; assign GCK = CK & l; endmodule\nmodule CLKGATETST_X{x} (input CK, E, SE, output GCK); reg l; always @(CK or E or SE) if (!CK) l = E | SE; assign GCK = CK & l; endmodule\n"
    open(f"{work}/cells.v", "w").write(s)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for x in ("netlist", "top", "table", "cells", "work"): ap.add_argument(x)
    for o, d in (("each", 2), ("gates", 200), ("jobs", 2), ("seed", 1)): ap.add_argument("--" + o, type=int, default=d)
    ap.add_argument("--left"); ap.add_argument("--models"); ap.add_argument("--whole", action="store_true"); a = ap.parse_args(); w = os.path.abspath(a.work); os.makedirs(w, exist_ok=True); rng = random.Random(a.seed); tab = B.table(a.table); s = open(a.netlist).read()
    b = B.Block(s, a.top, tab); used = {}
    for m, t, pins in b.mems:
        for _, p in t["ports"]:
            if "mask" in p: t["maskpins"] = len(pins[p["mask"][0]])
        t["pins"] = {q: len(v) for q, v in pins.items()}; used[m[1]] = t
    # pins of the engine's own cells, each with a switch
    eng = [m for m in re.finditer(rf"^  (\w+) (mt_u_\d+) \((.*?)\);$", s, re.M)]; sites = []
    if a.left:
        at = {m[2]: m for m in eng}; l = [x.split() for x in open(a.left)]; mine = [x for x in l if x[0].startswith("mt_u_")]; l = [x for x in mine if x[2] != "found"]
        l = [(at[n.split("/")[0]], n.split("/")[1].split(">")[0], int(v[2])) for n, v, _ in l]; l = [x for x in l if x[1] not in ("CK", "GCK", "E")]; total = len(l); l = rng.sample(l, min(a.gates, len(l)))
        pick = [(m, next(p for p in re.findall(r"\.(\w+)\(((?:\\\S+ |[\w$]+)(?: ?\[\d+\])? ?)\)", m[3]) if p[0] == pin), v) for m, pin, v in l]; print(f"scan leaves {sum(x[2] != 'found' for x in mine)} of {len(mine)} faults on the engine's cells; {len(pick)} of the {total} that are not on its clock gate drawn", flush=True)
    else: pick = [(m, rng.choice([p for p in re.findall(r"\.(\w+)\(((?:\\\S+ |[\w$]+)(?: ?\[\d+\])? ?)\)", m[3]) if p[0] not in ("CK", "GCK")]), rng.randrange(2)) for m in rng.sample(eng, min(a.gates, len(eng)))]
    for m, p, v in pick: sites.append((m, p, v))
    n = s; extra = []
    sites.sort(key=lambda q: -q[0].start()); cells = {}
    for i, (m, (pin, net), v) in enumerate(sites): cells.setdefault(m.start(), (m, []))[1].append((i + 1, pin, net, v))
    for m, l in cells.values():
        c = m[0]
        for pin, net in {(p, n_) for _, p, n_, _ in l}:
            g = [(i, v) for i, p, _, v in l if p == pin]; e = lambda x: "".join(f"mt_f::gate == {i} ? 1'b{v} : " for i, v in g) + x
            if pin in ("Z", "ZN", "Q", "QN", "CO") or (pin == "S" and m[1][:2] in ("HA", "FA")): extra.append(f"assign {net} = {e(f'sw_{g[0][0]}')};"); c2 = c.replace(f".{pin}({net})", f".{pin}(sw_{g[0][0]})")
            else: c2 = c.replace(f".{pin}({net})", f".{pin}({e(net)})")
            assert c2 != c; c = c2
        n = n[:m.start()] + c + n[m.end():]
    gates = [(m[1], pin, v) for m, (pin, _), v in sites]
    if not a.whole: n = re.sub(rf"^[ \t]*\w+_X\d+\s+(?!mt_u_){B.NAME}\s*\([^;]*?\)\s*;", "", n, flags=re.M | re.S)
    j = n.rindex("endmodule"); n = n[:j] + "\n".join(extra) + "\nendmodule\n"; k = "  output mt_done, mt_fail;\n"; n = n.replace(k, k + "".join(f"  wire sw_{i + 1};\n" for i in range(len(sites))), 1); open(f"{w}/n.v", "w").write(n)
    cell_models(os.path.abspath(a.cells), B.YOSYS, w)
    ports = [(x[0], x[1], q.strip()) for x in re.findall(r"^\s*(input|output)\s*(\[[^\]]*\])?\s*([^;]+);", s, re.M) for q in x[2].split(",")]
    words = max(t["words"] for t in used.values()); limit = 40 * words + 400
    decl = "".join(f"{'reg' if d == 'input' else 'wire'} {r} {q};\n" for d, r, q in ports); con = ", ".join(f".{q}({q})" for _, _, q in ports); zero = " ".join(f"{q} = 0;" for d, _, q in ports if d == "input")
    open(f"{w}/tb.sv", "w").write(f"""package mt_f; int n = 0, who = -1, kind = 0, x = 0, b = 0, y = 0, c = 0, v = 0, gate = 0; bit fresh = 0; endpackage
{'' if a.models else ''.join(model(k, t) for k, t in used.items())}
module tb; {decl}
{a.top} dut ({con});
int f, r, t; string line;
task run(output int clocks, output bit failed); begin mt_run = 0; repeat (4) begin #5 clk = 1; #5 clk = 0; end mt_f::fresh = ~mt_f::fresh; #1 mt_run = 1; clocks = 0;
  repeat (4) begin #5 clk = 1; #5 clk = 0; end while (!mt_done && clocks < {limit}) begin #5 clk = 1; #5 clk = 0; clocks = clocks + 1; end repeat (3) begin #5 clk = 1; #5 clk = 0; end failed = mt_fail; end endtask
bit bad; initial begin {zero} #1; f = $fopen(line_file(), "r");
  while ($fscanf(f, "%d %d %d %d %d %d %d %d", mt_f::who, mt_f::kind, mt_f::x, mt_f::b, mt_f::y, mt_f::c, mt_f::v, mt_f::gate) == 8) begin run(t, bad); $display("RUN %0d %0d %0d %0d %0d", mt_f::who, mt_f::kind, mt_f::gate, bad, t); end
  $finish; end
function string line_file(); if (!$value$plusargs("list=%s", line_file)) line_file = "list"; endfunction
endmodule
""")
    r = subprocess.run([os.path.join(os.path.dirname(B.YOSYS), "verilator"), "--binary", "--timing", "-O3", "-Wno-fatal", "-Wno-lint", "-Wno-style", "-Wno-MULTIDRIVEN", "-Wno-UNOPTFLAT", "-Wno-LATCH", "--top-module", "tb", "-j", str(a.jobs), "-Mdir", "obj", "-o", "tb", "tb.sv", "n.v", "cells.v", *(["+define+FUNCTIONAL", *map(os.path.abspath, a.models.split(","))] if a.models else [])], cwd=w, capture_output=True, text=True)
    if r.returncode: sys.exit("chip_mbist_check: verilator: " + (r.stderr + r.stdout)[-2500:])
    def sim(name, l): open(f"{w}/{name}", "w").write("".join(" ".join(map(str, x)) + "\n" for x in l)); return subprocess.run(["obj/tb", f"+list={name}"], cwd=w, capture_output=True, text=True).stdout
    o = sim("good", [(-1, 0, 0, 0, 0, 0, 0, 0)] * 3); ids = {int(x): (c, i) for x, c, i in re.findall(r"^ID (\d+) (\S+) (.*)$", o, re.M)}; good = re.findall(r"^RUN -?\d+ \d+ \d+ (\d) (\d+)$", o, re.M)
    if a.models:
        ok = len(good) == 3 and all(g[0] == "0" and int(g[1]) < limit for g in good); print(f"RESULT {'PASS' if ok else 'FAIL'} good memories, the vendor's models ({len(b.mems)}), 3 runs: {good}"); sys.exit(not ok)
    if len(ids) != len(b.mems) or len(good) != 3: sys.exit("chip_mbist_check: the bench did not run: " + o[-600:])
    print(f"GOOD memories ({len(ids)}, random content), 3 runs: {'pass' if all(g[0] == '0' and int(g[1]) < limit for g in good) else 'FAIL'}, {good[0][1]} clocks", flush=True); ok = all(g[0] == "0" and int(g[1]) < limit for g in good)
    faults = []
    for i, (c, _) in ids.items():
        t = used[c]; W, K = t["words"], t["bits"]; aw = max(1, (W - 1).bit_length()); inst = next(p for m, tt, p in b.mems if m[1] == c); mk = next((inst[p["mask"][0]] for _, p in t["ports"] if "mask" in p), [])
        for kind in KINDS:
            if (kind >= 16) != (t["kind"] == "rom") and kind not in (14, 15): continue
            if t["kind"] == "rom" and kind in (14, 15) and False: continue
            if kind == 11 and K < 2 or kind == 15 and not any("R" in k and "en" in p for k, p in t["ports"]): continue
            if kind == 12 and len(set(mk)) < 2 and not (mk and "mux" in t["own"] and len(mk) > 1): continue
            if kind == 13 and not mk: continue
            for _ in range(a.each):
                x = rng.randrange(W); y = rng.randrange(W); y = (y + 1) % W if y == x else y; B_ = rng.randrange(K); C = rng.randrange(K); v = rng.randrange(2)
                if kind in (5, 6, 17):          # a line that some word needs in both states
                    B_ = rng.choice([q for q in range(aw) if W > 1 << q])
                if kind == 11: B_ = rng.randrange(K - 1); C = B_ + 1
                if kind in (12, 13): B_ = rng.randrange(len(mk))
                faults.append((i, kind, x, B_, y, C, v, 0))
    out = "".join(sim_split(sim, "faults", faults, a.jobs)); res = collections.Counter(); miss = []
    runs = re.findall(r"^RUN (-?\d+) (\d+) (\d+) (\d) (\d+)$", out, re.M); assert len(runs) == len(faults), (len(runs), len(faults), out[-300:])
    for fl, r_ in zip(faults, runs): hit = r_[3] == "1" or int(r_[4]) >= limit; res[fl[1], hit] += 1; miss += [] if hit else [fl]
    for k, name in KINDS.items():
        if res[k, True] + res[k, False]: print(f"PLANTED {name}: {res[k, True]} found, {res[k, False]} not")
    for m in miss[:8]: print("NOT FOUND", KINDS[m[1]], ids[m[0]], m)
    if gates:
        out = "".join(sim_split(sim, "gates", [(-1, 0, 0, 0, 0, 0, 0, g + 1) for g in range(len(gates))], a.jobs)); runs = re.findall(r"^RUN (-?\d+) (\d+) (\d+) (\d) (\d+)$", out, re.M); by = collections.Counter(); lost = []
        for r_ in runs: g = gates[int(r_[2]) - 1]; miss_g = r_[3] == "0" and int(r_[4]) < limit; lost += [g] if miss_g else []; by["all", r_[3] == "1" or int(r_[4]) >= limit] += 1
        print("ENGINE'S OWN CELLS, stuck pins found by the self-test" + (" among those" if a.left else " alone") + ":", ", ".join(f"{k} {by[k, True]} of {by[k, True] + by[k, False]}" for k in sorted({x for x, _ in by})), "| not found, e.g.", lost[:6])
    print("RESULT", "PASS" if ok and not miss else "FAIL", f"{len(ids)} memories, {len(faults)} faults in them, {len(miss)} not found"); sys.exit(0 if ok and not miss else 1)


def sim_split(sim, name, l, jobs):
    from concurrent.futures import ThreadPoolExecutor
    n = max(1, min(jobs, len(l))); cut = [l[len(l) * i // n:len(l) * (i + 1) // n] for i in range(n)]
    with ThreadPoolExecutor(n) as e: return list(e.map(lambda q: sim(f"{name}{q[0]}", q[1]), enumerate(cut)))


if __name__ == "__main__": main()
