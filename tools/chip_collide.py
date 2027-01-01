#!/usr/bin/env python3
"""chip_collide.py: does the decoder need the old word of a memory that is read and written at one address in one clock? (docs/chip-collisions.md)

  chip_collide.py <chip dir> <work dir> [--ivf a,b] [--frames 1] [--jobs 3] [--off a,b | --only a,b] [--name NAME]

A compiled memory with a read and a write port usually leaves that read undefined; the FPGA's memories give the old word. tools/chip_lockstep.py inverts it in every memory
and says only that an output differs. This one finds the memory: every memory macro of the netlist returns the word inverted, all of its bits, and until its next read,
when a read and a write with any bit enabled overlap in one clock; which ones do is chosen, and the collisions are counted. The rest is the lockstep: the netlist beside the RTL, every output compared in every clock, a
channel's address and data while it is valid.
Every stream is a run of its own beside the others (--jobs at a time) from one build; a second call with the same work dir uses the build again.

--off:  these memories keep the old word (they are counted all the same); --only: all others keep it. Names as the first column of the table, or a part of them:
        `mv_mem` is every memory with that in its module's name. --only none: only count.
Result: <work dir>/<name>/<stream>.tsv, a line a memory: reads that met a write up to the first clock with a difference, those that overlap in enabled bits, the first and the last
clock, whether the word was inverted; and <work dir>/<name>/summary.txt. Exit status 1 if an output differed.
A difference does not say which memory: --off the suspects, or --only one, from the same build. No collision in a run proves nothing."""
import argparse
import concurrent.futures
import hashlib
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chip_lockstep as cl  # noqa: E402

STREAMS = ','.join([f'{cl.ROOT}/streams/inter/{x}.ivf' for x in cl.STREAMS])

# linked into the bench: which memories invert (COLL_BAD, one number a line), the counts (COLL_OUT), written every 65,536 clocks, at the first difference and at the end
COUNT = r'''
#include <cstdio>
#include <cstdlib>
#include <map>
struct Hit { long long n = 0, bits = 0, first = 0, last = 0; };
static std::map<int, Hit> hits; static std::map<int, bool> bad; static long long now = 0, first_diff = -1; static bool init = false; static int asked = 0;
static void dump() {
    const char* p = getenv("COLL_OUT"); if (!p) return;
    FILE* f = fopen(p, "w"); if (!f) abort();
    fprintf(f, "# clocks %lld first_difference %lld memories %d inverting %d\n", now, first_diff, asked, (int)bad.size());
    for (auto& h : hits) fprintf(f, "%d\t%lld\t%lld\t%lld\t%lld\t%d\n", h.first, h.second.n, h.second.bits, h.second.first, h.second.last, (int)bad.count(h.first));
    fclose(f);
}
extern "C" int coll_bad(int id) {
    if (!init) {
        init = true; atexit(dump); const char* p = getenv("COLL_BAD"); FILE* f = p ? fopen(p, "r") : nullptr; if (!f) { fprintf(stderr, "COLL_BAD?\n"); abort(); }
        for (int i; fscanf(f, "%d", &i) == 1;) bad[i] = true;
        fclose(f);
    }
    asked++; return bad.count(id);
}
extern "C" void coll_hit(int id, int bits) { if (first_diff >= 0) return; Hit& h = hits[id]; if (!h.n++) h.first = now; h.bits += bits; h.last = now; }
extern "C" void coll_tick(long long clocks, int diff) { now = clocks; if (diff && first_diff < 0) { first_diff = clocks; dump(); } if (!(clocks & 0xffff)) dump(); }
'''


def table(chip):
    """csram number -> (name in the netlist, module, ports)"""
    rows = [l.split('\t') for l in open(f'{chip}/mems.tsv').read().splitlines()[1:]]
    t = {int(r[1].split('_')[1]): (r[2], r[3], f'{r[4]}x{r[5]}', r[11].strip()) for r in rows if r[0] == 'SRAM' and r[1] != '-'}
    return t


