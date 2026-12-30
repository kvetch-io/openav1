#!/usr/bin/env python3
"""chip_power_idle.py: when each part of the decoder has nothing to do, and what it burns then (K60-289; docs/chip-idle.md)

  chip_power_idle.py build <checkout> <work dir> [--keep] [--jobs 2]   chip_power_budget.py's model with every register and memory port reporting to C++ in every clock
  chip_power_idle.py run <work dir> <rle> <tag> [--to N] [--tail N] [--trace REGEX]     -> <work>/<tag>.act.zst   a bit a module and clock: something in it changed
                                                                                           <tag>.en.zst    3 floats a group and clock: fJ of the registers whose enable was on, fJ of
                                                                                                           the memory accesses, register bits that toggled
                                                                                           <tag>.trc.zst   the registers that match REGEX ("<module path>/<register>"): (clock, id, value)
                                                                                           <tag>.who       what changed when little changed, and what changed first after a quiet stretch
A module is quiet in a clock if no flip-flop in it takes a new value, no memory in it is written and no memory output changes. Then its
clock could have been left out: nothing in it would be different. That is the most a clock gate can find; a gate's own signal finds less.
  chip_power_idle.py report <work dir> <tag> --tail N --start F      by part of the decoder: when it is quiet, in stretches of what length, and mW (F: clocks before the frame)
  chip_power_idle.py gates <work dir> <tag> --tail N --start F [--who K] [--only REGEX]    gate signals (gate_table) against what is really quiet: mW saved, and what would have changed while shut
The work dir needs energy.tsv, the memories' energies (as for chip_power_budget.py).
Not seen: the output registers of ROMs (they change a clock after their address, so a stretch may begin one clock too early)."""
import argparse
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, 'tools'))
import chip_power as cp            # noqa: E402
import chip_power_budget as cb     # noqa: E402

