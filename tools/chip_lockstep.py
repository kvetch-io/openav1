#!/usr/bin/env python3
"""chip_lockstep.py: does the netlist of a chip run decode? (K60-288; docs/chip-memories.md)

  chip_lockstep.py <chip dir> [--ivf a.ivf,b.ivf] [--frames 0,1] [--jobs 4] [--work DIR] [--random SEED] [--name NAME] [--block MODULE=<synthesis dir>/netlist_scan.v]

The netlist of `bin/chip_synth.sh decoder` as it stands once the memories are cut out (<chip dir>/words.il, written by that run), bound beside the RTL in the
decoder's own bench: the same inputs, every output compared at every clock while the bench decodes the streams and compares the pictures. No recording, so it
holds for any commit and any -G; the RTL is this checkout's and has to be the run's. A memory macro does here what docs/chip-memories.md says and nothing more, and a word
that is read in the clock of its write comes out inverted, all of it (K60-311, docs/chip-collisions.md). The RTL beside it gives the old word (SRAM_OLD, rtl/px_pkg.sv): inverted on
both sides, a use of such a word would be the same mistake twice, so a bench built without SRAM_OLD does not compile. valid and ready are compared in every clock, address and data of
a channel while it is valid. tools/chip_collide.py says which memory it was.
Through ramq (--base-gb 12 --max-width 1), once for every decoder run whose figures are used: 1 h 40 min on 2026-12-29 (18 min to build the netlist with 3 compilers, 9.2 GB; most
of the rest is the simulation, 1.64 M clocks).
--random SEED: as after power-up. Every register, memory word and memory output of the netlist starts with a random value (ROMs keep theirs), the RTL beside it with zeros;
then the bench's reset. Compared from the first clock after the reset. Result in lockstep_random<SEED>.txt instead.
Result: <chip dir>/lockstep.txt (tools/chip_scoreboard.py takes no figures from a run without a PASS there; the one before is removed at the start). Exit status: 0 PASS; 1 FAIL: something
was compared and differs (with --fault: the run went through and nothing differs); 2 NOT-JUDGED: no build, a missing file, a bench that stopped early or failed without a difference, a gate that never shut.
--block (needs --name): that module of words.il is taken out and the block's own netlist of library cells put in its place, with scan chains and the memories' self-test if it has them, their
pins low (bin/chip_scan.sh; cells.lib and mems.tsv from the synthesis directory). MODULE without what stands behind the $ if the decoder has only one of it. So for that block what comes after
the memories is covered too, and the rest of the decoder runs on it.
Its cells are written as assignments and registers (plain), and that text is proven to be the same logic (plain_same). itx2d: 4 min for the proof (9.4 GB), 6 for Verilator, 35 to compile with 3 to 4
compilers (10.8 GB), 7 to simulate frames 0 and 1 of inter_10bit (2026-12-31).
--ports (needs --name): every port of every module in it is compared as well, which finds the module where a difference starts; the outputs alone show it 14,000 clocks later and
say nothing about where (BUG-121: a hold of fc_rstore too many). For that the RTL is built as a synthesis reads it (TS_NOCHECK): in simulation it spoils answers that nobody asked
for, and the netlist does not; and a memory gives the old word on both sides. <work>/ports.tsv: a line for each port that differs, with the first clock (the module's own clock,
counted from 0) and both values there (ports wider than 64 bits: folded to 64). A port is compared from that module's clock 200 on. Ports that may differ while nobody takes them: PORT_WHEN.
Not compared, and named in the result: the ports of memories and clock cells (NO_PORTS), a module without a clk.
The bench reads two counters that only a simulation build has; it says that it leaves them out.
--plant NET, --fault: with --plant the cell that drives NET in the block can be made wrong (it gives the inverse); a run with --fault makes it so, and passes if the lockstep reports
differences. --frames: numbers from 0, not how many (0,1 the first two; 2 the third alone). --reuse: the netlist built by the run before in the same --work, for another stream or for --fault.
Not covered: what comes after the memories (yosys' fine steps, ABC, clock gates, OpenROAD); hardware multipliers, adders and shifters are still words here."""
import argparse
import glob
import hashlib
import os
import random
import re
import shutil
import subprocess
import sys
import time
import traceback

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, 'tools'))
import chip_power as cp     # noqa: E402

# the arithmetic cells write_verilog has no words for
ARITH = r'''
(* techmap_celltype = "$alu" *) module _alu (A, B, CI, BI, X, Y, CO);
    parameter A_SIGNED = 0; parameter B_SIGNED = 0; parameter A_WIDTH = 1; parameter B_WIDTH = 1; parameter Y_WIDTH = 1;
    input [A_WIDTH-1:0] A; input [B_WIDTH-1:0] B; input CI, BI; output [Y_WIDTH-1:0] X, Y, CO;
    wire [Y_WIDTH-1:0] a, b0;
    generate if (A_SIGNED) begin assign a = $signed(A); end else begin assign a = A; end
    if (B_SIGNED) begin assign b0 = $signed(B); end else begin assign b0 = B; end endgenerate
    wire [Y_WIDTH-1:0] b = b0 ^ {Y_WIDTH{BI}};
    assign Y = a + b + CI; assign X = a ^ b; assign CO = (a & b) | (X & ~Y);
endmodule
(* techmap_celltype = "$lcu" *) module _lcu (P, G, CI, CO);
    parameter WIDTH = 1; input [WIDTH-1:0] P, G; input CI; output [WIDTH-1:0] CO;
    wire [WIDTH-1:0] a = P | G; wire [WIDTH-1:0] s = a + G + CI; assign CO = G | ((a ^ G) & ~s);
endmodule
(* techmap_celltype = "$fa" *) module _fa (A, B, C, X, Y);
    parameter WIDTH = 1; input [WIDTH-1:0] A, B, C; output [WIDTH-1:0] X, Y;
    assign Y = A ^ B ^ C; assign X = (A & B) | (A & C) | (B & C);
endmodule
'''


