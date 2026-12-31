#!/usr/bin/env python3
"""chip_modules.py <dir> --canon <chip_canon.so> [--jobs N] [--orders FILE | N | none] [--store DIR] [--yosys BIN]
Runs <dir>/flow.ys (bin/chip_synth.sh wrote it) module by module, so that a module's gates hang on its own circuit and on nothing else (K60-309,
docs/chip-repeat.md). One yosys for the whole design does not do that: what it makes of a module follows the order in which it has met names, and all
modules share one table of names. Here instead

  1. front: one yosys reads the design up to its first `opt`, and chip_canon (synth/chip/chip_canon.cc) writes each module as a text that depends on its
     circuit alone;
  2. units: every different text goes through the flow in a yosys process of its own, with its submodules as empty shells. Modules with the same text
     are made once, and a unit made before is taken from the store (key: the text, its order, the flow, the plugins, the library, the yosys);
  3. merge: one yosys reads the mapped modules under their names in the design and writes netlist.v, stat.txt, stat.json and check.txt.

--orders: which order of its cells each text is given to yosys in (synth/chip/orders.tsv: module, sum of the text, order; tools/chip_draws.py makes it).
N: that order for all. Order 0 is the text as written, order k its cells shuffled with seed k. A text that is not in the file gets order 0 and is listed as "not chosen yet".
The number of a memory macro (csram_<n>, crom_<n>) is made from its module's name and its place there: it stays when a memory comes or goes elsewhere.
Also written: units.tsv (module, unit in the store, sums of the text and of the gates, order, chosen or not), words.il, fsm.tsv, gates.tsv, mems.tsv,
mems_wide.tsv, crom_<n>.hex, yosys.log."""
import argparse, hashlib, os, pathlib, random, re, shutil, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor

STORE = pathlib.Path.home() / 'chip/units'
YOSYS = next((str(d / 'yosys') for d in (pathlib.Path.home() / 'toolchains/tc-chip/oss-cad-suite/bin', pathlib.Path(__file__).resolve().parent.parent / 'toolchain/oss-cad-suite/bin') if (d / 'yosys').exists()), 'yosys')      # the chip flow's (as bin/chip_synth.sh), not the one of env.sh
sha = lambda b: hashlib.sha1(b if isinstance(b, bytes) else b.encode()).hexdigest()
short = lambda n: n.lstrip('\\')
CELL = re.compile(r'(?:^  attribute [^\n]*\n)*^  cell \S+ (\S+)\n(?:^    [^\n]*\n)*^  end\n', re.M); WIRE = re.compile(r'(?:^  attribute [^\n]*\n)*^  wire [^\n]*?(\S+)\n', re.M)
BODY = re.compile(r'(?:^attribute [^\n]*\n)*^module (\S+)\n.*?^end\n', re.M | re.S)
modules_of = lambda t: {x[1]: x[0] for x in BODY.finditer(t)}


def reorder(text, k):
    """the canonical text (its last module) with its cells shuffled by seed k, private wires and cells numbered by the new order"""
    if k == 0: return text
    at = [x.start() for x in BODY.finditer(text)][-1]; head, m = text[:at], text[at:]
    cells = [x[0] for x in CELL.finditer(m)]; first = CELL.search(m).start() if cells else len(m); last = [x.end() for x in CELL.finditer(m)][-1] if cells else len(m)
    if sum(map(len, cells)) != last - first: raise SystemExit('chip_modules.py: something between the cells of a canonical text')
    random.Random(k).shuffle(cells); pre, post = m[:first], m[last:]; body = ''.join(cells)
    wn = {}; cn = {}
    for w in re.findall(r'\$w\d+\$', body + post): wn.setdefault(w, f'$w{len(wn)}$')
    for c in cells:
        n = re.search(r'^  cell \S+ (\S+)$', c, re.M)[1]
        if n[0] == '$': cn[n] = f'$c{len(cn)}$'
    ren = lambda t: re.sub(r'\$[wc]\d+\$', lambda x: wn.get(x[0]) or cn[x[0]], t)
    ws = [(x.start(), x.end(), x[1]) for x in WIRE.finditer(pre) if re.fullmatch(r'\$w\d+\$', x[1])]
    if ws:
        a, b = ws[0][0], ws[-1][1]
        if sum(y - x for x, y, _ in ws) != b - a: raise SystemExit('chip_modules.py: something between the wires of a canonical text')
        pre = pre[:a] + ''.join(pre[x:y] for x, y, _ in sorted(ws, key=lambda w: int(wn[w[2]][2:-1]))) + pre[b:]
    return head + ren(pre) + ren(body) + ren(post)


