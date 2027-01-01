#!/usr/bin/env python3
"""chip_draws.py draw <run dir> --orders 0-7 [--only a,b] [--jobs N] [--store DIR] [--yosys BIN]
chip_draws.py choose <run dir> --orders 0-7 --near FILE --out synth/chip/orders.tsv [--table FILE]
chip_draws.py missing <run dir> --near FILE --out synth/chip/orders.tsv [--jobs N] [--table FILE]
Every module of the chip is synthesised by itself from a text of its own (tools/chip_modules.py), and the order of the cells in that text moves size and clock by
some per cent, for no reason that a better order could be derived from. So each module is made in several orders, and the best is kept (K60-309, docs/chip-repeat.md).

draw    makes what is not yet in the store (order k: chip_modules.reorder) and measures each by itself: OpenROAD's repair_design, then the slowest path without
        wires, every port at the clock edge. A submodule is a shell without timing: a path through one ends and starts at its pins. Written beside the unit
        in the store as draw.txt.
choose  by the rule of docs/chip-repeat.md. --near: the modules on the slow paths of the whole decoder ("T", tools/chip_near.py), one name a line, first line the
        slowest path in ns. T: least needed time, those within 1 % of it by size. The others: smallest, if no slower than order 0 or under 85 % of the slowest path.
missing after a change: draw and choose for the texts that --out does not have yet. The other choices stay; those of texts that the design no longer has go."""
import argparse, collections, os, pathlib, re, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
import chip_modules as cm

ROOT = pathlib.Path(__file__).resolve().parent.parent; PERIOD = 1.0
STA = r'''set p $::env(RP_PERIOD)
set f [open $::env(RP_OUT)/draw.txt w]
set r2r -
if {[llength [all_registers -edge_triggered -cells]]} { set e [find_timing_paths -path_delay max -from [all_registers -edge_triggered -clock_pins] -to [all_registers -edge_triggered -data_pins]]; if {[llength $e]} { set r2r [format %.4f [expr {$p - [get_property [lindex $e 0] slack]}]] } }
set w [sta::worst_slack_cmd max]; set all [expr {$w > 1e20 ? "0.0000" : [format %.4f [expr {$p - $w * 1e9}]]}]
puts $f "need_ns $all r2r_ns $r2r area_um2 [format %.1f [expr {[rsz::design_area] * 1e12}]]"
close $f
'''


def shells(text, own):
    """the submodules in a canonical text: {name: [(port, width, direction)]}"""
    r = {}
    for n, t in cm.modules_of(text).items():
        if cm.short(n) != own: r[cm.short(n)] = [(x[4], int(x[1] or 1), 'INPUT' if x[2] == 'input' else 'OUTPUT') for x in re.finditer(r'^  wire (?:width (\d+) )?(?:upto )?(?:offset \d+ )?(input|output) (\d+) (?:signed )?\\(\S+)$', t, re.M)]
    return r


def macros(d, base, t, lib):
    """liberty and LEF of the memory macros (as bin/chip_synth.sh makes them) and of the submodules' shells"""
    subprocess.run([sys.executable, ROOT / 'synth/chip/sram_lib.py', d / 'mems.tsv', t / 'macros.lib', '0.305', '0.050', t / 'macros.lef', 'metal1'], check=True, stdout=subprocess.DEVNULL, env=dict(os.environ, SRAM_LIKE=str(lib)))
    sh = shells((d / 'in.il').read_text(), base); sh = {k: v for k, v in sh.items() if k != 'CLKGATE_X1'}
    if not sh: return
    L = (t / 'macros.lib').read_text().rstrip(); assert L.endswith('}'); L = L[:-1]; F = (t / 'macros.lef').read_text().replace('END LIBRARY\n', '')
    for w in sorted({w for v in sh.values() for _, w, _ in v if w > 1}): L += f'  type (s{w}) {{ base_type : array; data_type : bit; bit_width : {w}; bit_from : {w - 1}; bit_to : 0; downto : true; }}\n'
    for n, ps in sh.items():
        L += f'  cell ("{n}") {{\n    area : 0;\n    dont_use : true;\n' + ''.join(f'    {"pin" if w == 1 else "bus"} ({p}) {{ {"" if w == 1 else f"bus_type : s{w}; "}direction : {i.lower()}; {"capacitance : 0.002; " if i == "INPUT" else ""}}}\n' for p, w, i in ps) + '  }\n'
        F += f'MACRO {n}\n  CLASS BLOCK ;\n  ORIGIN 0 0 ;\n  SIZE 10 BY 10 ;\n' + ''.join(f'  PIN {q}\n    DIRECTION {i} ;\n    USE SIGNAL ;\n    PORT\n      LAYER metal1 ;\n        RECT 0 0 0.01 0.01 ;\n    END\n  END {q}\n' for p, w, i in ps for q in ([p] if w == 1 else [f'{p}[{b}]' for b in range(w)])) + f'END {n}\n'
    (t / 'macros.lib').write_text(L + '}\n'); (t / 'macros.lef').write_text(F + 'END LIBRARY\n')


