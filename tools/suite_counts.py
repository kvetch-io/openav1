#!/usr/bin/env python3
"""suite_counts.py: which cases does a night no longer reach? Compares every counter two nightly runs printed, suite by suite.

    python tools/suite_counts.py <old> <new> [--part 0.1] [--only REGEX] [--jobs 4]      # a run: <worktree>/logs/nightly-<tag>.txt

A suite that passes says nothing about a case its streams have stopped producing: a faster block fills no queue behind it any more, and
only a suite with a minimum (TS_NEED, OK_NEED) notices. This reads each suite's log in both runs and adds up, for a suite,
  - every number of its `OK: {...}` line (a list or a set counts its members), and
  - every number of the lines the benches and the RTL print under a name in brackets ([rate], [bank], [lr], ...): `t=...` is left out, and
    a counter is the line's text around the number; and how many such lines there are with the same first words.
A suite in shards has a log for each (`.log.0`, ...): their counters are added up.
Two texts are the same counter when they agree with every number in them folded; else when the line has the same tag and first words and
the number stands at the same place in it (hdr.mi_rows 9 and hdr_y.mi_rows 9). A counter that is 0 now or under --part of what it was:
    GONE   at 0, or no longer printed in this suite (an event that no longer happens, a name no longer in the OK line), and no suite of
           the new run has it. The exit status is 1 when there is one. Behind it: the lines of the same tag that are new in
           the suite, since a line whose first words changed looks the same
    torn   the same, but it was in a single line of both runs together, or in one or under a tenth of the lines with its first words
           (or with nearly the same ones), which are still printed: mostly lines that other output tore apart
    zero   at 0 here, and reached elsewhere;  fewer  under --part of what it was
    text   lines like it are still printed here, but without this number: reworded, not at 0 (a number that is 0 is printed as 0)
First a line for each counter with the number of suites (torn: one for all), then, but for text and torn, one for each suite, with the suites of the new run that still have it.
What a line means is the reader's to judge: fewer waits are often the very point of a change. A suite that did not pass in both runs is
named and left out; suites that only one run has are named. --selftest: two small runs made up here, with a counter planted at 0."""
import argparse, ast, collections, contextlib, io, multiprocessing, re, sys, tempfile
from pathlib import Path

NUM = r"(?<![A-Za-z0-9_.])-?\d+(?:\.\d+)?(?![A-Za-z_0-9])"

# no counts: the time, positions, sizes
DROP = re.compile(r"\bt=\d+ ?|\b(band|row|plane|frame|slot) \d+|\(\d+,\d+\)|\b\d+ ?x ?\d+\b|-> ?\d+")


class Counts:
    """The counters of some logs. A counter's name is its text without spaces (a line put together again can lack one)."""
    def __init__(self):
        self.n = collections.Counter(); self.lines = collections.Counter(); self.show = {}      # name: sum, lines it was in, text
        self.at = {}                                                                             # name: (its line's tag and first words, the number's place in the line)

    def add(self, k, v, at):
        self.n[k] += v; self.lines[k] += 1; self.at[k] = at

    def rare(self, k):
        """Is the counter in one of the lines with its first words (when there are three), or in under a tenth?"""
        n = self.lines[self.at[k][0]] if self.at[k] else 0; return self.lines[k] == 1 and n > 2 or 10 * self.lines[k] < n

    def torn(self, k):
        """Are these first words (their letters) the start of others, or the other way round, that ten times as many lines have?"""
        a = letters(k); return any(self.lines[k] * 10 <= self.lines[j] and j != k and at and at[1] == 0 and (a.startswith(letters(j)) or letters(j).startswith(a)) for j, at in self.at.items())

    def join(self, o):
        self.n.update(o.n); self.lines.update(o.lines); self.show.update(o.show); self.at.update(o.at); return self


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


def letters(k):
    return re.sub(r"[^a-z_]", "", k.removesuffix(":lines"))


def names(parts, show):
    """The counters of a line split at its numbers: [(name, (tag and first words, place))]."""
    tag, rest = parts[0].split("]", 1); fold = [re.sub(r"\d+", "N", rest), *(re.sub(r"\d+", "N", p) for p in parts[1:])]
    kind = f"{tag}] {' '.join(fold[0].split()[:3])}: lines"; show[kind.replace(" ", "")] = kind; r = [(kind.replace(" ", ""), (kind.replace(" ", ""), 0))]
    for i in range(1, len(parts)):
        k = re.sub(r"\s+", " ", (tag + "]" + fold[0])[:24] + (" .. " + fold[i - 1][-34:] if i > 1 else "") + "#" + fold[i][:34])
        show.setdefault(k.replace(" ", ""), k); r.append((k.replace(" ", ""), (kind.replace(" ", ""), i)))
    return r


