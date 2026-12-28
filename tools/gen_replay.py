#!/usr/bin/env python3
"""Generate a gate-level replay testbench for a block from its port list.

  tools/gen_replay.py rtl/<block>.sv [--clk clk] [--param NAME=VAL ...] [--gate VALID:sig,sig,...] > tb/gate/replay_<block>.sv

The testbench drives per-cycle input vectors (tools/vcd2vec.py, inputs in port order, clk excluded) and compares every
output each cycle; outputs listed after --gate are compared only when the named output is 1 in the recorded vector
(for registers that are don't-care while idle); output bits listed after --gate-in are compared only when a named input
bit was 1 a given number of cycles earlier (a read port's data after its request). Prints the vcd2vec --in/--out lists to stderr. Parameters are taken
from their defaults unless overridden. The ports are read by slang (env.sh's toolchain); one of a shape not handled here is refused by
its name."""
import re, sys, argparse, glob, json, os, shutil, subprocess, tempfile

ap = argparse.ArgumentParser()
ap.add_argument('src'); ap.add_argument('--clk', default='clk'); ap.add_argument('--param', action='append', default=[])
ap.add_argument('--maxv', type=int, default=800000, help='vector capacity (a whole-decoder multi-frame recording is ~700k cycles)')
ap.add_argument('--gate', action='append', default=[], help='VALID:sig,sig — compare those outputs only when VALID is 1 in the recorded vector (repeatable; an output under several gates is compared when any is 1)')
ap.add_argument('--gate-in', action='append', default=[], help='IN[bit]@LAT:out[hi:lo],out — compare those output bits only when input bit IN[bit] '
                'was 1 in the vector LAT cycles earlier (a read port whose data is defined only for a request: '
                're[0]@2:rdata[11:0]); bits of the output outside the slices stay compared every cycle')
a = ap.parse_args()
def refuse(why): sys.exit(f'gen_replay: {a.src}: {why}')
strip = lambda s: re.sub(r'//[^\n]*', '', s)
m = re.search(r'\bmodule\s+(\w+)', strip(open(a.src).read()))
if not m: refuse('no module in it')
name = m.group(1)
# The port list as slang elaborates it (2026-12-27, WF-14; before, regular expressions here, which could not read 11 of the modules):
# names, widths at these parameters, struct members, array ranges. SYNTHESIS is defined, as for the netlist; the ports that only the
# simulation has stay open in the RTL control.
slang = shutil.which('slang') or os.path.join(os.path.dirname(os.path.abspath(__file__)), '../toolchain/oss-cad-suite/bin/slang')
pkgs = {os.path.splitext(os.path.basename(f))[0]: f for f in sorted(glob.glob(os.path.join(os.path.dirname(a.src), '*pkg*.sv')))}
def run_slang(*args):
    with tempfile.TemporaryDirectory() as d:
        try: r = subprocess.run([slang, '--ignore-unknown-modules', '--allow-use-before-declare', '-Wno-multiple-always-assigns', *args, '--ast-json', d + '/ast.json', '--ast-json-detailed-types'],
                                capture_output=True, text=True)
        except OSError as e: refuse(f'cannot run slang ({e}); source env.sh')
        if r.returncode:
            sys.stderr.write(r.stdout + r.stderr); refuse('slang does not elaborate it: ' + next((l for l in (r.stdout + r.stderr).splitlines() if 'error:' in l), f'rc {r.returncode}'))
        return json.load(open(d + '/ast.json'))
def port_nodes(*opts):
    """the module's ports, submodules left unknown"""
    top = run_slang('--top', name, *[f'-G{x}' for x in a.param], *opts, *pkgs.values(), a.src, '--ast-json-scope', name)
    out = [x for x in top['body']['members'] if x['kind'].endswith('Port')]
    for x in out:
        if x['kind'] != 'Port' or x['direction'] not in ('In', 'Out'): refuse(f"port {x['name']}: {x['kind']} {x.get('direction', '')} is not handled")
    return out