def measure(fl, base, d, dont):
    if (d / 'draw.txt').exists(): return
    with tempfile.TemporaryDirectory(dir=fl.store) as t:
        t = pathlib.Path(t); (t / 'run/d').mkdir(parents=True); macros(d, base, t, fl.libs[0])
        for f in (fl.libs[0], fl.out / 'lib/tech.lef', fl.out / 'lib/cells.lef'): shutil.copy(f, t / f.name)
        # `$kid<i>` in a name is nothing that a Tcl or Verilog reader should meet: _kid<i>
        cm.yosys(fl.bin, t, [f'read_rtlil {d}/out.il', f'select {base}', f'write_verilog -noattr -noexpr -nohex -nodec -selected {t}/netlist.v'], 'v')
        for f in ('netlist.v', 'macros.lib', 'macros.lef'): (t / f).write_text((t / f).read_text().replace('$kid', '_kid'))
        (t / 'draw.tcl').write_text((ROOT / 'synth/chip/repair.tcl').read_text().replace('[file dirname [info script]]', '/s') + STA)
        # a module without a clock gets one on paper; the shells' pins are no reason to stop
        s = (t / 'draw.tcl').read_text().replace('create_clock -name clk -period $p [get_ports clk]', 'if {[llength [get_ports -quiet clk]]} { create_clock -name clk -period $p [get_ports clk] } else { create_clock -name clk -period $p }')
        (t / 'draw.tcl').write_text(s)
        env = dict(RP_TECH_LEF='/w/tech.lef', RP_LEFS='/w/cells.lef /w/macros.lef', RP_LIBS=f'/w/{fl.libs[0].name} /w/macros.lib', RP_NETLIST='/w/netlist.v', RP_TOP=base, RP_PERIOD=str(PERIOD), RP_CLK_SLEW='0.05', RP_DONT_USE=dont, RP_OUT='/w', RP_TIMING='0')
        r = subprocess.run(['bash', '-c', f'source {ROOT}/bin/dock.sh; dock "$@"', 'draw', '-v', f'{t}:/w', '-v', f'{ROOT}/synth/chip:/s:ro', *[x for k, v in env.items() for x in ('-e', f'{k}={v}')], '--', 'openroad', '-no_init', '-exit', '/w/draw.tcl'], capture_output=True, text=True)
        if r.returncode or not (t / 'draw.txt').exists(): raise SystemExit(f'chip_draws.py: {d.name}: OpenROAD failed: {(r.stdout + r.stderr)[-900:]}')
        shutil.copy(t / 'draw.txt', d / 'draw.new'); (d / 'draw.new').rename(d / 'draw.txt')


def orders_of(s):
    r = []
    for x in s.split(','): a, _, b = x.partition('-'); r += range(int(a), int(b or a) + 1)
    return r


def read(d): w = (d / 'draw.txt').read_text().split(); return float(w[1]), None if w[3] == '-' else float(w[3]), float(w[5])


