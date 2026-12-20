#!/usr/bin/env python3
"""mvs_calls.py <syntax.csv>... [--engine N] [--top N]

What a find_mv_stack call costs and where, from a simulation's TS_PERF_SYN file (tb/test_dec_host_inter.py; fsm = mvs,
mvs_rd, mvs_len: mv_stack's perf_st / perf_rd / perf_len). Row-end lines only (snapshot tags "... @<clocks>" are
skipped), summed over every row in the files.

calls = M_DONE clocks (M_DONE lasts one clock a call). Printed: clocks per call; the states grouped (spatial read,
temporal, phase setup, sort, extra search, fixed); the states largest first; mv_mem reads per scan phase; the calls by
length in 16-clock classes with the running share. blk_syntax waits two clocks more per call than mv_stack is busy
(S_MVS_W: the start pulse and the done pulse are registered).
"""
import argparse
import collections
import csv

# state names of mv_stack before and after the read-ahead (60040de: M_ISSUE .. M_PROC, M_TPL_*, M_PH; since: M_SCAN, M_TPL)
GROUPS = (("spatial read", ("M_ISSUE", "M_WAIT", "M_WAIT2", "M_PROC", "M_SCAN")),
          ("temporal", ("M_TPL", "M_TPL_ISSUE", "M_TPL_WAIT0", "M_TPL_CAP0", "M_TPL_PROC0", "M_TPL_WAIT1", "M_TPL_CAP1", "M_TPL_PROC1", "M_TPL_ADD", "M_TPL_ADV")),
          ("phase setup", ("M_PH",)),
          ("sort", ("M_SORT_END", "M_SORT")),
          ("extra search", ("M_EXTRA", "M_EX_ISSUE", "M_EX_WAIT", "M_EX_WAIT2", "M_EX_P0", "M_EX_P1", "M_EX_NEXT", "M_EX_COMB", "M_FILL")),
          ("fixed", ("M_GM_A", "M_GM_B", "M_GM_C", "M_NEAR", "M_CTX", "M_CLAMP", "M_SEL", "M_DONE")))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("csv", nargs="+"); ap.add_argument("--engine", type=int); ap.add_argument("--top", type=int, default=20)
    a = ap.parse_args()
    st, rd, ln, blk = (collections.Counter() for _ in range(4))
    by = {"mvs": st, "mvs_rd": rd, "mvs_len": ln, "blk": blk}
    for p in a.csv:
        for r in csv.DictReader(open(p)):
            if " @" in r["tag"] or (a.engine is not None and int(r["engine"]) != a.engine) or r["fsm"] not in by:
                continue
            by[r["fsm"]][r["state"]] += int(r["clocks"])
    calls = st["M_DONE"]
    if not calls:
        raise SystemExit("mvs_calls: no M_DONE clocks (no inter block, or a file written before mv_stack had perf_st)")
    busy = sum(v for k, v in st.items() if k != "M_IDLE")
    known = {s for _, ss in GROUPS for s in ss}
    other = tuple(sorted(k for k in st if k not in known and k != "M_IDLE"))
    w = blk["S_MVS_W"]
    print(f"calls {calls}, busy {busy} clocks, {busy / calls:.1f} a call; blk_syntax S_MVS_W {w} "
          f"({w / calls:.1f} a call, {100 * w / max(1, sum(blk.values())):.1f} % of the block FSM's clocks)")
    for name, ss in GROUPS + ((("other", other),) if other else ()):
        v = sum(st[s] for s in ss)
        print(f"  {name:13s} {v:9d} {100 * v / busy:5.1f} % {v / calls:7.2f} a call")
    print("states, largest first:")
    for k, v in sorted(((k, v) for k, v in st.items() if k != "M_IDLE"), key=lambda kv: -kv[1])[:a.top]:
        print(f"  {k:13s} {v:9d} {100 * v / busy:5.1f} % {v / calls:7.2f} a call")
    if rd:
        print("mv_mem reads by scan phase (a call):")
        print("  " + ", ".join(f"{k} {v / calls:.2f}" for k, v in rd.items()))
    if ln:
        print("calls by length (clocks, 16 wide; share, running share):")
        run = 0
        for k in sorted(ln):
            run += ln[k]
            print(f"  {int(k):3d}{'+' if int(k) == 496 else ' '} {ln[k]:8d} {100 * ln[k] / calls:5.1f} % {100 * run / calls:5.1f} %")


if __name__ == "__main__":
    main()
