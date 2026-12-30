#!/usr/bin/env python3
"""chip_params.py [<ref>] [module ...]: the parameters each module of the decoder is built with (WF-100)

Elaborates dec_host of a commit (Verilator, about 3 s) at the chip configuration: bin/chip_synth.sh's options of the
target `decoder`, and TPE=2, which is what gets built. The result, one entry per instance, is kept in
~/chip/check/params/<git tree of rtl/>-<hash of the options>.json, so a commit is elaborated once.
tools/chip_check.py takes a block's parameters from here. As a program it prints them (default ref: HEAD), every
distinct set of a module's instances on its own line.
Until 2026-12-26 chip_check built every block at the default parameters of its source file. Of the 28 modules in its
record, recon_top, mc_lane and mc_filt were then other logic than the decoder's, and tile_syntax had eight times its rows."""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CACHE = os.path.expanduser('~/chip/check/params')
EXTRA = ['TPE=2']           # beside bin/chip_synth.sh's decoder options


def config():
    m = re.search(r'^\s*params=\((FBX=[^)]*)\)', open(os.path.join(ROOT, 'bin', 'chip_synth.sh')).read(), re.M)
    if not m:
        raise ValueError("bin/chip_synth.sh: no 'params=(FBX=...' line for the target decoder")
    names = {x.split('=')[0] for x in EXTRA}
    return [p for p in m.group(1).split() if p.split('=')[0] not in names] + EXTRA


def number(v):
    """a Verilator constant (32'sh1f, 6'h3f) as an int; None for anything else (a string, a real, an unresolved value)"""
    m = re.fullmatch(r"(\d+)'(s?)h([0-9a-fA-F_]+)", v or '')
    if not m:
        return int(v) if re.fullmatch(r'-?\d+', v or '') else None
    w, n = int(m.group(1)), int(m.group(3).replace('_', ''), 16)
    return n - (1 << w) if m.group(2) and n >> (w - 1) & 1 else n


def cells(node, prefix, out):
    """the instances under a module's statements: (name with its generate blocks, address of the module)"""
    if isinstance(node, list):
        for x in node:
            cells(x, prefix, out)
    elif isinstance(node, dict):
        if node.get('type') == 'CELL':
            out.append((prefix + node['name'], node.get('modp')))
            return
        if node.get('type') == 'GENBLOCK' and node.get('name'):
            prefix += node['name'] + '.'
        for x in node.values():
            if isinstance(x, (list, dict)):
                cells(x, prefix, out)


def elaborate(wt, tree):
    """{instance path: [module, {parameter: value}]} of dec_host in the checkout wt, whose rtl/ is the git tree `tree`"""
    cfg = config()
    key = f"{tree}-{hashlib.sha1(' '.join(cfg).encode()).hexdigest()[:8]}"
    kept = os.path.join(CACHE, key + '.json')
    if os.path.exists(kept):
        return json.load(open(kept))
    os.makedirs(CACHE, exist_ok=True)
    src = subprocess.run([os.path.join(wt, 'fpga', 'u200', 'build.sh'), '--sources'], check=True, capture_output=True,
                         text=True).stdout.split()
    src = [f for f in src if os.path.dirname(f).endswith('/rtl')]           # not the FPGA shell and Vivado's stand-ins
    # the picture memory's stand-ins of commits before K60-265 and the library's clock gate, from the checkout that has them
    src += [f for f in (os.path.join(wt, 'synth', 'chip', n) for n in ('URAM288.sv', 'chip_ram_2rw.sv', 'CLKGATE_X1.sv')) if os.path.exists(f)]
    tmpd = tempfile.mkdtemp(prefix='elab-', dir=CACHE); raw = os.path.join(tmpd, 'dec_host.json')
    cmd = ['verilator', '--json-only', '--json-only-output', raw, '--Mdir', tmpd, '-Wno-fatal', '-Wno-lint',
           '-DSYNTHESIS', '-DCHIP', '-UVERILATOR', f'-I{wt}/rtl', '--top-module', 'dec_host', *['-G' + p for p in cfg], *src]
    try:
        p = subprocess.run(['bash', '-c', 'source "$0/env.sh" > /dev/null; cd "$0"; exec "$@"', ROOT, *cmd],
                           capture_output=True, text=True)
        if p.returncode or not os.path.exists(raw):
            err = [x for x in p.stderr.splitlines() if x.startswith('%Error')] or [p.stderr.strip()[-200:]]
            raise ValueError(f"dec_host does not elaborate at {' '.join(cfg)}: {err[0][:300]}")
        mods = {m['addr']: m for m in json.load(open(raw))['modulesp'] if m['type'] == 'MODULE'}
    finally:
        shutil.rmtree(tmpd)
    out = {}

    def down(addr, path):
        m = mods[addr]
        pars = {}
        for s in m.get('stmtsp', []):
            if s['type'] == 'VAR' and s.get('varType') == 'GPARAM':
                v = (s.get('valuep') or [{}])[0].get('name')
                n = number(v)
                pars[s['name']] = n if n is not None else f'?{v}'          # not a number: chip_check says so
        out[path] = [m.get('origName', m['name']), pars]
        inner = []
        cells(m.get('stmtsp', []), '', inner)
        for name, sub in inner:
            if sub in mods:
                down(sub, f'{path}.{name}')

    down(next(a for a, m in mods.items() if m.get('origName', m['name']) == 'dec_host'), 'dec_host')
    tmp = f'{kept}.{os.getpid()}'
    json.dump(out, open(tmp, 'w'), indent=0)
    os.replace(tmp, kept)
    return out


def text(pars):
    """a set of parameters as bin/chip_synth.sh's -G takes them, one line"""
    return ' '.join(f'{k}={v}' for k, v in sorted(pars.items())) or '(none)'


def main():
    a = sys.argv[1:]
    if a and a[0].startswith('-'):
        sys.exit(__doc__)
    ref = a[0] if a else 'HEAD'
    git = lambda *x: subprocess.run(['git', *x], cwd=ROOT, check=True, capture_output=True, text=True).stdout.strip()
    tree = git('rev-parse', ref + ':rtl')
    wt = os.path.join(CACHE, f'wt-p{os.getpid()}')
    os.makedirs(CACHE, exist_ok=True)
    git('worktree', 'add', '-q', '--detach', wt, ref + '^{commit}')
    try:
        inst = elaborate(wt, tree)
    finally:
        git('worktree', 'remove', '--force', wt)
    sets = {}
    for path, (m, pars) in inst.items():
        sets.setdefault((m, text(pars)), []).append(path)
    for (m, t), paths in sorted(sets.items()):
        if not a[1:] or m in a[1:]:
            print(f"{m}: {t}   [{len(paths)} x, {paths[0]}]")
    for m in a[1:]:
        if not any(k[0] == m for k in sets):
            print(f"{m}: not in the decoder at this configuration")


if __name__ == '__main__':
    main()
