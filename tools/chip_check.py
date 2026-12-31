#!/usr/bin/env python3
"""chip_check.py <ref> [--base REF] [--modules a,b] [--name-prefix P] [--tol 0.04] [--at-once 16] [--gb m=N,..] [--at-defaults] [--keep-netlists] [--out FILE]

The chip clock as a merge check (K60-189, WF-49; rule of 2026-12-05: every changed module gets a block-level
Nangate45 synthesis before it goes on `next`). For the RTL modules <ref> changes against --base (default: the merge
base of main and <ref>):
  1. the modules: every `module` declared in an rtl/*.sv file the change touches (or --modules). Packages are listed,
     not synthesised (their users are not followed). A file that is not among the decoder's sources
     (`fpga/u200/build.sh --sources`: a bench top such as coef_top) is listed, not synthesised: bin/chip_synth.sh
     reads that list and cannot elaborate it (K60-201: the check of a change to coef_top.sv aborted on it). dec_top / dec_host / tile_engines are the whole decoder's
     business (one whole-decoder run a batch: tools/chip_scoreboard.py) and are listed, not run;
     A module whose file did not change but which the decoder now builds with other parameters is added (dec_top can
     halve a memory by a parameter alone);
  2. each module on both sides, as its own top AT THE DECODER'S PARAMETERS, eight times: `bin/chip_synth.sh <module> --lib
     nangate45 --no-repair-timing` (1 ns target; the whole decoder's flow, so buffers and slews are repaired and the
     timing is not) with each of eight orders of its cells (--order 0 .. 7), in a detached checkout of that side,
     through ramq (label chip-synth), --at-once of them side by side. A side whose rtl/ tree was synthesised before is read from the
     record (~/chip/check/decoder-params.tsv: module, the git tree id of rtl/, parameters, figures) instead of run again;
  3. the figures: needed ns = 1 ns less the worst setup slack (every endpoint, ports included: as docs/chip-memories.md
     reads a block), the register-to-register needed ns, NAND2-equivalents (tools/chip_figures.py's total) and
     flip-flops; of each the mean of the eight;
  4. the verdict per module on that mean needed ns: SLOWER when it grew by more than --tol (default 4 %), FASTER when
     it fell by more, SAME otherwise; BIGGER when the NAND2-eq grew by more than 5 %.
Why the mean of eight orders, and 4 % (K60-310, 2026-12-31):
  - Which of several equally good netlists a module gets hangs on the order of its cells (tools/chip_modules.py, docs/chip-repeat.md). It moves the
    needed ns by 7.5 % between the least and the most of eight orders (the median module). Until then the verdict was on the worse of two: batch 40's
    mc_filt read SLOWER, 2.143 -> 2.258 ns, and is not: 2.113 -> 2.123 on the mean, 2.072 -> 2.062 on the best.
  - Measured on the draws of K60-309, of the 58 modules above 1 ns: two sets of orders of the SAME RTL drawn from a module's eight, and the second
    called slower by more than 4 %; then the second made slower by 6, 8 and 10 %:
        judged on          the same    +6 %     +8 %    +10 %
        the worse of two    10.8 %    77.4 %   88.4 %   95.0 %
        the best of eight    3.8 %    91.4 %   96.2 %   98.2 %
        median of eight      2.8 %    87.1 %   96.7 %   99.3 %
        mean of eight        1.0 %    92.2 %   98.8 %   99.7 %
    The best hangs on one lucky draw: itx_unr has 1.704 ns in order 0 and nothing below 1.98 in the other fifteen that were tried.
  - The difference is printed for every module, also where the verdict is SAME, with its standard error: several losses of 3 % in a row are a loss.
  - So the best of the eight is shown (the decoder gets a chosen order: synth/chip/orders.tsv), but the verdict is on the mean.
  - What it does not see: a loss below 4 % (several in a row add up: compare with main, not with the last batch), and
    paths that cross the block's ports (msac: 1.73 ns alone, 2.24 in the decoder of 17b163d).
  - A block with submodules has all of them in order k at once; the decoder chooses for each by itself.
Why before the repair of the timing (K60-221, 2026-12-24): the whole decoder does not get OpenROAD's repair_timing. The worst path of warp_setup at
e33f6ac read 2.036 ns after it, FASTER than 2.198 before the change, and was 2.627 in the decoder (2.553 before).
The parameters (WF-100, 2026-12-26): tools/chip_params.py elaborates dec_host at the chip configuration with TPE=2, once a
commit and for each side by itself, since a change may add a parameter or pass another value. The report prints them.
A module with several sets of parameters in the decoder (fc_plane: luma, chroma) is run once for every pair of sets, base
and ref, that the same instance has on the two sides. A module the decoder does not contain, or whose parameters are not
numbers, runs at its defaults and is marked NOT AT THE DECODER'S PARAMETERS in its row and in the last line.
When dec_host does not elaborate on a side the check aborts without a verdict (2026-12-26: 6138e7d broke the elaboration, and
blocks were judged at their defaults, with that mark only). --at-defaults goes on all the same, marks and all: for a commit
that cannot be elaborated.
Until then every block ran at its defaults: recon_top, mc_lane and mc_filt without the decoder's options, tile_syntax with
eight times its rows. That record (~/chip/check/numberings.tsv) and the figures in docs/ from before are not comparable.
A module without a clock port (itx_row) is timed from its inputs to its outputs. A module whose synthesis fails is marked FAILED; the
others get their rows, and the last line is CHIP_CHECK_ABORT.
The repaired netlists of a run it started (netlist_rd.v, netlist_rt.v: half of the run's size) are deleted once its figures are in the
record; --keep-netlists keeps them, for another timing of the same run (bin/chip_synth.sh --from sta). A failed run keeps its own. (WF-91)
Prints a table and, last, `CHIP_CHECK <ref sha>: N modules, K slower[: names]` (or `CHIP_CHECK_ABORT <why>`), also
written to --out (default ~/chip/check/<sha>.txt). Exit 0 when nothing is slower, 3 when something is, 1 on an abort.
Every memory macro is modelled with the same delay, whatever its size (bin/chip_synth.sh): a memory's size shows in the
bits and in the address and bank logic only."""
import argparse
import datetime
import os
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chip_params      # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHK = os.path.expanduser('~/chip/check')
REC = os.path.join(CHK, 'decoder-params.tsv')
FIELDS = ['module', 'rtl_tree', 'commit', 'lib', 'needed_ns', 'needed_each', 'r2r_ns', 'nand2_k', 'ff', 'run', 'written', 'params']
# the orders of its cells a module is synthesised in (bin/chip_synth.sh --order), one synthesis each
ORDERS = 8
TOL = 0.04
WHOLE = {'dec_top', 'dec_host', 'tile_engines'}
# ramq reservations (GB): the block's peak in ramq's ledger x 1.4, 1 at least (2026-12-26). That is yosys; OpenROAD and
# OpenSTA run after it in containers, whose memory ramq counts too since WF-86, and stay below it (recon_top 6.6 against 11.7 to 14.4).
# The peaks are those of the RTL since a3b6b67. Before it (K60-234) CDEF took far more: fc_top 25.9 (now 8.4), fc_plane 17.7
# (4.2), cdef_stream 15.7 (2.2), cdef_row 14.4 (0.6). A check against an older commit gives them by hand:
# --gb fc_top=35,fc_plane=22,cdef_stream=20,cdef_row=18.
# A job killed at its ceiling (1.25 x the reservation) is queued once more by ramq itself, with 1.5 x the reservation.
GB = {'recon_top': 13, 'fc_top': 12, 'fc_plane': 6, 'mc_filt': 4, 'mc_lane': 4, 'cdef_stream': 3, 'ipred': 3, 'itx2d': 3,
      'tile_syntax': 3, 'blk_syntax': 2, 'itx_unr': 2, 'lr_stream': 2}