aliases = {}    # a named type is written as "<address> <package>::<name>"
def package_types():
    """the types of the packages that define some (the others are tables, 60 MB of AST), with the packages these use"""
    text = {p: strip(open(f).read()) for p, f in pkgs.items()}
    use = [p for p in text if re.search(r'\btypedef\b', text[p])]
    for p in use: use += [q for q in dict.fromkeys(re.findall(r'\b(\w+)::', text[p])) if q in text and q not in use]
    def walk(o, pkg):
        if isinstance(o, dict):
            if o.get('kind') == 'Package': pkg = o['name']
            if o.get('kind') == 'TypeAlias': aliases[f"{pkg}::{o['name']}"] = o['target']
            for v in o.values(): walk(v, pkg)
        elif isinstance(o, list):
            for v in o: walk(v, pkg)
    walk(run_slang(*[pkgs[p] for p in use]), '')
def resolve(t, port):
    while isinstance(t, str) or t['kind'] == 'TypeAlias':
        if isinstance(t, dict): t = t['target']; continue
        if not aliases: package_types()
        k = t.split()[-1]
        if k not in aliases: refuse(f'port {port}: type {t} is not handled')
        t = aliases[k]
    return t
def dims_of(t, port):
    """(unpacked ranges, packed ranges, element type), the outermost range first"""
    un, pk = [], []
    t = resolve(t, port)
    while t['kind'] in ('FixedSizeUnpackedArrayType', 'PackedArrayType'):
        (pk if t['kind'] == 'PackedArrayType' else un).append(tuple(int(x) for x in t['range'].strip('[]').split(':')))
        t = resolve(t['elementType'], port)
    return un, pk, t
def fields(t): return [x for x in t['members'] if x['kind'] == 'Field']
def type_width(t, port):
    un, pk, e = dims_of(t, port)
    n = 1
    for l, r in un + pk: n *= abs(l - r) + 1
    if e['kind'] == 'ScalarType': return n
    if e['kind'] == 'EnumType': return n * type_width(e['baseType'], port)
    if e['kind'] == 'PackedStructType': return n * sum(type_width(f['type'], port) for f in fields(e))
    if e['kind'] == 'PackedUnionType': return n * type_width(fields(e)[0]['type'], port)     # until 2026-12-27 counted as 1 bit: blk_rec_t was 231 wide, not 638
    refuse(f"port {port}: type {e['kind']} is not handled")
def leaf_fields(t, prefix, hi):
    """Vivado flattens a struct port into one port per leaf field named \\port[f] (nested: \\port[f][g]):
    [(escaped_name, hi, lo)] with bit positions in the packed vector. A union is one port."""
    out = []
    for f in fields(t):
        w = type_width(f['type'], prefix); un, pk, e = dims_of(f['type'], prefix); nm = f"{prefix}[{f['name']}]"
        if e['kind'] == 'PackedStructType' and not pk: out += leaf_fields(e, nm, hi)
        elif len(pk) > 1 or (pk and e['kind'] != 'ScalarType'): refuse(f'port {nm}: a field with several dimensions is not handled')
        else: out.append((nm, hi, hi - w + 1))
        hi -= w
    return out
ins, outs = [], []
port_struct = {}
port_dims = {}
unpacked = {}   # port -> its unpacked ranges
for x in port_nodes('-DSYNTHESIS'):
    pname = x['name']; un, pk, e = dims_of(x['type'], pname)
    if un and e['kind'] == 'PackedStructType': refuse(f'port {pname}: an unpacked array of structs is not handled')
    # Several dimensions ([2:0][5:0]: the filter chain's per-plane ports; or unpacked, x [4]): the harness holds them as one
    # vector, the funcsim netlist has one port per element of the outer dimensions (\\bk_row[2] , width of the last one).
    # The element with the highest index is the vector's top one, as tools/vcd2vec.py puts an unpacked port's elements together.
    if un and len(pk) > 1: refuse(f'port {pname}: an unpacked array of elements with several dimensions is not handled')
    if un: unpacked[pname] = un
    rngs = [(max(r), min(r)) for r in un] + pk
    if (un and not pk) or (pk and e['kind'] == 'PackedStructType'): rngs.append((type_width(e, pname) - 1, 0))      # structs: a port per element and field, \\rd_info[2][bsize]
    sg = e.get('isSigned', False) if e['kind'] == 'ScalarType' else False
    (ins if x['direction'] == 'In' else outs).append((pname, type_width(x['type'], pname), sg))
    port_struct[pname] = e if e['kind'] == 'PackedStructType' else None
    port_dims[pname] = rngs if len(rngs) >= 2 else None
