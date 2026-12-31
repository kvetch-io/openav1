#!/usr/bin/env python3
"""chip_lockstep.py: does the netlist of a chip run decode? (K60-288; docs/chip-memories.md)

  chip_lockstep.py <chip dir> [--ivf a.ivf,b.ivf] [--frames 0,1] [--jobs 4] [--work DIR] [--random SEED] [--name NAME] [--block MODULE=<synthesis dir>/netlist_scan.v]

The netlist of `bin/chip_synth.sh decoder` as it stands once the memories are cut out (<chip dir>/words.il, written by that run), bound beside the RTL in the
decoder's own bench: the same inputs, every output compared at every clock while the bench decodes the streams and compares the pictures. No recording, so it
holds for any commit and any -G; the RTL is this checkout's and has to be the run's. A memory macro does here what docs/chip-memories.md says and nothing more.
Through ramq (--base-gb 12 --max-width 1), once for every decoder run whose figures are used: 1 h 40 min on 2026-12-29 (18 min to build the netlist with 3 compilers, 9.2 GB; most
of the rest is the simulation, 1.64 M clocks).
--random SEED: as after power-up. Every register, memory word and memory output of the netlist starts with a random value (ROMs keep theirs), the RTL beside it with zeros;
then the bench's reset. Compared from the first clock after the reset; address and data of a channel only while its valid is up. Result in lockstep_random<SEED>.txt instead.
Result: <chip dir>/lockstep.txt (tools/chip_scoreboard.py takes no figures from a run without a PASS there), exit status 1 on a difference.
--block (needs --name): that module of words.il is taken out and the block's own netlist of library cells put in its place, with scan chains and the memories' self-test if it has them, their
pins low (bin/chip_scan.sh; cells.lib and mems.tsv from the synthesis directory). MODULE without what stands behind the $ if the decoder has only one of it. So for that block what comes after
the memories is covered too, and the rest of the decoder runs on it.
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
NEED = 'bd8:8,bd10:12,inter:15,cfl:8,local_warp:350,obmc:400,compound:100,scaled:400,wedge:20,deblock:8,cdef:100,wiener:4,sgr:2'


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


def put_block(w, spec):
    """nl.v's module nl_<MODULE> becomes a shell round the block's netlist of cells; the cells' and memories' models beside it. Returns the files to add"""
    import chip_mbist_check as mc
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
    lib = re.search(r'^liberty (\S+)', open(f'{d}/config.txt').read(), re.M)[1]; mc.cell_models(lib, f'{cp.TC}/yosys', w)
    open(f'{w}/block_mems.sv', 'w').write(cp.mem_models(f'{d}/mems.tsv', counters=False)); shutil.copy(path, f'{w}/block.v')
    n = len(re.findall(r'^\s*[A-Z]\w*_X\d+ ', net, re.M)); what = ' and '.join(x for x, y in (('scan chains', 'scan_en'), ("the memories' self-test", 'mt_run')) if y in own) or 'no test logic'
    print(f"in place of {m[1].strip()}: {path}, {n} cells, {what}, test pins low", flush=True); return [f'{w}/cells.v', f'{w}/block_mems.sv', f'{w}/block.v']


def netlist(chip, w, jobs, seed=None, block=None):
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
    open(f'{w}/nl_mems.sv', 'w').write(re.sub(r'^module ', 'module nl_', cp.mem_models(f'{chip}/mems.tsv', counters=False), flags=re.M) + (GATE if '\\CLKGATE_X1' in names else ''))
    more = put_block(w, block) if block else []
    if seed is not None:
        rnd = random.Random(seed); print(f'random start values: {power_up(f"{w}/nl.v", rnd)} bits of registers and small arrays, {power_up(f"{w}/nl_mems.sv", rnd)} of memory macros', flush=True)
    cp.sh([cp.VER, '--cc', '-O3', '-fno-inline', '--lib-create', 'nl_lib', '--x-assign', 'fast', '--x-initial', 'fast', '--output-split', '20000', '--top-module', 'nl_dec_host', '-Wno-fatal', '-Wno-lint', '-Wno-style',
           '-Wno-UNOPTFLAT', '-Wno-MULTITOP', '-Wno-TIMESCALEMOD', '--no-assert-case', '--no-assert', '--Mdir', f'{w}/nlib', f'{w}/nl.v', f'{w}/nl_mems.sv', *more], log=f'{w}/ver.log')
    # (-fno-inline: a class a module. As one class, the header alone is 11 MB and each of 400 files took 20 s and more)
    cp.sh(['make', '-j', str(jobs), '-C', f'{w}/nlib', '-f', 'Vnl_dec_host.mk', 'OPT_FAST=-O1', 'OPT_SLOW=-O0', 'libnl_lib.a'], log=f'{w}/make.log')
    ins, outs = cp.ports('dec_host'); rng = lambda n: f'[{n-1}:0] '
    def when(n):        # with random start values: a channel's address and data only while it is valid
        m = re.fullmatch(r'(.*_)(aw|ar|w|r|b)(\w+)', n)
        return '' if seed is None or not m or m[3] in ('valid', 'ready') else f'({m[1]}{m[2]}valid | n_{m[1]}{m[2]}valid) && '
    cmp = '\n'.join(f'        if ({when(n)}{n} !== n_{n}) begin bad = 1; if (diffs < 5) $display("LOCKSTEP: clock %0d: {n} is %h in the netlist, %h in the RTL", clocks, n_{n}, {n}); end' for n, _ in outs)
    open(f'{w}/nl_chk.sv', 'w').write(f"""// written by tools/chip_lockstep.py: the chip run's netlist beside the RTL, on the same inputs
