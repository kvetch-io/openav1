#!/usr/bin/env python3
"""chip_mems_check.py [work dir]: does what synth/chip/chip_mems.cc puts in a memory's place do what the RTL does? (K60-288)

A memory for each property of a read port goes through bin/chip_synth.sh's own yosys steps up to chip_mems; the macros get tools/chip_power.py's
models, which have neither write-through nor reset, and RTL and result run beside each other on random inputs. The same with the pass broken
on purpose: without what it builds around the macro every one of these memories must differ and the plain one must not; without that and with the pass's own check
left in, the run must end with an error. A written memory with a start content must be refused. Exit 1 if anything is not so. About a minute."""
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chip_power as cp                                                                    # noqa: E402

ROOT = cp.ROOT
PORTS = 'input logic clk, rst, we, en, input logic [5:0] wa, ra, input logic [39:0] d, output logic [39:0] q'
WR = 'logic [39:0] m [64]; always_ff @(posedge clk) if (we) m[wa] <= d;'
CASES = {
    'plain': WR + ' always_ff @(posedge clk) if (en) q <= m[ra];',
    'late_read': WR + ' logic [5:0] a; always_ff @(posedge clk) a <= ra; assign q = m[a];',
    'bypass': WR + ' always_ff @(posedge clk) if (en) q <= we && wa == ra ? d : m[ra];',
    'reset': WR + " always_ff @(posedge clk) if (rst) q <= 40'h5a5a5a5a5a; else if (en) q <= m[ra];",
    'reset_when_read': WR + " always_ff @(posedge clk) if (en) begin if (rst) q <= '0; else q <= m[ra]; end",
    'bypass_reset': WR + " always_ff @(posedge clk) if (rst) q <= '0; else if (en) q <= we && wa == ra ? d : m[ra];",
    'parts': 'logic [39:0] m [64]; always_ff @(posedge clk) for (int i = 0; i < 4; i++) if (we && d[i]) m[wa][10*i +: 10] <= d[10*i +: 10];'
             ' logic [5:0] a; always_ff @(posedge clk) a <= ra; assign q = m[a];',
    'rom_reset': 'logic [39:0] m [64]; initial $readmemh("rom.hex", m); always_ff @(posedge clk) if (rst) q <= \'0; else if (en) q <= m[ra];',
}
START = "logic [39:0] m [64]; initial for (int i = 0; i < 64; i++) m[i] = 40'(i * 77); always_ff @(posedge clk) begin if (we) m[wa] <= d; if (en) q <= m[ra]; end"
BUILD = re.compile(r'^.*mem\.emulate_(?:transparency|reset)\(.*\n', re.M)
CHECK = re.compile(r'^.*refuse\("(?:write-through|a reset of the read register|a start value of the read register)"\);\n', re.M)


def plugin(src, out):
    open(out + '.cc', 'w').write(src)
    fl = subprocess.run([f'{cp.TC}/yosys-config', '--cxxflags'], capture_output=True, text=True, check=True).stdout.split()
    subprocess.run(['g++', *fl, '-O1', '-shared', '-o', out + '.so', out + '.cc'], check=True)
    return out + '.so'


def synth(plug, name, body, w):
    """the flow's steps on one memory: (exit code, output); the result in <name>_n.v"""
    open(f'{w}/{name}.sv', 'w').write(f'module {name} ({PORTS}); {body} endmodule\n')
    src = open(f'{ROOT}/bin/chip_synth.sh').read()
    steps = re.findall(r'^    echo "([^"]*)"$', src[src.index('echo "hierarchy -top $top"'):src.index('echo "synth -top $top')], re.M)
    if not any(x.startswith('chip_mems -min_bits') for x in steps):
        sys.exit('chip_mems_check: no chip_mems among the steps read from bin/chip_synth.sh')
    ys = [f'plugin -i {plug}', f'read_slang -D SYNTHESIS --top {name} {name}.sv']
    for x in steps:
        if x not in ('booth', 'alumacc', 'arith_tree') and not x.startswith('chip_fsm'):          # chip_fsm: a plugin of its own, and no case has a state register
            ys.append(re.sub(r'\$\{am:[^}]*\}', '', x).replace('$top', name).replace('$minbits', '1024').replace('$perpin', '4').replace('$out/mems_wide.tsv', f'{name}_wide.tsv').replace('$out/mems.tsv', f'{name}.tsv'))
    if '$' in ''.join(ys):
        sys.exit(f"chip_mems_check: a variable of bin/chip_synth.sh it does not know: {[y for y in ys if '$' in y]}")
    ys += ['memory_map', 'opt_clean', f'rename {name} {name}_n', f'write_verilog -noattr {name}_n.v']
    open(f'{w}/{name}.ys', 'w').write('\n'.join(ys) + '\n')
    r = subprocess.run([f'{cp.TC}/yosys', '-q', '-l', f'{name}.log', f'{name}.ys'], cwd=w, capture_output=True, text=True)
    return r.returncode, r.stdout + r.stderr


