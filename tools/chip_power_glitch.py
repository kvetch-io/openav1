#!/usr/bin/env python3
"""chip_power_glitch.py <block> <synth dir> <work dir> <rle> <tag> --start N --from N --clocks N [--mhz 330]: the block's gates with their delays
(K60-273, docs/chip-power.md)

tools/chip_power.py's gate model has no delays: a net changes at most once a clock, and the pulses a real circuit makes while its
inputs arrive one after another (glitches) are missing. This runs a short window in Icarus with one delay a gate (OpenSTA's, the mean
of its arcs, no wires). Writes <work>/<tag>.vcd's activity as a power
report by OpenSTA, power_<tag>.txt, and a second one for the same clocks without delays, power_<tag>0.txt: the ratio of their
Combinational lines is the block's glitch factor. The VCDs are deleted. The
outputs are compared in the traced clocks: with differences the figure means nothing."""
import argparse
import os
import re
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chip_power as cp     # noqa: E402


def main():
    p = argparse.ArgumentParser(); p.add_argument('block'); p.add_argument('synth'); p.add_argument('work'); p.add_argument('rle'); p.add_argument('tag')
    p.add_argument('--from', dest='frm', type=int, required=True); p.add_argument('--clocks', type=int, required=True)
    p.add_argument('--start', type=int, required=True, help='a clock at which the block is idle; the replay is the first 32 clocks (the reset), then from here'); p.add_argument('--mhz', type=float, default=330)
    a = p.parse_args(); w, syn = os.path.abspath(a.work), os.path.abspath(a.synth); d = f'{w}/g_{a.tag}'; os.makedirs(d, exist_ok=True)
    libs = '/syn/lib/NangateOpenCellLibrary_typical.lib /syn/macros.lib'; per = round(1e6 / a.mhz)
    head = f'foreach l {{{libs}}} {{ read_liberty $l }}\nread_verilog /syn/netlist_rd.v\nlink_design {a.block}\ncreate_clock -name clk -period {per / 1000} [get_ports clk]\nset_clock_transition 0.05 [all_clocks]\n'
    sta = lambda t, log: cp.sh(['bash', '-c', f'source {cp.ROOT}/bin/dock.sh; dock -v {w}:/w -v {syn}:/syn:ro -- sta -no_init -exit {t} > {log} 2>&1'])
    if not os.path.exists(f'{w}/{a.block}.sdf'):
        open(f'{d}/sdf.tcl', 'w').write(head + f'write_sdf -digits 4 /w/{a.block}.sdf\n'); sta(f'/w/g_{a.tag}/sdf.tcl', f'{d}/sdf.log')
    # one delay (ps) for each cell instance; hierarchical names in the SDF are a/b/_1_, instances in the netlist are by module: flat blocks only
    dl = {}
    for m in re.finditer(r'\(INSTANCE ([^)]*)\)(.*?)(?=\(CELL\b|\Z)', open(f'{w}/{a.block}.sdf').read(), re.S):
        v = [float(x) for q in re.findall(r'\(IOPATH [^\n]*?((?:\([\d.:eE+-]+\) ?)+)\)', m[2]) for x in re.findall(r'\(([\d.eE+-]+)', q)]
        if v:
            dl[m[1].replace('\\', '')] = max(1, round(1000 * sum(v) / len(v)))
    if len(set(re.findall(r'^module (\S+)', open(f'{syn}/netlist_rd.v').read(), re.M))) != 1:
        sys.exit('chip_power_glitch: a hierarchical netlist')
    miss = []

    def inst(m):
        n = m[2].strip().lstrip('\\')
        if n not in dl:
            miss.append(n)
        return f'  {m[1]} #({dl.get(n, 1)}) {m[2]}('
    nl, k = re.subn(r'^ +([A-Z][A-Z0-9]*_X\d+) (\S+\s*)\(', inst, cp.netlist(syn), flags=re.M)
    if k < 0.98 * len(dl):
        sys.exit(f'chip_power_glitch: {k} cells found in the netlist, {len(dl)} in the SDF')
    print(f'{k} cells, {len(miss)} without a delay {miss[:3]}, delays {min(dl.values())} .. {max(dl.values())} ps, mean {sum(dl.values()) / len(dl):.1f}')
    # the cells with a delay parameter: every output through one assign, the flip-flop's behind the edge
    cells = open(f'{w}/cells.v').read(); out = ''
    for m in re.finditer(r'^module (\w+)\((.*?)\);(.*?)^endmodule', cells, re.M | re.S):
        outs = re.findall(r'^\s*output (\w+);', m[3], re.M); body = m[3]
        for o in outs:
            body = re.sub(rf'\b{o}\b', f'{o}_z', body)
            body = re.sub(rf'^\s*output {o}_z;', f'  output {o};', body, flags=re.M)
            body = re.sub(rf'^(\s*)reg {o}_z', rf'\1reg {o}_z', body, flags=re.M)
            body += f'  assign #(DLY) {o} = {o}_z;\n'
            if not re.search(rf'\b(wire|reg) {o}_z\b', body):
                body = f'\n  wire {o}_z;' + body
        out += f'module {m[1]} #(parameter DLY = 1) ({m[2]});{body}endmodule\n'
    out = re.sub(r'^(  reg \w+);', r'\1 = 0;', out, flags=re.M)
    open(f'{d}/cells.v', 'w').write('`timescale 1ps/1ps\n' + out); open(f'{d}/net.v', 'w').write('`timescale 1ps/1ps\n' + nl)
    # the vectors, one a line: the reset, then from --start on; traced from --from on
    vec = open(f'{d}/vec.hex', 'w'); q = subprocess.Popen(['zstdcat' if a.rle.endswith('.zst') else 'cat', a.rle], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    k = nv = warm = 0; end = a.frm + a.clocks; outv = open(f'{d}/out.hex', 'w')
    for l in q.stdout:
        i, o, n = l.split(); n = int(n)
        for x in [*range(k, min(k + n, 32)), *range(max(k, a.start, 32), min(k + n, end))]:
            warm += x < a.frm; vec.write(i + '\n'); outv.write(o + '\n'); nv += 1
        k += n
        if k >= end:
            break
    q.kill(); vec.close(); outv.close()
    ins, outs = cp.ports(a.block); ni, no = sum(x for _, x in ins), sum(x for _, x in outs)
    con = ', '.join(f'.{n}({n})' for n, _ in ins + outs); decl = ''.join(f'  {"tri0" if y else "wire"} [{x - 1}:0] {n};\n' for y, l in enumerate((ins, outs)) for n, x in l)     # (an output bit that is constant 0 has no driver)
    open(f'{d}/tb.sv', 'w').write(f'''`timescale 1ps/1ps
module tb; reg clk = 0; reg [{ni - 1}:0] v, vec [0:{nv - 1}]; reg [{no - 1}:0] q, ex [0:{nv - 1}]; integer i, bad = 0;
{decl}  assign {{{', '.join(n for n, _ in ins)}}} = v;
  {a.block} dut (.clk(clk), {con});
  initial begin
    $readmemh("vec.hex", vec); $readmemh("out.hex", ex); v = vec[0];
    #{per} for (i = 0; i < {nv}; i = i + 1) begin
      if (i == {warm}) begin $dumpfile("t.vcd"); $dumpvars(0, dut); end
      if (i > {warm}) begin q = {{{', '.join(n for n, _ in outs)}}}; if (q !== ex[i]) begin bad = bad + 1; if (bad < 4) $display("clock %0d: differ in %h, X in %h", i, q ^ ex[i], q ^ q); end end
      clk = 1; #100 if (i + 1 < {nv}) v = vec[i + 1]; #{per // 2 - 100} clk = 0; #{per - per // 2};
    end
    $display("GLITCH: %0d clocks, %0d traced, outputs differ in %0d", {nv}, {nv - warm}, bad); $finish;
  end
endmodule
''')
    open(f'{d}/mems.sv', 'w').write('`timescale 1ps/1ps\n' + cp.mem_models(f'{syn}/mems.tsv', counters=False))
    iv = os.path.join(cp.ROOT, 'toolchain', 'oss-cad-suite', 'bin')
    for z, src in (('', 'cells.v'), ('0', 'cells0.v')):
        t0 = time.time()
        if z:   # the same without delays: every cell's delay 0
            open(f'{d}/cells0.v', 'w').write(open(f'{d}/cells.v').read().replace('assign #(DLY)', 'assign'))
        cp.sh([f'{iv}/iverilog', '-g2012', '-s', 'tb', '-o', f'{d}/tb.vvp', f'{d}/tb.sv', f'{d}/net.v', f'{d}/{src}', f'{d}/mems.sv'], log=f'{d}/iv{z}.log')
        r = subprocess.run([f'{iv}/vvp', '-n', f'{d}/tb.vvp', '+fast'], cwd=d, capture_output=True, text=True); print(f'{z or "delays"} {time.time() - t0:.0f} s', r.stdout[-1800:].strip(), os.path.getsize(f'{d}/t.vcd') >> 20, 'MB')
        open(f'{d}/pw{z}.tcl', 'w').write(head + f'read_vcd -scope tb/dut /w/g_{a.tag}/t.vcd\nreport_activity_annotation\nreport_power -digits 4\n')
        sta(f'/w/g_{a.tag}/pw{z}.tcl', f'{w}/power_{a.tag}{z}.txt'); os.remove(f'{d}/t.vcd')
        print(re.search(r'Annotated.*?\nTotal[^\n]*', open(f'{w}/power_{a.tag}{z}.txt').read(), re.S)[0])


if __name__ == '__main__':
    main()
