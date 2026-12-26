#!/usr/bin/env python3
"""chip_check.py <ref> [--base REF] [--modules a,b] [--name-prefix P] [--tol 0.04] [--out FILE]

The chip clock as a merge check (K60-189, WF-49; rule of 2026-12-05: every changed module gets a block-level
Nangate45 synthesis before it goes on `next`). For the RTL modules <ref> changes against --base (default: the merge
base of main and <ref>):
  1. the modules: every `module` declared in an rtl/*.sv file the change touches (or --modules). Packages are listed,
     not synthesised (their users are not followed). A file that is not among the decoder's sources
     (`fpga/u200/build.sh --sources`: a bench top such as coef_top) is listed, not synthesised: bin/chip_synth.sh
     reads that list and cannot elaborate it (K60-201: the check of a change to coef_top.sv aborted on it). dec_top / dec_host / tile_engines are the whole decoder's
     business (one whole-decoder run a batch: tools/chip_scoreboard.py) and are listed, not run;
  2. each module on both sides, as its own top at its default parameters, twice: `bin/chip_synth.sh <module> --lib
     nangate45 --no-repair-timing` (1 ns target; the whole decoder's flow, so buffers and slews are repaired and the
     timing is not) with each of two numberings of yosys's cells (NUMBERINGS), in a detached checkout of that side,
     through ramq (label chip-synth), all side by side. A side whose rtl/ tree was synthesised before is read from the
     record (~/chip/check/numberings.tsv: module, the git tree id of rtl/, figures) instead of run again;
  3. the figures: needed ns = 1 ns less the worst setup slack (every endpoint, ports included: as docs/chip-memories.md
     reads a block), the register-to-register needed ns, NAND2-equivalents (tools/chip_figures.py's total) and
     flip-flops; of the two numberings the worse of each;
  4. the verdict per module on that worse needed ns: SLOWER when it grew by more than --tol (default 4 %), FASTER when
     it fell by more, SAME otherwise; BIGGER when the NAND2-eq grew by more than 5 %.
Why before the repair, twice, and 4 % (K60-221, 2026-12-24):
  - Until then the figure was the one after OpenROAD's repair_timing, which the whole decoder does not get. The worst
    path of warp_setup at e33f6ac read 2.036 ns here (FASTER than 17b163d's 2.198) and was 2.627 ns in the decoder
    (2.553 at 17b163d); before the repair the same run said 2.464. Its fix cf19e1f read SAME (2.016).
  - The cells' names order the mapping, so the same RTL gives other figures under another numbering. Needed ns of
    eight numberings a block (yosys's default; from 10,000,000, so that no name changes its length; six starts that put
    the step to 10,000,000 at 15 .. 90 % of the cells), at 6009c0a unless named:
      cdf_store 0.502, cfl 1.759, lf_filt 3.507: the same in all eight
      itx_unr 1.879 .. 1.951 (3.8 %)     mv_stack 1.801 .. 1.924 (6.8 %)     lr_sgr_f 2.081 .. 2.099 (0.9 %)
      warp_setup 17b163d 2.475 .. 2.563 (3.6 %), e33f6ac 2.464 .. 2.729 (10.8 %), cf19e1f 2.143 .. 2.199 (2.6 %)
    The worse of the first two is within 2 % of the worst of the eight in all nine.
  - A change that does nothing, taken as two of a block's eight figures against another two: the worse grows by more
    than 1 % in 8.0 % of the draws, 2 and 3 % in 5.4, 4 % in 0.4. With one figure a side: 10.1, 7.7, 7.5, 3.8. The
    limit of 1 % on one figure until then called such a change SLOWER one time in ten.
  - Another numbering is a mild disturbance, so read SAME near 4 % with care: lf_filt did not move here (default
    parameters), but its copies in the decoder went from 2.220 to 2.342 ns between e33f6ac and cf19e1f, its file
    unchanged (docs/chip-figures.md, "How far to trust these figures"); and two spellings of one function of tile_syntax
    were 10 % apart (2.271 and 2.498 ns, one numbering, after the repair: docs/eight-columns.md).
  - What it does not see: a loss below 4 % (several in a row add up: compare with main, not with the last batch), and
    paths that cross the block's ports (msac: 1.73 ns alone, 2.24 in the decoder of 17b163d).
Figures in the record of the tool before (~/chip/check/blocks.tsv, and in docs/) are after the repair: not comparable.
Prints a table and, last, `CHIP_CHECK <ref sha>: N modules, K slower[: names]` (or `CHIP_CHECK_ABORT <why>`), also
written to --out (default ~/chip/check/<sha>.txt). Exit 0 when nothing is slower, 3 when something is, 1 on an abort.
The block's figure is at its default parameters, which differ from the decoder's for some blocks (docs/chip-layout.md
lists them): good for before / after, not for the decoder's clock."""
import argparse
import datetime
import os
import re
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHK = os.path.expanduser('~/chip/check')
REC = os.path.join(CHK, 'numberings.tsv')
FIELDS = ['module', 'rtl_tree', 'commit', 'lib', 'needed_ns', 'needed_each', 'r2r_ns', 'nand2_k', 'ff', 'run', 'written']
# where yosys starts numbering its cells (bin/chip_synth.sh --autoidx; None: its default), one synthesis each
NUMBERINGS = (None, 10000000)
TOL = 0.04
WHOLE = {'dec_top', 'dec_host', 'tile_engines'}
# ramq reservations (GB): the highest peak of the block in ramq's ledger up to 2026-12-24 plus a quarter, 2 at least.
# That is yosys. OpenROAD and OpenSTA run after it in containers ramq does not count, and stay below it: recon_top 6.6
# against 11.7 to 14.4, fc_plane 2.4 against 17.7, tile_syntax 1.3 against 2.6 (anonymous memory, sampled every 3 s).
# Until then recon_top reserved 50, itx2d 30 and the small blocks 8, and a batch's checks held the image and the gate back.
GB = {'fc_top': 35, 'fc_plane': 22, 'cdef_stream': 20, 'recon_top': 18, 'cdef_row': 18, 'itx2d': 8, 'mc_lane': 5, 'itx_unr': 5, 'tile_syntax': 5,
      'mc_filt': 4, 'lr_stream': 3}
