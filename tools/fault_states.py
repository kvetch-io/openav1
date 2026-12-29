#!/usr/bin/env python3
"""fault_states.py <bench> [--tag T] [--ids 3,17] : the proof tools/fault_run.py cannot do, for a block with a state machine (docs/fault-runs.md).

fault_run.py proves a missed fault harmless when some set of registers stays equal in both copies whatever the state. A fault on a value nobody
reads in that state (a multiplexer's default, a register about to be loaded) needs more: here a register's equality is asked for A STATE. For every
value of the key (the state register and what else tb/faults/<block>.keys names) there is a set of registers assumed equal; from all of them, those
which one clock from any state can come out different are left out of the next state's set, until nothing changes. If then no output can differ in
any state, the fault is harmless: induction over the clock, from a clock of reset with both copies in the same state, whichever.

A fault on a register that holds its value through its own output inverts it once a clock. So for the faulted bit a second relation is tried: inverted, with
cnot1 / cnot0 where the controlling bit is set / clear.

tb/faults/<block>.keys: `key <signal>..`, and `inv <SMT-LIB expression>` with |signal| for the block's signals: facts about the unfaulted block, each
proven here by the same induction, all together, before they are used. Answers: harmless, or what the proof failed on; that is NOT a proof of a difference.
First four faults the bench did catch are tried: were one of them "harmless", the tool stops."""
import argparse, collections, re, sys, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import fault_run as fr                                                   # noqa: E402