sim_only = [x['name'] for x in port_nodes() if x['name'] not in port_dims]
ins_v = [p for p in ins if p[0] != a.clk]
gates = {}      # output -> [valid signals]
for g in a.gate:
    v, outs_g = g.split(':')
    for o in outs_g.split(','): gates.setdefault(o, []).append(v)
gated = list(gates)
NI = sum(w for _, w, _ in ins_v); NO = sum(w for _, w, _ in outs)
print(f"--in {','.join(p for p, _, _ in ins_v)} --out {','.join(p for p, _, _ in outs)}   # NI={NI} NO={NO}", file=sys.stderr)
def decl(p, w, s): return f"logic {'signed ' if s else ''}{f'[{w-1}:0] ' if w > 1 else ''}{p};"
# bit positions of outputs within the packed vector (MSB first)
pos = {}; off = NO
for p, w, _ in outs: off -= w; pos[p] = (off + w - 1, off)
# --gate-in (2026-12-03, run 23): a read port's data is defined two cycles after a request only; while the port is idle
# the simulation model holds the last read and the UltraRAM build shows whichever UltraRAM the idle address selects (its
# own last read), so a block replay of frame_mem_uram compared idle cycles and failed on 1,151 of 20,001 (none read).
ipos = {}; off = NI
for p, w, _ in ins_v: off -= w; ipos[p] = (off + w - 1, off)
gin = []        # (output, hi, lo) of a slice relative to the output, (absolute input bit, latency)
for g in a.gate_in:
    mg = re.match(r'(\w+)(?:\[(\d+)\])?@(\d+):(.+)$', g)
    if not mg: sys.exit(f'--gate-in: cannot parse {g}')
    vin_p, vbit, lat, sl = mg.group(1), int(mg.group(2) or 0), int(mg.group(3)), mg.group(4)
    if vin_p not in ipos: sys.exit(f'--gate-in: {vin_p} is not a recorded input')
    if lat > 3: sys.exit('--gate-in: latency above 3 (the compare starts at cycle 3)')
    ib = ipos[vin_p][1] + vbit
    if ib > ipos[vin_p][0]: sys.exit(f'--gate-in: {vin_p}[{vbit}] out of range')
    for s in sl.split(','):
        ms = re.match(r'(\w+)(?:\[(\d+):(\d+)\])?$', s)
        if not ms or ms.group(1) not in pos: sys.exit(f'--gate-in: {s} is not an output (or slice of one)')
        o = ms.group(1); w = pos[o][0] - pos[o][1] + 1
        hi, lo = (int(ms.group(2)), int(ms.group(3))) if ms.group(2) else (w - 1, 0)
        if o in gates: sys.exit(f'--gate-in: {o} is also under --gate')
        if not (0 <= lo <= hi < w): sys.exit(f'--gate-in: {s} out of range')
        gin.append((o, hi, lo, ib, lat))
def uncovered(o):
    """the bit ranges of output o that no --gate-in slice covers, [(hi, lo)] relative to o"""
    w = pos[o][0] - pos[o][1] + 1; cov = [False] * w
    for oo, hi, lo, _, _ in gin:
        if oo == o:
            for b in range(lo, hi + 1): cov[b] = True
    out = []; b = w - 1
    while b >= 0:
        if cov[b]: b -= 1; continue
        h = b
        while b >= 0 and not cov[b]: b -= 1
        out.append((h, b + 1))
    return out
gin_outs = sorted({o for o, *_ in gin})
always = [p for p, _, _ in outs if p not in gated and p not in gin_outs]
cmp_terms = [f"{p} !== vout[n][{pos[p][0]}:{pos[p][1]}]" for p in always]
for o in gin_outs:
    cmp_terms += [f"{o}[{hi}:{lo}] !== vout[n][{pos[o][1] + hi}:{pos[o][1] + lo}]" for hi, lo in uncovered(o)]
