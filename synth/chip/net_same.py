#!/usr/bin/env python3
"""net_same.py: OpenROAD and net_drivers.py may change sizes and drivers of a chip netlist and nothing else (K60-293)

  net_same.py check <top> <before.v> <after.v> <out.tsv> <liberty>...   ends with 1 unless every module of <before.v> is EQUAL in <after.v>
  net_same.py test [<netlist folder>=<nets without a driver> ...] [<liberty> ...]   its own cases; real netlists that are known to be faulty;
                                                                        libraries: do the cells it takes for sizes of one another have the same state and functions

What is compared, and what counts as the same, is at the head of net_same.cpp; this script compiles that (once a version, to ~/chip/build) and runs it. A minute and
5 GB for the whole decoder. <out.tsv> has a line a module: name, verdict, cells and pins compared, what differs. bin/chip_synth.sh runs `check` after net_drivers.py.
Not covered: whether <before.v> is the RTL."""
import gzip
import hashlib
import os
import re
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))


def program():
    src = f'{HERE}/net_same.cpp'; d = os.path.expanduser('~/chip/build'); os.makedirs(d, exist_ok=True)
    b = f'{d}/net_same-{hashlib.sha1(open(src, "rb").read()).hexdigest()[:8]}'
    if not os.path.exists(b):
        subprocess.run(['g++', '-std=c++17', '-O2', '-o', f'{b}.{os.getpid()}', src], check=True); os.rename(f'{b}.{os.getpid()}', b)   # whole or not there
    return b


def pin(n, d, f=''): return f'    pin ({n}) {{\n      direction : {d};\n' + (f'      function : "{f}";\n' if f else '') + '    }\n'
def cell(n, body): return f'  cell ({n}) {{\n{body}  }}\n'


LIB = 'library (t) {\n' + ''.join(
    cell(f'INV_X{x}', pin('A', 'input') + pin('ZN', 'output', '!A')) + cell(f'BUF_X{x}', pin('A', 'input') + pin('Z', 'output', 'A')) +
    cell(f'NAND2_X{x}', pin('A1', 'input') + pin('A2', 'input') + pin('ZN', 'output', '!(A1 & A2)')) + cell(f'NOR2_X{x}', pin('A1', 'input') + pin('A2', 'input') + pin('ZN', 'output', '!(A1 | A2)')) +
    cell(f'AOI21_X{x}', pin('A', 'input') + pin('B1', 'input') + pin('B2', 'input') + pin('ZN', 'output', '!(A | (B1 & B2))')) +
    cell(f'DFF_X{x}', '    ff ("IQ" , "IQN") {\n    }\n' + pin('D', 'input') + pin('CK', 'input') + pin('Q', 'output', 'IQ') + pin('QN', 'output', 'IQN')) +
    cell(f'CLKGATE_X{x}', '    clock_gating_integrated_cell : "latch_posedge";\n' + pin('CK', 'input') + pin('E', 'input') + pin('GCK', 'output')) for x in (1, 2)) + \
    ''.join(cell(f'sg13g2_{n}_{x}', '    ff (IQ,IQN) {\n    }\n' + pin('D', 'input') + pin('CLK', 'input') + (pin('RESET_B', 'input') if r else '') + pin('Q', 'output', 'IQ') + (pin('Q_N', 'output', 'IQN') if i else ''))
            for n, r, i in (('dfrbpq', 1, 0), ('dfrbp', 1, 1), ('dfsbpq', 1, 0), ('dfnq', 0, 0)) for x in (1, 2)) + \
    cell('sg13g2_odd_1', '    ff (IQ,IQN) {\n    }\n' + pin('D', 'input') + pin('CLK', 'input') + pin('Q', 'output', 'IQ')) + cell('sg13g2_odd_2', '    ff (IQ,IQN) {\n    }\n' + pin('D', 'input') + pin('CLK', 'input') + pin('Q', 'output', 'IQN')) + \
    ''.join(cell(f'gf180mcu_fd_sc_mcu9t5v0__{n}_{x}', '    ff (IQ1,IQN1) {\n    }\n' + pin('D', 'input') + pin('CLK', 'input') + pin(r, 'input') + pin('Q', 'output', 'IQ1')) for n, r in (('dffrnq', 'RN'), ('dffsnq', 'SETN')) for x in (1, 2)) + \
    cell('sky130_fd_sc_hd__conb_1', pin('HI', 'output', '1') + pin('LO', 'output', '0')) + cell('half_tie_1', pin('HI', 'output', '1') + pin('Z', 'output')) + \
    cell('LOGIC0_X1', pin('Z', 'output', '0')) + cell('LOGIC1_X1', pin('Z', 'output', '1')) + cell('FILL_X1', '') + cell('ANTENNA_X1', pin('A', 'input')) + \
    '  cell (csram_1) {\n    pin (W0_CLK) { direction : input; }\n    bus (W0_EN) { direction : input; timing () { } }\n    bus (W0_D) { direction : input; }\n    bus (R0_Q) { direction : output; }\n  }\n}\n'