# e: loaded (enable on, or the reset); always for the kinds without an enable, which report only a change
FF = '''module {name} #(parameter WIDTH = 1) (input [31:0] ID, input EN, SRST, input [WIDTH-1:0] V, D, output logic [WIDTH-1:0] Q);
    import "DPI-C" function void pw_ff(input int id, input int e, input int tg, input longint v);
    initial Q = '0;
    always @(posedge pow_top.{clock}) begin : f
        automatic logic [WIDTH-1:0] d; automatic logic e;
        {body}
        if ({when}) pw_ff(ID, 32'(e), $countones(d ^ Q), 64'(d));
        Q <= d;
    end
endmodule
'''
PORT = '''module pow_port{x} #(parameter W = 1, parameter B = 1) (input [31:0] ID, input [W-1:0] EN);
    import "DPI-C" function void pw_port(input int id, input int bits);
    always @(posedge pow_top.{clock}) if (|EN) pw_port(ID, W == 1 ? B : $countones(EN));
endmodule
'''
MAIN = r'''
#include "Vpow_top.h"
#include "verilated.h"
#include "svdpi.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <map>
#include <string>
#include <vector>
struct Id { int mod, grp; float e, per_bit; bool write, trace, port; };
static std::vector<Id> ids; static std::vector<std::string> mods; static std::vector<int> mgrp; static std::map<std::string, int> modix;
static int NG = 0; static long clk_ = 0; static std::vector<uint8_t> act; static std::vector<float> en; static FILE *fa, *fe, *ft;
struct G { int n; int who[8]; long quiet; }; static std::vector<G> grp; static std::vector<long> few, firsts, alone; static std::vector<int> minst;
struct __attribute__((packed)) T { uint32_t clk, id; uint64_t v; };
static inline void changed(int m, int g, int id) { act[m >> 3] |= 1 << (m & 7); G& x = grp[g]; if (x.n < 8) x.who[x.n] = id; x.n++; }
extern "C" void pw_ff(int id, int e, int tg, long long v) {
    const Id& i = ids[id]; if (e) en[3 * i.grp] += i.e; if (!tg) return;
    en[3 * i.grp] += tg * 0.46f; en[3 * i.grp + 2] += tg; changed(i.mod, i.grp, id);
    if (i.trace) { T t{(uint32_t)clk_, (uint32_t)id, (uint64_t)v}; fwrite(&t, sizeof t, 1, ft); }
}
extern "C" void pw_port(int id, int bits) { const Id& i = ids[id]; en[3 * i.grp + 1] += bits * i.per_bit; if (i.write) changed(i.mod, i.grp, id); }
// a memory's instance: "TOP.pow_top.dut.<path>.<cell>", known by the longest module path in front
extern "C" int pw_inst(const char* s) {
    std::string p(s); size_t k = p.find(".dut."); p = "dec_host." + (k == std::string::npos ? p : p.substr(k + 5)); std::string o;
    for (char c : p) if (c != '\\' && c != ' ') o += c;
    for (;;) { auto f = modix.find(o); if (f != modix.end()) { minst.push_back(f->second); return minst.size() - 1; } k = o.rfind('.'); if (k == std::string::npos) { printf("NO MODULE for %s\n", s); exit(3); } o.resize(k); }
}
extern "C" void pw_q(int h) { int m = minst[h]; changed(m, mgrp[m], -1 - m); }
static void hex2w(const std::string& s, uint32_t* w, int n) {
    memset(w, 0, 4 * n); int b = 0;
    for (int i = (int)s.size() - 1; i >= 0; i--, b += 4) { int c = s[i]; c = c <= '9' ? c - '0' : (c | 32) - 'a' + 10; if (b / 32 < n) w[b / 32] |= (uint32_t)c << (b % 32); }
}
int main(int argc, char** argv) {
    long to = atol(argv[1]), tail = atol(argv[2]); char b1[4096]; FILE* f = fopen("ids.txt", "r"); Id i; int w, t, p;
    while (fscanf(f, "%d %d %f %f %d %d %d", &i.mod, &i.grp, &i.e, &i.per_bit, &w, &t, &p) == 7) { i.write = w; i.trace = t; i.port = p; ids.push_back(i); if (i.grp >= NG) NG = i.grp + 1; }
    fclose(f); f = fopen("mods.txt", "r"); int g; while (fscanf(f, "%4095s %d", b1, &g) == 2) { modix[b1] = mods.size(); mods.push_back(b1); mgrp.push_back(g); if (g >= NG) NG = g + 1; } fclose(f);
    act.assign((mods.size() + 7) / 8, 0); en.assign(3 * NG, 0); grp.assign(NG, G{0, {}, 0}); size_t nk = ids.size() + mods.size(); few.assign(nk, 0); firsts.assign(nk, 0); alone.assign(nk, 0);
    fa = popen("zstd -q -1 -f -o act.zst", "w"); fe = popen("zstd -q -1 -f -o en.zst", "w"); ft = popen("zstd -q -1 -f -o trc.zst", "w");
    VerilatedContext* ctx = new VerilatedContext; Vpow_top* tp = new Vpow_top(ctx); auto key = [&](int id) { return id >= 0 ? (size_t)id : ids.size() + (size_t)(-1 - id); };
    const int WI = (NI + 31) / 32, WO = (NO + 31) / 32; std::vector<uint32_t> v(WI), q(WO); std::string a, b; long n, k = 0, errs = 0, cmp = 0; std::map<std::pair<int, uint32_t>, long> diff;
    tp->clk = 0; tp->clk2x = 0; tp->phase = 0; tp->cnt_on = 0;
    auto cycle = [&](bool check) {
#ifdef TWO_CLOCKS
        tp->clk2x = 0; tp->phase = 1; tp->eval(); tp->clk = 0; tp->clk2x = 1; tp->eval(); tp->clk2x = 0; tp->phase = 0; tp->eval();
#else
        tp->clk = 0; tp->eval();
#endif
        if (check) { cmp++; for (int i = 0; i < WO; i++) if (tp->q[i] != q[i]) { diff[{i, tp->q[i] ^ q[i]}]++; if (errs++ < 5) printf("MISMATCH clock %ld word %d got %08x want %08x\n", k, i, tp->q[i], q[i]); break; } }
        tp->clk = 1; tp->clk2x = 1; tp->eval();
        fwrite(act.data(), 1, act.size(), fa); fwrite(en.data(), 4, en.size(), fe); std::fill(act.begin(), act.end(), 0); std::fill(en.begin(), en.end(), 0.f);
        for (G& x : grp) {
            if (!x.n) { x.quiet++; continue; }
            if (x.n <= 3) for (int j = 0; j < x.n; j++) few[key(x.who[j])]++;
            if (x.n == 1) alone[key(x.who[0])]++;
            if (x.quiet >= 32) for (int j = 0; j < x.n && j < 8; j++) firsts[key(x.who[j])]++;
            x.quiet = 0; x.n = 0;
        }
        clk_++;
    };
    while (k < to && (std::cin >> a >> b >> n)) {
        hex2w(a, v.data(), WI); hex2w(b, q.data(), WO);
        for (int i = 0; i < WI; i++) tp->v[i] = v[i];
        for (long i = 0; i < n && k < to; i++, k++) { cycle(k > 2); if (k % 200000 == 0) { printf("clock %ld errs %ld\n", k, errs); fflush(stdout); } }
    }
    for (long i = 0; i < tail; i++) cycle(false);
    pclose(fa); pclose(fe); pclose(ft); f = fopen("who", "w");
    for (size_t i = 0; i < nk; i++) if (few[i] || firsts[i]) fprintf(f, "%zu %ld %ld %ld\n", i, alone[i], few[i], firsts[i]);
    fclose(f);
    printf("REPLAY: %ld clocks, %ld compared, %ld with differences -> %s; tail %ld\n", k, cmp, errs, errs == 0 && cmp ? "PASS" : "FAIL", tail);
    for (auto &d : diff) printf("differs: word %d bits %08x in %ld clocks\n", d.first.first, d.first.second, d.second);      // (a clock counts for its first word)
    return errs != 0;
}
'''
# group (energy a clock is kept for each): the first that fits its module path
E = r'u_ts\.g_e\[(\d)\]'
GROUPS = [(r'\.u_ts\.g_e\[(\d)\]\.u_ts\.u_msac(\.|$)', 'e{}.msac'), (r'\.u_ts\.g_e\[(\d)\]\.u_ts\.u_blk(\.|$)', 'e{}.blk_syntax'), (r'\.u_ts\.g_e\[(\d)\]\.u_ts\.u_coef(\.|$)', 'e{}.coef_rd'),
          (r'\.u_ts\.g_e\[(\d)\]\.u_ts\.u_ctx(\.|$)', 'e{}.blk_ctx'), (r'\.u_ts\.g_e\[(\d)\]\.u_ts(\.|$)', 'e{}.tile_syntax'), (r'\.u_ts\.g_e\[(\d)\]\.', 'e{}.queues'), (r'^dec_host\.u_dec\.u_ts(\.|$)', 'tile_engines'),
          (r'\.u_rc\.(\S*\.)?u_itx(\.|$)', 'itx2d'), (r'\.u_rc\.(\S*\.)?u_ip(\.|$)', 'ipred'), (r'\.g_inter\.u_mc(\.|$)', 'mc_filt.a'), (r'\.g_inter\.u_lb\.u_mc(\.|$)', 'mc_filt.b'),
          (r'\.g_inter\.u_rf(\.|$)', 'ref_fetch.a'), (r'\.g_inter\.u_lb\.u_rf(\.|$)', 'ref_fetch.b'), (r'\.g_inter\.u_lb(\.|$)', 'mc_lane.b'), (r'\.u_rc\.(u_cfl)(\.|$)', 'cfl'), (r'\.u_rc\.(g_ws)(\.|$)', 'warp_setup'),
          (r'^dec_host\.u_dec\.u_rc(\.|$)', 'recon_top'), (r'\.g_p\[(\d)\]\.u_pl\.u_sra(\.|$)', 'p{}.sr_a'), (r'\.g_p\[(\d)\]\.u_pl\.u_srb(\.|$)', 'p{}.sr_b'), (r'\.g_p\[(\d)\]\.u_pl\.u_cdef(\.|$)', 'p{}.cdef'),
          (r'\.g_p\[(\d)\]\.u_pl\.u_lr\.(u_sg)(\.|$)', 'p{}.lr_sgr'), (r'\.g_p\[(\d)\]\.u_pl\.u_lr(\.|$)', 'p{}.lr'), (r'\.g_p\[(\d)\]\.u_pl\.u_lf(\.|$)', 'p{}.lf'), (r'u_fc\.g_p\[(\d)\]\.', 'p{}.fc_plane'),
          (r'^dec_host\.u_dec\.u_fc(\.|$)', 'fc_top'), (r'\.u_fb2(\.|$)', 'picture ring'), (r'\.u_rs(\.|$)', 'row store'), (r'\.u_dec\.\S*u_mi(\.|$)', 'mi_store'), (r'\.u_fsw(\.|$)', 'frame_state_w'),
          (r'\.u_pj(\.|$)', 'mf_project'), (r'\.u_fsl(\.|$)', 'fs_load'), (r'\.u_el(\.|$)', 'edge_line'), (r'\.u_dec(\.|$)', 'dec_top'), (r'\.u_flush(\.|$)', 'pic_flush'), (r'\.u_tf(\.|$)', 'tile_fetch'),
          (r'\.u_save(\.|$)', 'cdf_save'), (r'', 'dec_host')]