GB.update(dict.fromkeys("""ipred lf_stream blk_syntax mv_mem blk_ctx lr_sgr_f lr_sgr_ab lr_wiener_v lr_wiener_h sr_stream
    warp_setup cfl mv_stack itx_row coef_rd msac sym_path sym_seq rec_fifo ev_store pace_cnt pal_syntax lr_syntax lf_edge lf_feed
    lf_filt cdf_store""".split(), 2))
GB_UNKNOWN = 8          # a block without a measured peak
TAG = f'p{os.getpid()}'       # this check's own checkouts, ramq names and run directories
out_lines = []
checkouts = []


def say(s):
    print(s, flush=True)
    out_lines.append(s)


def git(*a, cwd=ROOT):
    return subprocess.run(['git', *a], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def abort(why):
    if checkouts:             # jobs of this check may still be using them
        say(f"checkouts left behind, for 'git worktree remove': {' '.join(checkouts)}")
    say(f"CHIP_CHECK_ABORT {why}")
    finish(1)


def finish(rc):
    if ARGS.out:
        os.makedirs(os.path.dirname(ARGS.out), exist_ok=True)
        open(ARGS.out, 'w').write('\n'.join(out_lines) + '\n')
    sys.exit(rc)


def modules_in(commit, path):
    try:
        src = git('show', f'{commit}:{path}')
    except subprocess.CalledProcessError:
        return [], []
    src = re.sub(r'//[^\n]*', '', src)
    return re.findall(r'^\s*module\s+(?:automatic\s+)?(\w+)', src, re.M), re.findall(r'^\s*package\s+(\w+)', src, re.M)


def record():
    rec = {}
    if os.path.exists(REC):
        for line in open(REC):
            p = line.rstrip('\n').split('\t')
            if p[0] == 'module' or len(p) != len(FIELDS):
                continue
            r = dict(zip(FIELDS, p))
            rec[(r['module'], r['rtl_tree'], r['lib'])] = r
    return rec


def figures(run):
    """needed ns (all endpoints), register-to-register needed ns, NAND2-eq (k), flip-flops of one chip_synth run"""
    cfg = open(os.path.join(run, 'config.txt')).readline().split()
    cfg = dict(zip(cfg[0::2], cfg[1::2]))
    period = int(cfg['clock_ps']) / 1000.0
    s = open(os.path.join(run, 'sta_summary.txt')).read()
    m = re.search(r'wns_ns (-?[0-9.]+)', s)
    if not m:
        raise ValueError(f"{run}/sta_summary.txt: no wns_ns line")
    needed = period - float(m.group(1))
    r2r = None
    for line in open(os.path.join(run, 'sta_reg2reg.txt')):
        m2 = re.match(r'\s*(-?[0-9.]+)\s+slack', line)
        if m2:
            r2r = period - float(m2.group(1))
    p = subprocess.run([sys.executable, os.path.join(ROOT, 'tools', 'chip_figures.py'), run, '--depth', '0'],
                       capture_output=True, text=True)
    m3 = re.search(r'total: logic \d+ um2 = ([0-9.]+) M NAND2-eq, (\d+) flip-flops', p.stdout)
    if p.returncode or not m3:
        raise ValueError(f"tools/chip_figures.py {run}: no total line (rc {p.returncode})")
    return needed, r2r, float(m3.group(1)) * 1e3, int(m3.group(2))


def worse(runs):
    """the record's figures of one side: the worse numbering's of each, and the needed ns of every numbering"""
    f = [figures(r) for r in runs]
    r2r = [x[1] for x in f if x[1] is not None]
    return {'needed_ns': f'{max(x[0] for x in f):.3f}', 'needed_each': '/'.join(f'{x[0]:.3f}' for x in f),
            'r2r_ns': f'{max(r2r):.3f}' if r2r else '', 'nand2_k': f'{max(x[2] for x in f):.1f}', 'ff': str(f[0][3])}


def checkout(commit):
    """a detached checkout of <commit> with THIS checkout's flow (bin/chip_synth.sh, synth/chip/) laid over it, so
    that both sides are synthesised by the same flow; the side's own fpga/u200/build.sh --sources lists its files"""
    wt = os.path.join(CHK, f'wt-{commit}-{TAG}')
    if wt in checkouts:
        return wt
    git('worktree', 'add', '-q', '--detach', wt, commit)
    checkouts.append(wt)
    if '--sources' not in open(os.path.join(wt, 'fpga', 'u200', 'build.sh')).read():
        abort(f"{commit}: its fpga/u200/build.sh has no --sources (older than 53f3035): bin/chip_synth.sh cannot list its files")
    shutil.copy2(os.path.join(ROOT, 'bin', 'chip_synth.sh'), os.path.join(wt, 'bin', 'chip_synth.sh'))
    shutil.copytree(os.path.join(ROOT, 'synth', 'chip'), os.path.join(wt, 'synth', 'chip'), dirs_exist_ok=True)
    return wt


def main():
    global ARGS
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('ref'); ap.add_argument('--base'); ap.add_argument('--modules')
    ap.add_argument('--name-prefix', default='cc-', help='ramq job names start with this (a fork uses its own)')
    ap.add_argument('--tol', type=float, default=TOL); ap.add_argument('--out')
    ap.add_argument('--lib', default='nangate45')
    ARGS = a = ap.parse_args()
    try:
        sha = git('rev-parse', '--short=7', a.ref + '^{commit}')
        base = git('rev-parse', '--short=7', (a.base or git('merge-base', 'main', a.ref)) + '^{commit}')
    except subprocess.CalledProcessError as e:
        a.out = a.out or os.path.join(CHK, f'{a.ref.replace("/", "_")}.txt')
        abort(f"cannot resolve {a.ref} / {a.base or 'merge-base with main'}: {e.stderr.strip()}")
    a.out = a.out or os.path.join(CHK, f'{sha}.txt')
    os.makedirs(CHK, exist_ok=True)
    # checks run side by side: each has its own checkouts, job names and run directories (TAG). Until 2026-12-25 one lock
    # covered a whole check, and four small ones waited 4.5 h without a word behind one that waited for memory (WF-97).
    say(f"chip check of {a.ref} ({sha}) against {base}, {a.lib}, {datetime.datetime.now().astimezone():%Y-%m-%d %H:%M %Z}")
    files = [f for f in git('diff', '--name-only', base, sha, '--', 'rtl').split() if f.endswith(('.sv', '.v'))]
    srcs = {os.path.basename(x) for x in subprocess.run([os.path.join(ROOT, 'fpga', 'u200', 'build.sh'), '--sources'],
                                                         check=True, capture_output=True, text=True).stdout.split()}
    bench = [f for f in files if os.path.basename(f) not in srcs]
    mods, pkgs, have = [], [], {base: set(), sha: set()}
    for f in files:
        if f in bench:
            continue
        for side in (sha, base):
            mn, pn = modules_in(side, f)
            have[side].update(mn)
            mods += [m for m in mn if m not in mods]; pkgs += [p for p in pn if p not in pkgs]
    if a.modules:
        mods = a.modules.split(',')
    say(f"files changed under rtl/: {len(files)} ({' '.join(files) or 'none'})")
    if bench:
        say(f"not among the decoder's sources (fpga/u200/build.sh --sources), not synthesised: {' '.join(bench)}")
    if pkgs:
        say(f"packages changed (their users are not synthesised by this check): {' '.join(pkgs)}")
    whole = [m for m in mods if m in WHOLE]
    if whole:
        say(f"whole-decoder modules, not run here (one whole-decoder run a batch, tools/chip_scoreboard.py): {' '.join(whole)}")
    mods = [m for m in mods if m not in WHOLE]
    if not mods:
        say(f"CHIP_CHECK {sha}: 0 modules, 0 slower")
        finish(0)
    rec = record()
    trees = {s: git('rev-parse', f'{s}:rtl') for s in (base, sha)}
    ramq = shutil.which('ramq') or os.path.expanduser('~/ramq/bin/ramq')
    jobs = {}
    for side in (base, sha):
        for m in mods:
            if (m, trees[side], a.lib) in rec:
                continue
            if a.modules is None and m not in have[side]:
                continue                     # the module does not exist on this side (new or deleted)
            wt = checkout(side)
            runs = []
            for i, start in enumerate(NUMBERINGS, 1):
                run = os.path.join(CHK, f'{m}-{a.lib}-{side}-{TAG}-n{i}')
                name = f'{a.name_prefix}{m}-{side}-{TAG}-n{i}'
                cmd = [ramq, 'run', '-', '--base-gb', str(GB.get(m, GB_UNKNOWN)), '--per-worker-gb', '0', '--max-width', '1',
                       '--label', 'chip-synth', '--name', name, '--detach', '--log', run + '.log', '--',
                       os.path.join(wt, 'bin', 'chip_synth.sh'), m, '--lib', a.lib, '--no-repair-timing', '--out', run]
                cmd += ['--autoidx', str(start)] if start else []
                p = subprocess.run(cmd, cwd=wt, capture_output=True, text=True)
                if p.returncode:
                    abort(f"ramq refused {name}: {p.stderr.strip()[-200:]}")
                runs.append((name, run))
                say(f"launched {name} -> {run}")
            jobs[(m, side)] = runs
    for (m, side), runs in jobs.items():
        for name, run in runs:
            p = subprocess.run([ramq, 'wait', name], capture_output=True, text=True)
            line = (p.stdout.strip().splitlines() or ['?'])[-1]
            say(f"  {line}")
            if p.returncode:
                # the job's own reason, where bin/chip_synth.sh gave one (a tool's failure)
                why = ''
                try:
                    with open(run + '.log') as f:
                        why = ([l.strip() for l in f if l.startswith('chip_synth.sh: ')] or [''])[0]
                except OSError:
                    pass
                abort(f"{name} failed (rc {p.returncode}): {why[:300] + ': ' if why else ''}see {run}.log")
        try:
            fig = worse([run for _, run in runs])
        except (OSError, ValueError, KeyError) as e:
            abort(f"{m} at {side}: {e}")
        r = {'module': m, 'rtl_tree': trees[side], 'commit': side, 'lib': a.lib, **fig,
             'run': os.path.join(CHK, f'{m}-{a.lib}-{side}-{TAG}-n*'),
             'written': f'{datetime.datetime.now().astimezone():%Y-%m-%d %H:%M}'}
        new = not os.path.exists(REC)
        with open(REC, 'a') as f:
            if new:
                f.write('\t'.join(FIELDS) + '\n')
            f.write('\t'.join(r[x] for x in FIELDS) + '\n')
        rec[(m, trees[side], a.lib)] = r
    say('')
    say(f"needed ns: the worse of {len(NUMBERINGS)} numberings (each in brackets), before any timing repair, as the whole decoder's")
    say(f"| module | needed ns {base} | needed ns {sha} | MHz before / after | reg2reg ns before / after | "
        f"kNAND2-eq before / after | flip-flops before / after | verdict |")
    say('|---|---:|---:|---|---|---|---|---|')
    ns = lambda x: f"{x['needed_ns']} ({x['needed_each'].replace('/', ' / ')})"
    slower = []
    for m in mods:
        b, n = rec.get((m, trees[base], a.lib)), rec.get((m, trees[sha], a.lib))
        if not b or not n:
            say(f"| {m} | {ns(b) if b else 'none'} | {ns(n) if n else 'none'} | | | | | "
                f"{'NEW' if not b else 'GONE'} |")
            continue
        bn, nn = float(b['needed_ns']), float(n['needed_ns'])
        v = 'SLOWER' if nn > bn * (1 + a.tol) else 'FASTER' if nn < bn * (1 - a.tol) else 'SAME'
        if float(n['nand2_k']) > float(b['nand2_k']) * 1.05:
            v += ', BIGGER'
        if v.startswith('SLOWER'):
            slower.append(f"{m} {bn:.3f} -> {nn:.3f} ns ({1000 / bn:.0f} -> {1000 / nn:.0f} MHz)")
        say(f"| {m} | {ns(b)} | {ns(n)} | {1000 / bn:.0f} / {1000 / nn:.0f} | {b['r2r_ns']} / {n['r2r_ns']} | "
            f"{b['nand2_k']} / {n['nand2_k']} | {b['ff']} / {n['ff']} | {v} |")
    say('')
    say(f"CHIP_CHECK {sha}: {len(mods)} modules, {len(slower)} slower" + (': ' + '; '.join(slower) if slower else ''))
    for wt in checkouts:
        subprocess.run(['git', 'worktree', 'remove', '--force', wt], cwd=ROOT, capture_output=True)
    finish(3 if slower else 0)


if __name__ == '__main__':
    main()