# the library's clock gate on the decoder's clock (rtl/clk_gate.sv, K60-289), an empty module in words.il
GATE = '''module nl_CLKGATE_X1 (input CK, input E, output GCK);
    reg q; /* verilator lint_off LATCH */ always_latch if (!CK) q = E;
    assign GCK = CK & q;
endmodule
'''


# key and inter frames of 8 and 10 bits, and what they must have brought (tb/features.py), or the run fails
STREAMS = ('mf_small_8bit', 'inter_warp_8bit', 'inter_10bit', 'inter_masks_10bit', 'inter_scaled_8bit', 'inter_scaled2_8bit')
# and one frame that used a word read in the clock of its write (BUG-115), beside them from the same build. It has to stay: with the line before BUG-115 back in the RTL
# the six streams above pass, 2,477,645 clocks without a difference, and this frame alone differs, from clock 36,142 on (2027-01-01, docs/chip-collisions.md)
MORE, MORE_FRAMES = 'streams/argon/profile0_core/streams/test10111.obu', '1'
NEED = 'bd8:8,bd10:12,inter:15,cfl:8,local_warp:350,obmc:400,compound:100,scaled:400,wedge:20,deblock:8,cdef:100,wiener:4,sgr:2'


# --ports: what has no ports worth a comparison, the outer dimension of a port with two unpacked ones (Verilator streams one; another such port stops the build), and ports that count only under a condition of the module's other ports
NO_PORTS = ('sram_1r1w', 'sram_1rw', 'clk_gate', 'copy_ff', 'rst_ff')
PORT_DIM = {('warp_strip', 'm'): 2}
# recon_top reads the global parameters and the order hints with reference 0 as well, where there are none (tools/open_reads.tsv): a block without a second reference has any distance weights
PORT_WHEN = {('warp_setup', 'gm_p'): 'start && mode', **{('mc_filt', x): "start && mode == 3'd3" for x in ('wt0', 'wt1')}, **{('mc_lane', x): "req_acc && q_mode == 3'd3" for x in ('q_wt0', 'q_wt1')}}
PORTS = r'''// written by tools/chip_lockstep.py --ports: every change of a port on one side against the next change on the other
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <vector>
typedef struct { long long n, v; } C;
static std::vector<std::deque<C>> q[2]; static std::vector<char> bad; static std::vector<long long> same;
static struct F { FILE *f; F() { const char *n = getenv("PORTS_OUT"); f = n ? fopen(n, "w") : 0; }
    void say(int id, C nl, C rt) { if (f) { fprintf(f, "%d\t%lld\t%llx\t%lld\t%llx\n", id, nl.n, nl.v, rt.n, rt.v); fflush(f); } }
    ~F() { size_t moved = 0; long long changes = 0; C none = {-1, 0};
        for (size_t i = 0; i < bad.size(); i++) { moved += same[i] > 0; changes += same[i]; if (f) fprintf(f, "same\t%zu\t%lld\n", i, same[i]); if (!bad[i] && q[0][i].size()) say(i, q[0][i][0], none); if (!bad[i] && q[1][i].size()) say(i, none, q[1][i][0]); }
        if (f) { fprintf(f, "end\t%zu\t%lld\n", moved, changes); fclose(f); } } } out;
extern "C" void port_tap(int side, int id, long long n, long long v) {      // side 0: the netlist
    if ((size_t)id >= bad.size()) { bad.resize(id + 1); same.resize(id + 1); q[0].resize(id + 1); q[1].resize(id + 1); }
    if (bad[id]) return;
    auto &o = q[!side][id]; C c = {n, v};
    if (o.empty()) { q[side][id].push_back(c); return; }
    C x = o.front(); if (x.n == n && x.v == v) { o.pop_front(); same[id]++; return; }
    bad[id] = 1; side ? out.say(id, x, c) : out.say(id, c, x); q[0][id].clear(); q[1][id].clear();
}
'''