def pick(t, arg):
    out = set()
    for x in filter(None, (arg or '').split(',')):
        m = {i for i, r in t.items() if x in (f'csram_{i}', str(i)) or x in f'{r[0]}/{r[1]}'} if x != 'none' else set()
        if not m and x != 'none':
            sys.exit(f'chip_collide: no memory is called {x}')
        out |= m
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('chip'); ap.add_argument('work'); ap.add_argument('--ivf', default=STREAMS); ap.add_argument('--frames'); ap.add_argument('--jobs', type=int, default=3)
    g = ap.add_mutually_exclusive_group(); g.add_argument('--off'); g.add_argument('--only'); ap.add_argument('--name', default='all'); a = ap.parse_args()
    chip, w = os.path.abspath(a.chip), os.path.abspath(a.work); t = table(chip); d = f'{w}/{a.name}'; os.makedirs(d, exist_ok=True)
    if w.startswith(chip + os.sep):
        sys.exit("chip_collide: the work directory is not to lie in the run's")
    bad = pick(t, a.only) if a.only else set(t) - pick(t, a.off)
    open(f'{d}/bad.txt', 'w').write(''.join(f'{i}\n' for i in sorted(bad)))
    params, sha = cl.run_params(chip)
    env = dict(os.environ, **params, CHIP_NETLIST=w, TS_BUILD_TAG=f'collide_{hashlib.sha1(w.encode()).hexdigest()[:6]}', TS_MAKE_JOBS=str(a.jobs), TS_POOL='10', TS_PAUSE='300', TS_PLUSARGS='+gate_hold=64')
    il = hashlib.sha1(open(f'{chip}/words.il', 'rb').read()).hexdigest()
    key = il + hashlib.sha1((open(cl.__file__).read() + open(cl.cp.__file__).read() + COUNT).encode()).hexdigest()
    bench = lambda e, log: subprocess.run([sys.executable, 'tb/runner.py', 'dec_host', 'test_dec_host_inter'], cwd=cl.ROOT, env=dict(env, **e), stdout=open(log, 'w'), stderr=subprocess.STDOUT).returncode
    done = lambda n: os.path.exists(f'{w}/{n}') and open(f'{w}/{n}').read() == key
    if not done('built'):
        if not done('compiled'):
            open(f'{w}/coll.cpp', 'w').write(COUNT); cl.netlist(chip, w, a.jobs, count=True); open(f'{w}/compiled', 'w').write(key)
        cl.checker(w, count=True)
        if bench({'TS_BUILD_ONLY': '1', 'TS_IVF': a.ivf}, f'{w}/build.log'):
            sys.exit(f'chip_collide: the bench does not build: {w}/build.log')
        open(f'{w}/built', 'w').write(key); print('built', flush=True)

    def one(ivf):
        s = os.path.basename(ivf); o = f'{d}/{s}.raw'; log = f'{d}/{s}.log'
        rc = bench({'TS_RUN_ONLY': '1', 'TS_IVF': ivf, 'TS_TEST_DIR': f'{d}/{s}.run', 'COLL_BAD': f'{d}/bad.txt', 'COLL_OUT': o, **({'TS_FRAMES': a.frames} if a.frames else {})}, log)
        text = open(log, errors='replace').read(); ls = [l[l.index('LOCKSTEP'):] for l in text.splitlines() if 'LOCKSTEP: ' in l]
        same = rc == 0 and bool(ls) and ls[-1].endswith('-> PASS') and not any(l.startswith('LOCKSTEP: clock') for l in ls)
        head, *rows = open(o).read().splitlines() if os.path.exists(o) else ['# no counts']
        m = re.search(r'memories (\d+) inverting (\d+)', head)
        if not m or int(m[1]) != len(t):
            return s, None, [f'{s}: the netlist asked for {m and m[1]} memories of {len(t)}, bench rc {rc}: {log}']
        with open(f'{d}/{s}.tsv', 'w') as f:
            f.write('memory\tmodule\tarray\tshape\tports\tcollisions\toverlap_in_enabled_bits\tfirst\tlast\tinverted\n')
            for r in rows:
                i, *c = r.split('\t'); x = t[int(i)]; f.write('\t'.join([f'csram_{i}', *x, *c]) + '\n')
        return s, same, [f"{s}: {'no output differs' if same else 'OUTPUTS DIFFER' if any('LOCKSTEP: clock' in l for l in ls) else 'BENCH FAILED'}, bench rc {rc}, {head[2:]}, memories with a collision {len(rows)}"] + ls[:4]

    lines = [f'commit {sha} words.il {il[:12]} memories {len(t)}, inverting {len(bad)}, off {a.off}, only {a.only}, frames {a.frames or "all"}']
    with concurrent.futures.ThreadPoolExecutor(a.jobs) as ex:
        res = []
        for s, same, ls in ex.map(one, a.ivf.split(',')):
            res.append(same); lines += ls; print('\n'.join(ls), flush=True)
    open(f'{d}/summary.txt', 'w').write('\n'.join(lines) + '\n'); sys.exit(0 if all(res) else 1)


if __name__ == '__main__':
    main()
