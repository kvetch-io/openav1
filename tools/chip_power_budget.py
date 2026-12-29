#!/usr/bin/env python3
"""chip_power_budget.py: activity of the whole decoder on a recorded window, for a power budget (K60-273; docs/chip-power.md says how far to trust it)

  chip_power_budget.py build <checkout> <work dir>                    a Verilator model of the checkout's decoder at the chip flow's parameters: the RTL through yosys as far
                                                                as the memories, every flip-flop word and every memory port replaced by a counting one
  chip_power_budget.py run <work dir> <rle> <tag> [--to N] [--every 8] [--tail N]     -> <work>/<tag>.raw, <tag>_tail.raw: counts of every word and port, a random one in --every
                                                                clocks; --tail: afterwards N clocks with the inputs held, counted apart
  chip_power_budget.py report <work dir> <chip dir> <energies> <tag>..  by block: register clock power without and with gates, memories (<energies>: CACTI's table), leakage of the cells

The difference to chip_power.py's census: the hierarchy stays (one model of a module, however many copies), so that 300,000 flip-flops can be built.
<rle>: the decoder's ports from chip_power_rec.py (block dec_host). Every output of every clock is compared with it."""
import argparse
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, 'tools'))
import chip_power as cp     # noqa: E402

KINDS = {'$dff': 'pow_dff', '$dffe': 'pow_dffe', '$sdff': 'pow_sdff', '$sdffe': 'pow_sdffe', '$sdffce': 'pow_sdffce'}
# a counting flip-flop word: edges with the enable on, words changed, bits changed
# (the clock is the top's own and the counts are one array of it: with a clock pin and counters of its own in each of 25,000 instances the C++
# was 450 MB and a file of it took a minute to compile)
FF = '''module {name} #(parameter WIDTH = 1) (input [31:0] ID, input EN, SRST, input [WIDTH-1:0] V, D, output logic [WIDTH-1:0] Q);
    initial Q = '0;
    always @(posedge pow_top.{clock}) begin : f
        automatic logic [WIDTH-1:0] d; automatic logic e;
        {body}
        if (pow_top.cnt_on) begin
            if (e) pow_top.en[ID] = pow_top.en[ID] + 1;
            if (d != Q) begin pow_top.ch[ID] = pow_top.ch[ID] + 1; pow_top.tg[ID] = pow_top.tg[ID] + 64'($countones(d ^ Q)); end
        end
        Q <= d;
    end
endmodule
'''
BODY = {'pow_dff': "d = D; e = 1'b1;", 'pow_dffe': 'e = EN; d = e ? D : Q;', 'pow_sdff': "d = SRST ? V : D; e = 1'b1;",
        'pow_sdffe': 'e = SRST | EN; d = SRST ? V : e ? D : Q;', 'pow_sdffce': 'e = EN; d = !e ? Q : SRST ? V : D;'}
# a memory port: accesses, bits (a write's enabled ones)
PORT = '''module pow_port{x} #(parameter W = 1, parameter B = 1) (input [31:0] ID, input [W-1:0] EN);
    always @(posedge pow_top.{clock}) if (pow_top.cnt_on && |EN) begin
        pow_top.ch[ID] = pow_top.ch[ID] + 1; pow_top.tg[ID] = pow_top.tg[ID] + 64'(W == 1 ? B : $countones(EN));
    end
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
#include <string>
#include <vector>
// stdin: "<inputs hex> <outputs hex> <n>"; arguments: to every tail
static void hex2w(const std::string& s, uint32_t* w, int n) {
    memset(w, 0, 4 * n); int b = 0;
    for (int i = (int)s.size() - 1; i >= 0; i--, b += 4) { int c = s[i]; c = c <= '9' ? c - '0' : (c | 32) - 'a' + 10; if (b / 32 < n) w[b / 32] |= (uint32_t)c << (b % 32); }
}
int main(int argc, char** argv) {
    long to = atol(argv[1]), every = atol(argv[2]), tail = atol(argv[3]);
    VerilatedContext* ctx = new VerilatedContext; ctx->commandArgs(argc, argv); Vpow_top* t = new Vpow_top(ctx);
    const int WI = (NI + 31) / 32, WO = (NO + 31) / 32; std::vector<uint32_t> v(WI), q(WO); std::string a, b; long n, k = 0, errs = 0, cmp = 0, cnt = 0, tcnt = 0; bool first = true; uint64_t r = 88172645463325252ull;
    t->clk = 0; t->clk2x = 0; t->phase = 0; t->cnt_on = 0;
    auto cycle = [&](bool check, bool tl) {
        // the new inputs are on: the clock's middle (clk2x's own edge, phase 1), then its end, where both clocks rise
        r ^= r << 13; r ^= r >> 7; r ^= r << 17; bool c = r % every == 0; t->cnt_on = c; if (c) (tl ? tcnt : cnt)++;
#ifdef TWO_CLOCKS
        t->clk2x = 0; t->phase = 1; t->eval(); t->clk = 0; t->clk2x = 1; t->eval(); t->clk2x = 0; t->phase = 0; t->eval();
#else
        t->clk = 0; t->eval();
#endif
        if (check) { cmp++; for (int i = 0; i < WO; i++) if (t->q[i] != q[i]) { if (errs++ < 5) printf("MISMATCH clock %ld word %d got %08x want %08x\n", k, i, t->q[i], q[i]); break; } }
        t->clk = 1; t->clk2x = 1; t->eval();
    };
    while (k < to && (std::cin >> a >> b >> n)) {
        hex2w(a, v.data(), WI); hex2w(b, q.data(), WO);
        for (int i = 0; i < WI; i++) t->v[i] = v[i];
        for (long i = 0; i < n && k < to; i++, k++) { cycle(k > 2, false); if (k % 200000 == 0) { printf("clock %ld errs %ld\n", k, errs); fflush(stdout); } }
    }
    svSetScope(svGetScopeFromName("TOP.pow_top")); t->dump("counts.raw");
    for (long i = 0; i < 64; i++) cycle(false, true); tcnt = 0; t->dump("skip.raw");
    for (long i = 0; i < tail; i++) cycle(false, true);
    t->dump("tail.raw"); t->final();
    printf("REPLAY: %ld clocks, %ld compared, %ld with differences -> %s; counted %ld and %ld of the tail\n", k, cmp, errs, errs == 0 && cmp ? "PASS" : "FAIL", cnt, tcnt);
    return errs != 0;
}
'''