GB.update(dict.fromkeys("""blk_ctx cdef_row cdf_store cfl coef_rd edge_line ev_store pic_ring sram_1rw fc_rstore frame_state_w lf_edge lf_feed
    lf_filt lf_stream lr_bstore lr_sgr_ab lr_sgr_f lr_syntax lr_wiener_h lr_wiener_v mf_band mf_project mi_store msac mv_mem
    mv_stack pace_cnt pal_syntax rec_fifo ref_fetch sr_stream sym_path sym_seq warp_setup""".split(), 1))
GB_UNKNOWN = 4          # a block without a measured peak
DEFAULTS = '(defaults)'
NOT_AT = "NOT AT THE DECODER'S PARAMETERS"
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


def clean():
    for wt in checkouts:
        subprocess.run(['git', 'worktree', 'remove', '--force', wt], cwd=ROOT, capture_output=True)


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


def sources(commit):
    """the names of the decoder's source files at a commit: its own fpga/u200/build.sh --sources (a file the change adds is
    in the list of its own commit only)"""
    with tempfile.TemporaryDirectory(dir=CHK) as d:
        tar = subprocess.run(['git', 'archive', commit, 'fpga/u200'], cwd=ROOT, check=True, capture_output=True).stdout
        subprocess.run(['tar', '-x', '-C', d], input=tar, check=True)
        p = subprocess.run([os.path.join(d, 'fpga', 'u200', 'build.sh'), '--sources'], capture_output=True, text=True)
        if p.returncode or not p.stdout.strip():
            abort(f"{commit}: fpga/u200/build.sh --sources gives no list: {p.stderr.strip()[-200:]}")
        return {os.path.basename(x) for x in p.stdout.split()}