def ports(w):
    """w/nl.v: each module reports the changes of its ports; w/ports_names.tsv; returns the same for the RTL, for the checker, which stands in dec_host"""
    parts = re.split(r'(?m)^(?=module )', open(f'{w}/nl.v').read()); rtl = []; names = []; left = []; dpi = '    import "DPI-C" function void port_tap(input int side, input int id, input longint n, input longint v);'
    def fold(x, wd):
        return f"64'({x})" if wd <= 64 else '(' + ' ^ '.join(f"(64'({x}[{min(wd - 1, k + 63)}:{k}]) * 64'h{(0x9E3779B97F4A7C15 * (k // 32 + 1)) & (2 ** 64 - 1) | 1:x})" for k in range(0, wd, 64)) + ')'
    def block(side, clk, n, its):
        return [f'    longint {n} = 0;', *(f'    logic [63:0] port_v{i} = 0; wire [63:0] port_w{i} = {e};' for i, e in its), f'    always @(posedge {clk}) begin {n} <= {n} + 1; if ({n} >= 200) begin',
                *(f'        if (port_w{i} != port_v{i}) begin port_tap({side}, {i}, {n}, port_w{i}); port_v{i} <= port_w{i}; end' for i, _ in its), '    end end']
    for k, m in enumerate(parts):
        x = re.match(r'module \\nl_([^$\s]+)\$(\S+) ', m); ps = re.findall(r'(?m)^  (input|output) (?:\[(\d+):0\] )?(\w+);', m)
        if not x or x[1] in NO_PORTS or 'clk' not in [p for _, _, p in ps]:
            left += [(x[1] if x else m.split('(')[0][7:].strip()[:40], len(ps))] * (k > 0); continue
        nl, rt = [], []
        for d, wd, p in ps:
            if p == 'clk':
                continue
            wd = int(wd or 0) + 1; i = len(names); names.append(f'{x[1]}\t{x[2]}.{p}\t{d}\t{wd}'); when = PORT_WHEN.get((x[1], p))
            n = PORT_DIM.get((x[1], p), 1); rtl.append(f'    wire [{wd - 1}:0] port_r{i};' + ''.join(f' assign port_r{i}[{wd // n * (n - j) - 1}:{wd // n * (n - 1 - j)}] = {{>>{{{x[2]}.{p}{f"[{j}]" if n > 1 else ""}}}}};' for j in range(n))); nl.append((i, (f'!({when}) ? 64' + "'d0 : " if when else '') + fold(p, wd)))
            there = when and re.sub(r"(?<!')\b[a-z]\w*", lambda q: f'{x[2]}.{q[0]}', when)        # the RTL's ports by their path; the letter of 3'd3 stays
            rt.append((i, (f'!({there}) ? 64' + "'d0 : " if when else '') + fold(f'port_r{i}', wd)))
        e = m.rindex('endmodule'); parts[k] = m[:e] + '\n'.join([dpi, *block(0, 'clk', 'port_n', nl)]) + '\n' + m[e:]; rtl += block(1, f'{x[2]}.clk', f'port_n{k}', rt)
    open(f'{w}/nl.v', 'w').write(''.join(parts)); open(f'{w}/ports_names.tsv', 'w').write(''.join(f'{x}\n' for x in names)); open(f'{w}/ports.cpp', 'w').write(PORTS)
    kinds = {}
    for n, c in left:
        kinds.setdefault(n, [0, 0]); kinds[n][0] += 1; kinds[n][1] += c
    open(f'{w}/ports_left.txt', 'w').write(f'{sum(c for _, c in left)} ports of {len(left)} modules not compared: ' + ', '.join(f'{n} ({a} x, {c} ports)' for n, (a, c) in sorted(kinds.items())) + '\n')
    return '\n'.join([dpi, *rtl]) + '\n'


def judge(text, rc):
    """a bench's output and exit status -> True: compared to the end and equal; False: something differs; None: neither can be said"""
    if re.search(r'LOCKSTEP: clock \d+: ', text) or any(int(n) for n in re.findall(r'LOCKSTEP: \d+ clocks, (\d+) with differences', text)):
        return False
    return True if rc == 0 and re.search(r'LOCKSTEP: \d+ clocks, 0 with differences -> PASS', text) else None


def both(*x):
    """several verdicts as one: a difference counts whatever the others say"""
    return False if False in x else None if None in x else True


def status(main):
    """runs main(): whatever ends it other than by a verdict of its own ends with 2"""
    try:
        main()
    except SystemExit as e:
        if isinstance(e.code, str):
            print(e.code, file=sys.stderr); sys.exit(2)
        raise
    except Exception:
        traceback.print_exc(); sys.exit(2)


def port_report(w, raw, name):
    """w/<name> from what the run wrote -> lines for the result, and the verdict as judge() gives it"""
    names = open(f'{w}/ports_names.tsv').read().splitlines(); rows = [x.split('\t') for x in open(raw).read().splitlines()] if os.path.exists(raw) else []; end = [x for x in rows if x[0] == 'end']; same = {int(x[1]): int(x[2]) for x in rows if x[0] == 'same'}
    diff = sorted((min(int(x) for x in (r[1], r[3]) if int(x) >= 0), *names[int(r[0])].split('\t'), 'none' if r[1] == '-1' else f'{r[1]}:{r[2]}', 'none' if r[3] == '-1' else f'{r[3]}:{r[4]}') for r in rows if r[0] not in ('end', 'same'))
    diff.sort(key=lambda d: (d[0], d[3] == 'input'))       # of the same clock the output first: the module behind it is the one to look at
    with open(f'{w}/{name}', 'w') as f:
        f.write('clock\tmodule\tport\tdirection\tbits\tnetlist\tRTL\n' + ''.join('\t'.join(map(str, d)) + '\n' for d in diff))
    text = [f'PORTS: {len(names)} compared, {end[0][1]} moved, {end[0][2]} equal changes, {len(diff)} ports differ: {w}/{name}' if end else 'PORTS: the run did not reach its end']
    text += [f'PORTS: {x[1]}, only while {PORT_WHEN[x[0], x[1].rsplit(".", 1)[1]]}: {same.get(i, 0)} equal changes' for i, x in enumerate(y.split('\t') for y in names) if (x[0], x[1].rsplit('.', 1)[1]) in PORT_WHEN]
    text.append('PORTS: ' + open(f'{w}/ports_left.txt').read().strip())
    return text + [f'PORTS: clock {d[0]}: {d[2]} ({d[3]}), {d[5]} in the netlist, {d[6]} in the RTL' for d in diff[:12]], False if diff else True if end and int(end[0][2]) > 1000 else None


def filler(rnd, width, i):
    """a Verilog expression of `width` bits that depends on the word number i and looks random"""
    return f"{width}'({{{', '.join(f'(({i} + {rnd.getrandbits(16)}) * {chr(39)}h{rnd.getrandbits(31) | 1:x}) ^ ((({i} + {rnd.getrandbits(16)}) * {chr(39)}h{rnd.getrandbits(31) | 1:x}) >> 11)' for _ in range((width + 31) // 32))}}})"


