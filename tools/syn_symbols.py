#!/usr/bin/env python3
"""syn_symbols.py <syntax.csv> [--engine N] [--top N]

Symbols and clocks a symbol of the syntax FSMs, from a simulation's TS_PERF_SYN file (K60-211). The file carries, per
tag and engine, clocks per state (fsm tile / blk / coef) and, as fsm <name>_sym, the sequencer dones seen in each
state. Whole-row tags only (a tag with "@" is a snapshot inside the row). Per engine that worked:
  - the row's clocks, its symbols (mode sequencer: tile_sym; coefficient sequencer: coef_sym) and clocks a symbol;
  - per state with symbols: clocks in that state, symbols, clocks a symbol, share of the row's clocks;
  - the clocks in states that saw no symbol at all (bookkeeping between symbols), as one line.
A wait state's clocks do not include the GO state before it: the block FSM's S_X_GO / S_X_W pairs are listed together
when both exist. The block FSM sees the mode sequencer's done while it is idle too: those are the tile FSM's own symbols
(partition, loop restoration) and are left out of the block FSM's. Checks (exit 1 on a miss): the tile FSM's T_BLK_W
symbols are no fewer than the block FSM's own, and no state shows fewer than 1 clock a symbol. Last line: CHECK_OK or CHECK_BAD with the reason."""
import argparse, collections, csv, sys
ap = argparse.ArgumentParser(); ap.add_argument("csv"); ap.add_argument("--engine", type=int); ap.add_argument("--top", type=int, default=16)
a = ap.parse_args()
d = collections.defaultdict(lambda: collections.Counter())
for r in csv.DictReader(open(a.csv)):
    if "@" in r["tag"]: continue
    d[(r["tag"], int(r["engine"]))][(r["fsm"], r["state"])] += int(r["clocks"])
bad = []
if not d: bad.append("no whole-row tags")
for (tag, e), s in sorted(d.items()):
    if a.engine is not None and e != a.engine: continue
    row = sum(v for (f, _), v in s.items() if f == "tile")
    work = row - s[("tile", "T_IDLE")] - s[("tile", "T_DONE")]
    if not work: continue
    if not any(f.endswith("_sym") for f, _ in s): bad.append(f"{tag} engine {e}: no *_sym rows (a run without perf_sym)"); continue
    ksym = sum(v for (f, _), v in s.items() if f == "tile_sym"); csym = sum(v for (f, _), v in s.items() if f == "coef_sym")
    bsym = sum(v for (f, st), v in s.items() if f == "blk_sym" and st != "S_IDLE")
    print(f"{tag} engine {e}: {row:,} clocks ({work:,} in a tile), {ksym + csym:,} symbols = {work / max(1, ksym + csym):.2f} clocks a symbol "
          f"(mode sequencer {ksym:,}, coefficient sequencer {csym:,})")
    if s[("tile_sym", "T_BLK_W")] < bsym: bad.append(f"{tag} engine {e}: T_BLK_W symbols {s[('tile_sym', 'T_BLK_W')]} < block FSM's {bsym}")
    rows = []; seen = collections.Counter()
    for fsm in ("tile", "blk", "coef"):
        for (f, st), n in s.items():
            if f != fsm + "_sym" or (fsm, st) in (("tile", "T_BLK_W"), ("blk", "S_IDLE")): continue
            c = s[(fsm, st)]; go = st[:-2] + "_GO" if st.endswith("_W") else None
            if go and (fsm, go) in s: c += s[(fsm, go)]; seen[(fsm, go)] = 1
            seen[(fsm, st)] = 1
            if c < n: bad.append(f"{tag} engine {e}: {fsm} {st} {c} clocks for {n} symbols")
            rows.append((c, fsm, st, n))
    for c, fsm, st, n in sorted(rows, reverse=True)[:a.top]:
        print(f"    {fsm:5s} {st:14s} {c:>11,} clocks {n:>10,} symbols {c / n:6.2f} a symbol {100 * c / row:5.1f} % of the row")
    rest = sum(v for (f, st), v in s.items() if f == "blk" and not seen[(f, st)] and st not in ("S_IDLE",))
    print(f"    block FSM states that saw no symbol (S_IDLE apart): {rest:,} clocks, {100 * rest / row:.1f} % of the row; S_IDLE {100 * s[('blk', 'S_IDLE')] / row:.1f} %")
print("CHECK_BAD " + "; ".join(bad[:3]) if bad else "CHECK_OK")
sys.exit(1 if bad else 0)
