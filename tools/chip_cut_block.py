#!/usr/bin/env python3
"""Cut one block out of the decoder's chip netlist, to be laid out by itself (K60-238).

    chip_cut_block.py <decoder run directory> <instance path, e.g. dec_host.u_dec.u_rc.u_itx> <out directory> <top name>

Writes <out>/netlist.v: the block's module under the name <top>, and every module below it, as they stand in the
decoder (synthesised with its parameters, before any repair). bin/chip_synth.sh <top> --out <out> --from repair --harden
then lays it out. The macros' tables and libraries are linked from the decoder's run."""
import os, re, sys
run, path, out, top = sys.argv[1:5]
src = os.path.join(run, 'netlist.v')
head = re.compile(r'^module (\\\S+|\w+)')
inst = re.compile(r'^\s+(\\\S+|\w+)\s+(?:\\\S+|\w+)\s*\(')
mods, cur = {}, None
off = 0
with open(src, 'rb') as f:                      # where each module starts and ends, and what it instantiates
    for raw in f:
        l = raw.decode()
        m = head.match(l)
        if m:
            cur = m[1]; mods[cur] = [off, 0, set()]
        elif cur:
            m = inst.match(l)
            if m: mods[cur][2].add(m[1])
        off += len(raw)
        if l.startswith('endmodule'):
            mods[cur][1] = off; cur = None
tops = [m for m in mods if m.lstrip('\\').split('$', 1)[-1] == path]
if len(tops) != 1:
    sys.exit(f'chip_cut_block.py: {len(tops)} modules for {path}: {tops}; near: ' + ', '.join([m for m in mods if path.rsplit(".", 1)[-1] in m][:8]))
need, todo = [], [tops[0]]
while todo:
    m = todo.pop()
    if m in need or m not in mods: continue
    need.append(m); todo += list(mods[m][2])
os.makedirs(out, exist_ok=True)
with open(src, 'rb') as f, open(os.path.join(out, 'netlist.v'), 'w') as o:
    for m in need:
        f.seek(mods[m][0]); t = f.read(mods[m][1] - mods[m][0]).decode()
        if m == tops[0]: t = f'module {top} ' + t[len('module ') + len(m):].lstrip(' ')
        o.write(t + '\n')
for n in ('mems.tsv', 'lib'):
    d = os.path.join(out, n)
    if os.path.lexists(d): continue
    if n == 'lib': import shutil; shutil.copytree(os.path.join(run, n), d)
    else: os.link(os.path.join(run, n), d)
print(f'{tops[0]} -> {out}: {len(need)} modules')