cmp_terms += [f"(vin[n-{lat}][{ib}] === 1'b1 && {o}[{hi}:{lo}] !== vout[n][{pos[o][1] + hi}:{pos[o][1] + lo}])" for o, hi, lo, ib, lat in gin]
cmp_always = ' || '.join(cmp_terms) or '1\'b0'
imask_fn = ("    function automatic logic [NO-1:0] imask(input int n);   // 0 over output bits whose request input was 0 (--gate-in)\n"
            "        imask = '1;\n" + ''.join("        imask[%d:%d] = {%d{vin[n-%d][%d] === 1'b1}};\n" % (pos[o][1] + hi, pos[o][1] + lo, hi - lo + 1, lat, ib)
                                              for o, hi, lo, ib, lat in gin) + "    endfunction\n")
def gate_term(p):
    v = ' || '.join(f"vout[n][{pos[g][0]}]" for g in gates[p])
    return f"(({v}) && {p} !== vout[n][{pos[p][0]}:{pos[p][1]}])"
gate_expr = ''.join(f" || {gate_term(p)}" for p in gated)
# the same gates for the X-masked compare: a mask that is 0 over a gated output while its strobes are low
gmask_body = ''.join("        gmask[%d:%d] = {%d{(%s)}};\n" % (pos[p][0], pos[p][1], pos[p][0] - pos[p][1] + 1,
                     ' || '.join("e[%d]" % pos[g][0] for g in gates[p])) for p in gated)
gmask_fn = ("    function automatic logic [NO-1:0] gmask(input logic [NO-1:0] e);   // 0 over outputs that are don't-care this cycle\n"
            "        gmask = '1;\n" + gmask_body + "    endfunction\n")
def elems(dims):
    """[(index suffix, offset in elements)] over the outer dimensions, e.g. [2:0] -> ('[2]', 2), ('[1]', 1), ('[0]', 0)."""
    out = [('', 0)]
    for hi, lo in dims:
        n = abs(hi - lo) + 1
        out = [(sfx + f'[{i}]', off * n + abs(i - lo)) for sfx, off in out for i in (range(hi, lo - 1, -1) if hi >= lo else range(hi, lo + 1))]
    return out
def conn(p, w, stype):
    def bits(hi, lo): return f'({p}[{hi}:{lo}])' if hi != lo else f'({p}[{hi}])'
    if port_dims.get(p):
        iw = abs(port_dims[p][-1][0] - port_dims[p][-1][1]) + 1
        el = [(f'{p}{sfx}', k * iw + iw - 1, k * iw) for sfx, k in elems(port_dims[p][:-1])]
        if stype: el = [x for nm, hi, _ in el for x in leaf_fields(stype, nm, hi)]
        return ', '.join(f'.\\{nm} {bits(hi, lo)}' for nm, hi, lo in el)
    if stype is None: return f'.{p}({p})'
    return ', '.join(f'.\\{nm} {bits(hi, lo)}' for nm, hi, lo in leaf_fields(stype, p, w - 1))
netlist_ports = ', '.join([f'.{a.clk}({a.clk})'] + [conn(p, w, port_struct[p]) for p, w, _ in ins_v + outs])
# the RTL control takes an unpacked port as the array it is, and leaves the simulation's own ports open
rtl_arrays = ''
for p, w, sg in ins_v + outs:
    if p not in unpacked: continue
    iw = abs(port_dims[p][-1][0] - port_dims[p][-1][1]) + 1
    rtl_arrays += f"    logic {'signed ' if sg else ''}[{iw - 1}:0] {p}_u {''.join(f'[{l}:{r}]' for l, r in unpacked[p])};\n"
    for sfx, k in elems(port_dims[p][:-1]):
        lhs, rhs = f'{p}_u{sfx}', f'{p}[{k * iw + iw - 1}:{k * iw}]'
        rtl_arrays += f'    assign {lhs} = {rhs};\n' if p in ipos else f'    assign {rhs} = {lhs};\n'
