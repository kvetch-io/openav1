#!/usr/bin/env python3
"""chip_power.py: a block's power from the activity of a decoder simulation, and which of its registers are clocked for nothing
(K60-273; docs/chip-power.md says how far to trust it)

  chip_power.py build <block> <synth dir> <work dir>     two Verilator models: the registers' census (the RTL through yosys, every
                                                         flip-flop word replaced by a counting one) and the gates (the netlist
                                                         netlist_rd.v of bin/chip_synth.sh, of the same commit)
  chip_power.py census <block> <work dir> <rle> <tag> [--from N --clocks N]       -> <work>/census_<tag>.tsv, .txt
  chip_power.py gates <block> <work dir> <rle> <tag> [--from N --clocks N] [--only busy|idle] [--freeze N]   -> <work>/<tag>.saif
  chip_power.py function <block> <synth dir> <work dir> <rle> [--against <synth dir>]    the netlist's outputs in every clock, clock gates included
  chip_power.py power <block> <synth dir> <work dir> <tag> [--mhz 330]      -> <work>/power_<tag>.txt (OpenSTA)

<rle>: a recording of tools/chip_power_rec.py, .zst or plain. Both models check every output of every clock against it.
--only idle: the clocks in which the block has had nothing to do for 16 clocks (IDLE below); --only busy: the others. --freeze N: after
the window the inputs are held for N clocks and only those are counted: the block with a clock and nothing else."""
import argparse
import collections
import json
import os
import re
import subprocess
import sys
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, 'tools'))
from chip_power_rec import BLOCKS, ports     # noqa: E402

TC = os.path.expanduser('~/toolchains/tc-chip/oss-cad-suite/bin')
VER = os.path.join(ROOT, 'toolchain', 'oss-cad-suite', 'bin', 'verilator')
# Yosys' shift by a signed number as Verilog has it (as in tools/fault_run.py): its own text for these is an index outside the vector
SHIFT = "".join(f"""module \\{c} (A, B, Y);
  parameter A_SIGNED = 0; parameter B_SIGNED = 0; parameter A_WIDTH = 1; parameter B_WIDTH = 1; parameter Y_WIDTH = 1;
  localparam W = A_WIDTH > Y_WIDTH ? A_WIDTH : Y_WIDTH;
  input [A_WIDTH-1:0] A; input [B_WIDTH-1:0] B; output [Y_WIDTH-1:0] Y;
  wire _TECHMAP_FAIL_ = A_SIGNED;
  wire [W-1:0] a = A; wire [B_WIDTH-1:0] n = -B;
  generate if (B_SIGNED) begin wire [W-1:0] y = B[B_WIDTH-1] ? a << n : a >> B; assign Y = y; end
  else begin wire [W-1:0] y = a >> B; assign Y = y; end endgenerate
endmodule
""" for c in ("$shift", "$shiftx"))
# Nangate45 DFF_X1, typical, 0.05 ns clock slew: the energy of one clock with D = Q (rise + fall, the mean of the two states: 7.36, 7.32),
# and of one in which D differs (7.8: the falling edge, the rising one is in the output's arc); the clock pin's load, 0.95 fF at 1.1 V.
# By hand from the library, because OpenSTA takes D, Q and QN for independent and reads a changing register too low (docs/chip-power.md)
E_KEEP, E_CHANGE, E_PIN = 7.34, 7.8, 1.15     # fJ
# a clock gate (CLKGATE_X1, same table, its clock pin's load in it): one clock with the enable off, one with it on; one for GATE_BITS flip-flops
E_GATE_OFF, E_GATE_ON, GATE_BITS = 7.5, 11.2, 32
# signals whose duty the census counts: what a missing enable would be made of (names of the RTL, in the block)
PROBES = {
    'msac': ['resp_valid', 'resp_valid && s1_upd', 'in_valid && in_ready'],
    'itx2d': ['busy', 'wr_all || wr_one', 'wr_one', 'rd_v', 'ld_v && netp', 'ld_v && !netp', 'st_v && !netp'],
    'ipred': ['busy', 'fq_v', 's_valid || fe_v', 'edge_we4_q', 'edge_we_q', 'aw_v_r'],
    'cdef_stream': ['pst == 2', 'ctx_we', 'dir_go', '\\g_dir.u_dir.v3 ', '\\u_row.vB ', '\\u_row.vC ', '\\u_row.vD '],
    'mc_filt': ['h0_v', 'h1_v && h1_em', 'h2_v', 'v0_v', 'v1_v && v1_c', 'v2_v', 'v0_v && v_mode >= 2', 'v2_v && x_mode >= 2', 'start', 'v_take || v_cont',
                *[f'h2_v && h2_gv[{i}]' for i in range(4)], *[f'v2_v && v2_gv[{i}]' for i in range(4)]],
}
# nothing to do, in terms of the block's ports
IDLE = {
    'msac': '!init && !swap && !(in_valid && in_ready) && !req_valid && !resp_valid && !resp_wb_valid',
    'mc_filt': '!patch_we && !start && !busy && !v_active && !out_valid && !out_valid_b && !done',
    'itx2d': '!coef_clr && !coef_we && !start && !busy && !done && res_be16 == 0',
    'ipred': '!edge_we && !edge_we4 && !start && !busy && !done && !out_valid',
    'cdef_stream': '!band_start && !busy && !in_valid && !out_valid && !dw_we',
}