def counters(log):
    c = Counts(); known = {}
    for l in whole(log.read_text(errors="replace")):
        if m := re.search(r"\bOK: (\{.*\})", l):                # the line may go on behind the first {...} ("}, warp {...}")
            try:
                d = first_dict(m[1])
            except (ValueError, SyntaxError):
                continue
            if isinstance(d, dict):
                for k, v in d.items():
                    if isinstance(v, (list, set, tuple, dict)): k = f"len({k})"; v = len(v)
                    if isinstance(v, (int, float)): c.show[f"OK{k}"] = f"OK {k}"; c.add(f"OK{k}", v, None)
        elif " hb: " in l or re.search(r"\bt=(?!\d)", l):       # a sign of life with the state at that clock, no count; a torn line
            continue
        elif m := re.match(r"(\[[a-z_][a-z_0-9]*(?: [\w.]+)?\] .*)", l):
            parts = re.split(f"({NUM})", DROP.sub(lambda x: x[1] + " N" if x[1] else "", m[1])); t = tuple(parts[::2])
            if t not in known: known[t] = names(t, c.show)
            for (k, at), v in zip(known[t], ["1", *parts[1::2]]): c.add(k, float(v), at)
    return c


def suites(name):
    """The suites of a run, {suite: PASS or FAIL}, and their logs."""
    f = Path(name).resolve(); r = {}
    for l in f.read_text().splitlines():
        if m := re.match(r"(PASS|FAIL) (\S+)", l): r[m[2]] = m[1]
    return r, [(s, p) for s in r for p in [f.with_name(f"{f.stem}-{s}.log"), *f.parent.glob(f"{f.stem}-{s}.log.[0-9]*")] if p.exists()]


def same(old, new):
    """{a counter of the old run: its name in the new run}, for one suite."""
    r = {k: k for k in old.n if k in new.n}; free = {at: k for k, at in new.at.items() if at and k not in old.n and not new.rare(k)}
    r.update((k, free[at]) for k, at in old.at.items() if k not in r and at in free and not old.rare(k)); return r


def compare(old, new, part=0.1, only=".", jobs=4):
    (ro, lo), (rn, ln) = suites(old), suites(new); logs = sorted([(0, *x) for x in lo] + [(1, *x) for x in ln], key=lambda x: -x[2].stat().st_size)
    co, cn, all_ = {}, {}, Counts()
    with multiprocessing.Pool(jobs) as pool:                      # the largest first
        for (which, s, _), c in zip(logs, pool.imap(counters, [p for _, _, p in logs])):
            (cn if which else co).setdefault(s, Counts()).join(c); all_.join(c)
    both = [s for s in ro if s in rn and re.search(only, s)]
    use = [s for s in both if ro[s] == rn[s] == "PASS" and s in co and s in cn]
    has = collections.defaultdict(list); found = []; n = 0
    for s in cn:
        if rn[s] == "PASS":
            for k, v in cn[s].n.items():
                if v: has[k].append((v, s))
    for s in use:
        o, w = co[s], cn[s]; to = same(o, w); kinds = {at[0] for at in w.at.values() if at}; before = {at[0] for at in o.at.values() if at}
        for k, v in o.n.items():
            if v <= 0: continue
            at = o.at[k]; n += 1; j = to.get(k); x = w.n[j] if j else 0
            if x >= part * v or at and at[1] and at[0] not in kinds: continue             # (no such line any more: its number of lines says so)
            e = sorted((y for y in has[j or k] if y[1] != s), reverse=True); hint = ""
            if x: what = "fewer"
            elif all_.lines[k] == 1 or at and (o.rare(k) if at[1] else o.torn(k)): what = "torn"
            elif j is None and at and at[1]: what = "text"
            elif e: what = "zero"
            else: what = "GONE"
            if j is None and at and what in ("GONE", "zero"):
                hint = ", ".join(sorted(all_.show[i] for i in kinds - before if w.lines[i] > 1 and i.split("]")[0] == at[0].split("]")[0]))
            found.append((what, k, s, v, x, e, hint))
    order = ["GONE", "zero", "fewer", "text", "torn"]; found.sort(key=lambda f: (order.index(f[0]), f[1], f[2]))
    groups = collections.defaultdict(list)
    for f in found: groups[f[0], f[1]].append(f)
    print("counters, with the number of suites:")
    for (what, k), g in groups.items():
        if what == "torn": continue
        f = max(g, key=lambda f: f[3]); new_ = sorted({f[6] for f in g if f[6]})
        print(f"  {what:5} {len(g):3}  {all_.show[k]}   (most in {f[2]}: {f[3]:g} -> {'not printed' if what == 'text' else format(f[4], 'g')})" + (f"; new there: {' | '.join(new_[:3])}" if new_ else ""))
    print(f"  torn  {sum(f[0] == 'torn' for f in found):3}  numbers of lines torn apart")
    print("suite by suite:")
    for what, k, s, v, x, e, hint in found:
        if what not in ("text", "torn"):
            print(f"{what:5} {s}: {all_.show[k]}: {v:g} -> {x:g}; elsewhere: " + ", ".join(f"{y} {z:g}" for z, y in e[:3]) + (f" and {len(e) - 3} more" if len(e) > 3 else ""))
    for t, x in (("not PASS in both runs, or without a log", set(both) - set(use)), ("only in the old run", set(ro) - set(rn)), ("only in the new run", set(rn) - set(ro))):
        if x: print(f"{t}: {len(x)}: {' '.join(sorted(x)[:12])}{' ..' if len(x) > 12 else ''}")
    lost = [f for f in found if f[0] == "GONE"]
    print(f"{len(use)} suites compared, {n} counters above 0 in the old run; {len(lost)} at 0 now that no suite of the new run has, {len({f[1] for f in lost})} different ones")
    return found