rtl_named = ''.join(f', .{p}({p}_u)' for p in unpacked) + ''.join(f', .{p}()' for p in sim_only)
edge_seq_main = f"{a.clk} = 1; #5 {a.clk} = 0;"
edge_seq = f"#5 {a.clk} = 1; #5 {a.clk} = 0;"
print(f'''// Generated by tools/gen_replay.py from {a.src}: gate-level replay of recorded per-cycle vectors.
//   inputs  (MSB first): {' '.join(f"{p}[{w}]" for p, w, _ in ins_v)}
//   outputs (MSB first): {' '.join(f"{p}[{w}]" for p, w, _ in outs)}
`timescale 1ns/1ps
module replay_{name};
    localparam int NI = {NI};
    localparam int NO = {NO};
    localparam int MAXV = {a.maxv};
    logic [NI-1:0] vin [0:MAXV-1];
    logic [NO-1:0] vout [0:MAXV-1];
    logic {a.clk} = 0;
''' + '\n'.join('    ' + decl(p, w, s) for p, w, s in ins_v + outs) + f'''
`ifdef NETLIST
    // the funcsim netlist has one port per leaf field of a struct port and per element of a port with several packed dimensions
    {name} dut ({netlist_ports});
`else
{rtl_arrays}    {name} dut (.*{rtl_named});
`endif
    int n, errs, cmp, xmask, preroll, maxerr, ncyc;
    string vecfile;
    initial begin
        if (!$value$plusargs("vec=%s", vecfile)) vecfile = "vectors.hex";
        if (!$value$plusargs("xmask=%d", xmask)) xmask = 0;
        if (!$value$plusargs("maxerr=%d", maxerr)) maxerr = 100000;   // how many MISMATCH lines to print    // 1: X bits of the DUT are don't-care (RTL control)
        if (!$value$plusargs("preroll=%d", preroll)) preroll = 15;   // cycles of vector 0 before the replay: the
                                                                     // funcsim netlist holds GSR for the first 100 ns
        if (!$value$plusargs("ncyc=%d", ncyc)) ncyc = 0;             // the recording's length, for a two-state simulator
                                                                     // (Verilator: the arrays hold zeros past it, not X)
        for (int i = 0; i < MAXV; i++) vin[i] = 'x;
        $readmemh(vecfile, vin, 0, MAXV-1);
        $readmemh({{vecfile, ".out"}}, vout, 0, MAXV-1);
    end
    function automatic logic [NO-1:0] xbits(input logic [NO-1:0] v);   // 1 where v is X or Z
        for (int b = 0; b < NO; b++) xbits[b] = (v[b] === 1'bx || v[b] === 1'bz);
    endfunction
{gmask_fn}{imask_fn}    initial begin
        errs = 0; cmp = 0; n = 0;
        for (int i = 0; i < preroll; i++) begin
            {{{', '.join(p for p, _, _ in ins_v)}}} = vin[0];
            {edge_seq}
        end
        while (n < MAXV && (ncyc != 0 ? n < ncyc : vin[n] !== 'x)) begin
            {{{', '.join(p for p, _, _ in ins_v)}}} = vin[n];
            #4;
            if (n > 2) begin
                cmp++;
                if (xmask ? ((({{{', '.join(p for p, _, _ in outs)}}} ^ vout[n]) & ~xbits({{{', '.join(p for p, _, _ in outs)}}}) & gmask(vout[n]) & imask(n)) !== '0)
                          : ({cmp_always}{gate_expr})) begin
                    errs++;
                    if (errs <= maxerr) $display("MISMATCH cycle %0d: got %h exp %h", n, {{{', '.join(p for p, _, _ in outs)}}}, vout[n]);
                end
            end
            #1 {edge_seq_main}
            n++;
        end
        $display("REPLAY %s: %0d cycles, %0d compared, %0d mismatches -> %s", vecfile, n, cmp, errs, errs == 0 && cmp != 0 ? "PASS" : "FAIL");
        $finish;
    end
endmodule
''')
