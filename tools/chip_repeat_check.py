#!/usr/bin/env python3
"""chip_repeat_check.py [--modules mv_stack,cdef_dir,ipred] [--jobs N] [--plant]     is the chip synthesis repeatable? (K60-309, docs/chip-repeat.md)
chip_repeat_check.py lines [--modules fc_lfifo,mv_stack,mc_filt] [--jobs N] [--plant]  does a line number of the source get into the gates? (nightly)
chip_repeat_check.py diff <run A> <run B>                                             what differs between two runs of bin/chip_synth.sh

Unchanged RTL has to give the same gates, whatever changes elsewhere. The first form disturbs what used to matter and must not: yosys has met the module's names before,
in another order (private ones; private and public ones), numbers its cells from elsewhere, orders its hash tables otherwise, reads another module of the decoder first.
Under each the text that chip_canon (synth/chip/chip_canon.cc) writes of every module must be the same byte for byte. Then the first module is synthesised twice from
that text, in two folders and with an empty store (tools/chip_modules.py), and the gates must be the same byte for byte. Exit 1 if not. Run it after a change to chip_canon.cc,
chip_modules.py or the yosys (4 min with 2 jobs). --plant: the same with a writer that leaves the cells in yosys' order; it must fail.
lines: each module's file with comment lines at its top, with comment lines in its middle, with two lines split in two, and with all of it: the same text byte for
byte, and the last one's netlist.v is that of the file as it is, each synthesised from an empty store. One gate more has to give another text. --plant: a writer that
looks at the source position; it must fail.
diff: a module with the same text, order and flow but other gates is an error (exit 1); a module with another text is a changed module, and listed."""
import hashlib, os, pathlib, random, re, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
import chip_modules as cm

ROOT = pathlib.Path(__file__).resolve().parent.parent
TC = next(d for d in (pathlib.Path.home() / 'toolchains/tc-chip/oss-cad-suite/bin', ROOT / 'toolchain/oss-cad-suite/bin') if (d / 'yosys').exists())
PLANT = ('std::sort(o.begin(), o.end(),', 'if (0) std::sort(o.begin(), o.end(),')
LINES = ('c->attributes.erase(ID::src);', ';')             # the source position stays, and is hashed with the other attributes
OTHER = {'itx_unr first': 'itx_unr', 'msac first': 'msac'}
WAYS = ['as it is', 'private names met before, order 1', 'private names met before, order 2', 'all names met before, order 1', 'all names met before, order 2', 'cells numbered from 99,000', 'another hash seed', *OTHER]


def diff(a, b):
    A, B = ({(c := l.split('\t'))[0]: c for l in (pathlib.Path(r) / 'units.tsv').read_text().splitlines()[1:]} for r in (a, b))
    both = sorted(set(A) & set(B)); text = [m for m in both if A[m][2] != B[m][2]]; order = [m for m in both if A[m][2] == B[m][2] and A[m][5] != B[m][5]]
    flow = [m for m in both if A[m][2] == B[m][2] and A[m][5] == B[m][5] and A[m][1] != B[m][1]]; lost = [m for m in both if A[m][1:3] == B[m][1:3] and A[m][3] != B[m][3]]
    for what, l in (('another text (its RTL or parameters changed)', text), ('the same text in another order', order), ('the same text and order through another flow', flow), ('only in the first', sorted(set(A) - set(B))), ('only in the second', sorted(set(B) - set(A))), ('THE SAME TEXT, ORDER AND FLOW BUT OTHER GATES', lost)):
        if l: print(f'{len(l)} modules: {what}: {" ".join(l[:12])}{" ..." if len(l) > 12 else ""}')
    print(f'chip_repeat_check: {"FAIL" if lost else "PASS"}: {sum(A[m][3] == B[m][3] for m in both)} of {len(both)} modules have the same gates'); return bool(lost)