BEFORE = r'''module top (clk, a, b, c, e, o, p, k);
  input clk, a, b, c, e; output [3:0] o; wire [3:0] o; output [1:0] p, k; wire [1:0] k; wire [2:0] s; wire g, n, z;
  assign k = 2'h2;
  \sub$x  \u.s  ( .clk(g), .i({ b, a }), .half(c), .q(s), .same(o[3]) );
  NAND2_X1 _1_ ( .A1(s[0]), .A2(s[1]), .ZN(n) );
  AOI21_X1 _2_ ( .A(n), .B1(s[2]), .B2(c), .ZN(o[0]) );
  CLKGATE_X1 _3_ ( .CK(clk), .E(e), .GCK(g) );
  CLKGATE_X1 _6_ ( .CK(clk), .E(e), .GCK(h) );
  DFF_X1 _7_ ( .CK(h), .D(n) );
  DFF_X1 _4_ ( .CK(g), .D(n), .Q(o[1]), .QN(o[2]) );
  csram_1 _5_ ( .W0_CLK(clk), .W0_EN({ e, 1'h0 }), .W0_D({ n, 1'hx }), .R0_Q(p) );
endmodule
module \sub$x (clk, i, half, q, same);
  input clk; input [1:0] i; input half; output [2:0] q; wire [2:0] q; output same; wire w;
  assign same = half;
  assign q[2] = 1'h1;
  NOR2_X1 _1_ ( .A1(i[0]), .A2(i[1]), .ZN(w) );
  DFF_X1 _2_ ( .CK(clk), .D(w), .Q(q[0]), .QN() );
  INV_X1 _3_ ( .A(w), .ZN(q[1]) );
endmodule
'''
AFTER = r'''module top (clk, a, b, c, e, o, p, k);
 input clk; input a; input b; input c; input e; output [3:0] o; output [1:0] p; output [1:0] k;
 wire g; wire n; wire net1; wire \u.s/w ; wire [2:0] s; wire one_;
 LOGIC1_X1 t1 (.Z(one_)); LOGIC1_X1 t2 (.Z(k[1])); LOGIC0_X1 t3 (.Z(k[0]));
 assign o[3] = c;
 assign s[2] = one_;
 NOR2_X2 \u.s/_1_  (.A1(a), .A2(b), .ZN(\u.s/w ));
 DFF_X1 \u.s/_2_  (.D(\u.s/w ), .CK(g), .Q(s[0]));
 INV_X1 \u.s/_3_  (.A(\u.s/w ), .ZN(s[1]));
 NAND2_X1 _1_ (.A1(s[0]), .A2(s[1]), .ZN(n));
 BUF_X2 b1 (.A(n), .Z(net1));
 AOI21_X1 _2_ (.A(net1), .B1(s[2]), .B2(c), .ZN(o[0]));
 CLKGATE_X1 _3_ (.CK(clk), .E(e), .GCK(g));
 CLKGATE_X1 _6_ (.CK(clk), .E(e), .GCK(h));
 DFF_X1 _7_ (.D(net1), .CK(h));
 DFF_X2 _4_ (.D(net1), .CK(g), .Q(o[1]), .QN(o[2]));
 csram_1 _5_ (.W0_CLK(clk), .W0_EN({e, one_0}), .W0_D({net1, float}), .R0_Q({p[1], p[0]}));
 LOGIC0_X1 t4 (.Z(one_0));
 FILL_X1 f1 (); ANTENNA_X1 f2 (.A(net1));
endmodule
'''
AOI, FF, SFF = ' AOI21_X1 _2_ (.A(net1), .B1(s[2]), .B2(c), .ZN(o[0]));', ' DFF_X2 _4_ (.D(net1), .CK(g)', r' DFF_X1 \u.s/_2_  (.D(\u.s/w ), .CK(g), .Q(s[0]));'
TOP, SUB = 'top', 'sub$x'
CASES = [        # what, [(from, to)], the modules that must be DIFFERENT, a word that the reason must have
    ('sizes, a buffer, tie cells, fill', [], [], ''),
    ('two inputs of a NAND exchanged', [('.A1(s[0]), .A2(s[1])', '.A1(s[1]), .A2(s[0])')], [], ''),
    ('B1 and B2 exchanged', [('.B1(s[2]), .B2(c)', '.B1(c), .B2(s[2])')], [], ''),
    ('A and B1 exchanged', [('.A(net1), .B1(s[2])', '.A(s[2]), .B1(net1)')], [TOP], 'another driver'),
    ('another net at one input', [('.A1(s[0])', '.A1(c)')], [TOP], 'another driver'),
    ('a cell that is missing', [(r' INV_X1 \u.s/_3_  (.A(\u.s/w ), .ZN(s[1]));', '')], [SUB, TOP], 'gone'),
    ('a cell without a reader that is missing', [(', .QN(o[2])', ''), (FF + ', .Q(o[1]));', ' assign o[1] = c; assign o[2] = c;')], [TOP], 'gone'),
    ('another function', [('NAND2_X1 _1_', 'NOR2_X1 _1_')], [TOP], 'another cell'),
    ('another function with the same pins: AND behind an inverter', [('NAND2_X1 _1_ (.A1(s[0]), .A2(s[1]), .ZN(n))', 'NAND2_X1 _1_ (.A1(s[0]), .A2(s[1]), .ZN(m)); INV_X1 i9 (.A(m), .ZN(n))')], [TOP], 'another driver'),
    ('a bus bit without a driver, the driver on a new net named like it (K60-297)', [(' assign s[2] = one_;', ' wire \\s[2] ;\n assign \\s[2]  = one_;')], [TOP], 'nothing drives'),
    ('an output of the top without a driver', [(' assign o[3] = c;', '')], [TOP], 'nothing drives'),
    ('a constant that nothing drives', [(' LOGIC1_X1 t1 (.Z(one_));', '')], [TOP], 'nothing drives'),
    ('the wrong constant', [('LOGIC1_X1 t1', 'LOGIC0_X1 t1')], [TOP], 'another driver'),
    ('the wrong constant at an output of the top', [('LOGIC0_X1 t3', 'LOGIC1_X1 t3')], [TOP], 'another driver'),
    ('a clock behind its gate', [(FF, FF.replace('(g)', '(clk)'))], [TOP], 'another driver'),
    ('Q and QN exchanged', [('.Q(o[1]), .QN(o[2])', '.Q(o[2]), .QN(o[1])')], [TOP], 'another driver'),
    ('two drivers on a net', [(' BUF_X2 b1', ' BUF_X2 b0 (.A(c), .Z(net1));\n BUF_X2 b1')], [TOP], 'two drivers'),
    ('an open data pin of a memory that is written', [('.W0_EN({e, one_0})', '.W0_EN({e, e})')], [TOP], 'open in both'),
    ('two buffers in a ring', [(' BUF_X2 b1 (.A(n), .Z(net1));', ' BUF_X2 b1 (.A(net2), .Z(net1)); BUF_X2 b2 (.A(net1), .Z(net2));')], [TOP], 'nothing drives'),
    ('a clock gate copied', [(FF, ' CLKGATE_X2 clone_7__3_ (.CK(clk), .E(e), .GCK(g2));\n' + FF.replace('(g)', '(g2)'))], [], ''),
    ('a copy of one of two equal clock gates', [(' DFF_X1 _7_ (.D(net1), .CK(h));', ' CLKGATE_X1 clone_1__6_ (.CK(clk), .E(e), .GCK(h2));\n DFF_X1 _7_ (.D(net1), .CK(h2));')], [], ''),
    ('a copied clock gate with another enable', [(FF, ' CLKGATE_X2 clone_7__3_ (.CK(clk), .E(c), .GCK(g2));\n' + FF.replace('(g)', '(g2)'))], [TOP], 'another driver'),
    ('a copied gate of a block', [(SFF, ' NOR2_X1 \\u.s/clone_1__1_  (.A1(b), .A2(a), .ZN(w2));\n' + SFF.replace('\\u.s/w ', 'w2'))], [], ''),
    ('two gates in a row copied under names that say nothing', [(AOI, ' NAND2_X1 c5 (.A1(s[1]), .A2(s[0]), .ZN(x1));\n BUF_X1 c6 (.A(x1), .Z(x2));\n INV_X1 c7 (.A(\\u.s/w ), .ZN(x3));\n NAND2_X1 c8 (.A1(s[0]), .A2(x3), .ZN(x4));\n' + AOI.replace('net1', 'x2')), (FF, FF.replace('net1', 'x4'))], [], ''),
    ('a copy with one other driver', [(AOI, ' NAND2_X1 clone_2__1_ (.A1(s[0]), .A2(c), .ZN(x1));\n' + AOI.replace('net1', 'x1'))], [TOP], 'another driver'),
    ('a copy of an AOI with A and B1 exchanged', [(AOI, AOI + '\n AOI21_X1 c5 (.A(s[2]), .B1(net1), .B2(c), .ZN(x1));'), (' assign o[3] = c;', ' assign o[3] = x1;')], [TOP], 'another driver'),
    ('a flip-flop copied', [(AOI, r' DFF_X1 \u.s/clone_1__2_  (.D(\u.s/w ), .CK(g), .Q(s9));' + '\n' + AOI), ('.A1(s[0])', '.A1(s9)')], [TOP], 'another driver'),
    ('an inverter that nothing reads, as the clock tree has them', [(AOI, ' INV_X2 clkload0 (.A(g), .ZN());\n' + AOI)], [], ''),
]