# registers that run on without work and that nothing uses then: counters for measuring (they must go on counting: outside any gate), the self-guided filter's clocks
# of a line (set to 0 by the next line), the loop-restoration syntax' walk over the three planes' sizes. They count as a module of their own
FREE = 'free-running'
FREE_RE = re.compile(r'/(\$\\)?perf_|\.u_pace/|\.u_lr/(n_p|n_rows|n_cols)|\.u_lr\.u_sg(\.u_f)?/[bij]\d$')


def group_of(path):
    for r, n in GROUPS:
        m = re.search(r, path)
        if m:
            return n.format(m[1]) if '{}' in n else n


def patch(work_models=cp.mem_models):
    """chip_power_budget's build with these monitors in the place of its counters"""
    cb.PORT = PORT; cb.MAIN = MAIN
    class F(str):
        def replace(self, a, b):        # the kinds with no enable report only what changes
            r = str.replace(self, a, b)
            return F(r.replace('{when}', "d != Q" if re.match(r'pow_s?dff(_n|_2x|$)', b) else 'e') if a == '{name}' else r)
    cb.FF = F(FF)

    def models(*a, **k):
        s = work_models(*a, **k)
        s = re.sub(r'if \(R(\d+)_EN\) R\1_Q <= (.*);\n', lambda m: f'if (R{m[1]}_EN) begin if (R{m[1]}_Q != {m[2]}) pw_q(h); R{m[1]}_Q <= {m[2]}; end\n', s)
        return re.sub(r'^(module .*;\n)', '\\1    import "DPI-C" function int pw_inst(input string s); import "DPI-C" function void pw_q(input int h); int h; initial h = pw_inst($sformatf("%m"));\n', s, flags=re.M)
    cp.mem_models = models