def script(root, w):
    """bin/chip_synth.sh's own yosys steps up to the memories, less those that turn arithmetic into gates"""
    src = open(f'{root}/bin/chip_synth.sh').read()
    params = re.search(r'^  params=\((.*)\)$', src, re.M)[1].split()
    srcs = [f for f in subprocess.run([f'{root}/fpga/u200/build.sh', '--sources'], capture_output=True, text=True, check=True).stdout.split() if '/fpga/u200/' not in f]
    srcs += [f for f in (f'{root}/synth/chip/chip_ram_2rw.sv',) if os.path.exists(f)]        # (up to batch 34: the picture memory's stand-in)
    body = re.findall(r'^    echo "([^"]*)"$', src[src.index('echo "hierarchy -top $top"'):src.index('echo "synth -top $top')], re.M)
    plug = subprocess.run(f'ls -t {os.path.expanduser("~/chip/build")}/chip_mems-*.so | head -1', shell=True, capture_output=True, text=True).stdout.strip()
    out = [f'plugin -i {plug}', f"read_slang -D SYNTHESIS -D CHIP --allow-use-before-declare --keep-hierarchy {' '.join('-G ' + x for x in params)} --top dec_host {' '.join(srcs)}"]
    for x in body:
        x = x.replace('$top', 'dec_host').replace('$minbits', '1024')
        if x in ('booth', 'alumacc', 'arith_tree') or x.startswith('chip_mems -min_bits'):
            continue
        out.append(x)
    # the memories with a write port become macros as in the flow; a ROM stays a memory (its content is needed), its ports get counters
    out += ['select -set rw t:$mem_v2 r:WR_PORTS>0 %i', f'chip_mems -min_bits 1024 -report {w}/mems.tsv @rw', 'select -set ram t:$mem_v2 r:WR_PORTS>0 %i', 'memory_nordff @ram',
            'select -set ram t:$mem_v2 r:WR_PORTS>0 %i', 'memory_map @ram', 'opt_expr', 'opt_dff -simple-dffe', 'opt_clean', 'opt_dff', 'opt_clean -purge', f'write_json {w}/dec.json']
    return out, params