def record():
    rec = {}
    if os.path.exists(REC):
        for line in open(REC):
            p = line.rstrip('\n').split('\t')
            if p[0] == 'module' or len(p) != len(FIELDS):
                continue
            r = dict(zip(FIELDS, p))
            rec[(r['module'], r['rtl_tree'], r['lib'], r['params'])] = r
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


def drop_netlists(runs):
    """the repaired netlists of finished runs: only bin/chip_synth.sh --from sta reads them again (WF-91)"""
    for run in runs:
        for f in ('netlist_rd.v', 'netlist_rt.v'):
            try:
                os.remove(os.path.join(run, f))
            except FileNotFoundError:
                pass


def means(runs):
    """the record's figures of one side: the mean over its orders, and the needed ns of every order"""
    f = [figures(r) for r in runs]
    r2r = [x[1] for x in f if x[1] is not None]
    return {'needed_ns': f'{statistics.mean(x[0] for x in f):.3f}', 'needed_each': '/'.join(f'{x[0]:.3f}' for x in f),
            'r2r_ns': f'{statistics.mean(r2r):.3f}' if r2r else '', 'nand2_k': f'{statistics.mean(x[2] for x in f):.1f}', 'ff': str(f[0][3])}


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
    shutil.copy2(os.path.join(ROOT, 'bin', 'dock.sh'), os.path.join(wt, 'bin', 'dock.sh'))      # chip_synth.sh calls it; no commit before WF-86 has it
    for f in ('chip_modules.py', 'chip_text_check.py', 'chip_mems_wide.py'):       # chip_synth.sh calls them
        shutil.copy2(os.path.join(ROOT, 'tools', f), os.path.join(wt, 'tools', f))
    shutil.copytree(os.path.join(ROOT, 'synth', 'chip'), os.path.join(wt, 'synth', 'chip'), dirs_exist_ok=True)
    return wt


def parameters(side, tree):
    """the decoder's instances at one side ({} and the reason where it does not elaborate)"""
    try:
        return chip_params.elaborate(checkout(side), tree), ''
    except (ValueError, OSError, StopIteration, subprocess.CalledProcessError) as e:
        return {}, str(e)