def differ(name, w):
    """clocks of 100,000 in which RTL and result differ; the read register's content before the first read or reset is nobody's"""
    macro = open(f'{w}/{name}.tsv').read().splitlines()[1].split('\t')[1]
    if macro == '-':
        sys.exit(f'chip_mems_check: {name} did not become a macro')
    v = re.sub(r'\bcs?rom?_0|\bcsram_0', lambda m: f'{name}_{m[0]}', open(f'{w}/{name}_n.v').read())
    open(f'{w}/{name}_n.v', 'w').write(v)
    open(f'{w}/{name}_m.sv', 'w').write(re.sub(r'(?<=module )(\S+)', lambda m: f'{name}_{m[0]}', cp.mem_models(f'{w}/{name}.tsv', counters=False)))
    open(f'{w}/{name}_tb.sv', 'w').write(f'''module tb;
    logic clk = 0, rst, we, en; logic [5:0] wa, ra; logic [39:0] d, q, r; int bad = 0;
    {name} rtl (.*); {name}_n net (.clk, .rst, .we, .en, .wa, .ra, .d, .q(r));
    initial begin
        for (int i = 0; i < 100200; i++) begin
            rst = i < 200 ? i == 199 : $urandom_range(9) == 0; we = i < 200 || $urandom_range(1) == 1; en = i >= 199 && $urandom_range(3) != 0;
            wa = i < 200 ? 6'(i) : 6'($urandom_range(7)); ra = 6'($urandom_range(7)); d = {{8'($urandom), $urandom}}; if (i < 200) d[3:0] = '1;
            if (i == 199) en = 1;
            #1 clk = 1; #1 if (i >= 200 && q !== r) bad++; clk = 0;
        end
        $display("differ %0d", bad); $finish;
    end
endmodule
''')
    r = subprocess.run([cp.VER, '--binary', '--timing', '-Wno-fatal', '-Wno-lint', '-Wno-style', '--Mdir', f'obj_{name}', '--top-module', 'tb', f'{name}_tb.sv', f'{name}.sv', f'{name}_n.v', f'{name}_m.sv'],
                       cwd=w, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f'chip_mems_check: {name}: {(r.stdout + r.stderr)[-1500:]}')
    return int(re.search(r'differ (\d+)', subprocess.run([f'{w}/obj_{name}/Vtb'], cwd=w, capture_output=True, text=True).stdout)[1])


def main():
    top = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser('~/chip/mems_check')); bad = 0
    src = open(f'{ROOT}/synth/chip/chip_mems.cc').read(); unbuilt = BUILD.sub(';\n', src); blind = CHECK.sub(';\n', unbuilt)
    if len(BUILD.findall(src)) != 2 or len(CHECK.findall(src)) != 3:
        sys.exit('chip_mems_check: chip_mems.cc no longer has the lines this test takes out')
    for kind, text in (('as it is', src), ('nothing built, no check', blind), ('nothing built', unbuilt)):
        w = f"{top}/{kind.replace(' ', '_').replace(',', '')}"; os.makedirs(w, exist_ok=True); plug = plugin(text, f'{w}/chip_mems')
        open(f'{w}/rom.hex', 'w').write('\n'.join(f'{(i * 0x9E3779B97F + 1) & 0xffffffffff:010x}' for i in range(64)) + '\n')
        for name, body in CASES.items():
            rc, out = synth(plug, name, body, w)
            if kind == 'nothing built':
                ok = (rc == 0) if name == 'plain' else (rc != 0 and 'which the macro does not have' in out); what = f'exit {rc}'
            elif rc:
                ok = False; what = out[-300:]
            else:
                n = differ(name, w); ok = (n == 0) == (kind == 'as it is' or name == 'plain'); what = f'{n} of 100000 clocks differ'
            bad += not ok; print(f"{'ok   ' if ok else 'WRONG'} {kind:24} {name:16} {what}", flush=True)
        if kind == 'as it is':
            rc, out = synth(plug, 'start_content', START, w); ok = rc != 0 and 'start content' in out; bad += not ok
            print(f"{'ok   ' if ok else 'WRONG'} {kind:24} {'start_content':16} exit {rc}")
    sys.exit(bad != 0)


if __name__ == '__main__':
    main()