MAIN = r'''
#include "Vpow_top.h"
#include "verilated.h"
#if VM_TRACE
#include "verilated_saif_c.h"
#endif
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <iostream>
#include <vector>
// stdin: "<inputs hex> <outputs hex> <n>". Arguments: from clocks only(0 all, 1 busy, 2 idle) freeze maxerr saif
static void hex2w(const std::string& s, uint32_t* w, int n) {
    memset(w, 0, 4 * n); int b = 0;
    for (int i = (int)s.size() - 1; i >= 0; i--, b += 4) { int c = s[i]; c = c <= '9' ? c - '0' : (c | 32) - 'a' + 10; if (b / 32 < n) w[b / 32] |= (uint32_t)c << (b % 32); }
}
int main(int argc, char** argv) {
    long from = atol(argv[1]), clocks = atol(argv[2]); int only = atoi(argv[3]); long freeze = atol(argv[4]); int maxerr = atoi(argv[5]);
    VerilatedContext* ctx = new VerilatedContext; ctx->commandArgs(argc, argv);
#if VM_TRACE
    ctx->traceEverOn(true);
#endif
    Vpow_top* t = new Vpow_top(ctx);
#if VM_TRACE
    VerilatedSaifC* tf = new VerilatedSaifC; t->trace(tf, 99); bool open = false;
#endif
    const int WI = (NI + 31) / 32, WO = (NO + 31) / 32; std::vector<uint32_t> v(WI), q(WO);
    std::string a, b; long n, k = 0, errs = 0, cmp = 0, cnt = 0, quiet = 0, nidle = 0, segs = 0, last = -1; std::vector<uint32_t> dm(WO); uint64_t T = 0; bool was = false;
    // before the first clock: the first vector on the inputs, clock low
    t->clk = 0; t->cnt_on = 0; t->idle16 = 0; bool first = true, stop = false;
    auto cycle = [&](bool on, bool check) {
        // the clock is low and the inputs are this clock's: what the registers will see at the edge
        t->clk = 0; t->eval();
        if (check) { cmp++; bool bad = false; for (int i = 0; i < WO; i++) { bad |= t->q[i] != q[i]; dm[i] |= t->q[i] ^ q[i]; } if (bad) last = k; if (bad && errs++ < maxerr) { printf("MISMATCH clock %ld: got ", k); for (int i = WO - 1; i >= 0; i--) printf("%08x", t->q[i]); printf(" exp "); for (int i = WO - 1; i >= 0; i--) printf("%08x", q[i]); printf("\n"); } }
        quiet = t->idle ? quiet + 1 : 0; bool id = quiet > 16;
        bool c = on && (only == 0 || (only == 2) == id);
        t->idle16 = id; t->cnt_on = c;
        if (c) { cnt++; nidle += id; if (!was) segs++; }
        was = c;
#if VM_TRACE
        // a dump with the clock low (inputs and logic settled), one after the edge (registers and logic behind them)
        if (c) { if (!open) { tf->open(argv[6]); open = true; } tf->dump(T); T += 1515; }
#endif
        t->clk = 1; t->eval();
#if VM_TRACE
        if (c) { tf->dump(T); T += 1515; }
#endif
    };
    while (!stop && (std::cin >> a >> b >> n)) {
        hex2w(a, v.data(), WI); hex2w(b, q.data(), WO);
        for (int i = 0; i < WI; i++) t->v[i] = v[i];
        for (long i = 0; i < n; i++) {
            if (k >= from + clocks) { stop = true; break; }
            cycle(freeze == 0 && k >= from, k > 2);
            k++;
        }
    }
    for (long i = 0; i < freeze; i++) cycle(i >= 64, false);
#if VM_TRACE
    if (open) { tf->dump(T); tf->close(); }
#endif
    t->final();
    printf("REPLAY: %ld clocks, %ld compared, %ld mismatches -> %s; counted %ld clocks in %ld pieces, %ld of them idle\n", k, cmp, errs, errs == 0 && cmp ? "PASS" : "FAIL", cnt, segs, nidle);
    if (errs) { printf("DIFFER until clock %ld bits ", last); for (int i = WO - 1; i >= 0; i--) printf("%08x", dm[i]); printf("\n"); }
    return errs != 0;
}
'''

# the counting flip-flops: yosys's word-level cells with their own semantics, one line each in census.raw at the end:
# id, then for the busy and the idle clocks each: clocks with the enable on, clocks in which the word changed, bits changed
FF_HEAD = '''    initial Q = '0;
    always @(posedge CLK) if (pow_top.cnt_on) begin
        if (pow_top.idle16) begin en_i <= en_i + 64'(e); if (d != Q) begin ch_i <= ch_i + 1; tg_i <= tg_i + 64'($countones(d ^ Q)); end end
        else begin en_b <= en_b + 64'(e); if (d != Q) begin ch_b <= ch_b + 1; tg_b <= tg_b + 64'($countones(d ^ Q)); end end
    end
    always @(posedge CLK) Q <= d;
    final $fdisplay(pow_top.fd, "%0d %0d %0d %0d %0d %0d %0d", ID, en_b, ch_b, tg_b, en_i, ch_i, tg_i);
endmodule
'''
FFS = f'''
module pow_dff #(parameter ID = 0, WIDTH = 1, CLK_POLARITY = 1) (input CLK, input [WIDTH-1:0] D, output logic [WIDTH-1:0] Q);
    assign d = D; assign e = 1'b1;
{FF_HEAD}
module pow_dffe #(parameter ID = 0, WIDTH = 1, CLK_POLARITY = 1, EN_POLARITY = 1) (input CLK, EN, input [WIDTH-1:0] D, output logic [WIDTH-1:0] Q);
    assign e = EN == EN_POLARITY[0]; assign d = e ? D : Q;
{FF_HEAD}
module pow_sdff #(parameter ID = 0, WIDTH = 1, CLK_POLARITY = 1, SRST_POLARITY = 1, parameter [WIDTH-1:0] SRST_VALUE = 0) (input CLK, SRST, input [WIDTH-1:0] D, output logic [WIDTH-1:0] Q);
    assign d = SRST == SRST_POLARITY[0] ? SRST_VALUE : D; assign e = 1'b1;
{FF_HEAD}
module pow_sdffe #(parameter ID = 0, WIDTH = 1, CLK_POLARITY = 1, SRST_POLARITY = 1, EN_POLARITY = 1, parameter [WIDTH-1:0] SRST_VALUE = 0) (input CLK, SRST, EN, input [WIDTH-1:0] D, output logic [WIDTH-1:0] Q);
    wire r = SRST == SRST_POLARITY[0]; assign e = r || EN == EN_POLARITY[0]; assign d = r ? SRST_VALUE : e ? D : Q;
{FF_HEAD}
module pow_sdffce #(parameter ID = 0, WIDTH = 1, CLK_POLARITY = 1, SRST_POLARITY = 1, EN_POLARITY = 1, parameter [WIDTH-1:0] SRST_VALUE = 0) (input CLK, SRST, EN, input [WIDTH-1:0] D, output logic [WIDTH-1:0] Q);
    assign e = EN == EN_POLARITY[0]; assign d = !e ? Q : SRST == SRST_POLARITY[0] ? SRST_VALUE : D;
{FF_HEAD}
'''.replace('Q);\n    ', '''Q);
    /*verilator no_inline_module*/
    longint en_b = 0, ch_b = 0, tg_b = 0, en_i = 0, ch_i = 0, tg_i = 0; logic [WIDTH-1:0] d; logic e;
    ''')


def sh(cmd, log=None, **kw):
    p = subprocess.run(cmd, stdout=open(log, 'w') if log else None, stderr=subprocess.STDOUT if log else None, **kw)
    if p.returncode:
        sys.exit(f"chip_power: rc {p.returncode}: {' '.join(map(str, cmd))[:300]}" + (f"\n{open(log).read()[-1500:]}" if log else ''))