def power_up(path, rnd):
    """random start values for every reg, memory and memory output of a file; what has an initial block of its own ($readmemh, a table) keeps it. Returns how many bits"""
    text = open(path).read(); out = []; bits = 0
    for mod in re.split(r'(?<=\nendmodule\n)', text):
        own = set(re.findall(r'(\\\S+ |[\w$]+) ?\[[^\]]*\] = ', ''.join(re.findall(r'^  initial begin\n.*?^  end\n', mod, re.M | re.S)))) | set(re.findall(r'\$readmemh\("[^"]*", (\w+)\)', mod))
        def reg(m):
            nonlocal bits
            w = int(m[2]) + 1 if m[2] else 1; n = m[3]
            if n in own or n.strip() in own:
                return m[0]
            if not m[4]:
                bits += w; return f"{m[0]}  initial {n} = {w}'h{rnd.getrandbits(w):x};\n"
            d = abs(int(m[4]) - int(m[5])) + 1; lo = min(int(m[4]), int(m[5])); bits += w * d
            return f"{m[0]}  initial for (int i_ = {lo}; i_ < {lo + d}; i_++) {n}[i_] = {filler(rnd, w, 'i_')};\n"
        mod = re.sub(r'^ +(reg|logic) (?:\[(\d+):0\] )?(\\\S+ |[\w$]+) ?(?:\[(\d+):(\d+)\])?;\n', reg, mod, flags=re.M)
        mod = re.sub(r"^    initial for \(int i = 0; [^\n]*m\[i\] = '0;\n", '', mod, flags=re.M)
        for q, w in re.findall(r'output logic \[(\d+):0\] (R\d+_Q)', mod) and [(b, int(a) + 1) for a, b in re.findall(r'output logic \[(\d+):0\] (R\d+_Q)', mod)]:
            assert mod.count(f"initial {q} = '0;") == 1; mod = mod.replace(f"initial {q} = '0;", f"initial {q} = {w}'h{rnd.getrandbits(w):x};"); bits += w
        out.append(mod)
    open(path, 'w').write(''.join(out)); return bits


def plain(path, lib, out, regs=True):
    """A mapped netlist as one module of assignments and registers: each cell its function, as the library states it; nets keep their names, memories stay instances.
    (With a module a cell Verilator makes an object of each of itx2d's 294,000: no file compiled in an hour.) regs=False leaves registers and clock gates cells, for plain_same. Returns the numbers of cells by kind"""
    L = open(lib).read(); cells = {}
    seq = lambda c, r, p, esc: re.sub(r'\b(CK|D|SE|SI|E|r)\b', lambda x: r if x[0] == 'r' else esc(p[x[0]]), SEQ[c.split('_')[0]][1])
    for b in re.split(r'(?m)^\s*cell\s*\(', L)[1:]:
        ff = re.search(r'\bff\s*\(', b); f = {}
        for p in re.split(r'(?m)^\s*pin\s*\(', b)[1:]:
            fn = re.search(r'(?m)^\s*function\s*:\s*"([^"]*)"', p)
            if fn: f[p.split(')')[0].strip().strip('"')] = fn[1]
        cells[b.split(')')[0].strip().strip('"')] = (f, (re.search(r'next_state\s*:\s*"([^"]*)"', b) or [0, None])[1] if ff else None, re.search(r'clocked_on\s*:\s*"([^"]*)"', b), 'clear' in b or 'preset' in b)
    s = open(path).read(); n = dict(comb=0, regs=0, gates=0, left=0); k = [0]
    def one(m):
        c, body = m[1], m[3]
        if re.match(r'c(sram|rom)_', c): n['left'] += 1; return m[0]
        if c not in cells: return m[0] if c in ('module',) else sys.exit(f'plain: unknown cell {c}')
        f, nxt, ck, cl = cells[c]; p = {a: v.strip() for a, v in re.findall(r'\.(\w+)\s*\(\s*((?:\\\S+ |[^()])*)\)', body)}
        esc = lambda v: v + ' ' if v.startswith('\\') else v; k[0] += 1; r = f'pl_{k[0]}'
        def ex(t, own={}):
            t = re.sub(r'[A-Za-z]\w*|\b[01]\b', lambda x: own.get(x[0]) or ("1'b" + x[0] if x[0] in '01' else '(' + esc(p[x[0]]) + ')'), t)
            return t.replace('!', '~').replace('*', '&').replace('+', '|')
        if not regs and (nxt or c.startswith('CLKGATE')): n['left'] += 1; return m[0]
        if nxt:
            if cl: sys.exit(f'plain: {c}: a register with clear or preset')
            assert ck[1] == 'CK', ck[1]; n['regs'] += 1
            return f"reg {r}; {seq(c, r, p, esc)}" + (f" assign {esc(p['Q'])} = {r};" if p.get('Q') else '') + (f" assign {esc(p['QN'])} = ~{r};" if p.get('QN') else '') + '\n'
        if c.startswith('CLKGATE'):
            n['gates'] += 1
            return f"reg {r}; {seq(c, r, p, esc)} assign {esc(p['GCK'])} = {esc(p['CK'])} & {r};\n"
        if not f: sys.exit(f'plain: {c}: no function')
        n['comb'] += 1; return ''.join(f'assign {esc(p[o])} = {ex(t)};\n' for o, t in f.items() if p.get(o))
    body = re.sub(r'(?m)^\s*([A-Za-z]\w*)\s+(\\\S+ |[A-Za-z_]\w*)\s*\(((?:\\\S+ |[^;\\])*?)\)\s*;\n?', lambda m: m[0] if m[1] in ('module', 'assign', 'input', 'output', 'wire', 'endmodule') else one(m), s)
    for t in ('zero_', 'one_'):
        if re.search(rf'\b{t}\b', body) and not re.search(rf'(?m)^\s*wire {t};', body): body = re.sub(r'(?s)^(.*?module .*?\);\n)', lambda m: m[1] + f'  wire {t};\n', body, count=1)
    open(out, 'w').write(body); return n


# a register and a clock gate as plain() writes them; plain_same proves these against the library's models
SEQ = {'SDFF': ('D, SE, SI', 'always @(posedge CK) r <= (((SE) & (SI)) | ((D) & ~(SE)));'), 'DFF': ('D', 'always @(posedge CK) r <= (D);'),
       'CLKGATETST': ('E, SE', 'always_latch if (!CK) r = (E) | (SE);'), 'CLKGATE': ('E', 'always_latch if (!CK) r = (E);')}


