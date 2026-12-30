#!/usr/bin/env python3
"""Small test of chip_lay_nets.py: a register, a gate, a renamed net, a buffer, a memory and back; every long net must land in the right group, short ones must be left out"""
import os
import subprocess
import sys
import tempfile

V = r'''module t (clk, d, z);
 input clk;
 input d;
 output z;
 DFF_X1 \tm_waddr[0]$_DFF_P_  (.D(d), .CK(clk), .Q(\tm_waddr[0] ), .QN(u0));
 DFF_X1 \wr_lo_r[3][1]$_DFF_P_  (.D(n5), .CK(clk), .Q(\wr_lo_r[3] [1]), .QN(u1));
 NAND2_X1 g1 (.A1(\tm_waddr[0] ), .A2(\wr_lo_r[3] [1]), .ZN(n1));
 BUF_X4 place7 (.A(n1), .Z(net7));
 csram_0 \g_bank[0].mem  (.R0_CLK(clk), .W0_CLK(clk), .R0_A({n9,
    n9}), .R0_Q({\q [1],
    \q [0]}), .W0_D({net7,
    net7}), .W0_EN({n9, n9}));
 INV_X1 g2 (.A(\q [1]), .ZN(z));
 INV_X1 g3 (.A(\q [0]), .ZN(n5));
endmodule
'''
N = 'n1\t150\t100\nnet7\t10\t400\nq[1]\t300\t0\nq[0]\t0\t250\nn5\t20\t20\nclk\t200\t200\n'
WANT = {('tm_waddr + wr_lo_r', 'g_bank write'): (2, 0.0), ('g_bank read', 'port z'): (1, 0.0), ('g_bank read', 'wr_lo_r'): (1, 0.0), ('clock', ''): (1, 0.0)}
w = tempfile.mkdtemp(); W = lambda n, t: open(os.path.join(w, n), 'w').write(t)
W('n.v', V); W('n.tsv', N); W('m.tsv', 'kind\tmacro\tx\tname\nSRAM\tcsram_0\tx\tg_bank[0].mem\n')
r = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), 'chip_lay_nets.py'), w + '/n.v', w + '/n.tsv', '--mems', w + '/m.tsv'], capture_output=True, text=True)
got = {tuple(s.strip() for s in l.split('|', 1)[1].split('->')): int(l.split(' m ')[1].split()[0]) for l in r.stdout.split('in detail:')[-1].splitlines() if '|' in l}
ok = got == {k: v[0] for k, v in WANT.items()} and 'nets over 200 um: 5,' in r.stdout
print('ok  ' if ok else 'FAIL', got, r.stderr[-300:]); sys.exit(not ok)