def variants(m, old, new):
    """what to run for module m: [(parameters at base, parameters at ref, instances)], one for each pair of parameter sets
    that an instance has on the two sides; None on a side where no instance could be matched"""
    side = lambda d: {p: chip_params.text(q) for p, (n, q) in d.items() if n == m}
    a, b = side(old), side(new)
    pairs = {}
    for path in [*b, *[p for p in a if p not in b]]:
        pairs.setdefault((a.get(path), b.get(path)), []).append(path)
    # an instance that was moved or renamed: with one set of parameters on the other side there is no doubt which
    fix = {}
    for (x, y), paths in pairs.items():
        x = next(iter(set(a.values()))) if x is None and len(set(a.values())) == 1 else x
        y = next(iter(set(b.values()))) if y is None and len(set(b.values())) == 1 else y
        fix.setdefault((x, y), []).extend(paths)
    return [(x, y, paths) for (x, y), paths in fix.items()]


def main():
    global ARGS
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('ref'); ap.add_argument('--base'); ap.add_argument('--modules')
    ap.add_argument('--name-prefix', default='cc-', help='ramq job names start with this (a fork uses its own)')
    ap.add_argument('--tol', type=float, default=TOL); ap.add_argument('--out')
    ap.add_argument('--at-once', type=int, default=16, help='syntheses side by side, one core each')
    ap.add_argument('--gb', default='', help='memory reservations in place of the table: fc_top=35,fc_plane=22')
    ap.add_argument('--lib', default='nangate45')
    ap.add_argument('--at-defaults', action='store_true', help='where dec_host does not elaborate, run the blocks at their default parameters')
    ap.add_argument('--keep-netlists', action='store_true', help='do not delete netlist_rd.v / netlist_rt.v of the runs once their figures are recorded')
    ARGS = a = ap.parse_args()
    GB.update((x.split('=')[0], float(x.split('=')[1])) for x in a.gb.split(',') if x)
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
    srcs = sources(base) | sources(sha)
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
    trees = {s: git('rev-parse', f'{s}:rtl') for s in (base, sha)}
    old, why_old = parameters(base, trees[base])
    new, why_new = parameters(sha, trees[sha])
    failed = [f'{side}: {why}' for side, why in dict([(base, why_old), (sha, why_new)]).items() if why]
    if failed and not a.at_defaults:
        clean(); checkouts.clear()          # nothing has been started in them
        abort('no parameters to run the blocks at (--at-defaults runs them at their defaults): ' + ' | '.join(failed))
    if not a.modules and old and new:       # the parameters both sides have, with other values
        moved = sorted({n[0] for p, n in new.items() if p in old and old[p][0] == n[0] and n[0] not in mods
                        and any(k in old[p][1] and old[p][1][k] != v for k, v in n[1].items())} - WHOLE)
        if moved:
            say(f"file unchanged, other parameters in the decoder: {' '.join(moved)}")
            mods += moved
            for side in (base, sha):
                have[side].update(moved)
    mods = [m for m in mods if m not in WHOLE]
    if not mods:
        clean()
        say(f"CHIP_CHECK {sha}: 0 modules, 0 slower")
        finish(0)
    say(f"parameters: dec_host at {' '.join(chip_params.config())}, elaborated on each side (tools/chip_params.py)")
    for why in failed:
        say(f"!! {why}")
    plan, notat = [], []                     # (row name, module, {side: parameters})
    for m in mods:
        vs = variants(m, old, new)
        for i, (x, y, paths) in enumerate(vs or [(None, None, [])], 1):
            row = m if len(vs) < 2 else f'{m} #{i}'
            use = {}
            for side, q, d in ((base, x, old), (sha, y, new)):
                if a.modules is None and m not in have[side]:
                    continue                 # a new or deleted module
                if q is not None and '=?' not in q:
                    use[side] = q
                elif q is not None or not any(n == m for n, _ in d.values()):       # unreadable, or not in the decoder
                    use[side] = DEFAULTS
            bad = [s for s in use if use[s] == DEFAULTS and (a.modules or m in have[s])]
            if bad:
                notat.append(row)
            plan.append((row, m, use, bool(bad)))
            p, q = use.get(base, 'none'), use.get(sha, 'none')
            where = f" [{len(paths)} x, {paths[0]}]" if paths else ''
            say(f"  {row}{where}: " + (q if p == q else f"{base}: {p} | {sha}: {q}") + (f"   <== {NOT_AT}" if bad else ''))
    rec = record()
    libkey = a.lib + ('+cg' if a.lib == 'nangate45' else '') + '+f3'      # the record's lib names the flow: figures of another one are not compared. +cg: nangate45 has clock gates since batch 35 (K60-283). f3: every module synthesised from its canonical text in a given order of its cells (K60-309). f2: without arith_tree and with the macros' write-through (0fa8791, K60-288), which moves recon_top alone by 5 %. A change to bin/chip_synth.sh's passes takes the next number
    ramq = shutil.which('ramq') or os.path.expanduser('~/ramq/bin/ramq')
    names, broken = {}, {}
    pool = ThreadPoolExecutor(a.at_once)

    def launch(name, run, cmd, wt):
        """one synthesis through ramq, to its end: (exit status, ramq's last line)"""
        p = subprocess.run(cmd, cwd=wt, capture_output=True, text=True)
        if p.returncode:
            return p.returncode, f'ramq refused {name}: {p.stderr.strip()[-200:]}'
        p = subprocess.run([ramq, 'wait', name], capture_output=True, text=True)
        return p.returncode, (p.stdout.strip().splitlines() or ['?'])[-1]

    def key_of(m, side, q):
        return m, trees[side], libkey, q

    def runs_of(key):
        return rec[key]['run'].split() if key in rec else []

    def ensure(todo, k):
        """orders 0 .. k - 1 of every (module, side, parameters) in todo: launch what the record lacks, wait, record"""
        jobs = {}
        for m, side, q in dict.fromkeys(todo):
            if (m, side, q) in broken:
                continue
            done = runs_of((m, trees[side], libkey, q))
            if len(done) >= k:
                continue
            wt = checkout(side)
            v = names.setdefault((m, side, q), f"{m}-v{n}" if (n := 1 + sum(x[:2] == (m, side) for x in names)) > 1 else m)
            gs = [] if q in (DEFAULTS, '(none)') else [x for g in q.split() for x in ('-G', g)]
            new = []
            for i in range(len(done) + 1, k + 1):
                run = os.path.join(CHK, f'{v}-{libkey}-{side}-{TAG}-n{i}')
                name = f'{a.name_prefix}{v}-{side}-{TAG}-n{i}'
                cmd = [ramq, 'run', '-', '--base-gb', str(GB.get(m, GB_UNKNOWN)), '--per-worker-gb', '0', '--max-width', '1',
                       '--label', 'chip-synth', '--name', name, '--detach', '--log', run + '.log', '--',
                       os.path.join(wt, 'bin', 'chip_synth.sh'), m, '--lib', a.lib, '--no-repair-timing', '--out', run, *gs]
                cmd += ['--order', str(i - 1), '--jobs', '1']
                new.append((name, run, pool.submit(launch, name, run, cmd, wt)))
            jobs[(m, side, q)] = (done, new)
        for (m, side, q), (done, new) in jobs.items():
            bad = ''
            for name, run, job in new:
                rc, line = job.result()
                say(f"  {line}")
                if rc:
                    # the job's own reason, where bin/chip_synth.sh gave one (a tool's failure)
                    why = ''
                    try:
                        with open(run + '.log') as f:
                            why = ([l.strip() for l in f if l.startswith('chip_synth.sh: ')] or [''])[0]
                    except OSError:
                        pass
                    bad = bad or f"{name} failed (rc {rc}): {why[:300] + ': ' if why else ''}see {run}.log"
            runs = done + [run for _, run, _ in new]
            try:
                fig = None if bad else means(runs)
            except (OSError, ValueError, KeyError) as e:
                bad = f"{m} at {side}: {e}"
            if bad:         # the other modules get their figures; the check ends with CHIP_CHECK_ABORT all the same
                broken[(m, side, q)] = bad
                say(f"!! {bad}")
                continue
            r = {'module': m, 'rtl_tree': trees[side], 'commit': side, 'lib': libkey, **fig, 'run': ' '.join(runs),
                 'written': f'{datetime.datetime.now().astimezone():%Y-%m-%d %H:%M}', 'params': q}
            head = not os.path.exists(REC)
            with open(REC, 'a') as f:
                if head:
                    f.write('\t'.join(FIELDS) + '\n')
                f.write('\t'.join(r[x] for x in FIELDS) + '\n')
            rec[(m, trees[side], libkey, q)] = r
            if not a.keep_netlists:
                drop_netlists(run for _, run, _ in new)

    todo = [(m, side, use[side]) for side in (base, sha) for _, m, use, _ in plan
            if side in use and (a.modules or m in have[side])]       # a new or deleted module is on one side only
    ensure(todo, ORDERS)
    say('')
    say(f"needed ns: the mean of {ORDERS} orders of the cells (least .. most), before any timing repair, as the whole decoder's")
    say(f"| module | needed ns {base} | needed ns {sha} | difference | MHz before / after | reg2reg ns before / after | "
        f"kNAND2-eq before / after | flip-flops before / after | best ns before / after | verdict |")
    say('|---|---:|---:|---:|---|---|---|---|---|---|')
    each = lambda x: [float(y) for y in x['needed_each'].split('/')]
    ns = lambda x: f"{x['needed_ns']} ({min(each(x)):.3f} .. {max(each(x)):.3f})"
    def change(b, n):
        """the mean's change in per cent, and its standard error from the spread of the orders"""
        x, y = each(b), each(n)
        d = (statistics.mean(y) / statistics.mean(x) - 1) * 100
        return f'{d:+.1f} +- {100 * (statistics.variance(x) / len(x) / statistics.mean(x) ** 2 + statistics.variance(y) / len(y) / statistics.mean(y) ** 2) ** .5:.1f} %'

    slower, diffs = [], []
    for m, mod, use, bad in plan:
        b, n = (rec.get((mod, trees[s], libkey, use.get(s))) for s in (base, sha))
        if any((mod, s, use.get(s)) in broken for s in (base, sha)):
            say(f"| {m} | {ns(b) if b else '?'} | {ns(n) if n else '?'} | | | | | | | FAILED, no verdict |")
            continue
        if not b or not n:
            say(f"| {m} | {ns(b) if b else 'none'} | {ns(n) if n else 'none'} | | | | | | | "
                f"{'NEW' if not b else 'GONE'}{', ' + NOT_AT if bad else ''} |")
            continue
        bn, nn = float(b['needed_ns']), float(n['needed_ns'])
        diffs.append(f'{m} {change(b, n)}')
        v = 'SLOWER' if nn > bn * (1 + a.tol) else 'FASTER' if nn < bn * (1 - a.tol) else 'SAME'
        if float(n['nand2_k']) > float(b['nand2_k']) * 1.05:
            v += ', BIGGER'
        if bad:
            v += ', ' + NOT_AT
        if v.startswith('SLOWER'):
            slower.append(f"{m} {bn:.3f} -> {nn:.3f} ns ({1000 / bn:.0f} -> {1000 / nn:.0f} MHz)")
        say(f"| {m} | {ns(b)} | {ns(n)} | {change(b, n)} | {1000 / bn:.0f} / {1000 / nn:.0f} | {b['r2r_ns']} / {n['r2r_ns']} | "
            f"{b['nand2_k']} / {n['nand2_k']} | {b['ff']} / {n['ff']} | {min(each(b)):.3f} / {min(each(n)):.3f} | {v} |")
    say('')
    if diffs:
        say(f"difference of the mean, with its standard error (small losses in a row add up): {'; '.join(diffs)}")
    if broken:
        if slower:
            say(f"slower among those that ran: {'; '.join(slower)}")
        clean(); checkouts.clear()          # every job has ended
        abort(f"{sha}: {len(broken)} synthesis run(s) failed: " + ' | '.join(broken.values()))
    say(f"CHIP_CHECK {sha}: {len(plan)} modules, {len(slower)} slower" + (': ' + '; '.join(slower) if slower else '')
        + (f"; {NOT_AT}: {', '.join(notat)}" if notat else ''))
    clean()
    finish(3 if slower else 0)


if __name__ == '__main__':
    main()
