#!/usr/bin/env python3
"""Test of tools/chip_lay_same.py's copies of clock gates: chip_lay_same_check.py <cells.lib> <work dir>. Needs yosys and ABC. A small netlist with two gates; after it, one of
them copied: rightly, and in the ways that must fail."""
import os, subprocess, sys
lib, w = sys.argv[1:3]; os.makedirs(w, exist_ok=True); tool = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'chip_lay_same.py')

def netlist(gates, clocks, extra=''):
    g = ''.join(f' CLKGATE_X{x} {n} (.CK({c}), .E({e}), .GCK({o}));\n' for n, x, c, e, o in gates)
    f = ''.join(f' DFF_X1 r{i} (.D(d[{i}]), .CK({c}), .Q(q[{i}]));\n' for i, c in enumerate(clocks))
    return f'module t (clk, a, b, d, q);\n input clk, a, b; input [3:0] d; output [3:0] q; wire e1, e2, k1, k2, k3, k4, cb, n1;\n AND2_X1 u1 (.A1(a), .A2(b), .ZN(e1));\n OR2_X1 u2 (.A1(a), .A2(b), .ZN(e2));\n{extra}{g}{f}endmodule\n'

G = [('_g1_', 1, 'clk', 'e1', 'k1'), ('_g2_', 1, 'clk', 'e2', 'k2')]; before = netlist(G, ['k1', 'k1', 'k1', 'k2']); after = ['k1', 'k3', 'k3', 'k2']
# the copy has its enable from a gate of its own, of another form, and its clock through a buffer: the same functions
own = ' NAND2_X1 u3 (.A1(b), .A2(a), .ZN(n1));\n INV_X1 u4 (.A(n1), .ZN(e3));\n CLKBUF_X1 u5 (.A(clk), .Z(cb));\n'
copy = lambda name='clone_1__g1_', c='clk', e='e1', o='k3': G + [(name, 2, c, e, o)]
cases = [('copy', netlist(copy(c='cb', e='e3'), after, own.replace(' NAND2', ' wire e3;\n NAND2', 1)), True),
         ('copy of a copy', netlist(copy() + [('clone_2_clone_1__g1_', 1, 'clk', 'e1', 'k4')], ['k1', 'k3', 'k4', 'k2']), True),
         ('original left without flip-flops (yosys drops it: refused, not judged)', netlist(copy(), ['k3', 'k3', 'k3', 'k2']), False),
         ('another enable', netlist(copy(e='e2'), after), False),
         ('another clock', netlist(copy(c='k2'), after), False),
         ('copy of the other gate by name', netlist(copy(name='clone_1__g2_'), after), False),
         ('no such original', netlist(copy(name='clone_1__g9_'), after), False),
         ('a flip-flop behind the wrong gate', netlist(copy(), ['k1', 'k3', 'k2', 'k2']), False)]
open(f'{w}/a.v', 'w').write(before); bad = 0
for name, after_v, want in cases:
    open(f'{w}/b.v', 'w').write(after_v)
    r = subprocess.run([sys.executable, tool, f'{w}/a.v', f'{w}/b.v', 't', lib, f'{w}/run'], capture_output=True, text=True); last = (r.stdout.strip().split('\n') or [''])[-1]
    ok = (r.returncode == 0) == want and ('SAME LOGIC' == last) == want and (want or 'DIFFERENT' in r.stdout or 'NOT SHOWN' in r.stdout); bad += not ok
    print(f"{'ok  ' if ok else 'BAD '} {name}: {last[:110]}{r.stderr[-200:] if not ok else ''}")
sys.exit(bad > 0)