# one cell before and after, for the rules that hang on a library's names: what, the cell before, the cell after, the word of the reason or '' for EQUAL
SG, GF, CONB = 'sg13g2_', 'gf180mcu_fd_sc_mcu9t5v0__', 'sky130_fd_sc_hd__conb_1'
IHP, GFF = '{} f (.D(a), .CLK(clk), .RESET_B(b), .Q(o));', GF + '{} f (.D(a), .CLK(clk), .RN(b), .Q(o));'
NOR = '{} f (.D(a), .CLK(clk), .Q(o));'
SINGLE = [
    ('ihp: a flip-flop of another size', IHP.format(SG + 'dfrbpq_1'), IHP.format(SG + 'dfrbpq_2'), ''),
    ('ihp: of another size, and set where it was reset, with the same pins', IHP.format(SG + 'dfrbpq_1'), IHP.format(SG + 'dfsbpq_2'), 'another cell'),
    ('ihp: of another size, and with an inverted output as well', IHP.format(SG + 'dfrbpq_1'), IHP.format(SG + 'dfrbp_2'), 'another cell'),
    ('ihp: of another size, the inverted output read', IHP.format(SG + 'dfrbp_1'), IHP.format(SG + 'dfrbp_2').replace('.Q(', '.Q_N('), 'another driver'),
    ('ihp: of another size, and without the reset', IHP.format(SG + 'dfrbpq_1'), NOR.format(SG + 'dfnq_2'), 'another cell'),
    ('ihp: of another size, the reset on another net', IHP.format(SG + 'dfrbpq_1'), IHP.format(SG + 'dfrbpq_2').replace('(b)', '(a)'), 'another driver'),
    ('ihp: the same name but for the size, and an inverted output behind the same pin', NOR.format(SG + 'odd_1'), NOR.format(SG + 'odd_2'), 'another cell'),
    ('gf180: a flip-flop of another size', GFF.format('dffrnq_1'), GFF.format('dffrnq_2'), ''),
    ('gf180: of another size, and set where it was reset', GFF.format('dffrnq_1'), GFF.format('dffsnq_2').replace('.RN', '.SETN'), 'another cell'),
    ('gf180: of another size, D and the reset exchanged', GFF.format('dffrnq_1'), GFF.format('dffrnq_2').replace('(a)', '(x)').replace('(b)', '(a)').replace('(x)', '(b)'), 'another driver'),
    ('sky130: constant 0 from the tie cell with two outputs', "INV_X1 g (.A(1'h0), .ZN(o));", CONB + ' t (.LO(x)); INV_X1 g (.A(x), .ZN(o));', ''),
    ('sky130: constant 1 from it', "INV_X1 g (.A(1'h1), .ZN(o));", CONB + ' t (.HI(x)); INV_X1 g (.A(x), .ZN(o));', ''),
    ('sky130: both outputs, each for its constant', "AOI21_X1 g (.A(a), .B1(1'h1), .B2(1'h0), .ZN(o));", CONB + ' t (.HI(x), .LO(y)); AOI21_X1 g (.A(a), .B1(x), .B2(y), .ZN(o));', ''),
    ('sky130: 1 where 0 was', "INV_X1 g (.A(1'h0), .ZN(o));", CONB + ' t (.HI(x)); INV_X1 g (.A(x), .ZN(o));', 'another driver'),
    ('sky130: 0 where 1 was', "INV_X1 g (.A(1'h1), .ZN(o));", CONB + ' t (.LO(x)); INV_X1 g (.A(x), .ZN(o));', 'another driver'),
    ('sky130: the two outputs exchanged', "AOI21_X1 g (.A(1'h1), .B1(1'h0), .B2(a), .ZN(o));", CONB + ' t (.HI(x), .LO(y)); AOI21_X1 g (.A(y), .B1(x), .B2(a), .ZN(o));', 'another driver'),
    ('a cell without inputs of which one output has no function is no tie cell', "INV_X1 g (.A(1'h1), .ZN(o));", 'half_tie_1 t (.HI(x)); INV_X1 g (.A(x), .ZN(o));', 'another driver'),
]