def mem_models(tsv, counters=True, collide=False):
    """behavioural models of the memory macros (chip_mems.cc's pins): a synchronous read gives the old content, zero at the start.
    counters: a line a port for the census, how often it was accessed (they need pow_top).
    collide: a read that meets a write at one address in one clock gives the word inverted; 'pick': as far as coll_bad() says so, and it is counted (tools/chip_collide.py)
    Nothing else is in a macro: chip_mems.cc builds write-through and resets around it (K60-288)"""
    s = ''
    for line in open(tsv).read().splitlines()[1:]:
        f = line.split('\t')
        if f[1] == '-':
            continue
        hexf = os.path.join(os.path.dirname(os.path.abspath(tsv)), f[1] + '.hex')
        if f[0] != 'SRAM' and not os.path.exists(hexf):
            sys.exit(f"chip_power: macro {f[1]} is a {f[0]}: its content is not in {hexf} ({f[5]} words of {f[4]} bits for $readmemh)")
        width, depth, pins = int(f[4]), int(f[5]), f[11].split()
        pl, body, wr, i, j, rp, wp = [], '', '', 0, 0, [], []
        for p in pins:
            m = re.fullmatch(r'(s|a|)([RW])(\d+)x(\d+)', p)
            aw, dw = int(m[3]), int(m[4]); n = dw // width      # a port n words wide: its address is a multiple of n
            if n * width != dw or n & (n - 1):
                sys.exit(f"chip_power: {f[1]}: a port of {dw} bits on a memory of {width}")
            at = lambda x: f'{{{", ".join(f"m[(32({x}) & ~32{chr(39)}d{n - 1}) + {k}]" for k in reversed(range(n)))}}}'.replace("32(", "32'(")
            if m[2] == 'R' and m[1] == 's':
                rp.append(n); pl += [f'input R{i}_CLK, R{i}_EN', f'input [{aw-1}:0] R{i}_A', f'output logic [{dw-1}:0] R{i}_Q']
                body += f"    initial R{i}_Q = '0;\n    always @(posedge R{i}_CLK) if (R{i}_EN) R{i}_Q <= {at(f'R{i}_A')};\n"; i += 1
            elif m[2] == 'R':
                pl += [f'input [{aw-1}:0] R{i}_A', f'output [{dw-1}:0] R{i}_Q']; body += f"    assign R{i}_Q = {at(f'R{i}_A')};\n"; i += 1
            else:
                wp.append(n); pl += [f'input W{j}_CLK', f'input [{dw-1}:0] W{j}_EN', f'input [{aw-1}:0] W{j}_A', f'input [{dw-1}:0] W{j}_D']
                # (whole words, all ports in one block and in order: bit writes in a loop were slow in Icarus and lost data there)
                for k in range(n):
                    aa, e, d = f"(32'(W{j}_A) & ~32'd{n - 1}) + {k}", f'W{j}_EN[{k * width} +: {width}]', f'W{j}_D[{k * width} +: {width}]'
                    wr += f"        if (|{e}) m[{aa}] = (m[{aa}] & ~{e}) | ({d} & {e});\n"
                j += 1
        if collide and f[0] == 'SRAM' and i and j:
            num = int(f[1].split('_')[1])
            for x, n in enumerate(rp):
                hit, bits = [], []
                for y, wn in enumerate(wp):     # a port n words wide starts at a multiple of n, a power of two: the wider port's block decides
                    k = max(n, wn); hit.append(f"((32'(R{x}_A) & ~32'd{k - 1}) == (32'(W{y}_A) & ~32'd{k - 1}) && |W{y}_EN)")
                    bits.append(f"({hit[-1]} && |W{y}_EN[(32'(R{x}_A) & 32'd{wn - n}) * {width} +: {n * width}])" if wn > n else hit[-1])
                old = f'if (R{x}_EN) R{x}_Q <= '; assert body.count(old) == 1; word = re.search(re.escape(old) + r'(.*);\n', body)[1]
                met = f'R{x}_Q <= ~{word};'
                if collide == 'pick':
                    met = f"begin coll_hit({num}, 32'({' || '.join(bits)})); R{x}_Q <= inv != 0 ? ~{word} : {word}; end"
                body = body.replace(f'{old}{word};\n', f"if (R{x}_EN) begin if ({' || '.join(hit)}) {met} else R{x}_Q <= {word}; end\n")
            if collide == 'pick':
                body = f'    import "DPI-C" function int coll_bad(input int id);\n    import "DPI-C" function void coll_hit(input int id, input int bits);\n    int inv; initial inv = coll_bad({num});\n' + body
        # the reads take their word first (Q <= m[..] in the same block, before the writes)
        rd = ''.join('        ' + x for x in re.findall(r'^    always @\(posedge R\d+_CLK\) (.*\n)', body, re.M)); body = re.sub(r'^    always @.*\n', '', body, flags=re.M)
        if ' assign ' in body:
            sys.exit(f'chip_power: {f[1]}: an asynchronous read')
        clk = 'W0' if j else 'R0'; body += f'    always @(posedge {clk}_CLK) begin\n{rd}{wr}    end\n'
        mon = '' if not counters else ''.join(f"    longint r{x}b = 0, r{x}i = 0; always @(posedge R{x}_CLK) if (pow_top.cnt_on && R{x}_EN) if (pow_top.idle16) r{x}i <= r{x}i + 1; else r{x}b <= r{x}b + 1;\n"
                      f"    final $fdisplay(pow_top.fd, \"M {f[1]} R{x} %0d %0d\", r{x}b, r{x}i);\n" for x in range(i) if f'R{x}_CLK' in ' '.join(pl)) + ''.join(
                      f"    longint w{x}b = 0, w{x}i = 0; always @(posedge W{x}_CLK) if (pow_top.cnt_on && |W{x}_EN) if (pow_top.idle16) w{x}i <= w{x}i + 1; else w{x}b <= w{x}b + 1;\n"
                      f"    final $fdisplay(pow_top.fd, \"M {f[1]} W{x} %0d %0d\", w{x}b, w{x}i);\n" for x in range(j))
        init = f"for (int i = 0; i < {depth}; i++) m[i] = '0" if f[0] == 'SRAM' else f'$readmemh("{hexf}", m)'
        s += f"module {f[1]} ({', '.join(pl)});\n    logic [{width-1}:0] m [0:{depth-1}];\n    initial {init};\n{body}{mon}endmodule\n"
    return s


def netlist(syn):
    """netlist_rd.v for a simulator (since K60-273 bin/chip_synth.sh gives every net in it a driver; an older one floats here)"""
    return open(f'{syn}/netlist_rd.v').read()