def yosys(binary, d, lines, log, *opt):
    (d / 'run/d').mkdir(parents=True, exist_ok=True)              # qm_rom loads ../../rtl/qm_rom.hex
    (d / f'{log}.ys').write_text('\n'.join(lines) + '\n')
    r = subprocess.run([binary, *opt, '-l', d / f'{log}.log', '-q', d / f'{log}.ys'], cwd=d / 'run/d', stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, env=dict(os.environ, YOSYS_MAX_THREADS='1'))
    if r.returncode: raise SystemExit(f'chip_modules.py: yosys failed (rc {r.returncode}), {d}/{log}.log: {r.stderr[-600:]}')


LIMIT = 40              # GB in the store: prune() takes the units that were not used for longest
KEEP = 24 * 3600        # but none that was used in the last day: a run may still read it


def prune(store, limit=LIMIT, keep=KEEP):
    """the store down to <limit> GB. When a unit was last used is the time of its `done` (make() touches it). A folder of a run that failed goes after a day"""
    store = pathlib.Path(store); now = time.time(); units = []; gone = 0
    def size(d): return sum(f.lstat().st_size for f in d.rglob('*') if not f.is_symlink() and f.is_file())
    for d in list(store.iterdir()):
        try:
            if not d.is_dir(): continue
            if d.name.startswith('tmp-'):
                if now - d.stat().st_mtime > max(keep, 3600): shutil.rmtree(d, ignore_errors=True)
            else: units.append(((d / 'done').stat().st_mtime, size(d), d))
        except FileNotFoundError: pass                        # another run is at it
    total = sum(u[1] for u in units); before = total
    for t, n, d in sorted(units, key=lambda u: u[0]):
        if total <= limit * 1e9 or now - t < keep: break
        try:
            if (d / 'done').stat().st_mtime != t: continue        # used since
            x = store / f'tmp-{os.getpid()}-gone-{d.name}'; d.rename(x); shutil.rmtree(x)
        except FileNotFoundError: continue
        total -= n; gone += 1
    if gone or total > limit * 1e9: print(f'chip_modules: store {store}: {before / 1e9:.1f} GB, {gone} units not used for longest removed, {total / 1e9:.1f} GB left' + (f' (over the limit of {limit} GB: the rest was used in the last day)' if total > limit * 1e9 else ''), flush=True)
    return gone


def sums(d): return ''.join(f'{f} {sha((d / f).read_bytes())}\n' for f in ('in.il', 'words.il', 'out.il', 'unit.log', 'mems.tsv', 'fsm.tsv', 'gates.tsv', 'mems_wide.tsv') if (d / f).exists())