def sizes(libs):
    '''cells with a state that net_same takes for sizes of one another: do the library's own words on their state agree? [(a, b, what differs)], groups, cells'''
    def groups(text):        # cell -> its statements about state and about pins' functions, without numbers of timing and power
        for m in re.finditer(r'^\s*cell\s*\(\s*"?([^")\s]+)"?\s*\)\s*\{', text, re.M):
            k = m.end(); depth = 1
            while depth: c = re.compile(r'[{}]').search(text, k); k = c.end(); depth += 1 if c[0] == '{' else -1
            yield m[1], text[m.end():k]
    def words(body):
        w = []
        for m in re.finditer(r'\b(ff|latch|ff_bank|latch_bank|statetable)\s*\(([^)]*)\)\s*\{([^}]*)\}', body): w.append((m[1], re.sub(r'[\s"]', '', m[2]), tuple(sorted(re.sub(r'[\s"\\]', '', x) for x in m[3].split(';') if x.strip()))))
        for m in re.finditer(r'\bpin\s*\(\s*"?([^")\s]+)"?\s*\)\s*\{', body):
            k = m.end(); depth = 1; own = ''
            while depth:
                c = re.compile(r'[{}]').search(body, k)
                if depth == 1: own += body[k:c.start()] + ';'
                k = c.end(); depth += 1 if c[0] == '{' else -1
            w.append((m[1], tuple(sorted((x[1], re.sub(r'[\s"]', '', x[2])) for x in re.finditer(r'\b(direction|function|three_state|state_function|clock)\s*:\s*([^;]+);', own)))))
        return sorted(w, key=str)
    seen, bad, n = {}, [], 0
    for f in libs:
        for c, body in groups((gzip.open if f.endswith('.gz') else open)(f, 'rt').read()):
            if not re.search(r'\b(ff|latch|ff_bank|latch_bank|statetable)\s*\(', body): continue
            n += 1; z = re.sub(r'_X\d+$', '', c); z = re.sub(r'x[\dp]+(_ASAP7.*)$', r'\1', z); z = re.sub(r'_[\dp]+$', '', z) if re.match(r'sky130_f|sg13g2_|gf180mcu_', c) else z
            w = words(body)
            if z in seen and seen[z][1] != w: bad.append((seen[z][0], c, str([x for x in w if x not in seen[z][1]])[:200]))
            seen.setdefault(z, (c, w))
    return bad, len(seen), n


