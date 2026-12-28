#!/usr/bin/env python3
"""suite_counts.py: which cases does a night no longer reach? Compares every counter two nightly runs printed, suite by suite.

    python tools/suite_counts.py <old> <new> [--part 0.1] [--only REGEX]      # a run: <worktree>/logs/nightly-<tag>.txt

A suite that passes says nothing about a case its streams have stopped producing: a faster block fills no queue behind it any more, and
only a suite with a minimum (TS_NEED, OK_NEED) notices. This reads each suite's log in both runs and adds up, for a suite,
  - every number of its `OK: {...}` line (a list or a set counts its members), and
  - every number of the lines the benches and the RTL print under a name in brackets ([rate], [bank], [lr], ...): `t=...` is left out, and
    a counter is the line's text around the number.
A suite in shards has a log for each (`.log.0`, ...): their counters are added up.
It lists each counter that is 0 now or under --part of what it was, with the suites of the new run that still have it (their own value):
    GONE   at 0, and no suite of the new run has it. The exit status is 1 when there is one
    once   the same, but it was in a single line of both runs together: mostly a line that other output tore apart
    zero   at 0 here, and reached elsewhere;  fewer  under --part of what it was
What a line means is the reader's to judge: fewer waits are often the very point of a change. A suite that did not pass in both runs is
named and left out; suites that only one run has are named."""
import argparse, ast, collections, re, sys
from pathlib import Path

NUM = r"(?<![A-Za-z0-9_.])-?\d+(?:\.\d+)?(?![A-Za-z_0-9])"

SHOW, LINES = {}, collections.Counter()                 # a counter's text; the lines it was in, both runs together


def first_dict(s):
    """The first complete {...} of s; ValueError when there is none."""
    for m in re.finditer(r"\}", s):
        try: return ast.literal_eval(s[:m.end()])
        except (SyntaxError, ValueError): pass
    raise ValueError(s)


def whole(text):
    """The log's lines, each in one piece: the simulator's and the bench's output share a file, and a line of the one often stands in the middle of the other's, its end after some more of them."""
    head = ""
    for l in text.splitlines():
        m = re.search(r"\d+\.\d+ns (?:INFO|DEBUG|WARNING|ERROR|CRITICAL) ", l)
        if m:
            yield l[m.start():]
            head += l[:m.start()].strip()
        elif not l.startswith(" " * 40):                      # (the rest of a message of the bench, its table of results among them)
            yield head + l; head = ""


def counters(log):
    c = collections.Counter()
    for l in whole(log.read_text(errors="replace")):
        if m := re.search(r"\bOK: (\{.*\})", l):                # the line may go on behind the first {...} ("}, warp {...}")
            try:
                d = first_dict(m[1])
            except (ValueError, SyntaxError):
                continue
            if isinstance(d, dict):
                for k, v in d.items():
                    if isinstance(v, (int, float)): c[f"OK {k}"] += v
                    elif isinstance(v, (list, set, tuple, dict)): c[f"OK len({k})"] += len(v)
        elif " hb: " in l:                                  # a sign of life with the state at that clock, no count
            continue
        elif m := re.match(r"(\[[a-z_0-9]+(?: [\w.]+)?\] .*)", l):
            s = re.sub(r"\bt=\d+ ?", "", m[1]); s = re.sub(r"\b(band|row|plane|frame|slot) \d+", r"\1 N", s); s = re.sub(r"\(\d+,\d+\)|\b\d+ ?x ?\d+\b|-> ?\d+", "", s)
            parts = re.split(f"({NUM})", s)
            for i in range(1, len(parts), 2):
                k = re.sub(r"\s+", " ", parts[0][:24] + (" .. " if i > 1 else "") + parts[i - 1][-34:] * (i > 1) + "#" + parts[i + 1][:34])
                k = SHOW.setdefault(k.replace(" ", ""), k); c[k] += float(parts[i]); LINES[k] += 1      # (a line put together again can lack a space)
    return c


def run(name):
    f = Path(name).resolve(); r = {}
    for l in f.read_text().splitlines():
        if m := re.match(r"(PASS|FAIL) (\S+)", l): r[m[2]] = m[1]
    logs = {s: [p for p in [f.with_name(f"{f.stem}-{s}.log"), *f.parent.glob(f"{f.stem}-{s}.log.[0-9]*")] if p.exists()] for s in r}
    return r, {s: sum((counters(p) for p in ps), collections.Counter()) for s, ps in logs.items() if ps}


def main():
    ap = argparse.ArgumentParser(); ap.add_argument("old"); ap.add_argument("new"); ap.add_argument("--part", type=float, default=0.1); ap.add_argument("--only", default=".")
    a = ap.parse_args(); (ro, co), (rn, cn) = run(a.old), run(a.new); gone = n = 0
    both = [s for s in ro if s in rn and re.search(a.only, s)]
    use = [s for s in both if ro[s] == rn[s] == "PASS" and s in co and s in cn]
    has = collections.defaultdict(list)
    for s in cn:
        if rn[s] == "PASS":
            for k, v in cn[s].items():
                if v: has[k].append((v, s))
    for s in use:
        low = [(k, v, cn[s].get(k, 0)) for k, v in co[s].items() if v > 0 and cn[s].get(k, 0) < a.part * v]; n += sum(v > 0 for v in co[s].values())
        for k, v, w in sorted(low, key=lambda x: (x[2] != 0, x[0])):
            e = sorted((x for x in has[k] if x[1] != s), reverse=True); once = LINES[k] == 1; lost = not e and w == 0 and not once; gone += lost
            print(f"{'GONE ' if lost else 'once ' if once else 'zero ' if w == 0 else 'fewer'} {s}: {k}: {v:g} -> {w:g}; elsewhere: " + ", ".join(f"{y} {x:g}" for x, y in e[:3]) + (f" and {len(e) - 3} more" if len(e) > 3 else ""))
    for t, x in (("not PASS in both runs, or without a log", set(both) - set(use)), ("only in the old run", set(ro) - set(rn)), ("only in the new run", set(rn) - set(ro))):
        if x: print(f"{t}: {len(x)}: {' '.join(sorted(x)[:12])}{' ..' if len(x) > 12 else ''}")
    print(f"{len(use)} suites compared, {n} counters above 0 in the old run; {gone} at 0 now that no suite of the new run has"); return bool(gone)


if __name__ == "__main__":
    sys.exit(main())