def top(block):
    ins, outs = ports(block)
    d = ''.join(f"    wire [{w-1}:0] {n};\n" for n, w in ins + outs)
    con = ', '.join(f'.{n}({n})' for n, _ in ins + outs)
    ni, no = sum(w for _, w in ins), sum(w for _, w in outs)
    pad = lambda n: (n + 31) // 32 * 32 if n > 64 else 96
    inner = lambda x: re.sub(r"(\\\S+ |(?<![\w'])[A-Za-z_]\w*)", r"dut.\1", x)       # (a flattened name: \\u_row.vB and a space)
    probes = ''.join(f"    longint p{i}b = 0, p{i}i = 0; always @(posedge clk) if (cnt_on && ({inner(x)})) if (idle16) p{i}i <= p{i}i + 1; else p{i}b <= p{i}b + 1;\n"
                     f'    final $fdisplay(fd, "P {i} %0d %0d", p{i}b, p{i}i);\n' for i, x in enumerate(PROBES.get(block, [])))
    return ni, no, f'''module pow_top (input clk, input cnt_on, input idle16, input [{pad(ni)-1}:0] v, output [{pad(no)-1}:0] q, output idle);
{d}    assign {{{', '.join(n for n, _ in ins)}}} = v[{ni-1}:0];
    assign q = {pad(no)}'({{{', '.join(n for n, _ in outs)}}});
    assign idle = {IDLE.get(block, chr(49) + chr(39) + 'b0')};
    int fd; initial fd = $fopen("census.raw", "w");
`ifdef CENSUS
{probes}`endif
    {block} dut (.clk(clk), {con});
endmodule
'''


def build(a):
    w = os.path.abspath(a.work); os.makedirs(w, exist_ok=True); syn = os.path.abspath(a.synth)
    ni, no, t = top(a.block)
    open(f'{w}/pow_top.sv', 'w').write(t); open(f'{w}/main.cpp', 'w').write(MAIN); open(f'{w}/mems.sv', 'w').write(mem_models(f'{syn}/mems.tsv'))
    open(f'{w}/probes.txt', 'w').write('\n'.join(PROBES.get(a.block, [])))        # (what the model was built with)
    # 1. the census: bin/chip_synth.sh's own flow as far as the memories, then the flip-flops as yosys sees them with their enables
    flow = open(f'{syn}/flow.ys').read().splitlines()
    cut = next(i for i, l in enumerate(flow) if l.startswith('chip_mems') and '-report' in l)
    head = [re.sub(r'-report \S+', f'-report {w}/mems_census.tsv', l) for l in flow[:cut + 1] if l not in ('booth', 'alumacc', 'arith_tree')]    # arithmetic stays as operators
    open(f'{w}/census.ys', 'w').write('\n'.join(head + ['opt_clean', 'flatten', 'memory_nordff', 'select -set ram t:$mem_v2 r:WR_PORTS>0 %i', 'memory_map @ram', 'opt_expr', 'opt_dff -simple-dffe', 'opt_clean', 'opt_dff', 'opt_clean -purge', f'write_json {w}/census.json']) + '\n')
    os.makedirs(f'{w}/run/d', exist_ok=True)
    if not os.path.exists(f'{w}/rtl'):
        os.symlink(f'{ROOT}/rtl', f'{w}/rtl')
    sh([f'{TC}/yosys', '-q', '-l', f'{w}/census_yosys.log', f'{w}/census.ys'], log=f'{w}/census_yosys.out', cwd=f'{w}/run/d')
    # the same memories (the numbers in the names that yosys makes up differ: each side has models of its own)
    # (the macros: how many ports yosys gives an array that stays logic hangs on the order of its cells, K60-309)
    ml = lambda t: sorted([x[0], '' if x[3][0] == '$' else x[3], *x[4:]] for x in (l.split('\t') for l in open(t).read().splitlines()) if x[0] in ('SRAM', 'ROM'))
    if ml(f'{w}/mems_census.tsv') != ml(f'{syn}/mems.tsv'):
        sys.exit('chip_power: the census and the netlist have different memories')
    open(f'{w}/mems_census.sv', 'w').write(mem_models(f'{w}/mems_census.tsv'))
    j = json.load(open(f'{w}/census.json')); m = j['modules'][a.block]
    nets = collections.defaultdict(list)
    for name, n in m['netnames'].items():
        for i, b in enumerate(n['bits']):
            nets[b].append((n.get('hide_name', 0), len(name), name, i, n['attributes'].get('src', '')))
    kinds = {'$dff': 'pow_dff', '$dffe': 'pow_dffe', '$sdff': 'pow_sdff', '$sdffe': 'pow_sdffe', '$sdffce': 'pow_sdffce'}
    ff, cells, seen = [], {}, set()
    for name, c in m['cells'].items():
        if c['type'] in kinds:
            if int(c['parameters']['CLK_POLARITY'], 2) != 1:
                sys.exit(f'chip_power: {name}: falling edge')
            q = c['connections']['Q']; best = min(nets[q[0]]); last = min(nets[q[-1]])
            nm = best[2] + (f'[{last[3]}:{best[3]}]' if last[2] == best[2] else '')
            en = c['connections'].get('EN', ['-'])[0]
            enn = '-' if en == '-' else str(en) if isinstance(en, str) else min(nets[en])[2]
            # bits that load the same net as another register's under the same enable: the synthesis keeps one (mc_filt's taps, a copy a lane)
            ctl = tuple(str(c['connections'].get(k)) for k in ('EN', 'SRST')); keys = {(b, *ctl) for b in c['connections']['D']} - seen; seen |= keys
            ff.append((len(ff), len(keys), c['type'], nm, best[4], c['attributes'].get('src', ''), enn))
            c['type'] = kinds[c['type']]; c['parameters']['ID'] = f'{ff[-1][0]:032b}'; name = f'ff{ff[-1][0]}'
        elif c['type'] in ('$adff', '$aldff', '$dlatch', '$adffe', '$dffsr'):
            sys.exit(f"chip_power: {name}: {c['type']} not handled")
        cells[name] = c
    m['cells'] = cells
    json.dump(j, open(f'{w}/census_mon.json', 'w')); open(f'{w}/shift.v', 'w').write(SHIFT)
    open(f'{w}/ff.tsv', 'w').write('\n'.join('\t'.join(map(str, x)) for x in ff) + '\n')
    sh([f'{TC}/yosys', '-q', '-p', f'read_json {w}/census_mon.json; bwmuxmap; techmap -map {w}/shift.v; opt_clean; write_verilog -noattr {w}/census.v'], log=f'{w}/census_wv.out')
    open(f'{w}/ffs.sv', 'w').write(FFS)
    print(f'{a.block}: {len(ff)} flip-flop words, {sum(x[1] for x in ff)} bits (duplicates left out); netlist has {len(re.findall(r"^ *DFF", open(f"{syn}/netlist_rd.v").read(), re.M))} DFF cells', flush=True)
    wn = ['-Wno-fatal', '-Wno-lint', '-Wno-style', '-Wno-UNOPTFLAT', '-Wno-MULTITOP', '-Wno-TIMESCALEMOD', '--no-assert-case', '--no-assert']
    com = [VER, '--cc', '--exe', '--build', '-j', '2', '-O3', '--x-assign', 'fast', '--x-initial', 'fast', '--top-module', 'pow_top', *wn,
           '-CFLAGS', f'-O1 -DNI={ni} -DNO={no}', f'{w}/main.cpp', f'{w}/pow_top.sv']
    if a.only in ('all', 'census'):
        sh(com + ['-DCENSUS', '--Mdir', f'{w}/obj_census', f'{w}/census.v', f'{w}/ffs.sv', f'{w}/mems_census.sv'], log=f'{w}/ver_census.log')
    if a.only == 'census':
        return
    # 2. the gates: the cells' functions from the liberty file
    lib = f'{syn}/lib/NangateOpenCellLibrary_typical.lib'
    used = sorted(set(re.findall(r'^\s*([A-Z][A-Z0-9]*_X\d+)\s', open(f'{syn}/netlist_rd.v').read(), re.M)))
    if any(c.startswith('CLKGATE') for c in used):
        sys.exit('chip_power: a netlist with clock gates: only `function` has a model of them')
    sh([f'{TC}/yosys', '-q', '-p', f"read_liberty -ignore_miss_func {lib}; select -set u {' '.join(used)}; delete =A:* @u %d; write_verilog -noattr {w}/cells.v"], log=f'{w}/cells.out')
    # (the cells are traced as instances: OpenSTA's read_saif knows pins, not the nets between them)
    open(f'{w}/net.v', 'w').write(netlist(syn))
    # (-O0 and no unity files: the C++ of a large block's cells is 200 MB, g++ -O1 did not end in 11 minutes)
    sh([x.replace('-O1', '-O0') for x in com] + ['--output-groups', '0', '-MAKEFLAGS', 'OPT_FAST=-O0', '--trace-saif', '--trace-underscore', '--Mdir', f'{w}/obj_gates', f'{w}/net.v', f'{w}/cells.v', f'{w}/mems.sv'], log=f'{w}/ver_gates.log')
    print(f'{a.block}: built in {w}')