def plain_same(w, path, lib, top, plant=None):
    """Is what plain() writes the same logic as the cells (read_verilog of the library's models)? Cut at every register, clock gate and memory by its name, both as one
    and-inverter graph in ABC (itx2d: 4 min, 9.4 GB); each kind of register by induction. Exits if not. plant: a function that alters the text, which must then be refused"""
    import chip_mbist_check as mc
    v = f'{w}/same'; os.makedirs(v, exist_ok=True); mc.cell_models(lib, f'{cp.TC}/yosys', v); plain(path, lib, f'{v}/gate.v', regs=False); mods = re.findall(r'(?ms)^module \w+.*?endmodule', open(f'{v}/cells.v').read())
    if plant:
        t = open(f'{v}/gate.v').read(); u = plant(t); assert u != t; open(f'{v}/gate.v', 'w').write(u)
    seq = {re.match(r'module (\w+)', m)[1]: m for m in mods if re.match(r'module (S?DFF|CLKGATE(TST)?)_X\d', m)}; used = {c for c in seq if re.search(rf'(?m)^\s*{c}\s', open(path).read())}
    open(f'{v}/comb.v', 'w').write('\n'.join(m for m in mods if not re.match(r'module (S?DFF|CLKGATE)', m)))
    stub = [f"module {c} (input CK, {SEQ[c.split('_')[0]][0]}, output {'GCK' if 'GATE' in c else 'Q, QN'}); endmodule" for c in used] + [l + ' endmodule' for l in open(f'{w}/block_mems.sv').read().split('\n') if l.startswith('module ')]
    open(f'{v}/stubs.sv', 'w').write('\n'.join(stub) + '\n')
    for c in sorted(used):
        i, l = SEQ[c.split('_')[0]]; o = 'output GCK); reg r; ' + l + ' assign GCK = CK & r;' if 'GATE' in c else 'output Q, QN); reg r; ' + l + ' assign Q = r; assign QN = ~r;'
        open(f'{v}/{c}.sv', 'w').write(f'module t (input CK, {i}, {o} endmodule\n')
        cp.sh([f'{cp.TC}/yosys', '-q', '-p', f'read_verilog {v}/cells.v; read_verilog -sv {v}/{c}.sv; proc; miter -equiv -flatten -make_assert {c} t m; hierarchy -top m; clk2fflogic; opt_clean; '
               'sat -verify -tempinduct -set-init-zero -prove-asserts -set-def-inputs -maxsteps 20 m'], log=f'{v}/{c}.out')
    cut = 'expose -evert ' + ' '.join(f'{top}/t:{x}*' for x in ('SDFF_X', 'DFF_X', 'CLKGATE', 'csram_', 'crom_')) + '; opt_clean; rename ' + top
    cp.sh([f'{cp.TC}/yosys', '-ql', f'{v}/same.log', '-p', f'read_verilog -sv -lib {v}/stubs.sv; read_verilog {v}/comb.v; read_verilog {path}; hierarchy -check -top {top}; proc; flatten; {cut} gold; '
           f'read_verilog -sv {v}/gate.v; {cut} gate; miter -equiv -flatten gold gate m; hierarchy -top m; opt_clean; techmap; opt_expr; aigmap; opt_clean; write_aiger -zinit {v}/m.aig'], log=f'{v}/same.out')
    t = subprocess.run([f'{cp.TC}/yosys-abc', '-c', f'read {v}/m.aig; strash; prove'], capture_output=True, text=True).stdout
    if 'UNSATISFIABLE' not in t:
        sys.exit(f'chip_lockstep: {path} as assignments is not the same logic as its cells: {t.strip()[-300:]}')
    shutil.rmtree(v); return f"its text proven the same logic as the cells, registers of {len(used)} kinds too"