def selftest():
    """Reworded lines are no loss; a counter at 0, an event that no longer comes and a name gone from the OK line are."""
    old = {"a": """[win] t=100 band start row 0 MI rows 0..127 (hdr.mi_rows 192, tile_busy 1)
[win] t=900 band start row 16 MI rows 64..191 (hdr.mi_rows 192, tile_busy 1)
[win] t=950 hold band 3 (fb2 free 0)
[win] t=960 hold band 4 (fb2 free 0)
[lr] t=990 plane 0: 40 self-guided segment lines in 700 clocks, and 12 clocks held by the taker
[lr] t=995 plane 1: 40 self-guided segment lines in 700 clocks, and 12 clocks held by the taker
[rate] t=1000 frame: 5000 clocks; held by the row store 77
[rate] t=2000 frame: 5000 clocks; held by the row store 70
[bank] t=1000 queue full 9
[bank] t=2000 queue full 9
9.00ns INFO  cocotb  OK: {'frames': 2, 'late': 5, 'sizes': [1, 2], 'gone': 4}
9.00ns INFO  cocotb  OK: {'frames': 2, 'late': 5, 'sizes': [1, 2], 'gone': 4}
""", "b": "[bank] t=5 queue full 3\n[bank] t=6 queue full 3\n[rc] t=7 waited 100 clocks\n[rc] t=8 waited 100 clocks\n"}
    new = {"a": old["a"].replace("hdr.mi", "hdr_y.mi").replace("..127", "..111").replace(", and 12 clocks held by the taker", "").replace("(fb2 ", "(fb1 "),
           "b": old["b"]}
    good = lambda t: t                                          # what is planted, what must be found (but for text)
    cases = [("reworded only", good, []),
             ("a suite that stopped at an assertion", lambda t: t + "[629160000] %Fatal: recon_top.sv:2505: Assertion failed in dec_top.u_rc: half 1\n", []),
             ("a number of a line at 0", lambda t: re.sub(r"row store \d+", "row store 0", t), [("GONE", "a", "rowstore")]),
             ("a reworded number at 0", lambda t: re.sub(r"hdr_y.mi_rows \d+", "hdr_y.mi_rows 0", t), [("GONE", "a", "hdr.mi_rows")]),
             ("an event that no longer comes", lambda t: re.sub(r"(?m)^.*hold band.*\n", "", t), [("GONE", "a", "holdbandN:lines")]),
             ("a name gone from the OK line", lambda t: t.replace(", 'gone': 4", ""), [("GONE", "a", "OKgone")]),
             ("a counter of the OK line at 0", lambda t: t.replace("'late': 5", "'late': 0"), [("GONE", "a", "OKlate")]),
             ("an empty list", lambda t: t.replace("[1, 2]", "[]"), [("GONE", "a", "OKlen(sizes)")]),
             ("at 0 here, reached in the other suite", lambda t: t.replace("full 9", "full 0"), [("zero", "a", "queuefull")]),
             ("under a tenth", lambda t: t.replace("full 9", "full 0", 1).replace("full 9", "full 1"), [("fewer", "a", "queuefull")])]
    bad = 0
    with tempfile.TemporaryDirectory() as d:
        def night(tag, logs):
            f = Path(d, f"nightly-{tag}.txt"); f.write_text("".join(f"PASS {s}\n" for s in logs))
            for s, t in logs.items(): Path(d, f"nightly-{tag}-{s}.log").write_text(t)
            return f
        o = night("old", old)
        for what, plant, want in cases:
            with contextlib.redirect_stdout(io.StringIO()) as out: r = compare(o, night("new", {"a": plant(new["a"]), "b": new["b"]}), jobs=2)
            got = [f for f in r if f[0] != "text"]
            ok = len(got) == len(want) and all(g[0] == w[0] and g[2] == w[1] and w[2] in g[1] for g, w in zip(got, want)); bad += not ok
            print(f"{'ok   ' if ok else 'WRONG'} {what}: " + (", ".join(f"{g[0]} {g[2]} {g[1]}" for g in got) or "nothing"))
            if not ok: print(out.getvalue())
    if not bad: print(f"OK: {{'suite_counts': {len(cases)}}}")
    return bad


def main():
    if "--selftest" in sys.argv: return bool(selftest())
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter); ap.add_argument("old"); ap.add_argument("new")
    ap.add_argument("--part", type=float, default=0.1); ap.add_argument("--only", default="."); ap.add_argument("--jobs", type=int, default=4, help="logs read at a time")
    a = ap.parse_args(); return any(f[0] == "GONE" for f in compare(a.old, a.new, a.part, a.only, a.jobs))


if __name__ == "__main__":
    sys.exit(main())