class Flow:
    """<out>/flow.ys, cut into the front, what each unit runs and the merge"""
    def __init__(s, out, binary, store):
        s.out, s.bin, s.store = out, binary, pathlib.Path(store); L = [l for l in (out / 'flow.ys').read_text().split('\n') if l and not l.startswith('#')]
        s.plug = [l for l in L if l.startswith('plugin')]; L = [l for l in L if l not in s.plug]
        s.top = next(l.split()[-1] for l in L if l.startswith('hierarchy -top')); cut = L.index('opt -nodffe -nosdff'); end = next(i for i, l in enumerate(L) if l.startswith('tee -o ') and ' stat' in l)
        s.front, s.end = L[:cut], L[end:]; s.words = any('words.il' in l for l in L)
        s.kept = [x.split('.')[0] for l in L if l.startswith('chip_fsm') for x in re.findall(r'-keep (\S+)', l)]; s.keep = s.kept if any(l.startswith('chip_fsm') and ' -all' in l for l in L) else []
        # a block by itself runs the decoder's commands to the letter, so that the two share their units
        if not s.words: k = next(i for i, l in enumerate(L) if l.startswith('chip_mems') and ' -report' in l); L.insert(k + 1, f'write_rtlil {out}/words.il'); end += 1
        L = [l if ' -all' in l or not l.startswith('chip_fsm') else l.replace(' -report', ' -all -report') for l in L]
        # "-all" (a register to keep that is not there is an error) is for the whole design: main() looks for the modules, chip_fsm for the registers of those it is given
        s.unit = [re.sub(rf'-top {re.escape(s.top)}\b', '-top @TOP', l) if l.startswith('synth') else l for l in L[cut:end]]
        s.rtl = (out / 'rtl').resolve(); s.libs = sorted((out / 'lib').glob('*.lib')); tools = [pathlib.Path(l.split()[-1]) for l in s.plug]
        files = re.findall(r'(?<= )(/\S+\.v)\b', '\n'.join(s.unit)); ver = subprocess.run([binary, '-V'], capture_output=True, text=True, check=True).stdout
        s.base = sha('\n'.join([re.sub(re.escape(str(out)), '@D', re.sub(r'(?<= )/\S+/(\S+\.v)', r'\1', '\n'.join(s.unit))), ver] + [sha(p.read_bytes()) for p in [*tools, *map(pathlib.Path, files), *s.libs, out / 'abc.script', out / 'abc.constr']]))

    def key(s, text, order): return sha(f'{s.base} {text} {order}')[:16]

    def make(s, base, text, path, order):
        """the unit's directory in the store, made if it is not there"""
        d = s.store / f'{base}-{s.key(text, order)}'
        if (d / 'done').exists():
            os.utime(d / 'done')                              # its last use: prune()
            if (d / 'done').read_text() != sums(d): raise SystemExit(f'chip_modules.py: {d} is not what was stored there: delete it')
            return d, False
        t = s.store / f'tmp-{os.getpid()}-{base}-{s.key(text, order)}'; shutil.rmtree(t, ignore_errors=True); t.mkdir(parents=True)
        src = path.read_text(); assert sha(src) == text; (t / 'in.il').write_text(reorder(src, order)); (t / 'rtl').symlink_to(s.rtl); (t / 'lib').mkdir()
        for f in s.libs: os.link(f, t / 'lib' / f.name) if f.stat().st_dev == t.stat().st_dev else shutil.copy(f, t / 'lib' / f.name)
        for f in ('abc.script', 'abc.constr'): shutil.copy(s.out / f, t / f)
        L = [l.replace(str(s.out), str(t)).replace('@TOP', base) for l in s.unit]
        keep = re.compile(r' -keep (\S+?)\.\S+')
        L = [keep.sub(lambda x: x[0] if x[1] == base else '', l).replace(' -all', ' -all' if base in s.kept else '') if l.startswith('chip_fsm') else l for l in L]
        yosys(s.bin, t, s.plug + [f'read_rtlil {t}/in.il'] + L + [f'write_rtlil {t}/out.il'], 'unit'); shutil.rmtree(t / 'run'); shutil.rmtree(t / 'lib'); (t / 'done').write_text(sums(t))
        try: t.rename(d)
        except OSError: shutil.rmtree(t)                      # another run was faster
        return d, True


def read_orders(f):
    """{sum of the text: (module, order)}"""
    r = {}
    for l in pathlib.Path(f).read_text().splitlines():
        if l and not l.startswith(('#', 'module\t')): m, t, k = l.split('\t')[:3]; r[t] = (m, int(k))
    return r


def front(fl, U, canon):
    """the canonical texts in U; [(name, base name, sum of the text, [submodules], file)]"""
    shutil.rmtree(U, ignore_errors=True); U.mkdir(); (U / 'rtl').symlink_to(fl.rtl)
    yosys(fl.bin, U, [f'plugin -i {canon}'] + fl.front + [f'write_rtlil {U}/raw.il', f'chip_canon -dir {U}'], 'front')
    r = []
    for l in (U / 'modules.tsv').read_text().splitlines(): n, b, f, kids = l.split('\t'); r.append((n, b, sha((U / f).read_bytes()), kids.split(' ') if kids else [], U / f))
    return sorted(r)


def main():
    p = argparse.ArgumentParser(); p.add_argument('out'); p.add_argument('--canon', required=True); p.add_argument('--jobs', type=int, default=4); p.add_argument('--orders', default='none')
    p.add_argument('--store', default=STORE); p.add_argument('--yosys', default=YOSYS); a = p.parse_args()
    out = pathlib.Path(a.out).resolve(); fl = Flow(out, a.yosys, a.store); t0 = time.time(); mods = front(fl, out / 'front', a.canon)
    for k in fl.keep:
        if k not in {m[1] for m in mods}: sys.exit(f'chip_modules.py: the design has no module {k} (--keep-codes)')
    units = {m[2]: m for m in mods}; fixed = a.orders.isdigit(); orders = {} if a.orders == 'none' else {m[2]: (m[1], int(a.orders)) for m in mods} if fixed else read_orders(a.orders)
    print(f'chip_modules: {len(mods)} modules, {len(units)} different; front {time.time() - t0:.0f} s', flush=True); todo = sorted(units.values(), key=lambda m: -m[4].stat().st_size)
    with ThreadPoolExecutor(a.jobs) as ex: D = dict(zip([m[2] for m in todo], ex.map(lambda m: fl.make(m[1], m[2], m[4], orders.get(m[2], ('', 0))[1]), todo)))
    new = sorted({units[t][1] for t, (d, made) in D.items() if made}); print(f'chip_modules: {sum(v[1] for v in D.values())} synthesised, {sum(not v[1] for v in D.values())} from the store, at {time.time() - t0:.0f} s' + (f'; synthesised: {" ".join(new)}' if len(new) < 30 else ''), flush=True)
    if a.orders != 'none' and not fixed:
        miss = sorted({m[1] for m in mods if m[2] not in orders}); gone = sorted({v[0] for t, v in orders.items() if t not in units})
        print(f'chip_modules: order not chosen yet (order 0 taken): {len(miss)} modules' + (': ' + ' '.join(miss) if miss else ''), flush=True)
        open(out / 'config.txt', 'a').write(f'orders_not_chosen {len(miss)} of {len({m[1] for m in mods})} modules' + (': ' + ' '.join(miss) if miss else '') + '\n')
        if gone: print(f'chip_modules: choices without a module in this design: {" ".join(gone) if len(gone) < 40 else len(gone)}', flush=True)
    merge(fl, out, mods, D, orders, a); prune(a.store); print(f'chip_modules: done in {time.time() - t0:.0f} s', flush=True)