def build(a):
    root, w = os.path.abspath(a.checkout), os.path.abspath(a.work); os.makedirs(f'{w}/run/d', exist_ok=True)
    y, params = script(root, w); open(f'{w}/dec.ys', 'w').write('\n'.join(y) + '\n')
    if not os.path.exists(f'{w}/rtl'):
        os.symlink(f'{root}/rtl', f'{w}/rtl')
    if not (a.keep and os.path.exists(f'{w}/dec.json')):
        cp.sh([f'{cp.TC}/yosys', '-q', '-l', f'{w}/yosys.log', f'{w}/dec.ys'], log=f'{w}/yosys.out', cwd=f'{w}/run/d')
    j = json.load(open(f'{w}/dec.json')); mods = j['modules']; bits = lambda s: int(s, 2) if isinstance(s, str) else s
    words = open(f'{w}/words.tsv', 'w'); used = set(); total = nid = 0; ident = lambda: list(f'{nid:032b}'[::-1])
    for mn, m in mods.items():
        if not m['cells']:
            continue
        nets = {}
        for name, n in m['netnames'].items():
            for i, b in enumerate(n['bits']):
                x = (n.get('hide_name', 0), len(name), name, i, n['attributes'].get('src', ''))
                if b not in nets or x < nets[b]:
                    nets[b] = x
        cells, k = {}, 0; seen = set()
        fast = lambda clk: '_2x' if mn.startswith('chip_ram_2rw') or nets[clk][2] == 'clk2x' else ''       # batch 34's double-pumped picture memory
        for name, c in m['cells'].items():
            if c['type'] in KINDS:
                p, con = c['parameters'], c['connections']; q = con['Q']; best = nets[q[0]]
                if bits(p['CLK_POLARITY']) != 1:
                    sys.exit(f'chip_power_budget: {mn} {name}: falling edge')
                en = con.get('EN', ['1'])[0]; enn = '-' if 'EN' not in con else en if isinstance(en, str) else nets[en][2]
                rs = con.get('SRST', ['0'])[0]; ctl = (str(con.get('EN')), str(con.get('SRST')))
                uniq = {(b, *ctl) for b in con['D']} - seen; seen |= uniq      # bits that load the same net under the same enable: synthesis keeps one
                fast_ = fast(con['CLK'][0]); print(nid, 'F' + fast_, mn, f'ff{k}', c['type'], len(q), len(uniq), best[2], os.path.basename(best[4].split('|')[0]), enn, rs, sep='\t', file=words)
                nc = {'type': KINDS[c['type']], 'hide_name': 0, 'attributes': {}, 'parameters': {'WIDTH': f'{len(q):032b}'}, 'port_directions': {}, 'connections': {}}
                nc['connections'] = {'EN': con.get('EN', ['1']), 'SRST': con.get('SRST', ['0']), 'V': list(reversed(p['SRST_VALUE'])) if 'SRST_VALUE' in p else ['0'] * len(q), 'D': con['D'], 'Q': q}
                if 'SRST_VALUE' in p and len(p['SRST_VALUE']) != len(q):
                    sys.exit(f'chip_power_budget: {mn} {name}: reset value')
                nc['connections']['V'] = ['0' if x not in '01' else x for x in nc['connections']['V']]
                nc['port_directions'] = {x: 'output' if x == 'Q' else 'input' for x in nc['connections']}
                for port, pol in (('EN', 'EN_POLARITY'), ('SRST', 'SRST_POLARITY')):
                    if port in con and bits(p[pol]) == 0:
                        nc['type'] += '_n' + port[0].lower()          # (an inverted control: a kind of its own)
                nc['connections']['ID'] = ident(); nc['port_directions']['ID'] = 'input'; nid += 1; nc['type'] += fast_; used.add(nc['type']); cells[f'ff{k}'] = nc; k += 1; total += len(uniq)
            elif c['type'] in ('$adff', '$aldff', '$dlatch', '$adffe', '$dffsr'):
                sys.exit(f"chip_power_budget: {mn} {name}: {c['type']} not handled")
            else:
                cells[name] = c
                if c['type'].startswith('csram_'):
                    for port in sorted(x for x in c['connections'] if re.fullmatch(r'[RW]\d+_EN', x)):
                        e = c['connections'][port]; other = c['connections'][port[:-2] + ('Q' if port[0] == 'R' else 'D')]
                        fast_ = fast(c['connections'][port[:-2] + 'CLK'][0]); print(nid, 'P' + fast_, mn, c['type'], port[:-3], len(other), sep='\t', file=words)
                        cells[f"mp_{c['type']}_{port[:-3]}"] = {'type': 'pow_port' + fast_, 'hide_name': 0, 'attributes': {}, 'parameters': {'W': f'{len(e):032b}', 'B': f'{len(other):032b}'},
                                                               'port_directions': {'ID': 'input', 'EN': 'input'}, 'connections': {'ID': ident(), 'EN': e}}; nid += 1
                elif c['type'] == '$mem_v2':
                    p = c['parameters']; nr, wd, ab = bits(p['RD_PORTS']), bits(p['WIDTH']), bits(p['ABITS'])
                    for r in range(nr):
                        if p['RD_CLK_ENABLE'][::-1][r] == '1':
                            print(nid, 'P', mn, f"rom{bits(p['SIZE'])}x{wd}_{len(cells)}", f'R{r}', wd, sep='\t', file=words)
                            cells[f"mp_rom{bits(p['SIZE'])}x{wd}_{len(cells)}_R{r}"] = {'type': 'pow_port', 'hide_name': 0, 'attributes': {}, 'parameters': {'W': f'{1:032b}', 'B': f'{wd:032b}'},
                                'port_directions': {'ID': 'input', 'EN': 'input'}, 'connections': {'ID': ident(), 'EN': [c['connections']['RD_EN'][r]]}}; nid += 1
        m['cells'] = cells
    words.close(); json.dump(j, open(f'{w}/mon.json', 'w')); open(f'{w}/shift.v', 'w').write(cp.SHIFT)
    # the hierarchy: path -> module, for the report
    top = 'dec_host'; path_of = {}
    with open(f'{w}/hier.tsv', 'w') as f:
        st = [(top, top)]
        while st:
            path, mn = st.pop(); print(path, mn, sep='\t', file=f)
            if path_of.setdefault(mn, path) != path:
                sys.exit(f'chip_power_budget: {mn} is there twice, its counts would be added')
            st += [(f'{path}.{n}', c['type']) for n, c in mods[mn]['cells'].items() if c['type'] in mods and mods[c['type']]['cells']]
    del j, mods, m, cells, nets
    print(f'{total} flip-flop bits a module once (duplicates left out)', flush=True)
    cp.sh([f'{cp.TC}/yosys', '-q', '-p', f'read_json {w}/mon.json; bwmuxmap; techmap -map {w}/shift.v; opt_clean; write_verilog -noattr {w}/dec.v'], log=f'{w}/wv.out')
    ffs = ''.join(PORT.replace('{x}', x).replace('{clock}', c) for x, c in (('', 'clk'), ('_2x', 'clk2x')))
    for t in sorted(used):
        b = BODY[re.sub(r'(_n[es])*(_2x)?$', '', t)]
        b = re.sub(r'\bEN\b', '(~EN)', b) if '_ne' in t else b
        b = re.sub(r'\bSRST\b', '(~SRST)', b) if '_ns' in t else b
        ffs += FF.replace('{name}', t).replace('{body}', b).replace('{clock}', 'clk2x' if t.endswith('_2x') else 'clk')
    open(f'{w}/ffs.sv', 'w').write(ffs); open(f'{w}/main.cpp', 'w').write(MAIN)
    # arrays read without a clock at a registered address: yosys takes the register into the port, whose read must then give what is written in the same
    # clock. The macro of the chip flow does not say so (59 of batch 35's), the decoder needs it
    # (or a bypass written beside the read, which yosys makes the same port property of: "transparent")
    log = open(f'{w}/yosys.log').read(); late = set(re.findall(r"^Checking read port address `(\S+?)'\[(\d+)\] in module `(\S+?)': merged address FF", log, re.M))
    late |= set(re.findall(r"^Checking read port `(\S+?)'\[(\d+)\] in module `(\S+?)': merging output FF to cell\.\n(?:    Write port \d+: .*\n)*?    Write port \d+: transparent", log, re.M))
    through = {(f[1], int(n)) for f in (l.split('\t') for l in open(f'{w}/mems.tsv')) for m, n, mod in late if mod == '\\' + f[2] and m in (f[3], '\\' + f[3])}
    print(len({m for m, _ in through}), 'memory macros read what is written in the same clock', flush=True)
    fastm = {f[1] for f in (l.split('\t') for l in open(f'{w}/mems.tsv')) if f[2].startswith('chip_ram_2rw')}
    ms = re.split(r'(?=^module )', cp.mem_models(f'{w}/mems.tsv', counters=False, through=through), flags=re.M)
    open(f'{w}/mems.sv', 'w').write(''.join(re.sub(r'@\(posedge \w+\)', f"@(posedge pow_top.{'clk2x' if x.split()[1] in fastm else 'clk'})", x) for x in ms if x))
    sys.path.insert(0, f'{root}/tools'); ins, outs = cp.ports('dec_host') if root == ROOT else ports_of(root)
    two = 'clk2x' in dict(ins); ni, no = sum(x for _, x in ins), sum(x for _, x in outs); pad = lambda n: (n + 31) // 32 * 32
    skip = ('clk2x', 'phase'); decl = ''.join(f"    wire [{x-1}:0] {'r_' if n in skip else ''}{n};\n" for n, x in ins + outs)
    con = ', '.join(f'.{n}({n})' for n, _ in ins + outs)
    open(f'{w}/pow_top.sv', 'w').write(f"""module pow_top (input clk, clk2x, phase, cnt_on, input [{pad(ni)-1}:0] v, output [{pad(no)-1}:0] q);
{decl}    assign {{{', '.join(('r_' if n in skip else '') + n for n, _ in ins)}}} = v[{ni-1}:0];
    assign q = {pad(no)}'({{{', '.join(n for n, _ in outs)}}});
    longint en [{nid}], ch [{nid}], tg [{nid}]; int fd;      // (blocking assignments: each entry belongs to one instance)
    initial for (int i = 0; i < {nid}; i++) begin en[i] = 0; ch[i] = 0; tg[i] = 0; end
    // the counts so far, at the end of the window and of the tail
    export "DPI-C" function dump;
    function void dump(input string name);
        fd = $fopen(name, "w"); for (int i = 0; i < {nid}; i++) begin $fdisplay(fd, "%0d %0d %0d %0d", i, en[i], ch[i], tg[i]); en[i] = 0; ch[i] = 0; tg[i] = 0; end
        $fclose(fd);
    endfunction
    dec_host dut (.clk(clk), {con});
endmodule
""")
    wn = ['-Wno-fatal', '-Wno-lint', '-Wno-style', '-Wno-UNOPTFLAT', '-Wno-MULTITOP', '-Wno-TIMESCALEMOD', '--no-assert-case', '--no-assert']
    cp.sh([cp.VER, '--cc', '--exe', '--build', '-j', str(a.jobs), '-O3', '--threads', str(a.threads), '--x-assign', 'fast', '--x-initial', 'fast', '--output-split', '20000', '--output-groups', '0', '-MAKEFLAGS', 'OPT_FAST=-O1', '-MAKEFLAGS', 'OPT_SLOW=-O0', '--top-module', 'pow_top', *wn, '-CFLAGS',
           f'-O1 -DNI={ni} -DNO={no}' + (' -DTWO_CLOCKS' if two else ''), '--Mdir', f'{w}/obj', f'{w}/main.cpp', f'{w}/pow_top.sv', f'{w}/dec.v', f'{w}/ffs.sv', f'{w}/mems.sv'], log=f'{w}/ver.log')
    print(f"built in {w}, {'two clocks' if two else 'one clock'}")