def put_block(w, spec, plant=None):
    """nl.v's module nl_<MODULE> becomes a shell round the block's netlist of cells; that as assignments and registers, the memories' models beside it. Returns the files to add"""
    mod, path = spec.split('=', 1); d = os.path.dirname(os.path.abspath(path)); text = open(f'{w}/nl.v').read()
    have = [m for m in re.finditer(r'^module (\\\S+ |[\w$]+) ?\((.*?)\);\n(.*?)^endmodule\n', text, re.M | re.S) if m[1].strip().lstrip('\\')[3:] in (mod,) or m[1].strip().lstrip('\\')[3:].split('$')[0] == mod]
    if len(have) != 1:
        sys.exit(f"chip_lockstep: --block {mod}: {len(have)} modules of that name{': ' + ', '.join(m[1].strip() for m in have[:6]) if have else ''}")
    m = have[0]; ports = {n.strip(): (a, b or '') for a, b, n in re.findall(r'^  (input|output) (\[[^\]]*\] )?(\\\S+ |[\w$]+) ?;', m[3], re.M)}
    net = open(path).read(); top = re.search(r'^\s*module (\w+)', net, re.M)[1]
    own = {x.strip(): (a, (b + ' ') if b else '') for a, b, l in re.findall(r'^\s*(input|output)\s*(\[[^\]]*\])?\s*([^;]+);', net, re.M) for x in l.split(',')}
    test = {x for x in own if re.match(r'(scan|mt)_', x)}
    if {k: (a, b.strip()) for k, (a, b) in own.items() if k not in test} != {k: (a, b.strip()) for k, (a, b) in ports.items()}:
        sys.exit(f'chip_lockstep: --block {mod}: its ports are not those of {path}: ' + ', '.join(sorted({k for k in set(ports) ^ (set(own) - test)} | {k for k in ports if k in own and own[k][1].strip() != ports[k][1].strip()})[:8]))
    con = [f'.{x}({x})' for x in ports] + [f'.{x}({chr(39)}0)' if own[x][0] == 'input' else f'.{x}()' for x in sorted(test)]
    shell = f"module {m[1]}({', '.join(ports)});\n" + ''.join(f'  {a} {b}{x};\n' for x, (a, b) in ports.items()) + f"  {top} cells ({', '.join(con)});\nendmodule\n"
    open(f'{w}/nl.v', 'w').write(text[:m.start()] + shell + text[m.end():])
    lib = re.search(r'^liberty (\S+)', open(f'{d}/config.txt').read(), re.M)[1]; n = sum(plain(path, lib, f'{w}/block.v').values())
    open(f'{w}/block_mems.sv', 'w').write(cp.mem_models(f'{d}/mems.tsv', counters=False, collide='all'))
    if n != len(re.findall(r'^\s*(?:[A-Z]\w*_X\d+|c(?:sram|rom)_\d+) ', net, re.M)):
        sys.exit(f'chip_lockstep: --block {mod}: {n} cells written of another number in {path}')
    print(plain_same(w, path, lib, top), flush=True)
    if plant:
        t, k = re.subn(rf'(?m)^assign {re.escape(plant)} ?= (.*);$', lambda m: f"reg pl_plant; initial pl_plant = $test$plusargs(\"block_fault\") != 0;\nassign {plant} = ({m[1]}) ^ pl_plant;", open(f'{w}/block.v').read())
        if k != 1:
            sys.exit(f'chip_lockstep: --plant {plant}: {k} cells drive a net of that name')
        open(f'{w}/block.v', 'w').write(t)
    what = ' and '.join(x for x, y in (('scan chains', 'scan_en'), ("the memories' self-test", 'mt_run')) if y in own) or 'no test logic'
    print(f"in place of {m[1].strip()}: {path}, {n} cells, {what}, test pins low", flush=True); return [f'{w}/block_mems.sv', f'{w}/block.v']


def netlist(chip, w, jobs, seed=None, count=False, block=None, plant=None, taps=False):
    """words.il -> w/nl.v, w/nl_mems.sv -> the netlist as a Verilator library (w/nlib/nl_lib.sv, libnl_lib.a; within the bench's own build cocotb makes every
    signal public, and the compilation takes hours); w/nl_chk.sv. Every module gets the prefix nl_, the RTL's stand beside them"""
    names = set()
    with open(f'{chip}/words.il') as f:
        for l in f:
            if l.startswith('module '):
                n = l.split()[1]; names.add(n)
                if n[0] != '\\':
                    sys.exit(f'chip_lockstep: module {n}: no name of its own')
    with open(f'{chip}/words.il') as f, open(f'{w}/nl.il', 'w') as g:
        for l in f:
            if l.startswith('module '):
                l = f'module \\nl_{l.split()[1][1:]}\n'
            elif l.startswith('  cell \\'):
                _, t, n = l.split()
                if t not in names:
                    sys.exit(f'chip_lockstep: cell {n} of an unknown module {t}')
                l = f'  cell \\nl_{t[1:]} {n}\n'
            g.write(l)
    open(f'{w}/arith.v', 'w').write(ARITH); open(f'{w}/shift.v', 'w').write(cp.SHIFT)
    cp.sh([f'{cp.TC}/yosys', '-q', '-p', f'read_rtlil {w}/nl.il; maccmap -unmap; bwmuxmap; techmap -map {w}/arith.v; techmap -map {w}/shift.v; opt_clean; '
           f'select -assert-none t:$alu t:$lcu t:$fa t:$macc t:$macc_v2; write_verilog -noattr {w}/nl.v'], log=f'{w}/wv.out')
    # (the macros' empty modules are not written: write_verilog leaves blackboxes out)
    open(f'{w}/nl_mems.sv', 'w').write(re.sub(r'^module ', 'module nl_', cp.mem_models(f'{chip}/mems.tsv', counters=False, collide=False if taps else 'pick' if count else 'all'), flags=re.M) + (GATE if '\\CLKGATE_X1' in names else ''))
    more = put_block(w, block, plant) if block else []; rtl = ports(w) if taps else ''
    if seed is not None:
        rnd = random.Random(seed); print(f'random start values: {power_up(f"{w}/nl.v", rnd)} bits of registers and small arrays, {power_up(f"{w}/nl_mems.sv", rnd)} of memory macros', flush=True)
    cp.sh([cp.VER, '--cc', '-O3', '-fno-inline', '--lib-create', 'nl_lib', '--x-assign', 'fast', '--x-initial', 'fast', *(('--output-split', '400000', '--output-split-cfuncs', '400000', '--output-groups', '0') if block else ('--output-split', '20000')), '--top-module', 'nl_dec_host', '-Wno-fatal', '-Wno-lint', '-Wno-style',
           '-Wno-UNOPTFLAT', '-Wno-MULTITOP', '-Wno-TIMESCALEMOD', '--no-assert-case', '--no-assert', '--Mdir', f'{w}/nlib', f'{w}/nl.v', f'{w}/nl_mems.sv', *more], log=f'{w}/ver.log')
    # (-fno-inline: a class a module. As one class, the header alone is 11 MB and each of 400 files took 20 s and more)
    # (a block of cells: with short functions nearly every net is a member of its class, 145,000 in itx2d, and each of 250 files took minutes; with long ones a dozen large files, which g++ -O1 does not finish)
    mk = ['make', '-j', str(jobs), '-C', f'{w}/nlib', '-f', 'Vnl_dec_host.mk']; large = [os.path.basename(x)[:-3] + 'o' for x in glob.glob(f'{w}/nlib/*.cpp') if os.path.getsize(x) > 3e6] if block else []
    if large:
        cp.sh(mk + ['OPT_FAST=-O0', 'OPT_SLOW=-O0', *large], log=f'{w}/make_large.log')
        # the headers compiled beforehand are made anew for the other files: g++ refuses them at another -O. Then the large files' objects are older than what they depend on, hence the touch
        gch = [os.path.basename(x) for x in glob.glob(f'{w}/nlib/*.gch')]; [os.remove(f'{w}/nlib/{x}') for x in gch]
        cp.sh(mk + ['OPT_FAST=-O1', 'OPT_SLOW=-O0', *gch], log=f'{w}/make_gch.log'); [os.utime(f'{w}/nlib/{x}') for x in large]
    cp.sh(mk + ['OPT_FAST=-O1', 'OPT_SLOW=-O0', 'libnl_lib.a'], log=f'{w}/make.log')
    checker(w, seed, count, rtl)