def merge(fl, out, mods, D, orders, a):
    mac = re.compile(r'\b(csram|crom)_(\d+)\b'); num = {}; tabs = {f: [] for f in ('mems.tsv', 'mems_wide.tsv', 'fsm.tsv', 'gates.tsv')}; head = {}; rows = []; shells = {}; cache = {}
    logs = [(out / 'front/front.log').read_text()]; words = open(out / 'words.il', 'w') if fl.words else None; mapped = open(out / 'front/mapped.il', 'w')
    for f in out.glob('crom_*.hex'): f.unlink()
    for name, base, text, kids, _ in mods:
        d = D[text][0]; names = {f'\\{base}': name} | {f'\\{short(k).split("$")[0]}$kid{i}': k for i, k in enumerate(kids)}
        def macro(x):                                         # the number hangs on the module's name and the macro's place in it, not on the memories elsewhere
            k = (name, x[0])
            if k not in num:
                num[k] = f'{x[1]}_{int(sha(name + " " + x[0]), 16) % 10**7}'
                if len(set(num.values())) != len(num): sys.exit(f'chip_modules.py: two macros with the number of {num[k]}: another modulus, please')
            return num[k]
        def back(t): return re.sub(r'^((?:module|  cell) )(\\\S+)', lambda x: x[1] + names.get(x[2], x[2]), mac.sub(macro, t), flags=re.M)
        if text not in cache: cache[text] = {f: modules_of((d / f).read_text()) for f in ('words.il', 'out.il') if (d / f).exists()}, (d / 'unit.log').read_text(), {f: (d / f).read_text().splitlines() for f in tabs if (d / f).exists()}
        ils, log, tables = cache[text]
        for f, ls in tables.items():
            head[f] = ls[0]; col = 2 if f == 'mems.tsv' else 0
            for l in ls[1:]:
                c = l.split('\t'); c[col] = short(name) if c[col] == base else c[col]; tabs[f].append(mac.sub(macro, '\t'.join(c)))
        for q in sorted(d.glob('crom_*.hex')): shutil.copy(q, out / (mac.sub(macro, q.stem) + '.hex'))
        for f, g in (('words.il', words), ('out.il', mapped)):
            if g is None: continue
            for n, t in ils[f].items():
                if n == f'\\{base}': g.write(back(t))
                elif mac.fullmatch(short(n)): g.write(mac.sub(macro, t))
                elif n not in names: shells[(f, n)] = t
        logs.append(log.replace(f"`\\{base}'", f"`{name}'").replace(f'module {base}\n', f'module {short(name)}\n'))
        gates = ils['out.il'][f'\\{base}']; rows.append('\t'.join([short(name), d.name, text, sha(gates), str(gates.count('\n  cell ')), str(orders.get(text, ('', 0))[1]), '-' if a.orders == 'none' or a.orders.isdigit() else 'chosen' if text in orders else 'not chosen yet']))
    for (f, n), t in shells.items():
        g = words if f == 'words.il' else mapped
        if g: g.write(t)
    mapped.close(); words and words.close()
    for f, t in tabs.items():
        if f in head: (out / f).write_text('\n'.join([head[f], *t]) + '\n')
    (out / 'units.tsv').write_text('\n'.join(['module\tunit\ttext\tgates\tcells\torder\tchoice', *rows]) + '\n')
    yosys(fl.bin, out / 'front', [f'read_rtlil {out}/front/mapped.il', f'hierarchy -top {fl.top}'] + fl.end, 'merge'); logs.append((out / 'front/merge.log').read_text())
    (out / 'yosys.log').write_text('\n'.join(logs)); (out / 'front/mapped.il').unlink()


if __name__ == '__main__': main()