def ports_of(root):
    """the port list as that checkout has it"""
    p = subprocess.run([sys.executable, '-c', "import sys; sys.path.insert(0, 'tools'); from chip_power_rec import ports; import json; print(json.dumps(ports('dec_host')))"], cwd=root, capture_output=True, text=True, check=True)
    return [[tuple(x) for x in y] for y in json.loads(p.stdout)]


def run(a):
    w = os.path.abspath(a.work); d = f'{w}/r_{a.tag}'; os.makedirs(d, exist_ok=True)
    p = subprocess.Popen(['zstdcat', a.rle], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    r = subprocess.run([f'{w}/obj/Vpow_top', str(a.to), str(a.every), str(a.tail)], stdin=p.stdout, stdout=open(f'{w}/{a.tag}.log', 'w'), cwd=d); p.kill(); print(open(f'{w}/{a.tag}.log').read()[-900:])
    os.replace(f'{d}/counts.raw', f'{w}/{a.tag}.raw'); os.replace(f'{d}/tail.raw', f'{w}/{a.tag}_tail.raw'); sys.exit(r.returncode)


# ---------------------------------------------------------------- the budget
# block: what its instances' paths contain; the first that fits
BLOCKS = [('msac (4)', r'\.u_msac(\.|$)'), ('blk_syntax (4)', r'u_ts\.g_e\[\d\]\.u_ts\.u_blk(\.|$)'), ('coef_rd (4)', r'\.u_coef(\.|$)'), ('blk_ctx (4)', r'u_ts\.g_e\[\d\]\.u_ts\.u_ctx(\.|$)'),
          ('tile engines, rest', r'^dec_host\.u_dec\.u_ts(\.|$)'), ('itx2d', r'\.u_rc\.(\S*\.)?u_itx(\.|$)'), ('ipred', r'\.u_rc\.(\S*\.)?u_ip(\.|$)'), ('mc_filt (2)', r'\.u_rc\.\S*u_mc(\.|$)'),
          ('recon_top, rest', r'^dec_host\.u_dec\.u_rc(\.|$)'), ('cdef_stream (3)', r'\.u_fc\.\S*\.u_cdef(\.|$)'), ('lr_stream (3)', r'\.u_fc\.\S*\.u_lr(\.|$)'), ('lf_stream (3)', r'\.u_fc\.\S*\.u_lf(\.|$)'),
          ('sr_stream (3)', r'\.u_fc\.\S*\.u_sra(\.|$)'), ('fc_top, rest', r'^dec_host\.u_dec\.u_fc(\.|$)'), ('picture ring fb2', r'\.u_fb2(\.|$)'), ('row store', r'\.u_rs(\.|$)'), ('dec_top and dec_host, rest', r'')]


def block_of(path):
    return next(n for n, r in BLOCKS if re.search(r, path))


def counted(work):
    """the ids of the memory ports that have a counter. A port whose enable is a constant has none: yosys drops a monitor that no signal reaches.
    Those are reads in every clock (235 and 318 macro ports of the two decoders, all with the constant 1, and 18 ROMs), and activity() counts them so"""
    return {int(x) for m in re.findall(r"pow_port(?:_2x)? #\([^;]*?\) \S+ \(\s*(.*?)\);", open(f'{work}/dec.v').read(), re.S) for x in re.findall(r"\.ID\(32'd(\d+)\)", m)}


def activity(work, tag):
    """[(block, path, register, bits, enable key, edges, on, changed, toggles)], [(block, path, macro, port, bits, edges, accesses, bits accessed)]; clocks counted"""
    n = re.search(r'counted (\d+) and (\d+)', open(f"{work}/{tag.replace('_tail', '')}.log").read()); clocks = int(n[2 if tag.endswith('_tail') else 1])
    path = {m: p for p, m in (l.rstrip('\n').split('\t') for l in open(f'{work}/hier.tsv'))}; ff, mp = [], []; seen = counted(work)
    for l, c in zip(open(f'{work}/words.tsv'), open(f'{work}/{tag}.raw')):
        f = l.rstrip('\n').split('\t'); i, e, ch, tg = map(int, c.split()); edges = clocks * (2 if f[1].endswith('_2x') else 1); par = path[f[2]]; b = block_of(par)
        if i != int(f[0]):
            sys.exit('chip_power_budget: the counts and words.tsv do not belong together')
        if f[1][0] == 'F':
            _, _, _, _, kind, wd, uniq, name, src, en, rs = f; ff.append((b, par, f'{name} {src}', int(uniq), (par, en, kind), edges, e, ch, tg * int(uniq) / int(wd)))
        else:
            if i not in seen:
                if f[4][0] != 'R' or ch:
                    sys.exit(f'chip_power_budget: {f[3]} {f[4]} has no counter and is not a read in every clock')
                ch, tg = edges, edges * int(f[5])
            mp.append((b, par, f[3], f[4], int(f[5]), edges, ch, tg))
    return ff, mp, clocks


def registers(ff, clocks, mhz=330, minimum=8):
    """mW by block: every flip-flop clocked; with gates; bits, gated bits, gates, toggles a clock, mean duty of the gated"""
    u = mhz * 1e-6 / clocks      # fJ a window -> mW
    r = {}; g = {}
    for b, par, name, bits, key, n, e, c, tg in ff:
        x = r.setdefault(b, dict(all=0., gated=0., bits=0, gbits=0, gates=0, tog=0., load=0., gclk=0.)); x['bits'] += bits; ch = tg * (cp.E_CHANGE - cp.E_KEEP) * u
        x['all'] += n * bits * (cp.E_KEEP + cp.E_PIN) * u + ch; x['tog'] += tg / clocks; y = g.setdefault((b, *key), [0, 0, 0, 0, 0.]); y[0] += bits; y[1] = max(y[1], n); y[2] = max(y[2], e); y[4] += ch
    for (b, par, en, kind), (bits, n, e, _, ch) in g.items():
        x = r[b]; ng = -(-bits // cp.GATE_BITS)
        if kind in ('$dffe', '$sdffe', '$sdffce') and bits >= minimum:
            x['gated'] += (e * bits * (cp.E_KEEP + cp.E_PIN) + ng * (cp.E_GATE_ON * e + cp.E_GATE_OFF * (n - e))) * u + ch; x['gbits'] += bits; x['gates'] += ng; x['load'] += e * bits / clocks; x['gclk'] += ng * (cp.E_GATE_ON * e + cp.E_GATE_OFF * (n - e)) * u
        else:
            x['gated'] += n * bits * (cp.E_KEEP + cp.E_PIN) * u + ch
    return r


def energies(tsv):
    """CACTI's table (docs/chip-power.md): (width, depth, ports) -> {design: (pieces, banks, read pJ, write pJ, leakage mW)}, a piece each"""
    t = {}
    for l in open(tsv).read().splitlines()[1:]:
        w, d, p, n, b, v, rd, wr, lk, *_ = l.split('\t'); t.setdefault((int(w), int(d), p), {})[v] = (int(n), int(b), float(rd), float(wr), float(lk))
    return t


def memories(work, mp, clocks, table, design, mhz=330):
    """[(block, path, macro, kind, bits of the macro, read mW, write mW, leakage mW, read duty, write duty)]"""
    desc = {}
    for l in open(f'{work}/mems.tsv').read().splitlines()[1:]:
        f = l.split('\t')
        if f[0] == 'SRAM':
            desc[f[1]] = (int(f[4]), int(f[5]), '1' if len(f) > 12 and f[12] == '1' else f"{f[11].count('sR')}r1w")
    out = {}
    for b, par, mac, port, pb, n, a, bb in mp:
        if mac.startswith('rom'):
            d, w = map(int, re.match(r'rom(\d+)x(\d+)', mac).groups()); ps = '1'
            if w * d < 1024:
                continue
        else:
            w, d, ps = desc[mac]
        pieces, banks, rd, wr, lk = table[w, d, ps][design]; x = out.setdefault((par, mac), [b, par, mac, f'{d} x {w} {ps}', w * d, 0., 0., pieces * banks * lk, 0., 0.])
        e = bb / w * pieces * (rd if port[0] == 'R' else wr) * mhz * 1e-3 / clocks      # pJ x MHz = uW; a port of several words, a write of part of one: by the bits
        x[5 if port[0] == 'R' else 6] += e; x[8 if port[0] == 'R' else 9] += a / clocks
    return list(out.values())


def cells(chip):
    """from the mapped netlist: (leakage mW, logic um2) by block"""
    lib = open(f'{chip}/lib/NangateOpenCellLibrary_typical.lib').read(); leak, area = {}, {}
    for m in re.finditer(r'\n\s*cell\s*\((\w+)\)\s*\{(.*?)(?=\n\s*cell\s*\(|\Z)', lib, re.S):
        v = [re.search(x + r'\s*:\s*([\d.]+)', m[2]) for x in (r'cell_leakage_power', r'\n\s*area')]; leak[m[1]], area[m[1]] = (float(x[1]) if x else 0. for x in v)
    mods, cur = {}, None
    for l in open(f'{chip}/netlist_rd.v'):
        m = re.match(r'module (\S+)', l)
        if m:
            cur = mods.setdefault(m[1].lstrip('\\').rstrip('('), [{}, []]); continue
        m = re.match(r'\s+(\\?\S+)\s+(\\\S+|\w+)\s*\(', l)
        if m and cur is not None and m[1] not in ('input', 'output', 'wire', 'assign'):
            t = m[1].lstrip('\\')
            if t in leak:
                x = cur[0].setdefault(m[2].lstrip('\\').replace('/', '.').rpartition('.')[0], [0., 0.])      # a flattened netlist: the instance names keep the path
                x[0] += leak[t] * 1e-6; x[1] += 0 if t.startswith(('DFF', 'CLKGATE')) else area[t]
            else:
                cur[1].append((m[2].lstrip('\\').replace('/', '.'), t))
    r = {}; st = [('dec_host', 'dec_host')]
    while st:
        p, t = st.pop(); st += [(f'{p}.{n}', q) for n, q in mods[t][1] if q in mods]
        for n, (l, u) in mods[t][0].items():
            x = r.setdefault(block_of(f'{p}.{n}' if n else p), [0., 0.]); x[0] += l; x[1] += u
    return r


def report(a):
    lk = cells(a.chip); tab = energies(a.energies)
    for tag in a.tags:
        ff, mp, n = activity(a.work, tag)
        if not n:
            continue
        r = registers(ff, n, a.mhz); m = {d: memories(a.work, mp, n, tab, d, a.mhz) for d in ('mid', 'high')}
        print(f"\n{tag}: {n} clocks counted\n{'block':28s} {'bits':>7s} {'gated':>7s} {'gates':>6s} {'reg all':>8s} {'reg gat':>8s} {'of it cg':>8s} {'tog/clk':>8s} {'log um2':>9s} {'leak':>6s} {'mem rd':>7s} {'mem wr':>7s} {'mem lk':>7s} {'hi rd':>7s} {'hi wr':>7s} {'hi lk':>7s}")
        tot = [0.] * 15
        for b, _ in BLOCKS:
            x = r.get(b, dict(all=0, gated=0, bits=0, gbits=0, gates=0, tog=0, gclk=0)); mm = [sum(y[i] for y in m[d] if y[0] == b) for d in ('mid', 'high') for i in (5, 6, 7)]
            v = [x['bits'], x['gbits'], x['gates'], x['all'], x['gated'], x['gclk'], x['tog'], lk.get(b, [0, 0])[1], lk.get(b, [0, 0])[0], *mm]; tot = [p + q for p, q in zip(tot, v)]
            print(f'{b:28s} {v[0]:7.0f} {v[1]:7.0f} {v[2]:6.0f} {v[3]:8.2f} {v[4]:8.2f} {v[5]:8.2f} {v[6]:8.0f} {v[7]:9.0f} {v[8]:6.2f} ' + ' '.join(f'{x:7.2f}' for x in v[9:]))
        v = tot; print(f'{"total":28s} {v[0]:7.0f} {v[1]:7.0f} {v[2]:6.0f} {v[3]:8.2f} {v[4]:8.2f} {v[5]:8.2f} {v[6]:8.0f} {v[7]:9.0f} {v[8]:6.2f} ' + ' '.join(f'{x:7.2f}' for x in v[9:]))
        g = {}
        for y in m['mid']:
            q = g.setdefault((y[0], y[3], re.sub(r'\[\d+\]', '[*]', y[1])[-60:]), [0, 0., 0., 0., 0., 0.]); q[0] += 1; q[1] += y[5]; q[2] += y[6]; q[3] += y[7]; q[4] += y[8]; q[5] += y[9]
        print('memories, the 25 largest: block, depth x width ports, where: how many, read mW, write mW, leakage mW, mean read duty, write duty')
        for k, q in sorted(g.items(), key=lambda t: -t[1][1] - t[1][2])[:25]:
            print(f'  {k[0]:26s} {k[1]:18s} {q[0]:4d} {q[1]:7.2f} {q[2]:7.2f} {q[3]:6.2f} {q[4] / q[0]:7.3f} {q[5] / q[0]:7.3f}  {k[2]}')
        h = {}
        for b, par, name, bits, key, nn, e, c, tg in ff:
            gated = key[2] in ('$dffe', '$sdffe', '$sdffce'); q = h.setdefault((b, name), [0, 0., 0., 0., key[1]]); q[0] += bits; q[1] += bits * (e if gated else nn); q[2] += bits * c; q[3] += bits * nn
        w = lambda x: x * (cp.E_KEEP + cp.E_PIN) * a.mhz * 1e-6 / n
        print('registers, the 40 that are clocked most with an unchanged word, gates on: block, register: bits, mW clocked, of it changing, share of the clocks, enable')
        for k, q in sorted(h.items(), key=lambda t: t[1][2] - t[1][1])[:40]:
            print(f'  {k[0]:26s} {q[0]:6d} {w(q[1]):7.2f} {w(q[2]):7.2f} {q[1] / max(q[3], 1):6.3f}  {k[1][:60]}  {q[4][:40]}')


# logic: mW at 330 MHz (glitches in, no wires) for each register bit that toggles in a clock, from 1,500 clocks of the block's own gates
# (docs/chip-power.md); a block that is not here takes the middle one, and the ends as its range
LOGIC = {'msac (4)': 0.097, 'blk_syntax (4)': 0.084, 'coef_rd (4)': 0.19, 'itx2d': 0.029, 'mc_filt (2)': 0.0215, 'cdef_stream (3)': 0.082, 'lr_stream (3)': 0.137}
LOGIC_REST = (0.02, 0.08, 0.19)
TREE = 1.2 / 2.6        # clock tree beside the registers' clock power, both clocked: msac placed, the only one there is


def budget(a):
    """one table by block and kind: `working` over the window, `frame` with the rest of 1/60 s idle (the tail of --idle)"""
    lk = cells(a.chip); tab = energies(a.energies); per = a.mhz * 1e6 / 60

    def table(tag):
        ff, mp, n = activity(a.work, tag); r = registers(ff, n, a.mhz); m = memories(a.work, mp, n, tab, a.design, a.mhz); out = {}
        for b, _ in BLOCKS:
            x = r.get(b); reg = x['gated' if a.gates else 'all'] if x else 0.; t = x['tog'] if x else 0.; k = LOGIC.get(b, LOGIC_REST[1]); y = [q for q in m if q[0] == b]
            out[b] = [reg, reg * TREE, t * k * a.mhz / 330, sum(q[5] + q[6] for q in y), lk.get(b, [0, 0])[0], sum(q[7] for q in y), t * (LOGIC.get(b, LOGIC_REST[0])), t * (LOGIC.get(b, LOGIC_REST[2]))]
        return out
    idle = table(a.idle)
    for tag, work in (x.split(':') for x in a.tags):
        t = table(tag); f = int(work) / per
        if f > 1:
            sys.exit(f'chip_power_budget: {tag}: {work} clocks do not fit in {per:.0f}')
        for name, g in (('working', lambda b, i: t[b][i]), (f'1/60 s, {100 * f:.0f} % of it working', lambda b, i: f * t[b][i] + (1 - f) * idle[b][i])):
            print(f"\n{tag}, {name}, {'clock gates' if a.gates else 'no clock gates'}, mW\n| block | registers | clock tree | logic | memories | leakage, logic | leakage, memories | all |\n|---|---:|---:|---:|---:|---:|---:|---:|"); tot = [0.] * 8
            for b, _ in sorted(BLOCKS, key=lambda q: -sum(g(q[0], i) for i in range(6))):
                v = [g(b, i) for i in range(8)]; tot = [p + q for p, q in zip(tot, v)]; print(f'| {b} | ' + ' | '.join(f'{x:.1f}' for x in [*v[:6], sum(v[:6])]) + ' |')
            print('| **all** | ' + ' | '.join(f'{x:.1f}' for x in [*tot[:6], sum(tot[:6])]) + f' |\nlogic from {tot[6]:.0f} to {tot[7]:.0f}')


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter); s = p.add_subparsers(dest='cmd', required=True)
    q = s.add_parser('build'); q.add_argument('checkout'); q.add_argument('work'); q.add_argument('--keep', action='store_true', help='with the dec.json that is there'); q.add_argument('--jobs', type=int, default=2)
    q.add_argument('--threads', type=int, default=1); q.set_defaults(f=build)
    q = s.add_parser('run'); q.add_argument('work'); q.add_argument('rle'); q.add_argument('tag'); q.add_argument('--to', type=int, default=1 << 60); q.add_argument('--every', type=int, default=8)
    q.add_argument('--tail', type=int, default=0); q.set_defaults(f=run)
    q = s.add_parser('report'); q.add_argument('work'); q.add_argument('chip'); q.add_argument('energies'); q.add_argument('tags', nargs='+'); q.add_argument('--mhz', type=float, default=330); q.set_defaults(f=report)
    q = s.add_parser('budget'); q.add_argument('work'); q.add_argument('chip'); q.add_argument('energies'); q.add_argument('idle', help='the tag of a tail'); q.add_argument('tags', nargs='+', help='<tag>:<clocks the frame takes>')
    q.add_argument('--mhz', type=float, default=330); q.add_argument('--design', default='mid'); q.add_argument('--gates', action='store_true'); q.set_defaults(f=budget)
    a = p.parse_args(); a.f(a)


if __name__ == '__main__':
    main()