def replay(a, exe, tag, extra):
    cat = ['zstdcat' if a.rle.endswith('.zst') else 'cat', a.rle]
    d = os.path.join(os.path.abspath(a.work), 'r_' + tag); os.makedirs(d, exist_ok=True)
    p = subprocess.Popen(cat, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    only = {'all': 0, 'busy': 1, 'idle': 2}[a.only]
    r = subprocess.run([exe, str(a.frm), str(a.clocks), str(only), str(a.freeze), '5', *extra], stdin=p.stdout, cwd=d, capture_output=True, text=True)
    p.kill()
    print(r.stdout[-3000:] + r.stderr[-1000:], flush=True)
    m = re.search(r'counted (\d+) clocks in (\d+) pieces, (\d+) of them idle', r.stdout)
    if not m:
        sys.exit('chip_power: the replay did not end')
    return d, r.stdout, int(m[1]), int(m[3])


def census(a):
    w = os.path.abspath(a.work); d, out, clocks, idle = replay(a, f'{w}/obj_census/Vpow_top', 'census', [])
    ff = [x.split('\t') for x in open(f'{w}/ff.tsv').read().splitlines()]
    rows = []
    mems, probed = [], []; probes = open(f'{w}/probes.txt').read().splitlines()
    mdesc = {f[1]: f for f in (l.split('\t') for l in open(f'{w}/mems_census.tsv').read().splitlines()[1:])}
    for l in open(f'{d}/census.raw'):
        if l.startswith('P '):
            _, i, b, x = l.split(); probed.append((probes[int(i)], int(b), int(x))); continue
        if l.startswith('M '):
            _, mac, port, b, i = l.split(); f = mdesc[mac]
            mems.append((f[3], f"{f[5]} x {f[4]}", port, int(b), int(i))); continue
        i, *v = map(int, l.split()); _, width, kind, name, decl, src, en = ff[i]
        if width == '0':
            continue
        rows.append([name, int(width), kind, en, decl, src, *v])
    busy = clocks - idle
    # one entry an array or register: elements of an array (memory_map: name[12]) and pieces of a word together
    g = collections.OrderedDict()
    for name, wd, kind, en, decl, src, eb, cb, tb, ei, ci, ti in rows:
        key = (re.sub(r'(\[[\d:]+\])+$', '', name), decl.split('|')[0], kind.lstrip('$'))
        x = g.setdefault(key, [0, 0, 0, 0, 0, 0, 0, 0, collections.Counter(), collections.Counter()])
        x[0] += wd; x[1] += 1; x[2] += wd * eb; x[3] += wd * cb; x[4] += tb; x[5] += wd * ei; x[6] += wd * ci; x[7] += ti; x[8][en] += wd; x[9][src.split('|')[0]] += wd
    bits = sum(r[1] for r in rows); tot = bits * clocks
    uw = lambda bitclocks: bitclocks / clocks * (E_KEEP + E_PIN) * a.mhz * 1e-3      # fJ x MHz = nW
    f = open(f'{w}/census_{a.tag}.tsv', 'w')
    print('register\tdeclared\tkind\tbits\twords\tclocked_busy\tchanged_busy\ttoggles_bit_busy\tclocked_idle\tchanged_idle\twasted_uW\tof_it_idle_uW\tenable\twritten', file=f)
    for (name, decl, kind), x in sorted(g.items(), key=lambda t: -(t[1][2] + t[1][5] - t[1][3] - t[1][6])):
        r = lambda v, n: f'{v / (x[0] * n):.4f}' if n else '-'
        print(name, os.path.basename(decl), kind, x[0], x[1], r(x[2], busy), r(x[3], busy), r(x[4], busy), r(x[5], idle), r(x[6], idle), f'{uw(x[2] + x[5] - x[3] - x[6]):.1f}', f'{uw(x[5] - x[6]):.1f}',
              x[8].most_common(1)[0][0], os.path.basename(x[9].most_common(1)[0][0]), sep='\t', file=f)
    f.close()
    s = lambda k: sum(x[k] for x in g.values())
    t = [f'{a.block} {a.tag}: {a.rle} from {a.frm}', next(l for l in out.splitlines() if l.startswith('REPLAY')),
         f'{bits} register bits, {clocks} clocks, {idle} idle ({100 * idle / clocks:.1f} %)',
         f'bit-clocks: all {tot}; with an enable in the RTL off {tot - s(2) - s(5)} ({100 * (tot - s(2) - s(5)) / tot:.1f} %), clocked {s(2) + s(5)} ({100 * (s(2) + s(5)) / tot:.1f} %)',
         f'of the clocked: word changes {100 * (s(3) + s(6)) / (s(2) + s(5)):.1f} %, word keeps its value {100 * (1 - (s(3) + s(6)) / (s(2) + s(5))):.1f} % (= {100 * (s(2) + s(5) - s(3) - s(6)) / tot:.1f} % of all bit-clocks)',
         f'bits that toggle: {100 * (s(4) + s(7)) / tot:.2f} % of all bit-clocks']
    ch = (s(4) + s(7)) * (E_CHANGE - E_KEEP) / clocks * a.mhz * 1e-3
    gate = lambda bits, on: -(-bits // GATE_BITS) * (E_GATE_OFF * (clocks - on) + E_GATE_ON * on) / clocks * a.mhz * 1e-3
    # (a) the enables the RTL has, one gate for each group of flip-flops that share one (and only where that saves)
    ga = collections.defaultdict(list)
    for r in rows:
        if r[2] not in ('$dff', '$sdff') and r[6] + r[9] < 0.99 * clocks:      # (an enable that is only '!rst' is none)
            ga[r[3], r[2], r[6] + r[9]].append(r)
    sa = ca = left = 0
    for (en, kind, on), rs in ga.items():
        n = sum(r[1] for r in rs); save = uw(n * (clocks - on)); cost = gate(n, on)
        if save > cost:
            sa += save; ca += cost
        else:
            left += save
    # (b) what a perfect enable would still save, a gate for each word
    wb = {True: 0, False: 0}
    for r in rows:
        on, chg = r[6] + r[9], r[7] + r[10]; none = r[2] in ('$dff', '$sdff') or on >= 0.99 * clocks
        wb[none] += max(uw(r[1] * (on - chg)) - (gate(r[1], chg) if none else 0), 0)
    need = uw(s(3) + s(6)) + ch
    t += [f'clock power of the registers at {a.mhz:g} MHz, table energies, uW (clock pin load in it, clock tree not): all of them clocked, as the netlist is, {uw(tot) + ch:.0f}',
          f'  (a) clock gates on the enables that the RTL has: {sa:.0f} saved less {ca:.0f} for the gates = {sa - ca:.0f} (groups too small to pay: {left:.0f})',
          f'  (b) at most, with perfect enables word by word, the gates paid: {wb[True]:.0f} in registers without an enable, {wb[False]:.0f} under enables wider than needed',
          f'  (c) the word changes: {need:.0f}',
          f'  clocked with an unchanged word while the block is idle, enables not counted as gates: {uw(tot * idle / clocks if clocks else 0) - uw(s(6)):.0f}, after (a) {uw(s(5) - s(6)):.0f}']
    t += [f'  {x}: on in {100 * b / max(busy, 1):.1f} % of the busy clocks, {100 * i / max(idle, 1):.1f} % of the idle, {100 * (b + i) / clocks:.1f} % of all' for x, b, i in probed]
    t += ['memory macros (name, words x bits, port: share of the busy clocks, of the idle clocks, in which it is accessed)'] if mems else []
    t += [f"  {n} {sz} {p}: {100 * b / max(busy, 1):.1f} % {100 * i / max(idle, 1):.1f} %" for n, sz, p, b, i in sorted(mems)]
    print('\n'.join(t)); open(f'{w}/census_{a.tag}.txt', 'w').write('\n'.join(t) + '\n')


def gates(a):
    w = os.path.abspath(a.work); saif = f'{w}/{a.tag}.saif'
    d, out, clocks, idle = replay(a, f'{w}/obj_gates/Vpow_top', a.tag, [saif])
    open(f'{w}/gates_{a.tag}.txt', 'w').write(next(l for l in out.splitlines() if l.startswith('REPLAY')) + f'\nfrom {a.frm} only {a.only} freeze {a.freeze}\n')


def lut(expr, pins):
    """a liberty function as a truth table, bit i = the value with pin k at bit k of i"""
    n = 1 << len(pins); full = (1 << n) - 1; env = {p: sum(1 << i for i in range(n) if i >> k & 1) for k, p in enumerate(pins)}
    if not re.fullmatch(r'[\w\s!&|^()]+', expr):
        sys.exit(f'chip_power: function {expr}')
    return eval(expr.replace('!', '~'), {'__builtins__': {}}, env) & full


def replay_netlist(syn, block, path, info=None, noreset=None):
    """netlist_rd.v, flat, as tools/netlist_replay.cpp reads it. A register's start value belongs to the name of its net (crc32), so that two
    netlists of the same RTL start alike. Returns the names. A gate on a whole block's clock (rtl/clk_gate.sv) is one more condition on every
    register, gate and memory port behind it. info: a dict that gets the registers' names and nets in the file's order, which are behind such a gate, the gates' enables and the inputs' nets.
    noreset: a planted fault, the register with this net at its Q is not clocked while rst is 1"""
    ids = []

    def mark(m):
        q = re.search(r'\.Q\s*\((.*?)\)\s*[,)]', m[0], re.S) or re.search(r'\.QN\s*\((.*?)\)\s*[,)]', m[0], re.S)
        ids.append(re.sub(r'[\\\s]', '', q[1])); return f"(* start = 32'd{zlib.crc32(ids[-1].encode())}, regname = \"{ids[-1]}\" *) {m[0]}"
    open(f'{path}.v', 'w').write(re.sub(r'\bDFF_X\d+\s+(?:\\\S+|\w+)\s*\(.*?;', mark, netlist(syn), flags=re.S))
    sh([f'{TC}/yosys', '-q', '-p', f'read_verilog {path}.v; hierarchy -top {block}; flatten; write_json {path}.json'], log=f'{path}.out')
    m = json.load(open(f'{path}.json'))['modules'][block]; os.remove(f'{path}.json'); os.remove(f'{path}.v'); lib = open(f'{syn}/lib/NangateOpenCellLibrary_typical.lib').read()
    num = {'0': 0, 'x': 0, '1': 1}; net = lambda b: num.setdefault(b, len(num) - 1); fun = {}; out = []; gate = {}
    kind = {f[1]: f for f in (l.split('\t') for l in open(f'{syn}/mems.tsv').read().splitlines()[1:]) if f[1] != '-'}
    bits = lambda c, p: [net(b) for b in c['connections'][p]]; vec = lambda v: f"{len(v)} {' '.join(map(str, v))}"
    clk = m['ports']['clk']['bits'][0]; hit = []; bad = None
    if noreset:
        x = re.fullmatch(r'(.*?)(?:\[(\d+)\])?', noreset); names = m['netnames']
        bad = net(names[noreset]['bits'][0]) if noreset in names else net(names[x[1]]['bits'][int(x[2] or 0)]) if x[1] in names else sys.exit(f'chip_power: no net {noreset}')
    icg = {n: c['connections'] for n, c in m['cells'].items() if c['type'].startswith('CLKGATE')}; block_en = {}; regs, behind = [], []
    for name, c in icg.items():                    # those on clk; the ones that clock other gates or memories are a block's
        if c['CK'] == [clk]:
            gate[c['GCK'][0]] = net(c['E'][0])
    outer = {c['CK'][0] for c in icg.values()} | {b for c in m['cells'].values() if c['type'] in kind for p, v in c['connections'].items() if p.endswith('_CLK') for b in v}
    for name, c in icg.items():
        if c['CK'] == [clk]:
            if c['GCK'][0] in outer:
                block_en[c['GCK'][0]] = (name, gate[c['GCK'][0]])
        elif c['CK'][0] in gate:
            both = net(f'both enables of {name}'); out.append(f"C {both} 8 2 {net(c['E'][0])} {gate[c['CK'][0]]}"); gate[c['GCK'][0]] = both; behind.append(c['GCK'][0])
        else:
            sys.exit(f'chip_power: {name}: neither on clk nor on a gate of clk')
    inner = set(behind); behind = []
    for name, c in m['cells'].items():
        t, con = c['type'], c['connections']
        if t.startswith('CLKGATE'):
            continue
        if re.fullmatch(r'DFF_X\d+', t):
            ck = con['CK'][0]
            if ck != clk and ck not in gate:
                sys.exit(f'chip_power: {name}: its clock is neither clk nor a gate')
            q = net(con['Q'][0]) if con.get('Q') else net(f'q of {name}'); regs.append((c['attributes']['regname'], q)); behind.append(ck in block_en or ck in inner)
            en = 1 if ck == clk else gate[ck]
            if noreset and q == bad:
                g = net('no reset'); out.append(f"C {g} 2 2 {en} {net(m['ports']['rst']['bits'][0])}"); en = g; hit.append(name)
            out.append(f"F {net(con['D'][0])} {q} {en} {int(c['attributes']['start'], 2)}")
            if con.get('QN'):
                out.append(f"C {net(con['QN'][0])} 1 1 {q}")
        elif t in kind:
            f = kind[t]
            if (f[0] != 'SRAM' and not (info is not None and f[0] == 'ROM')) or re.search(r'\baR', f[11]):      # (info: tools/gate_powerup_net.py, a ROM's words count as unknown)
                sys.exit(f'chip_power: {t}: a {f[0]}, {f[11]}: not handled')
            out.append(f'M {f[4]} {f[5]}'); n = {'R': 0, 'W': 0}; mem_en = []
            for x in f[11].split():
                k = 'R' if 'R' in x else 'W'; pin = f'{k}{n[k]}'; n[k] += 1
                e = bits(c, f'{pin}_EN'); ck = con[f'{pin}_CLK'][0]
                if ck in block_en:
                    e2 = [net(f'{name} {pin} enable {i} and its clock') for i in range(len(e))]; mem_en += [f'C {y} 8 2 {x} {block_en[ck][1]}' for x, y in zip(e, e2)]; e = e2
                elif ck != clk:
                    sys.exit(f'chip_power: {name}: {pin} not on clk')
                out.append(' '.join([k, vec(e), vec(bits(c, f'{pin}_A')), vec(bits(c, f"{pin}_{'Q' if k == 'R' else 'D'}"))]))
            out += mem_en
        else:
            if t not in fun:
                i = re.search(rf'^\s*cell\s*\({t}\)\s*\{{(.*?)(?=^\s*cell\s*\(|\Z)', lib, re.S | re.M) or sys.exit(f'chip_power: cell {t}?'); body = i[1]
                pins = [(x[1], re.search(r'direction\s*:\s*"?(\w+)', x[2])[1], re.search(r'function\s*:\s*"([^"]*)"', x[2])) for x in re.finditer(r'\bpin\s*\((\w+)\)\s*\{(.*?)(?=\bpin\s*\(|\Z)', body, re.S)]
                ins = [p for p, d, _ in pins if d == 'input']
                if len(ins) > 6 or len(ins) == len(pins) or any(d == 'output' and not f for _, d, f in pins):
                    sys.exit(f'chip_power: cell {t}: not a function of up to six inputs')
                fun[t] = ins, [(p, lut(f[1], ins)) for p, d, f in pins if d == 'output']
            ins, outs = fun[t]
            out += [f"C {net(con[p][0])} {tt:x} {vec([net(con[x][0]) for x in ins])}" for p, tt in outs if con.get(p)]
    if noreset and len(hit) != 1:
        sys.exit(f'chip_power: {noreset} is the output of {len(hit)} registers')
    pi, po = ports(block); pb = lambda ps: [net(b) for n, _ in reversed(ps) for b in m['ports'][n]['bits']]
    out += ['I ' + vec(pb(pi)), 'O ' + vec(pb(po))]
    if info is not None:
        info.update(regs=regs, behind=behind, block_gates=dict(block_en.values()), inputs={n: net(b) for n, _ in pi for b in m['ports'][n]['bits'][:1]})
    open(path, 'w').write(f'N {len(num)}\n' + '\n'.join(out) + '\n'); return sorted(ids)


# outputs that mean something only under a valid: (input, clocks later). Who reads them: recon_top takes t_less and t_dc in the clock of start (x_corr <= itx_start), and the
# residual in the clock after res_re (stage q, masked by q_zero for a block without coefficients)
VALID = {'itx2d': {'t_less': ('start', 0), 't_dc': ('start', 0), 'res_data16': ('res_re', 1), 'res_be16': ('res_re', 1)}}


def function(a):
    """every output of every clock of the recording from the netlist: its registers at 0 before the first clock, as in the recording's
    simulation, then at random values, where a register without a reset may show until it is loaded: which ports, until when.
    --against: another netlist of the block (without the clock gates) must give the same outputs in every clock from every start"""
    w = os.path.abspath(a.work); os.makedirs(w, exist_ok=True); exe = f'{w}/netlist_replay'; res = []; bad = False
    sh(['g++', '-O2', '-o', exe, f'{ROOT}/tools/netlist_replay.cpp'], log=f'{w}/gxx.log')
    pi, po = ports(a.block); low = lambda ps: {n: sum(b for _, b in ps[i + 1:]) for i, (n, _) in enumerate(ps)}; li, lo = low(pi), low(po)
    val = [f'{lo[n]}:{dict(po)[n]}:{li[v]}:{d}' for n, (v, d) in VALID.get(a.block, {}).items()]
    for syn in [a.synth] + ([a.against] if a.against else []):
        x = f'{w}/net{len(res)}'; names = replay_netlist(os.path.abspath(syn), a.block, x, noreset=a.no_reset); runs = []
        for seed in ([t if t == 'x' else int(t) for t in a.starts.split(',')] if a.starts else (0, 1, 2, 'x')):
            p = subprocess.Popen(['zstdcat', a.rle], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            o = subprocess.run([exe, x, str(seed), str(min(a.clocks, a.random_clocks) if seed else a.clocks), *val], stdin=p.stdout, capture_output=True, text=True); p.kill()
            if 'DIGEST' not in o.stdout:
                sys.exit(f'chip_power: {o.stderr}')
            r = dict(l.split(' ', 1) for l in o.stdout.splitlines()); l = f"{syn}, start {'unknown' if seed == 'x' else seed or 'zero'}: {r['REPLAY:']}"; l += f"; under their valid {r['VALID']}" if val else ''
            if 'DIFFER' in r:
                m = re.search(r'until clock (\d+) bits (\S+)', r['DIFFER']); v, ns = int(m[2], 16), []
                for n, b in reversed(ports(a.block)[1]):
                    if v & ((1 << b) - 1):
                        ns.insert(0, n)
                    v >>= b
                l += f"; the last at clock {m[1]}, in {' '.join(ns)}"
            print(f"{l}; ones {r['ONES']}, digest {r['DIGEST']}", flush=True); runs.append(r)
        res.append((names, runs)); bad |= any(r['VALID'] != '0' for r in runs) if val else not a.against and 'PASS' not in runs[0]['REPLAY:']
    if a.against:
        x, y = (collections.Counter(r[0]) for r in res); print(f'registers: {sum(x.values())} and {sum(y.values())}, {sum((x & y).values())} with the same name')
        for i, (p, q) in enumerate(zip(res[0][1], res[1][1])):
            same = p['DIGEST'] == q['DIGEST']; bad |= not same
            print(f"start {i or 'zero'}: the two netlists' outputs are {'THE SAME in every clock' if same else 'DIFFERENT'}")
    sys.exit(bad)


STA = '''foreach l {%(libs)s} { read_liberty $l }
set_cmd_units -time ns -capacitance fF -power uW
read_verilog /syn/netlist_rd.v
link_design %(block)s
create_clock -name clk -period %(period).5f [get_ports clk]
set_clock_transition 0.05 [all_clocks]
if {%(wlm)d} { set_wire_load_mode top; set_wire_load_model -name 5K_hvratio_1_1 }
puts "== saif"
read_saif -scope %(scope)s /w/%(tag)s.saif
report_activity_annotation
puts "== power, wires: %(wires)s"
report_power -digits 4
puts "== registers [llength [all_registers -cells]]"
%(subs)s
puts "== end"
'''


def power(a):
    w, syn = os.path.abspath(a.work), os.path.abspath(a.synth)
    subs = f'puts "== by instance"\nforeach c [get_cells *] {{ set r [get_property $c ref_name]; if {{![string match "*_X*" $r]}} {{ puts "inst [get_full_name $c] $r"; report_power -digits 4 -instances $c }} }}' if a.by_instance else ''
    open(f'{w}/sta_{a.tag}.tcl', 'w').write(STA % dict(libs='/syn/lib/NangateOpenCellLibrary_typical.lib /syn/macros.lib', block=a.block, period=1000 / a.mhz, scope=a.scope, tag=a.tag, subs=subs, wlm=a.wires, wires='wire load model 5K_hvratio_1_1' if a.wires else 'none (pin loads only)'))
    out = f"{w}/power_{a.tag}{'_wlm' if a.wires else ''}.txt"
    sh(['bash', '-c', f'source {ROOT}/bin/dock.sh; dock -v {w}:/w -v {syn}:/syn:ro -- sta -no_init -exit /w/sta_{a.tag}.tcl > {out} 2>&1'])
    t = open(out).read(); print(t[t.index('== saif'):])
    m, u = re.search(r'Annotated (\d+) pin', t), re.search(r'^unannotated +(\d+)', t, re.M)
    if not m or int(m[1]) == 0 or (u and int(u[1]) > 0.02 * int(m[1])):
        sys.exit('chip_power: THE ACTIVITY WAS NOT READ (see the annotation lines): OpenSTA filled in its default activity, the figure means nothing')


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    s = p.add_subparsers(required=True)
    q = s.add_parser('build'); q.set_defaults(f=build); q.add_argument('block', choices=BLOCKS); q.add_argument('synth'); q.add_argument('work'); q.add_argument('--only', choices=['all', 'census', 'gates'], default='all')
    for name, fn in (('census', census), ('gates', gates)):
        q = s.add_parser(name); q.set_defaults(f=fn); q.add_argument('block', choices=BLOCKS); q.add_argument('work'); q.add_argument('rle'); q.add_argument('tag')
        q.add_argument('--from', dest='frm', type=int, default=0); q.add_argument('--clocks', type=int, default=1 << 60)
        q.add_argument('--only', choices=['all', 'busy', 'idle'], default='all'); q.add_argument('--mhz', type=float, default=330); q.add_argument('--freeze', type=int, default=0)
    q = s.add_parser('function'); q.set_defaults(f=function); q.add_argument('block', choices=BLOCKS); q.add_argument('synth'); q.add_argument('work'); q.add_argument('rle')
    q.add_argument('--against', help='a synthesis of the same RTL with bin/chip_synth.sh --no-clock-gates'); q.add_argument('--clocks', type=int, default=1 << 60)
    q.add_argument('--random-clocks', type=int, default=1 << 60, help='how many clocks from the random starts')
    q.add_argument('--starts', help='of 0, 1, 2, x (unknown), by commas; default all')
    q.add_argument('--no-reset', metavar='NET', help='a planted fault: the register with this output is not reset')
    q = s.add_parser('power'); q.set_defaults(f=power); q.add_argument('block', choices=BLOCKS); q.add_argument('synth'); q.add_argument('work'); q.add_argument('tag')
    q.add_argument('--mhz', type=float, default=330); q.add_argument('--scope', default='TOP/pow_top/dut'); q.add_argument('--wires', action='store_true', help='with the library\'s wire load model'); q.add_argument('--by-instance', action='store_true')
    a = p.parse_args(); a.f(a)


if __name__ == '__main__':
    main()
