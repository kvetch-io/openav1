#!/usr/bin/env python3
"""chip_near.py <run dir> [--share 0.85] [--out FILE]: the modules on the slow paths of a whole decoder run (bin/chip_synth.sh, after its timing): every module with
a cell on the worst path of an endpoint that needs at least <share> of the slowest path's time, gate delays without wires. First line: that time in ns; then a
line for each module instance: its name, paths through it, the slowest of them in ns. tools/chip_draws.py choose reads it (K60-309, docs/chip-repeat.md)."""
import argparse, collections, pathlib, re, subprocess, sys
ROOT = pathlib.Path(__file__).resolve().parent.parent
p = argparse.ArgumentParser(); p.add_argument('run'); p.add_argument('--share', type=float, default=0.85); p.add_argument('--out'); a = p.parse_args(); run = pathlib.Path(a.run).resolve()
cfg = (run / 'config.txt').read_text(); period = int(re.search(r'clock_ps (\d+)', cfg)[1]) / 1000; top = re.search(r' top (\S+)', cfg)[1]
slow = period - float((run / 'sta_summary.txt').read_text().split()[1]); lim = period - a.share * slow
t = (ROOT / 'synth/chip/sta.tcl').read_text(); t = t[:t.index('proc reports')].replace('[file dirname [info script]]', '/s') + f'report_checks -path_delay max -slack_max {lim:.4f} -group_path_count 1000000 -endpoint_path_count 1 -digits 3 > /w/near_paths.txt\n'
(run / 'near.tcl').write_text(t); nl = 'netlist_rt.v' if (run / 'netlist_rt.v').exists() else 'netlist_rd.v'; libs = ' '.join(f'/w/lib/{f.name}' for f in sorted((run / 'lib').glob('*.lib')))
env = dict(STA_LIBS=libs + ' /w/macros.lib', STA_NETLIST='/w/' + nl, STA_TOP=top, STA_PERIOD=str(period), STA_CLK_SLEW='0.05', STA_WLM='', STA_OUT='/w')
r = subprocess.run(['bash', '-c', f'source {ROOT}/bin/dock.sh; dock "$@"', 'near', '-v', f'{run}:/w', '-v', f'{ROOT}/synth/chip:/s:ro', *[x for k, v in env.items() for x in ('-e', f'{k}={v}')], '--', 'sta', '-no_init', '-exit', '/w/near.tcl'], capture_output=True, text=True)
if r.returncode: sys.exit(f'chip_near.py: OpenSTA failed: {(r.stdout + r.stderr)[-800:]}')
mods = {l.split('\t')[0] for l in (run / 'units.tsv').read_text().splitlines()[1:]}; at = {(m.split('$', 1)[1] if '$' in m else m): m for m in mods}
n = collections.Counter(); worst = {}; here = set(); paths = 0
for l in open(run / 'near_paths.txt'):
    if l.startswith('Startpoint'): here = set(); paths += 1
    m = re.match(r'.* [v^] (\S+) \(\S+\)\s*$', l)
    if m:
        w = m[1].split('/')
        for cut in range(len(w) - 1, 0, -1):               # <instances>/<cell>/<pin>; a cell's own name may hold no slash
            k = '.'.join([top, *w[:cut]])
            if k in at: here.add(at[k]); break
        else: here.add(at[top])
    m = re.match(r'\s+(-?[\d.]+)\s+slack', l)
    if m:
        for k in here: n[k] += 1; worst[k] = max(worst.get(k, 0), period - float(m[1]))
o = open(a.out, 'w') if a.out else sys.stdout; print(f'{slow:.3f} ns slowest, {a.share} of it, {paths} paths, {run}', file=o)
for k in sorted(worst, key=lambda k: -worst[k]): print(k, n[k], f'{worst[k]:.3f}', sep='\t', file=o)