def test(real):
    b = program(); bad = 0
    def say(ok, what, got):
        nonlocal bad
        bad += not ok; print(f'{"ok  " if ok else "BAD "} {what}: {got}', flush=True)
    with tempfile.TemporaryDirectory() as d:
        def run(top, x, y, libs):
            r = subprocess.run([b, top, x, y, f'{d}/o.tsv', *libs], capture_output=True, text=True); t = [l.rstrip('\n').split('\t') for l in open(f'{d}/o.tsv')] if r.returncode < 2 else []
            os.path.exists(f'{d}/o.tsv') and os.remove(f'{d}/o.tsv'); return r, t
        open(f'{d}/l.lib', 'w').write(LIB); open(f'{d}/a.v', 'w').write(BEFORE)
        for what, subs, want, why in CASES:
            v = AFTER
            for x, y in subs:
                assert v.count(x) == 1, (what, x); v = v.replace(x, y)
            open(f'{d}/b.v', 'w').write(v); r, t = run('top', f'{d}/a.v', f'{d}/b.v', [f'{d}/l.lib']); got = [x[0] for x in t if x[1] != 'EQUAL']
            say(len(t) == 2 and set(want) == set(got) and r.returncode == bool(want) and (not want or any(why in x[3] for x in t)), what, 'DIFFERENT in ' + ', '.join(got) + ': ' + ' '.join(x[3] for x in t)[:150] if got else 'EQUAL' if t else r.stderr.strip())
        open(f'{d}/b.v', 'w').write(AFTER[:-40]); r, t = run('top', f'{d}/a.v', f'{d}/b.v', [f'{d}/l.lib']); say(r.returncode == 2, 'a file that ends too early', r.stderr.strip())
        for what, x, y, why in SINGLE:
            for n, s in (('a', x), ('b', y)): open(f'{d}/{n}.v', 'w').write(f'module top (clk, a, b, o); input clk, a, b; output o; {s} endmodule\n')
            r, t = run('top', f'{d}/a.v', f'{d}/b.v', [f'{d}/l.lib'])
            say(len(t) == 1 and (t[0][1] == 'EQUAL' and r.returncode == 0 if not why else t[0][1] == 'DIFFERENT' and r.returncode == 1 and why in t[0][3]), what, ' '.join(t[0][1:2] + t[0][3:])[:150] if t else r.stderr.strip())
        bad_, g, n = sizes([f'{d}/l.lib']); say([x[:2] for x in bad_] == [('sg13g2_odd_1', 'sg13g2_odd_2')], 'two sizes with another function in the library: found by the check of libraries', bad_)
        for x in [x for x in real if '=' not in x]:          # liberty files: what the size rule takes for one cell
            bad_, g, n = sizes([x]); say(not bad_ and n > 0, f'{os.path.basename(x)}: {n} cells with a state, {g} without their sizes', bad_[:3] or 'the same state and functions in each size')
        for x in [x for x in real if '=' in x]:
            f, n = x.rsplit('=', 1); f = os.path.abspath(f); r, t = run('dec_host', f'{f}/netlist.v', f'{f}/netlist_rd.v', sorted(f'{f}/lib/{l}' for l in os.listdir(f'{f}/lib') if l.endswith('.lib')) + [f'{f}/macros.lib'])
            k = sum(l.startswith('nothing drives') and 'never written' not in l for l in r.stdout.split('\n')); say(k == int(n) and r.returncode == (k > 0), f'{os.path.basename(f)}: {n} nets without a driver', f'{k}; ' + r.stdout.strip().split('\n')[-1])
    print(f'net_same test: {bad} bad'); return bad != 0


if __name__ == '__main__':
    if len(sys.argv) > 6 and sys.argv[1] == 'check': sys.exit(subprocess.run([program(), *sys.argv[2:]]).returncode)
    if len(sys.argv) > 1 and sys.argv[1] == 'test': sys.exit(test(sys.argv[2:]))
    print(__doc__); sys.exit(2)