def checker(w, seed=None, count=False, more=''):
    """w/nl_chk.sv: the netlist beside the RTL. A channel's address and data count only while it is valid, everything else always"""
    ins, outs = cp.ports('dec_host'); rng = lambda n: f'[{n-1}:0] '
    def when(n):
        m = re.fullmatch(r'(.*_)(aw|ar|w|r|b)(\w+)', n)
        return '' if not m or m[3] in ('valid', 'ready') else f'({m[1]}{m[2]}valid | n_{m[1]}{m[2]}valid) && '
    cmp = '\n'.join(f'        if ({when(n)}{n} !== n_{n}) begin bad = 1; if (diffs < 5) $display("LOCKSTEP: clock %0d: {n} is %h in the netlist, %h in the RTL", clocks, n_{n}, {n}); end' for n, _ in outs)
    open(f'{w}/nl_chk.sv', 'w').write(f"""// written by tools/chip_lockstep.py: the chip run's netlist beside the RTL, on the same inputs
`ifndef SRAM_OLD
$error("chip_lockstep: the RTL inverts a word read in the clock of its write as the netlist does: SRAM_OLD is missing, the comparison would say nothing");
`endif
module chip_lockstep (input clk, {', '.join('input ' + rng(x) + n for n, x in ins + outs)});
{''.join(f'    wire {rng(x)}n_{n};' + chr(10) for n, x in outs)}    nl_lib nl (.clk(clk), {', '.join(f'.{n}({n})' for n, _ in ins)}, {', '.join(f'.{n}(n_{n})' for n, _ in outs)});
{'    import "DPI-C" function void coll_tick(input longint clocks, input int diff);' + chr(10) if count else ''}    longint clocks = 0, diffs = 0; bit bad, started = 0;
    always @(posedge clk) begin
        bad = 0;
        if (aresetn) started = 1;
        if ({'clocks > 2' if seed is None else 'started'}) begin
{cmp}
        end
        clocks = clocks + 1; if (bad) diffs = diffs + 1;{' coll_tick(clocks, int' + chr(39) + '(bad));' if count else ''}
        if (diffs == 200) begin $display("LOCKSTEP: %0d clocks, %0d with differences: given up", clocks, diffs); $fatal(1, "the netlist is not the RTL"); end
    end
{more}    final $display("LOCKSTEP: %0d clocks, %0d with differences -> %s", clocks, diffs, diffs == 0 && clocks > 1000 ? "PASS" : "FAIL");
endmodule
bind dec_host chip_lockstep u_chip_lockstep (.*);
""")


