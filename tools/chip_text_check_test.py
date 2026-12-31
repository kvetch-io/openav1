#!/usr/bin/env python3
"""chip_text_check_test.py <run dir> [--store DIR] [--yosys BIN] [--work DIR]: mistakes planted in the writer (synth/chip/chip_canon.cc) and in reorder()
(tools/chip_modules.py), one at a time; tools/chip_text_check.py must call out every one. <run dir>: a small run of tools/chip_modules.py that passes, e.g.
blk_syntax. Only the front end runs again and the units are taken as the mistaken texts: nothing is synthesised."""
import argparse, pathlib, re, subprocess, sys, tempfile
import chip_modules as cm
import chip_text_check as ck

CC = pathlib.Path(__file__).resolve().parent.parent / 'synth/chip/chip_canon.cc'
BITS = 'for (int b : ports[i][k].bits) q.append(bit[b]);'
CON = 'if (r != b) con.push_back({b, r});'
DUMP = 'RTLIL_BACKEND::dump_cell(f, "  ", cs[i]);'
PLANTS = [('two bits of an input swapped', BITS, BITS + ' if (i == n / 2 && x.first.str() == "\\\\A" && GetSize(q) > 1) { auto z = q[0]; q[0] = q[1]; q[1] = z; }'),
          ('an input taken from its neighbour', BITS, BITS + ' if (i == n / 3 && x.first.str() == "\\\\A") q[0] = bit[(ports[i][k].bits[0] + 1) % nc.size()];'),
          ('A and B of a subtraction swapped', DUMP, 'static int done1 = 0; if (cs[i]->type.str() == "$sub" && !done1) { done1 = 1; auto z = cs[i]->getPort(ID::A), y = cs[i]->getPort(ID::B); cs[i]->setPort(ID::A, y); cs[i]->setPort(ID::B, z); } ' + DUMP),
          ('a constant 0 is 1', BITS, BITS + ' { static int c = 0; for (auto &z : x.second.chunks()) (void)z; if (!c) for (int j = 0; j < GetSize(q); j++) if (q[j] == RTLIL::S0) { q[j] = RTLIL::S1; c = 1; break; } }'),
          ('a parameter changed', DUMP, 'static int done2 = 0; if (cs[i]->type.str() == "$dff" && !done2) { done2 = 1; cs[i]->setParam(ID::CLK_POLARITY, RTLIL::Const(0, 1)); } ' + DUMP),
          ('a cell left out', DUMP, 'if (i != n / 2) ' + DUMP),
          ('an alias of a net left out', CON, 'static int c3 = 0; if (r != b && c3++) con.push_back({b, r});'),
          ('an alias the wrong way round', CON, 'if (r != b) con.push_back({r, b});'),
          ('an alias to the next bit', CON, 'if (r != b) { if (r.wire && r.wire->width > 1) r.offset = (r.offset + 1) % r.wire->width; con.push_back({b, r}); }'),
          ('two memories in one', 'mn[s] = "$m" + std::to_string(nm++);', 'mn[s] = "$m" + std::to_string(nm++ / 2);'),
          ('submodules numbered the wrong way', '"$kid" + std::to_string(kidmod.size());', '"$kid" + std::to_string(kidmod.size() ^ 1);'),
          ('an attribute of a cell lost', DUMP, 'cs[i]->attributes.clear(); ' + DUMP),
          ('an attribute of a memory lost', "if (s[0] == '$') x.second->attributes.clear();", 'x.second->attributes.clear();')]


def main():
    p = argparse.ArgumentParser(); p.add_argument('out'); p.add_argument('--store', default=cm.STORE); p.add_argument('--yosys', default=cm.YOSYS); p.add_argument('--work'); a = p.parse_args()
    src = CC.read_text(); run = pathlib.Path(a.out).resolve(); bad = 0; cfg = [str(pathlib.Path(a.yosys).parent / 'yosys-config') if '/' in a.yosys else 'yosys-config']
    flags = subprocess.run(cfg + ['--cxxflags'], capture_output=True, text=True, check=True).stdout.split()

    def go(what, cc, order, cut=None):
        """the design's texts by this writer, and what the check says"""
        with tempfile.TemporaryDirectory(dir=a.work) as t:
            t = pathlib.Path(t); d = t / 'd'; d.mkdir(); st = t / 'store'
            for f in ('abc.script', 'abc.constr', 'lib', 'rtl'): (d / f).symlink_to((run / f).resolve())
            (d / 'flow.ys').write_text((run / 'flow.ys').read_text().replace(str(run), str(d))); (t / 'c.cc').write_text(cc)
            subprocess.run(['g++', *flags, '-O1', '-shared', '-o', t / 'c.so', t / 'c.cc'], check=True)
            fl = cm.Flow(d, a.yosys, st); mods = cm.front(fl, d / 'front', t / 'c.so'); rows = ['']
            for n, b, x, kids, f in mods:
                (st / f'{b}-{x}').mkdir(parents=True, exist_ok=True); s = cm.reorder(f.read_text(), order); (st / f'{b}-{x}/in.il').write_text(cut(s) if cut else s); rows.append(f'{cm.short(n)}\t{b}-{x}')
            (d / 'units.tsv').write_text('\n'.join(rows) + '\n')
            r = subprocess.run([sys.executable, pathlib.Path(ck.__file__), d, '--store', st, '--yosys', a.yosys], capture_output=True, text=True); return r.returncode, r.stdout.strip().split('\n')

    for what, order in (('as it is, order 0', 0), ('as it is, order 5', 5)):
        rc, o = go(what, src, order); bad += rc != 0; print(('ok     ' if rc == 0 else 'WRONG  ') + f'{what}: {o[-1]}', flush=True)
    for what, old, new in PLANTS:
        if src.count(old) != 1: sys.exit(f'chip_text_check_test: {CC} has changed, "{old}" is there {src.count(old)} times')
        rc, o = go(what, src.replace(old, new), 0); bad += rc != 1; print(('caught ' if rc == 1 else 'MISSED ') + f'{what}: {o[0][:230]}', flush=True)
    def swap(s):                                              # the shuffle gives two multiplexers of one bit each other's output
        y = [x for x in re.finditer(r'cell \$mux \S+\n    parameter \\WIDTH 1\n    connect \\Y (\$w\d+\$)$', s, re.M)][:2]
        return s if len(y) < 2 else s[:y[0].start(1)] + y[1][1] + s[y[0].end(1):y[1].start(1)] + y[0][1] + s[y[1].end(1):]
    rc, o = go('', src, 5, swap); bad += rc != 1; print(('caught ' if rc == 1 else 'MISSED ') + f'the shuffle swaps two outputs: {o[0][:230]}')
    print(f'chip_text_check_test: {"FAIL" if bad else "PASS"}: {len(PLANTS) + 1} mistakes, {bad} not as expected'); sys.exit(bool(bad))


if __name__ == '__main__': main()