def tables(work, trace, design='mid', minimum=8):
    """(ids: (module, group, fJ when enabled, fJ a bit accessed, write, trace, is a port)), modules, groups, {group: [bits, bits clocked always, gates, fJ a clock of these, fJ a clock of the
    memory ports read in every clock, macros]}, names. Gates as chip_power_budget.registers() puts them"""
    hier = [l.rstrip('\n').split('\t') for l in open(f'{work}/hier.tsv')]; mods = [p for p, _ in hier]; ix = {m: i for i, (_, m) in enumerate(hier)}
    gn = sorted({group_of(p) for p in mods}); gi = {g: i for i, g in enumerate(gn)}; mg = [gi[group_of(p)] for p in mods]; mods.append(FREE); mg.append(gi['dec_host'])
    st = {g: [0, 0, 0, 0., 0., set()] for g in gn}; lines = [l.rstrip('\n').split('\t') for l in open(f'{work}/words.tsv')]; nb = {}
    for f in lines:
        if f[1][0] == 'F':
            nb[f[2], f[9], f[4]] = nb.get((f[2], f[9], f[4]), 0) + int(f[6])
    tab = cb.energies(f'{work}/energy.tsv'); desc = {}; seen = cb.counted(work); t = re.compile(trace) if trace else None; done = set(); ids, names = [], []
    for l in open(f'{work}/mems.tsv').read().splitlines()[1:]:
        f = l.split('\t')
        if f[0] == 'SRAM':
            desc[f[1]] = (int(f[4]), int(f[5]), '1' if len(f) > 12 and f[12] == '1' else f"{f[11].count('sR')}r1w")
    for f in lines:
        m = ix[f[2]]; g = mg[m]; s = st[gn[g]]
        if f[1][0] == 'F':
            bits = int(f[6]); key = (f[2], f[9], f[4]); s[0] += bits; e = bits * (cp.E_KEEP + cp.E_PIN); names.append(f'{mods[m]}/{f[7]}')
            if f[4] in ('$dffe', '$sdffe', '$sdffce') and nb[key] >= minimum:
                ng = -(-nb[key] // cp.GATE_BITS); e += ng * (cp.E_GATE_ON - cp.E_GATE_OFF) * bits / nb[key]
                if key not in done:
                    done.add(key); s[2] += ng; s[3] += ng * cp.E_GATE_OFF
            else:
                s[1] += bits; s[3] += e; e = 0.
            ids.append((len(mods) - 1 if FREE_RE.search(names[-1]) else m, g, e, 0., 0, int(bool(t and t.search(names[-1]))), 0))
        else:
            names.append(f'{mods[m]}/{f[3]}.{f[4]}'); per = 0.; n = int(f[5])
            if f[3].startswith('rom'):
                d, w = map(int, re.match(r'rom(\d+)x(\d+)', f[3]).groups()); ps = '1'; ok = w * d >= 1024
            else:
                w, d, ps = desc[f[3]]; ok = True
            if ok:
                pc, bk, rd, wr, lk = tab[w, d, ps][design]; per = pc * (rd if f[4][0] == 'R' else wr) * 1000 / w; s[5].add((f[2], f[3], pc * bk, pc * bk * lk))
            if int(f[0]) not in seen:
                s[4] += per * n; per = 0.
            ids.append((m, g, 0., per, int(f[4][0] == 'W'), 0, 1))
    return ids, mods, mg, gn, st, names


def run(a):
    w = os.path.abspath(a.work); d = f'{w}/r_{a.tag}'; os.makedirs(d, exist_ok=True); ids, mods, mg, gn, st, names = tables(w, a.trace)
    with open(f'{d}/ids.txt', 'w') as f:
        f.writelines(' '.join(map(str, i)) + '\n' for i in ids)
    open(f'{d}/mods.txt', 'w').writelines(f'{m} {g}\n' for m, g in zip(mods, mg)); print(len(ids), 'ids', len(mods), 'modules', len(gn), 'groups', sum(i[5] for i in ids), 'traced', flush=True)
    p = subprocess.Popen(['zstdcat', a.rle], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    r = subprocess.run([f'{w}/obj/Vpow_top', str(a.to), str(a.tail)], stdin=p.stdout, stdout=open(f'{w}/{a.tag}.log', 'w'), cwd=d); p.kill(); print(open(f'{w}/{a.tag}.log').read()[-900:])
    for x in ('act', 'en', 'trc'):
        os.replace(f'{d}/{x}.zst', f'{w}/{a.tag}.{x}.zst')
    n = [*names, *(m + '/(a memory output)' for m in mods)]; rows = [tuple(map(int, l.split())) for l in open(f'{d}/who')]
    open(f'{w}/{a.tag}.who', 'w').writelines(f'{gn[ids[i][1]] if i < len(ids) else gn[mg[i - len(ids)]]}\t{x}\t{y}\t{z}\t{n[i]}\n' for i, x, y, z in sorted(rows, key=lambda q: -q[2]))
    sys.exit(r.returncode)


# ---------------------------------------------------------------- the report
FC, RC, TS = r'^dec_host\.u_dec\.u_fc', r'^dec_host\.u_dec\.u_rc', r'^dec_host\.u_dec\.u_ts'
DOMAINS = [('whole decoder', r'^dec_host'), ('dec_top and below', r'^dec_host\.u_dec(\.|$)'),
           *[(f'engine {e}', TS + rf'\.g_e\[{e}\]\.u_ts(\.|$)') for e in range(4)], ('4 engines together', TS + r'\.g_e\[\d\]\.u_ts(\.|$)'),
           *[(f'engine 0: {n}', TS + rf'\.g_e\[0\]\.u_ts\.{x}(\.|$)') for n, x in (('msac', 'u_msac'), ('blk_syntax', 'u_blk'), ('mv_stack', r'u_blk\.u_mvs'), ('pal_syntax', r'u_blk\.u_pal'), ('coef_rd', 'u_coef'), ('blk_ctx', 'u_ctx'))],
           *[(f'engine {e} queues', TS + rf'\.g_e\[{e}\]\.(u_q|u_es)(\.|$)') for e in range(4)], ('tile_engines, rest', TS + r'(\.u_(?!ts)\w+)*$'),
           ('reconstruction, all', RC + r'(\.|$)'), ('recon_top, rest', RC + r'(\.(u_qm|u_here|u_wstrip|g_inter\.u_ff))?$'), ('itx2d', RC + r'\.u_itx(\.|$)'), ('ipred', RC + r'\.u_ip(\.|$)'), ('cfl', RC + r'\.u_cfl(\.|$)'), ('warp_setup', RC + r'\.g_ws'),
           ('inter, both lanes', RC + r'\.g_inter\.'), ('mc_filt luma', RC + r'\.g_inter\.u_mc'), ('ref_fetch luma', RC + r'\.g_inter\.u_rf'), ('chroma lane', RC + r'\.g_inter\.u_lb'), ('mc_filt chroma', RC + r'\.g_inter\.u_lb\.u_mc'),
           ('ref_fetch chroma', RC + r'\.g_inter\.u_lb\.u_rf'), ('ibc_fetch', RC + r'\.g_inter\.u_ff'),
           ('row store', r'\.u_rs(\.|$)'), ('mi_store', r'\.u_dec\.(g_mi\[\d\]\.)?u_mi(\.|$)'), ('edge_line', r'\.u_el(\.|$)'), ('picture ring', r'\.u_fb2(\.|$)'),
           ('filter chain, all', FC + r'(\.|$)'), *[(f'plane {p}', FC + rf'\.g_p\[{p}\]') for p in range(3)],
           *[(f'plane {p}: {n}', FC + rf'\.g_p\[{p}\]\.u_pl{x}(\.|$)') for p in range(3) for n, x in (('deblocking', r'\.(u_lf|u_feed)'), ('cdef', r'\.u_cdef'), ('restoration', r'\.(u_lr|u_bs|u_bc)'), ('self-guided', r'\.u_lr\.u_sg'))],
           ('super-resolution, 6', r'\.u_sr[ab](\.|$)'), ('pic_flush', r'\.u_flush(\.|$)'), ('tile_fetch', r'\.u_tf(\.|$)'), ('cdf_save', r'\.u_save(\.|$)'), ('fs_load', r'\.u_fsl(\.|$)'), ('mf_project', r'\.u_pj(\.|$)'),
           ('frame_state_w', r'\.u_fsw(\.|$)'), ('dec_top, rest', r'^dec_host\.u_dec(\.u_sbm|\.u_w_rc)?$'), ('dec_host, rest', r'^dec_host(\.u_(rg|ls|src)\w*)?$')]
MW = 330e6 * 1e-12        # fJ a clock -> mW


def load(work, tag, what, dtype, cols):
    import numpy as np
    f = f'{work}/{tag}.{what}.bin'
    if not os.path.exists(f) or os.path.getmtime(f) < os.path.getmtime(f[:-3] + 'zst'):
        subprocess.run(['zstd', '-q', '-d', '-f', f'{work}/{tag}.{what}.zst', '-o', f], check=True); os.utime(f)
    return np.memmap(f, dtype=dtype, mode='r').reshape(-1, cols) if cols else np.memmap(f, dtype=dtype, mode='r')


def runs(q):
    """(starts, lengths) of the stretches in which q is true"""
    import numpy as np
    d = np.flatnonzero(np.diff(np.concatenate(([0], q.view(np.uint8), [0])))); return d[0::2], d[1::2] - d[0::2]


def quiet_of(act, mods, rx):
    """clocks in which nothing in the modules that match changes"""
    import numpy as np
    ix = [i for i, m in enumerate(mods) if re.search(rx, m)]; mask = np.zeros(act.shape[1], np.uint8)
    for i in ix:
        mask[i >> 3] |= 1 << (i & 7)
    b = np.flatnonzero(mask); q = np.ones(len(act), bool)
    for x in b:
        q &= (act[:, x] & mask[x]) == 0
    return q, ix


def energy_of(g, gn, st, en, f0, n, tail):
    """-> f(m, w): mW over 1/60 s of the groups g in the frame's clocks of m, and in the share w of the time after the frame: registers without an enable, clock gates, registers behind them, clock tree, memories"""
    import numpy as np
    per = int(330e6 / 60); rest = max(0, per - (n - f0)); ff = sum(st[gn[i]][1] for i in g) * (cp.E_KEEP + cp.E_PIN); gt = sum(st[gn[i]][3] for i in g) - ff
    mc = sum(st[gn[i]][4] for i in g if not re.fullmatch(r'p\d\.sr_[ab]', gn[i]))       # the super-resolution's buffers: read in every clock in this netlist, never without super-resolution since 7ff7c0d
    er = np.zeros(len(en), np.float32); em = np.zeros(len(en), np.float32)
    for i in g:
        er += en[:, 3 * i]; em += en[:, 3 * i + 1]
    ti = slice(n + 64, None); ir, im = (er[ti].mean(), em[ti].mean()) if tail > 64 else (0., 0.)

    def f(m, w):
        k = m.sum(); r = rest * w; v = [x * MW / per for x in (ff * (k + r), gt * (k + r), er[f0:n][m].sum(dtype=np.float64) + ir * r, 0, mc * (k + r) + em[f0:n][m].sum(dtype=np.float64) + im * r)]
        v[3] = cb.TREE * sum(v[:3]); return v
    return f


def report(a):
    """by domain: the share of 1/60 s in which it is quiet, in stretches of at least 8, 32, 128, 1024 clocks; mW over 1/60 s it takes, and takes in its quiet clocks"""
    import numpy as np
    w = os.path.abspath(a.work); ids, mods, mg, gn, st, names = tables(w, ''); per = int(330e6 / 60)
    act = load(w, a.tag, 'act', np.uint8, (len(mods) + 7) // 8); en = load(w, a.tag, 'en', np.float32, 3 * len(gn)); n = len(act) - a.tail; f0 = a.start
    print(f'{a.tag}: {n} clocks recorded, {f0} left out before the frame, frame {n - f0} = {100 * (n - f0) / per:.1f} % of 1/60 s; {a.tail} clocks with the inputs held')
    # a group belongs to a domain when all its modules do; a domain smaller than a group has no energy of its own
    print(f"{'domain':26s} {'quiet in frame':>14s} {'>=8':>6s} {'>=32':>6s} {'>=128':>6s} {'>=1024':>7s} {'stretches':>9s} {'median':>7s} {'of 1/60 s':>9s} | mW over 1/60 s: {'reg+tree':>8s} {'memory':>7s} | in quiet clocks: {'const reg':>9s} {'gates':>6s} {'en reg':>6s} {'tree':>6s} {'mem':>6s} {'all':>6s} {'>=32':>6s}")
    for d, rx in DOMAINS:
        q, ix = quiet_of(act, mods, rx); g = [i for i in range(len(gn)) if all(re.search(rx, m) for m, k in zip(mods, mg) if k == i and m != FREE)]
        qf = q[f0:n]; s, l = runs(qf); T = n - f0; sh = lambda k: 100 * l[l >= k].sum() / T; tq = q[n + 64:].mean() if a.tail > 64 else 1.; rest = per - T
        long_ = np.zeros(T, bool)
        for x, y in zip(s[l >= 32], l[l >= 32]):
            long_[x:x + y] = True
        tot = energy_of(g, gn, st, en, f0, n, a.tail)
        aq = tot(qf, tq); al = tot(long_, tq); aa = tot(np.ones(T, bool), 1.)
        print(f"{d:26s} {sh(1):13.1f}% {sh(8):5.1f}% {sh(32):5.1f}% {sh(128):5.1f}% {sh(1024):6.1f}% {len(l):9d} {int(np.median(np.repeat(l, l))) if len(l) and l.sum() < 1e8 else 0:7d} {100 * (l.sum() + rest * tq) / per:8.1f}% | " + (
            f"{'':15s} {sum(aa[:4]):8.2f} {aa[4]:7.2f} | {'':16s} {aq[0]:9.2f} {aq[1]:6.2f} {aq[2]:6.2f} {aq[3]:6.2f} {aq[4]:6.2f} {sum(aq):6.2f} {sum(al):6.2f}" if g else ''), flush=True)


# ---------------------------------------------------------------- a gate's signal against what is really quiet
# (domain of DOMAINS, [registers, each open when not at rest], [pairs, open when they differ], modules of the domain that stay outside); names as in <tag>.trc, "D" is dec_host.u_dec
def gate_table():
    ts = lambda e: f'D.u_ts.g_e[{e}].u_ts'; pl = lambda p: f'D.u_fc.g_p[{p}].u_pl'; rc = 'D.u_rc'; lb = rc + '.g_inter.u_lb'
    mc = lambda m: [f'{m}/{x}' for x in ('hst', 'vst', 'pend', 'f_we', 'f_qv', 'f_curv', 'f_cnt')]
    chain = ['D/fc_go', 'D/fc_pend', 'D.u_fc/busy']; sg = lambda p: [f'{pl(p)}.u_lr.u_sg/{x}' for x in ('run0', 'run1', 'rv0', 'rv1')]
    # an engine: its tile's state, then until its coefficient queue is empty and the CDFs are read back. Not behind its gate: the band stores of the motion field and the segment map
    eng = lambda e: ([ts(e) + '/st', 'dec_host/start', ts(e) + '.u_pick/v'], [(ts(e) + '.u_coef/cq_wp', ts(e) + '.u_coef/cq_rp')]); bands = r'\.g_bands\.'
    rec = [f'{rc}/{x}' for x in ('rs', 'xs', 'x_done_n', 'bst', 'a_valid', 'lst', 'ld_u', 's_busy', 'ii_run', 'mc_start', 'rf_req_valid', 'lb_req_valid')] + [rc + '.u_cfl/state', rc + '.g_inter.u_rf/ast', rc + '.g_inter.u_rf/rows_alloc',
           lb + '.u_rf/ast', lb + '.u_rf/rows_alloc', lb + '/start'] + mc(rc + '.g_inter.u_mc') + mc(lb + '.u_mc')
    frame = ['dec_host/start', 'dec_host/aw_v', 'dec_host/w_v', 'D/frame_busy', 'D/tile_row', 'D/seq_active', 'D/fc_pend', 'dec_host/sv_busy', 'D.g_fsl.u_fsl/st', 'D.g_fsl.u_pj/as', 'D.g_fsw.u_fsw/fs_owed']; ring = r'\.u_fb2(\.|$)'
    fl = ['dec_host.u_flush/rows_out', 'dec_host.u_flush/quit_q']
    # an engine that waits for a place in its block queue (32 blocks): nothing is being decoded; and one whose tile is over
    def stall(e):
        t = ts(e); q = f'D.u_ts.g_e[{e}].u_q/count'
        still = [(t + '/st', (0, 7, 11)), (t + '.u_blk/st', (0, 64, 64 << 32)), (t + '.u_coef/st', (1,)), *[(t + x, (0,)) for x in ('.u_sq_c/st', '.u_sq_k/st', '.u_mvm/busy', '.u_blk.u_pal/st', '.u_lr/st')]]
        return still, q, t
    def engine_stalls(value):
        import numpy as np
        out = {}
        for e in range(4):
            still, q, t = stall(e); v = np.logical_and.reduce([np.isin(value(y), z) if z else value(y) == value(y)[-1] for y, z in still])
            out[e] = ~((v & (value(q) == 32)) | (value(t + '/st') == 0) & ~(value('dec_host/start') != 0))
        return out
    def drained(p):       # a plane of the filter chain: no column to take, nothing in a stage
        f = pl(p); return (*[(f'{f}.{x}', (0,)) for x in ('u_feed/rq_v', 'u_feed/q_n', 'u_lf/v1', 'u_lf/v2', 'u_lf/out_valid', 'u_lf/b_pend', 'u_cdef/pst', 'u_cdef/tail', 'u_cdef.u_row/v_out', 'u_ff/m_v', 'u_ff/out_valid', 'u_lr.u_h/v1', 'u_lr.u_v/v1', 'u_lr.u_v/v_out')],
                           (f + '.u_lf/bst', ()), (f + '.u_lr/gst', ()), (f + '.u_lr/ast', ()), (f + '/band_start', (0,)), (f + '/band_done', (0,)))
    return [('dec_top and below', frame, [], ring), ('dec_top and below / as built (rtl/idle_gate.sv)', ['dec_host.u_gate/shut'], [], ''), ('dec_top and below / with the ring, until the picture has left', frame + fl, [('dec_host.u_flush/fq_w', 'dec_host.u_flush/fq_r')], ''), ('picture ring', ['D.u_fc/busy'] + fl, [], ''), *[(f'engine {e}', *eng(e), bands) for e in range(4)], *[(f'engine {e} / tile only', eng(e)[0], [], bands + r'|\.u_coef\.u_cq|\.u_pick') for e in range(4)], ('4 engines together', sum((eng(e)[0] for e in range(4)), []), sum((eng(e)[1] for e in range(4)), []), bands),
            ('reconstruction, all / but inter', rec, [(rc + '/acc_cnt', rc + '/done_cnt')], r'\.g_inter\.'), ('filter chain, all', chain, [], ''), *[(f'plane {p}', ['D/fc_go', pl(p) + '/busy', pl(p) + '/band_start'], [], '') for p in range(3)], *[(f'plane {p} / waits', [drained(p), lambda value, f=pl(p): (value(f + '.u_feed/i_ok') != 0) & (value(f + '.u_feed/i_act') != 0)], [], '') for p in range(3)], *[(f'engine {e} / waits', [lambda value, e=e: engine_stalls(value)[e]], [], bands + r'|\.u_coef\.u_cq|\.u_pick') for e in range(4)], *[(f'plane {p}: self-guided', sg(p), [], '') for p in range(3)],
            ('plane 0: restoration', [pl(0) + '/band_start', pl(0) + '.u_lr/busy'], [], ''), ('plane 0: cdef', [pl(0) + '/band_start', pl(0) + '.u_cdef/a_act', pl(0) + '.u_cdef/pst', pl(0) + '.u_cdef/done_pend'], [], ''),
            ('reconstruction, all', rec, [(rc + '/acc_cnt', rc + '/done_cnt')], ''), ('itx2d', [rc + '.u_itx/busy', rc + '/xs', rc + '/itx_start'], [], ''),
            ('ipred', [rc + '.u_ip/busy', rc + '/lst', rc + '/s_busy', rc + '/ld_u', rc + '/ip_start', rc + '/ii_run'], [], ''),
            ('inter, both lanes', [rc + '/bst', rc + '/mc_start', lb + '/start'] + mc(rc + '.g_inter.u_mc') + mc(lb + '.u_mc'), [], ''), ('mc_filt luma', [rc + '/mc_start'] + mc(rc + '.g_inter.u_mc'), [], ''),
            ('mc_filt chroma', [lb + '/start'] + mc(lb + '.u_mc'), [], ''), ('cfl', [rc + '.u_cfl/state', rc + '.u_cfl/r1_v', rc + '/xs'], [], ''), ('warp_setup', [rc + '.g_ws.u_ws/st'], [], ''), ('mf_project', ['D.g_fsl.u_pj/as'], [], ''),
            ('fs_load', ['D.g_fsl.u_fsl/st'], [], ''), ('frame_state_w', ['D.g_fsw.u_fsw/fs_owed'], [], ''), ('mi_store', ['D/seq_active'], [], ''), ('pic_flush', fl, [('dec_host.u_flush/fq_w', 'dec_host.u_flush/fq_r')], '')]


def gates(a):
    """each gate's signal against the clocks in which its domain changes: hold, how many clocks it must stay open after the signal falls (99.9 % of the changes, all but those that come before the signal
    rises); missed, the changes with the gate shut then; and the mW it would save over 1/60 s"""
    import numpy as np
    w = os.path.abspath(a.work); ids, mods, mg, gn, st, names = tables(w, ''); act = load(w, a.tag, 'act', np.uint8, (len(mods) + 7) // 8); n = len(act) - a.tail; en = load(w, a.tag, 'en', np.float32, 3 * len(gn))
    trc = load(w, a.tag, 'trc', np.dtype([('c', '<u4'), ('i', '<u4'), ('v', '<u8')]), 0); order = np.argsort(trc['i'], kind='stable'); si = trc['i'][order]
    where = {}
    for i, x in enumerate(names):
        where.setdefault(x.replace('dec_host.u_dec', 'D'), []).append(i)

    def value(reg):
        v = np.zeros(len(act) + 1, np.uint64)
        if reg not in where:
            sys.exit(f'chip_power_idle: no register {reg}')
        for k, i in enumerate(where[reg]):
            e = trc[order[np.searchsorted(si, i):np.searchsorted(si, i, 'right')]]
            if len(e):       # the value is there from the clock after the change on
                c = np.concatenate(([0], e['c'].astype(np.int64) + 1, [len(v)])); x = np.concatenate(([0], e['v'])); v += np.repeat(x.astype(np.uint64), np.diff(c)) << np.uint64(k * (64 // len(where[reg])))
        return v[:len(act)]
    dom = dict(DOMAINS); whole = None; taken = []; total = 0.
    for d, regs, pairs, less in gate_table():
        if whole is not None and not re.search(a.only, d) or 'as built' in d and regs[0] not in where:
            continue
        name = d; d = d.split(' /')[0]; s = np.zeros(len(act), bool)
        for r in regs:
            if callable(r):
                s |= r(value); continue
            if isinstance(r, tuple):       # (group of registers, their values at rest): open unless every one of them has one of its values
                s |= ~np.logical_and.reduce([np.isin(value(y), z) if z else value(y) == value(y)[-1] for y, z in r]); continue
            v = value(r); s |= v != v[-1]        # yosys chooses the codes of the states: idle is what stands there at the end, long after the frame
        for x, y in pairs:
            s |= value(x) != value(y)
        rx = f'^(?!.*({less})).*{dom[d]}' if less else dom[d]; q, _ = quiet_of(act, mods, rx); idx = np.arange(len(act)); last = np.maximum.accumulate(np.where(s, idx, -10**9)); late = (idx - last)[~q & ~s & (idx >= a.start) & (idx < n)]
        near = late[late <= 64]; hold = int(np.percentile(near, 99.9)) if len(near) else 0; shut = (idx - last) > max(hold, a.hold); ms = ~q & shut & (idx >= a.start) & (idx < n)
        T = n - a.start; f = shut[a.start:n]; rl = runs(f)[1]; m1 = np.flatnonzero(ms)
        g = [i for i in range(len(gn)) if all(re.search(dom[d] if 'g_bands' in less else rx, m) for m, k in zip(mods, mg) if k == i and m != FREE)]; tw = shut[n + 64:].mean() if a.tail > 64 else 0.
        of = energy_of(g, gn, st, en, a.start, n, a.tail); e = of(f, tw); ee = of(np.ones(T, bool), 1.); inf = sum(of(f & ~whole, 0.)) if whole is not None else 0.
        qf = q[a.start:n].copy(); qs, ql = runs(qf)
        for x, y in zip(qs[ql < 32], ql[ql < 32]):
            qf[x:x + y] = False
        best = sum(of(qf & ~whole, 0.)) if whole is not None else 0.
        more = f.copy(); under = False
        for g0, f0 in taken:       # what this gate adds to those before it (the ones to be built) that cover all of its groups
            if set(g) <= set(g0):
                more &= ~f0; under = True
        add = sum(of(more, 0. if under else tw)); built = re.search(r'^dec_top(?!.*ring)|waits|self-guided|^inter, both', name); word = 'adds' if built else 'would add'
        if built:
            taken.append((g, f)); total += add
        if whole is None:
            whole = f       # the first gate of the table is the one for the whole decoder: what the others save beyond it
        print(f'{name:24s} saves {sum(e[:4]):6.2f} + memories {e[4]:5.2f} of {sum(ee[:4]):6.2f} + {ee[4]:5.2f} mW, beyond the first gate {inf:5.2f} (at best {best:5.2f}), {word} {add:6.2f}, after the frame shut {100 * tw:3.0f} %; signal up {100 * s[a.start:n].mean():5.1f} %, quiet {100 * q[a.start:n].mean():5.1f} %; hold {hold:3d} (longest near {near.max() if len(near) else 0}); shut {100 * f.mean():5.1f} % in {len(rl)} stretches; '
              f'changes while shut: {ms.sum()} clocks, first {m1[:3].tolist()}')
        if len(m1) and a.who:       # who changes then, and how long after the signal fell or before it rises
            b = np.asarray(act[m1]); c = sorted(((int((b[:, i >> 3] >> (i & 7) & 1).sum()), m.replace('dec_host.u_dec', 'D')) for i, m in enumerate(mods) if re.search(rx, m)), reverse=True)[:a.who]
            up = np.flatnonzero(s); nx = np.searchsorted(up, m1); before = np.where(nx < len(up), up[np.minimum(nx, max(0, len(up) - 1))] - m1 if len(up) else 1 << 30, 1 << 30)
            print('      ' + ', '.join(f'{m} {k}' for k, m in c if k) + f'; {int((before <= 8).sum())} of them at most 8 clocks before the signal rises, {int((before <= 64).sum())} at most 64')

    print(f'the gates that say "adds", together: {total:.1f} mW')


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter); s = p.add_subparsers(dest='cmd', required=True)
    q = s.add_parser('build'); q.add_argument('checkout'); q.add_argument('work'); q.add_argument('--keep', action='store_true', help='with the dec.json that is there'); q.add_argument('--jobs', type=int, default=2)
    q.add_argument('--threads', type=int, default=1); q.set_defaults(f=lambda a: (patch(), cb.build(a)))
    q = s.add_parser('run'); q.add_argument('work'); q.add_argument('rle'); q.add_argument('tag'); q.add_argument('--to', type=int, default=1 << 60); q.add_argument('--tail', type=int, default=0)
    q.add_argument('--trace', default=''); q.set_defaults(f=run)
    q = s.add_parser('report'); q.add_argument('work'); q.add_argument('tag'); q.add_argument('--tail', type=int, default=0, help='as in the run'); q.add_argument('--start', type=int, default=0, help='clocks before the frame'); q.set_defaults(f=report)
    q = s.add_parser('gates'); q.add_argument('work'); q.add_argument('tag'); q.add_argument('--tail', type=int, default=0); q.add_argument('--start', type=int, default=0); q.add_argument('--hold', type=int, default=0); q.add_argument('--who', type=int, default=0); q.add_argument('--only', default=''); q.set_defaults(f=gates)
    a = p.parse_args(); a.f(a)


if __name__ == '__main__':
    main()