def main():
    p = argparse.ArgumentParser(); p.add_argument("bench"); p.add_argument("--tag", default=""); p.add_argument("--ids"); p.add_argument("-j", "--workers", type=int, default=4)
    p.add_argument("--solve-limit", type=float, default=120); p.add_argument("--map-mem", type=int, default=0); p.add_argument("--trace", action="store_true", help="every claim that falls"); a = p.parse_args(); a.block = a.bench; a.keep_smt = False
    out = fr.ROOT / "build" / (f"faults_{a.block}" + (f"_{a.tag}" if a.tag else "")); keys, invs = [], []
    for l in (fr.ROOT / "tb" / "faults" / f"{a.block}.keys").read_text().splitlines():
        w, _, r = l.partition(" ")
        if w == "key": keys += r.split()
        elif w == "inv": invs.append(r)
    faults = (out / "faults.txt").read_text().splitlines(); got = dict(l.split("\t", 1) for l in (out / "results.tsv").read_text().splitlines())
    ids = [int(x) for x in a.ids.split(",")] if a.ids else [int(k) for k, v in got.items() if v.startswith("passed") and "harmless" not in v]
    M = fr.solver_model(a, out); sig = lambda n: next((x for x in (f"|chk_n u.{n}|", f"|chk_n {n}|") if x in M["defs"]), None)
    rst = next(r for r in fr.RESETS if r in M["ins"]); on = lambda q, x: f"(= {q.port(rst, x)} {'true' if fr.RESETS[rst] else 'false'})"
    def stored(b):                                      # the register under the faults' multiplexers, whose last input is the value without a fault
        while b not in M["nxt"]:
            b = re.findall(r"\((\|chk#[^|]*\|) state\)", M["defs"][b][1])[-1]
        return b
    def bits(n):
        """(register, place in it) of every bit of a signal, lowest first: a register of the model is a piece of the RTL's"""
        v = []
        for b in re.findall(r"\((\|chk#[^|]*\|) state\)", M["defs"][sig(n)][1])[::-1]:
            b = stored(b); v += [(b, j) for j in range(int(re.fullmatch(r"\(_ BitVec (\d+)\)", M["decl"][b])[1]))]
        return v
    def label(r):                                       # a register's name in the RTL, from the comment in the model
        m = re.search(re.escape(f"(declare-fun {r} ") + r".*?; \\(\S+)", smt); return m[1] if m else r
    smt = (out / "chk.smt2").read_text()
    kb = [b for k in keys for b, _ in bits(k)]
    assert len(set(kb)) == len(kb), "a piece of more than a bit in the key"
    expr = lambda q, e, x: re.sub(r"\|([^|]+)\|", lambda m: q(sig(m[1]), x), e)

    def flags(r, n):
        v = re.findall(r"\s(true|false)\)(?=[\s)])", r + " ")
        assert len(v) == n, (len(v), n, r[:300]); return [x == "true" for x in v]

    # the facts: true after a reset, and kept by a clock from any state in which all are true
    q = fr.Query(M); x = fr.State("a", 0); xn = fr.State("an", 0, x); q.asserts.append(f"(assert {on(q, x)})")
    g = [f"(not {expr(q, e, xn)})" for e in invs]; w, r = fr.ask(a, q.text(g, g), "inv0", out) if g else ("unsat", "")
    if w != "unsat": sys.exit(f"not true after a reset: {w} {[e for e, f in zip(invs, flags(r, len(g))) if f] if w == 'sat' else ''}")
    for k, e in enumerate(invs):
        q = fr.Query(M); x = fr.State("a", 0); xn = fr.State("an", 0, x); q.asserts += [f"(assert {q.port('ok', x)})"] + [f"(assert {expr(q, f, x)})" for f in invs]
        w, r = fr.ask(a, q.text([f"(not {expr(q, e, xn)})"]), f"inv{k}", out)
        if w != "unsat": sys.exit(f"not kept by a clock ({w}): {e}")
    print(f"{len(invs)} facts proven", flush=True)
    # the values of the key that the facts allow
    space, q = [], fr.Query(M); x = fr.State("a", 0); ks = [q(b, x) for b in kb]; q.asserts += [f"(assert {expr(q, f, x)})" for f in invs]
    bit = lambda s, v: f"(= {s} #b{int(v)})"
    while True:
        w, r = fr.ask(a, q.text(["true"], [bit(s, 1) for s in ks]), "keys", out)
        if w == "unsat": break
        v = tuple(flags(r, len(ks))); space.append(v); q.asserts.append("(assert (not (and " + " ".join(bit(s, b) for s, b in zip(ks, v)) + ")))")
        assert w == "sat" and len(space) <= 256, "more than 256 values of the key"
    print(f"{len(space)} values of the key", flush=True)

    def prove(i, control=False):                        # a control only has to fail: no claim given up, and at most 500 questions (the proofs took up to 400)
        t0 = time.time(); f = faults[i - 1]; mode = re.search(r"-mode (\w+)", f)[1]; m = re.search(r"-cell \$driver\$(\S+) -port Q -portbit (\d+)(?: -ctrlbit (\d+))?", f); fb = cb = None
        if m and mode in ("inv", "cnot0", "cnot1"):
            b = bits(m[1]); fb, cb = b[int(m[2])][0], m[3] and b[int(m[3])]
        rest = [r for r in M["regs"] if r != fb]; n = 0
        eq = {k: set(rest) for k in space}; two = {k: {"same", "turned"} if fb else set() for k in space}      # all that is still claimed for a state
        def two_of(q, x, y):                            # what each relation of the faulted bit says of a pair of states
            c = "#b1"
            if cb: c = f"((_ extract {cb[1]} {cb[1]}) {q(cb[0], x)})"
            if mode == "cnot0": c = f"(bvnot {c})"
            return {"same": f"(= {q(fb, y)} {q(fb, x)})", "turned": f"(= {q(fb, y)} (bvxor {q(fb, x)} {c}))"} if fb else {}
        def step(k):
            """One clock from state k (None: a clock of reset from any state, the same in both copies): None, or what of the next state's claims it refutes"""
            q = fr.Query(M); x = fr.State("a", 0); y = fr.State("b", i, None, x, eq[k] if k else M["regs"]); xn, yn = fr.State("an", 0, x), fr.State("bn", i, y)
            if k:
                q.asserts += [f"(assert {q.port('ok', x)})"] + [f"(assert {expr(q, e, x)})" for e in invs] + [f"(assert {bit(q(b, x), v)})" for b, v in zip(kb, k)]
                now = two_of(q, x, y); q.asserts += [f"(assert {now[z]})" for z in sorted(two[k])]
            else: q.asserts.append(f"(assert {on(q, x)})")
            for z, s in enumerate(space): q.lines.append(f"(define-fun |next {z}| () Bool (and {' '.join(bit(q(b, xn), v) for b, v in zip(kb, s))}))")
            nx = lambda ss: "false" if not ss else "true" if len(ss) == len(space) else "(or false " + " ".join(f"|next {space.index(s)}|" for s in ss) + ")"
            then = two_of(q, xn, yn); regs = [r for r in rest if any(r in eq[s] for s in space)]
            goal = [f"(or false {' '.join(g for _, g in q.differ(x, y))})" if k else "false"]
            goal += [f"(and (distinct {q(r, xn)} {q(r, yn)}) {nx([s for s in space if r in eq[s]])})" for r in regs] + [f"(and (not {then[z]}) {nx([s for s in space if z in two[s]])})" for z in sorted(then)]
            ask = goal + [bit(q(b, xn), 1) for b in kb]         # named: the reply repeats what was asked, and a name has no "true" in it
            q.lines += [f"(define-fun |asked {j}| () Bool {e})" for j, e in enumerate(ask)]; ask = [f"|asked {j}|" for j in range(len(ask))]
            w, r = fr.ask(a, q.text(ask[:len(goal)], ask), f"s{i}", out)
            if w == "timeout" and control: return w
            if w == "timeout":                          # one by one; a claim that is too hard is given up, which is always sound: the proof has less to stand on
                gone = 0
                for j, g in enumerate(ask[:len(goal)]):
                    if fr.ask(short, q.text([g]), f"s{i}", out)[0] != "unsat":
                        if not 0 < j <= len(regs): return w
                        for z, s in enumerate(space):       # for the next states it is too hard for, no others
                            if regs[j - 1] in eq[s] and fr.ask(short, q.text([f"(and {g} |next {z}|)"]), f"s{i}", out)[0] != "unsat": eq[s].discard(regs[j - 1]); gone += 1
                return ("given up", gone) if gone else None
            if w != "sat": return None
            v = flags(r, len(ask)); return v[0], {g for g, z in zip(regs, v[1:]) if z}, {g for g, z in zip(sorted(then), v[1 + len(regs):]) if z}, tuple(v[len(goal):])
        todo = collections.deque([None, *space]); clean = False   # clean: a whole pass over the states refuted nothing, and only that is the proof
        while todo or not clean:
            if not todo: todo.extend([None, *space]); clean = True
            k = todo.popleft(); name = "a reset" if k is None else "state " + "".join("01"[v] for v in k)
            while (v := step(k)) is not None:
                n += 1; clean = False
                if control and n > 500: return f"not proven in {n} questions"
                if v[0] == "given up":
                    todo.extend(s for s in [None, *space] if s not in todo); continue
                if isinstance(v, str): return f"open: no answer in {a.solve_limit:.0f} s from {name}, question {n}"
                if v[0]: return f"not proven: an output can differ in {name} ({len(rest) - len(eq[k])} registers not equal there), question {n}"
                assert v[3] in eq, "the facts allow a state that is not in the list"
                eq[v[3]] -= v[1]; two[v[3]] -= v[2]
                if a.trace: print(f"{i}: {name} -> {''.join('01'[z] for z in v[3])}: gone {sorted({label(g) for g in v[1]})} {sorted(v[2])}, left {sorted(two[v[3]])}", flush=True)
                if v[3] != k and v[3] not in todo: todo.append(v[3])
            n += 1
        return f"harmless: {n} questions, {time.time() - t0:.0f} s, equal in every state: {sum(all(r in eq[k] for k in space) for r in rest)} of {len(M['regs'])} registers"
    ok = 0; short = argparse.Namespace(**{**vars(a), "solve_limit": 5})
    with ThreadPoolExecutor(a.workers) as ex:
        ctl = sorted(int(k) for k, v in got.items() if v.startswith("failed")); ctl = ctl[len(ctl) // 8::max(1, len(ctl) // 4)][:4]
        said = dict(zip(ctl, ex.map(lambda i: prove(i, True), ctl))); print("controls, caught by the bench: " + "; ".join(f"{i} {v.split(' in ')[0].split(':')[0]}" for i, v in said.items()), flush=True)
        if any(v.startswith("harmless") for v in said.values()): sys.exit("fault_states: a fault the bench caught is not harmless: the keys, the facts or the wrapper are wrong")
        for i, v in zip(ids, ex.map(prove, ids)):
            w = re.search(r"-mode (.*?) -module .*?(-cell .*?) -src [./]*(\S+)", faults[i - 1])
            ok += v.startswith("harmless"); print(f"{i:5} {v}   [{' '.join(w.groups())}]", flush=True)
    print(f"harmless {ok} of {len(ids)}")


if __name__ == "__main__":
    main()