def main():
    p = argparse.ArgumentParser(); p.add_argument('what', choices=['draw', 'choose', 'missing']); p.add_argument('run'); p.add_argument('--orders', default='0-7'); p.add_argument('--only'); p.add_argument('--jobs', type=int, default=4); p.add_argument('--store', default=cm.STORE)
    p.add_argument('--yosys', default=cm.YOSYS); p.add_argument('--near'); p.add_argument('--out'); p.add_argument('--table'); a = p.parse_args()
    run = pathlib.Path(a.run).resolve(); fl = cm.Flow(run, a.yosys, a.store); ks = orders_of(a.orders); dont = re.search(r'^dont_use (.*)$', (run / 'config.txt').read_text(), re.M)[1]
    texts = collections.OrderedDict(); files = {l.split('\t')[0]: l.split('\t')[2] for l in (run / 'front/modules.tsv').read_text().splitlines()}; names = collections.defaultdict(list); cells = {}
    for l in (run / 'units.tsv').read_text().splitlines()[1:]: c = l.split('\t'); base = cm.short(c[0]).split('$')[0]; texts.setdefault(c[2], (base, run / 'front' / files['\\' + c[0]])); names[c[2]].append(c[0]); cells[c[2]] = int(c[4])
    if a.only: texts = {t: v for t, v in texts.items() if v[0] in a.only.split(',')}
    kept = []
    if a.what == 'missing':
        have = cm.read_orders(a.out); kept = [(texts[t][0], t, k) for t, (_, k) in have.items() if t in texts]; texts = {t: v for t, v in texts.items() if t not in have}
        print(f'chip_draws: {len(kept)} choices stay, {len(have) - len(kept)} go, {len(texts)} to draw: {" ".join(sorted(v[0] for v in texts.values()))}', flush=True)
    if a.what != 'choose':
        J = sorted(((t, k) for t in texts for k in ks), key=lambda x: (-cells[x[0]], x[1])); bad = []
        def one(j):
            try: base, f = texts[j[0]]; d, _ = fl.make(base, j[0], f, j[1]); measure(fl, base, d, dont); print(base, j[0][:10], j[1], (d / 'draw.txt').read_text().strip(), flush=True)
            except SystemExit as e: bad.append(j); print(f'FAILED {texts[j[0]][0]} {j}: {e}', flush=True)
        with ThreadPoolExecutor(a.jobs) as ex: list(ex.map(one, J))
        print(f'chip_draws: {len(J) - len(bad)} of {len(J)} draws of {len(texts)} modules', flush=True)
        cm.prune(a.store)
        if bad or a.what == 'draw': sys.exit(bool(bad))
    N = pathlib.Path(a.near).read_text().split('\n'); slow = float(N[0].split()[0]); near = {l.split('\t')[0] for l in N[1:] if l}; rows = []; tab = []
    for t, (base, f) in texts.items():
        v = {k: read(fl.store / f'{base}-{fl.key(t, k)}') for k in ks}; T = any(n in near for n in names[t]); need = {k: x[0] for k, x in v.items()}; area = {k: x[2] for k, x in v.items()}
        if T: lim = 1.01 * min(need.values())
        else: lim = max(need[0], 0.85 * slow)
        k = min((k for k in ks if need[k] <= lim), key=lambda k: (area[k], k)); rows.append((base, t, k)); tab.append((len(names[t]) * area[0], base, t, len(names[t]), 'T' if T else 'A', k, need, area))
    if a.out: pathlib.Path(a.out).write_text(f'# tools/chip_draws.py choose, orders {a.orders}: which order of its cells each module text is synthesised in (docs/chip-repeat.md)\nmodule\ttext\torder\n' + ''.join(f'{b}\t{t}\t{k}\n' for b, t, k in sorted(rows + kept)))
    o = open(a.table, 'w') if a.table else sys.stdout; print('module\ttext\tinstances\tclass\torder\tneed_0\tneed_mean\tneed_chosen\tarea_0\tarea_mean\tarea_chosen\tneeds\tareas', file=o)
    for _, b, t, n, c, k, need, area in sorted(tab, reverse=True, key=lambda x: x[0]):
        m = lambda d: sum(d.values()) / len(d); print(b, t[:10], n, c, k, f'{need[0]:.3f}', f'{m(need):.3f}', f'{need[k]:.3f}', f'{area[0]:.0f}', f'{m(area):.0f}', f'{area[k]:.0f}', ' '.join(f'{need[j]:.3f}' for j in ks), ' '.join(f'{area[j]:.0f}' for j in ks), sep='\t', file=o)
    s = lambda q: sum(x[3] * q(x) for x in tab); print(f'chip_draws: area after repair, all instances: order 0 {s(lambda x: x[7][0]):.0f}, mean {s(lambda x: sum(x[7].values()) / len(ks)):.0f}, chosen {s(lambda x: x[7][x[5]]):.0f} um2; {sum(x[4] == "T" for x in tab)} T, {sum(x[4] == "A" for x in tab)} A')


if __name__ == '__main__': main()