def run_params(chip):
    """the run's parameters and commit; this checkout's rtl/ has to be that commit's"""
    cfg = open(f'{chip}/config.txt').read(); params = dict(x.split('=') for x in re.search(r'^params (.*)$', cfg, re.M)[1].split()); sha = re.search(r' commit (\S+)', cfg)[1]
    if sha.endswith('-dirty'):
        print(f'chip_lockstep: the run was made of changed files ({sha}): whether this checkout has the same is not checked', flush=True)
    elif subprocess.run(['git', '-C', ROOT, 'diff', '--quiet', sha, '--', 'rtl']).returncode:
        sys.exit(f"chip_lockstep: rtl/ here is not that of the run's commit {sha}")
    return params, sha


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('chip'); ap.add_argument('--ivf', default=','.join(f'{ROOT}/streams/inter/{x}.ivf' for x in STREAMS))
    ap.add_argument('--frames', metavar='N,N', help='which frames, by number from 0: 0,1 is the first two, 2 is the third alone. Not how many. Without it: all'); ap.add_argument('--jobs', type=int, default=4); ap.add_argument('--work')
    ap.add_argument('--random', type=int, metavar='SEED')
    ap.add_argument('--name', default='', help='a run beside the usual one: its result goes to lockstep_<name>.txt')
    ap.add_argument('--block'); ap.add_argument('--plant', metavar='NET'); ap.add_argument('--fault', action='store_true'); ap.add_argument('--reuse', action='store_true'); ap.add_argument('--ports', action='store_true')
    a = ap.parse_args(); a.block and not a.name and ap.error('--block needs --name: its result is not the run\'s'); a.block and a.random is not None and ap.error('--block with --random: the cells have no random start'); ext = (f'_{a.name}' if a.name else '') + ('' if a.random is None else f'_random{a.random}'); chip = os.path.abspath(a.chip); w = os.path.abspath(a.work or f'{chip}/lockstep' + ext); os.makedirs(w, exist_ok=True)
    a.ports and (not a.name or a.block or a.random is not None) and ap.error('--ports needs --name, and goes neither with --block (the cells have no such ports) nor with --random (the RTL starts at zero)')
    if not os.path.exists(f'{chip}/words.il'):
        sys.exit(f'chip_lockstep: no {chip}/words.il: a decoder run of bin/chip_synth.sh from before K60-288 does not have it')
    params, sha = run_params(chip); os.path.exists(f'{chip}/lockstep{ext}.txt') and os.remove(f'{chip}/lockstep{ext}.txt')
    (a.plant or a.fault) and not (a.block and a.plant) and ap.error('--fault needs --plant, and that --block'); a.reuse and not a.work and ap.error('--reuse needs --work')
    sum1 = lambda f: hashlib.sha1(open(f, 'rb').read()).hexdigest(); made = f"{sum1(f'{chip}/words.il')} {a.block and sum1(a.block.split('=', 1)[1])} {a.plant} {a.random} {'ports' if a.ports else 'colliding words inverted'}\n"; t0 = time.time()
    if a.reuse:
        if not os.path.exists(f'{w}/made.txt') or open(f'{w}/made.txt').read() != made:
            sys.exit(f'chip_lockstep: --reuse: what is in {w} was not built of this netlist, block and plant')
    else:
        netlist(chip, w, a.jobs, a.random, block=a.block, plant=a.plant, taps=a.ports); open(f'{w}/made.txt', 'w').write(made)
    print(f'netlist built in {time.time() - t0:.0f} s', flush=True)
    env = dict(os.environ, **params, CHIP_NETLIST=w, TS_BUILD_TAG=f"lockstep_{hashlib.sha1(w.encode()).hexdigest()[:6]}", TS_MAKE_JOBS=str(a.jobs), TS_POOL='10', TS_IVF=a.ivf, TS_PAUSE='300',
               TS_PLUSARGS='+gate_hold=64' + (' +block_fault' if a.fault else ''),      # the netlist's hold (rtl/idle_gate.sv), and a host that pauses: the decoder's clock stops and starts in both
               TS_TEST_DIR=f'{w}/t')
    env.update(TS_FRAMES=a.frames) if a.frames else None; env.update(TS_NOCHECK='1') if a.ports else None
    env.update(TS_NEED=NEED) if a.ivf == ap.get_default('ivf') and not a.frames else None
    shutil.rmtree(f'{w}/t', ignore_errors=True); log = f'{w}/run.log'
    def bench(log, **e):
        with open(log, 'w') as f:
            return subprocess.Popen([sys.executable, 'tb/runner.py', 'dec_host', 'test_dec_host_inter'], cwd=ROOT, env=dict(env, **e), stdout=f, stderr=subprocess.STDOUT)
    def verdict(log, rc):
        text = open(log, errors='replace').read(); lines = [l for l in text.splitlines() if 'LOCKSTEP: ' in l]
        return text, lines, judge(text, rc)
    if bench(f'{w}/build.log', TS_BUILD_ONLY='1').wait():
        sys.exit(f'chip_lockstep: the bench does not build: {w}/build.log')
    runs = [bench(log, TS_RUN_ONLY='1', PORTS_OUT=f'{w}/ports.raw')]; more = a.ivf == ap.get_default('ivf') and not a.frames; log2 = f'{w}/run_more.log'
    if more:
        runs.append(bench(log2, TS_RUN_ONLY='1', TS_IVF=f'{ROOT}/{MORE}', TS_FRAMES=MORE_FRAMES, TS_NEED='', TS_TEST_DIR=f'{w}/t_more', PORTS_OUT=f'{w}/ports_more.raw'))
    rc = [r.wait() for r in runs]; text, lines, ok = verdict(log, rc[0]); cov = re.findall(r'\[features\].*', text)[-1:]
    if more:
        _, lines2, ok2 = verdict(log2, rc[1]); lines = lines[:8] + [l.replace('LOCKSTEP: ', f'LOCKSTEP: {os.path.basename(MORE)} frame {MORE_FRAMES}: ') for l in lines2]; ok = both(ok, ok2)
    # a netlist with the gate on the decoder's clock (K60-289): how often it shut here. A replay in which it never did says nothing about the shut-off and the wake-up
    shut = re.findall(r'\[idle_gate\] \S+ shut in \d+ of \d+ clocks, (\d+) times', text); gated = 'cell \\CLKGATE_X1 ' in open(f'{chip}/words.il').read(); ok = both(ok, True if not gated or sum(map(int, shut)) > 0 else None)
    if a.ports:
        for raw, name in [(f'{w}/ports.raw', 'ports.tsv')] + [(f'{w}/ports_more.raw', 'ports_more.tsv')] * more:
            says, same = port_report(w, raw, name); ok = both(ok, same); lines += [f'LOCKSTEP {x}' for x in says]
    if a.fault:
        ok = None if ok is None else not ok
    il = hashlib.sha1(open(f'{chip}/words.il', 'rb').read()).hexdigest()[:12]
    text = f"{'PASS' if ok else 'NOT-JUDGED' if ok is None else 'FAIL'} commit {sha} words.il {il} streams {','.join(os.path.basename(x) for x in a.ivf.split(','))} frames {a.frames or 'all'}{f' and {os.path.basename(MORE)} frame {MORE_FRAMES}' if more else ''}{'' if a.random is None else f' random start values, seed {a.random}'}{f' block {a.block}' if a.block else ''}{f' planted fault at {a.plant}: PASS means that it was reported' if a.fault else ''} bench rc {' '.join(map(str, rc))}\n" + (f"the gate on the decoder's clock shut {sum(map(int, shut))} times\n" if gated else '') + ''.join(l[l.index('LOCKSTEP'):] + '\n' for l in lines[:16]) + 'covered: ' + (cov[0] if cov else '(nothing: it did not get to the end)') + '\n'
    open(f'{chip}/lockstep{ext}.txt', 'w').write(text); print(text, end=''); print(f'{time.time() - t0:.0f} s in all')
    if ok:
        [shutil.rmtree(d, ignore_errors=True) for d in (glob.glob(f"{ROOT}/build/*_{env['TS_BUILD_TAG']}") + [w] if not a.work else [])]
    else:
        print(f'log: {log}')
    sys.exit(2 if ok is None else not ok)


if __name__ == '__main__':
    status(main)