module chip_lockstep (input clk, {', '.join('input ' + rng(x) + n for n, x in ins + outs)});
{''.join(f'    wire {rng(x)}n_{n};' + chr(10) for n, x in outs)}    nl_lib nl (.clk(clk), {', '.join(f'.{n}({n})' for n, _ in ins)}, {', '.join(f'.{n}(n_{n})' for n, _ in outs)});
    longint clocks = 0, diffs = 0; bit bad, started = 0;
    always @(posedge clk) begin
        bad = 0;
        if (aresetn) started = 1;
        if ({'clocks > 2' if seed is None else 'started'}) begin
{cmp}
        end
        clocks = clocks + 1; if (bad) diffs = diffs + 1;
        if (diffs == 200) begin $display("LOCKSTEP: %0d clocks, %0d with differences: given up", clocks, diffs); $fatal(1, "the netlist is not the RTL"); end
    end
    final $display("LOCKSTEP: %0d clocks, %0d with differences -> %s", clocks, diffs, diffs == 0 && clocks > 1000 ? "PASS" : "FAIL");
endmodule
bind dec_host chip_lockstep u_chip_lockstep (.*);
""")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('chip'); ap.add_argument('--ivf', default=','.join(f'{ROOT}/streams/inter/{x}.ivf' for x in STREAMS))
    ap.add_argument('--frames'); ap.add_argument('--jobs', type=int, default=4); ap.add_argument('--work')
    ap.add_argument('--random', type=int, metavar='SEED')
    ap.add_argument('--name', default='', help='a run beside the usual one: its result goes to lockstep_<name>.txt')
    ap.add_argument('--block')
    a = ap.parse_args(); a.block and not a.name and ap.error('--block needs --name: its result is not the run\'s'); a.block and a.random is not None and ap.error('--block with --random: the cells have no random start'); ext = (f'_{a.name}' if a.name else '') + ('' if a.random is None else f'_random{a.random}'); chip = os.path.abspath(a.chip); w = os.path.abspath(a.work or f'{chip}/lockstep' + ext); os.makedirs(w, exist_ok=True)
    if not os.path.exists(f'{chip}/words.il'):
        sys.exit(f'chip_lockstep: no {chip}/words.il: a decoder run of bin/chip_synth.sh from before K60-288 does not have it')
    cfg = open(f'{chip}/config.txt').read(); params = dict(x.split('=') for x in re.search(r'^params (.*)$', cfg, re.M)[1].split()); sha = re.search(r' commit (\S+)', cfg)[1]
    if sha.endswith('-dirty'):
        print(f'chip_lockstep: the run was made of changed files ({sha}): whether this checkout has the same is not checked', flush=True)
    elif subprocess.run(['git', '-C', ROOT, 'diff', '--quiet', sha, '--', 'rtl']).returncode:
        sys.exit(f"chip_lockstep: rtl/ here is not that of the run's commit {sha}")
    t0 = time.time(); netlist(chip, w, a.jobs, a.random, a.block); print(f'netlist built in {time.time() - t0:.0f} s', flush=True)
    env = dict(os.environ, **params, CHIP_NETLIST=w, TS_BUILD_TAG=f"lockstep_{hashlib.sha1(w.encode()).hexdigest()[:6]}", TS_MAKE_JOBS=str(a.jobs), TS_POOL='10', TS_IVF=a.ivf, TS_PAUSE='300',
               TS_PLUSARGS='+gate_hold=64',      # the netlist's hold (rtl/idle_gate.sv), and a host that pauses: the decoder's clock stops and starts in both
               TS_TEST_DIR=f'{w}/t')
    env.update(TS_FRAMES=a.frames) if a.frames else None
    env.update(TS_NEED=NEED) if a.ivf == ap.get_default('ivf') and not a.frames else None
    shutil.rmtree(f'{w}/t', ignore_errors=True); log = f'{w}/run.log'
    with open(log, 'w') as f:
        rc = subprocess.run([sys.executable, 'tb/runner.py', 'dec_host', 'test_dec_host_inter'], cwd=ROOT, env=env, stdout=f, stderr=subprocess.STDOUT).returncode
    text = open(log, errors='replace').read(); lines = [l for l in text.splitlines() if 'LOCKSTEP: ' in l]; cov = re.findall(r'\[features\].*', text)[-1:]; ok = rc == 0 and any(l.endswith('-> PASS') for l in lines) and not any('differences' in l and not l.endswith('-> PASS') for l in lines)
    # a netlist with the gate on the decoder's clock (K60-289): how often it shut here. A replay in which it never did says nothing about the shut-off and the wake-up
    shut = re.findall(r'\[idle_gate\] \S+ shut in \d+ of \d+ clocks, (\d+) times', text); gated = 'cell \\CLKGATE_X1 ' in open(f'{chip}/words.il').read(); ok = ok and (not gated or sum(map(int, shut)) > 0)
    il = hashlib.sha1(open(f'{chip}/words.il', 'rb').read()).hexdigest()[:12]
    text = f"{'PASS' if ok else 'FAIL'} commit {sha} words.il {il} streams {','.join(os.path.basename(x) for x in a.ivf.split(','))} frames {a.frames or 'all'}{'' if a.random is None else f' random start values, seed {a.random}'}{f' block {a.block}' if a.block else ''} bench rc {rc}\n" + (f"the gate on the decoder's clock shut {sum(map(int, shut))} times\n" if gated else '') + ''.join(l[l.index('LOCKSTEP'):] + '\n' for l in lines[:8]) + 'covered: ' + (cov[0] if cov else '(nothing: it did not get to the end)') + '\n'
    open(f'{chip}/lockstep{ext}.txt', 'w').write(text); print(text, end=''); print(f'{time.time() - t0:.0f} s in all')
    if ok:
        [shutil.rmtree(d, ignore_errors=True) for d in glob.glob(f"{ROOT}/build/*_{env['TS_BUILD_TAG']}") + ([w] if not a.work else [])]
    else:
        print(f'log: {log}')
    sys.exit(not ok)


if __name__ == '__main__':
    main()