def edits(src):
    """{what: the file with that edit}: where a line stands, or how many it takes, and one real gate"""
    L = src.split('\n'); at = lambda pat, a, z: next(i for i in range(a, z) if re.search(pat, L[i]) and '//' not in L[i] and '`' not in L[i]); note = ['// a line', '// and another', '']
    end = max(i for i, l in enumerate(L) if l.startswith('endmodule')); blocks = [i for i, l in enumerate(L) if re.match(r'    always_(ff|comb)', l)]; mid = min((i for i in blocks if i < end), key=lambda i: abs(i - end // 2))
    # inside that block: its cells start above the lines put in and end below them; the block of fc_lfifo that K60-311 stumbled over was such a one
    mid = at(r'^ +[^ ].*;$', mid, end); a = at(r'^    assign [^=]* = [^=].*;$', 0, end); f = at(r'^ +(if .*\) )?[\w.\[\]]+ <= .*;$', 0, end); cut = lambda i, op: [L[i].replace(op, op + '\n            ', 1)]
    top = note + L; middle = L[:mid + 1] + note + L[mid + 1:]; split = [*L]; split[a:a + 1] = cut(a, ' = '); split[f:f + 1] = cut(f, ' <= ')
    both = [*split]; both[mid] += '\n' + '\n'.join(note); gate = [*L]; gate[a] = re.sub(r' = (.*);$', r' = ~(\1);', gate[a])
    return {k: '\n'.join(v) for k, v in (('as it is', L), ('comment lines at the top', top), ('comment lines in the middle', middle), ('two lines split', split), ('all of it', note + both), ('one gate more', gate))}


def main():
    if sys.argv[1:2] == ['diff']: sys.exit(diff(*sys.argv[2:4]))
    lines = sys.argv[1:2] == ['lines']
    av = sys.argv[1:]; get = lambda o, d: av[av.index(o) + 1] if o in av else d; mods = get('--modules', 'fc_lfifo,mv_stack,mc_filt' if lines else 'mv_stack,cdef_dir,ipred').split(','); jobs = int(get('--jobs', '2')); bad = []
    with tempfile.TemporaryDirectory(dir=get('--work', None)) as t:
        t = pathlib.Path(t); cc = (ROOT / 'synth/chip/chip_canon.cc').read_text()
        if '--plant' in av:
            plant = LINES if lines else PLANT
            if cc.count(plant[0]) != 1: sys.exit('chip_repeat_check: chip_canon.cc has changed, the plant does not fit')
            cc = cc.replace(*plant)
        (t / 'c.cc').write_text(cc); flags = subprocess.run([TC / 'yosys-config', '--cxxflags'], capture_output=True, text=True, check=True).stdout.split(); subprocess.run(['g++', *flags, '-O1', '-shared', '-o', t / 'c.so', t / 'c.cc'], check=True)
        srcs = [l for l in subprocess.run([ROOT / 'fpga/u200/build.sh', '--sources'], capture_output=True, text=True, check=True).stdout.split() if '/fpga/u200/' not in l] + [f'{ROOT}/synth/chip/sanity.sv', f'{ROOT}/synth/chip/CLKGATE_X1.sv']
        reads = next(l for l in (ROOT / 'bin/chip_synth.sh').read_text().split('\n') if 'read_slang' in l and 'echo' in l); line = re.sub(r'\$\(.*?\)', '', re.search(r'echo "(read_slang[^"]*)"', reads)[1])          # without $([ $gates = 1 ] ...): clock gates are on
        read = lambda m: line.replace('$srcs', ' '.join(srcs)).replace('$gargs', '').replace('$top', m).replace('$root', str(ROOT))
        if '$' in read('x'): sys.exit(f'chip_repeat_check: a variable of bin/chip_synth.sh it does not know: {read("x")[:300]}')

        def run(d, m, pre, post, opt, root=ROOT):
            """{module: sum of its text}"""
            d.mkdir(parents=True); (d / 'rtl').symlink_to(root / 'rtl')
            cm.yosys(TC / 'yosys', d, [f'plugin -i {t}/c.so', *pre, read(m).replace(f'{ROOT}/rtl/', f'{root}/rtl/'), *post, 'proc', 'opt_expr', 'opt_clean', f'write_rtlil {d}/raw.il', f'chip_canon -dir {d}'], 'f', *opt)
            return {(c := l.split('\t'))[0]: hashlib.sha1((d / c[2]).read_bytes()).hexdigest() for l in (d / 'modules.tsv').read_text().splitlines()}

        def one(x):
            m, w = x; d = t / m / str(WAYS.index(w)); pre, post, opt = [], [f'hierarchy -top {m}'], []
            if w.startswith(('private', 'all')):
                raw = (t / m / '0/raw.il').read_text(); ids = sorted(set(re.findall(r'^  (?:wire|cell) .*?(\S+)$', raw, re.M))); ids = [i for i in ids if i[0] == '$' or w[0] == 'a']; random.Random(int(w[-1])).shuffle(ids)
                d.parent.mkdir(exist_ok=True); p = d.parent / f'names{WAYS.index(w)}.il'; p.write_text('module \\names\n' + ''.join(f'  wire {i}\n' for i in ids) + 'end\n'); pre = [f'read_rtlil {p}']; post = ['delete names', *post]
            elif w in OTHER: pre = [read(OTHER[w])]; post = []
            elif 'numbered' in w: opt = ['--autoidx', '99000']
            elif 'hash' in w: opt = ['--hash-seed', '5']
            return m, w, run(d, m, pre, post, opt)

        def synth(root, m, i):
            """netlist.v of bin/chip_synth.sh, from an empty store"""
            h = dict(os.environ, HOME=str(t / f'home-{m}-{i}')); (t / f'home-{m}-{i}/chip').mkdir(parents=True)
            for l in ('toolchains', 'chiplib', 'openav1', 'pdk'): (pathlib.Path(h['HOME']) / l).symlink_to(pathlib.Path.home() / l)
            r = subprocess.run([root / 'bin/chip_synth.sh', m, '--synth-only', '--jobs', '1', '--out', t / f'out-{m}-{i}'], env=h, capture_output=True, text=True)
            if r.returncode: sys.exit(f'chip_repeat_check: bin/chip_synth.sh failed: {(r.stdout + r.stderr)[-800:]}')
            if (t / f'out-{m}-{i}/rtl/{m}.sv').read_bytes() != (root / f'rtl/{m}.sv').read_bytes(): sys.exit(f'chip_repeat_check: bin/chip_synth.sh did not read {root}/rtl/{m}.sv')
            return re.sub(r'^/\*.*?\*/$', '', (t / f'out-{m}-{i}/netlist.v').read_text(), flags=re.M)
        if lines:
            work = []
            for m in mods:
                for i, (w, text) in enumerate(edits((ROOT / f'rtl/{m}.sv').read_text()).items()):
                    root = t / f'tree-{m}-{i}'; root.mkdir(); [(root / x.name).symlink_to(x) for x in ROOT.iterdir() if x.name not in ('rtl', '.git', 'build', 'logs')]
                    shutil.copytree(ROOT / 'rtl', root / 'rtl'); (root / f'rtl/{m}.sv').write_text(text); work.append((m, i, w, root))
            with ThreadPoolExecutor(jobs) as ex:
                texts = list(ex.map(lambda x: run(t / 'lines' / f'{x[0]}-{x[1]}', x[0], [], [f'hierarchy -top {x[0]}'], [], x[3]), work)); nets = {x[:2]: g for x, g in zip([x for x in work if x[2] in ('as it is', 'all of it')], ex.map(lambda x: synth(x[3], *x[:2]), [x for x in work if x[2] in ('as it is', 'all of it')]))}
            of = {x[:2]: s for x, s in zip(work, texts)}
            for m, i, w, _ in work:
                other = [n for n in of[m, 0] if of[m, i].get(n) != of[m, 0][n]]; fine = bool(other) == (w == 'one gate more'); bad += [] if fine else [m]
                if i: print(f'{"ok     " if fine else "WRONG  "} {m}, {w}: {len(other)} of {len(of[m, 0])} texts differ', flush=True)
                if (m, i) in nets and i: ok = nets[m, i] == nets[m, 0]; bad += [] if ok else [m]; print(f'{"ok     " if ok else "WRONG  "} {m}, {w}: netlist.v {"is the same" if ok else "DIFFERS"}, {nets[m, 0].count(chr(10))} lines', flush=True)
            if not bad: print(f"OK: {{'modules': {len(mods)}, 'edits': {sum(1 for x in work if x[1])}}}")
            print(f'chip_repeat_check lines: {"FAIL" if bad else "PASS"}'); sys.exit(bool(bad))
        first = {m: one((m, WAYS[0]))[2] for m in mods}
        with ThreadPoolExecutor(jobs) as ex: R = list(ex.map(one, [(m, w) for m in mods for w in WAYS[1:]]))
        for m, w, s in R:
            other = [n for n in first[m] if s.get(n) != first[m][n]]; print(f'{"DIFFERS" if other else "same   "} {m}, {w}: {len(first[m]) - len(other)} of {len(first[m])} texts' + (f', not {" ".join(other[:4])}' if other else ''), flush=True); bad += other
        if '--plant' not in av:
            g = [synth(ROOT, mods[0], i) for i in (1, 2)]
            ok = g[0] == g[1]; bad += [] if ok else [mods[0]]; print(f'{"same   " if ok else "DIFFERS"} {mods[0]} synthesised twice, two folders, empty store: netlist.v {hashlib.sha1(g[0].encode()).hexdigest()[:10]}, {g[0].count(chr(10))} lines')
    print(f'chip_repeat_check: {"FAIL" if bad else "PASS"}'); sys.exit(bool(bad))


if __name__ == '__main__': main()
