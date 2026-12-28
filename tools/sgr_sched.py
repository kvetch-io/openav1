#!/usr/bin/env python3
"""sgr_sched.py (K60-32, docs/sgr-rate.md): the schedule of a self-guided engine at rate, clock by clock, on paper. For each design: when every a2 / b2
position is written and when the line filter reads it, over a segment column of three stripes; from that the smallest delay of the line filter, the rows of
a2 / b2 to keep, and the clocks a segment line, with the extra lines of the stripes and the lines pushed again at a band's start.
  A line of N samples has N + 2 positions and N + 6 columns. Radius 1 takes the columns 1 .. N + 4 of every row, C1 a clock (three squares each), radius 2
  the columns 0 .. N + 5 of odd rows only, C0 a clock (five squares each). A position is written D clocks after its last column was read. The line filter
  reads L + 2 positions of its rows a clock, for N / L clocks. A line that only fills the window (the first four of a stripe or of a band's start) takes one
  clock. At a stripe's end the engine runs empty before the next unit is read (UNIT clocks): the next unit may be of another type.
"""
D = 6                                                        # box sums 2 clocks, lr_sgr_ab 4
FOUT = 4                                                     # lr_sgr_f: from its last beat to the line outside
UNIT = 2
OFF = [1]                                                    # clocks from a row's first column to the line filter's first beat
DESIGNS = [("A luma", 8, 2, 1, 7, 2), ("A chroma", 4, 2, 1, 5, 2), ("B luma", 8, 3, 2, 4, 2), ("B chroma", 4, 3, 2, 3, 2),
           ("C luma", 8, 6, 4, 2, 4), ("C chroma", 4, 6, 4, 2, 4), ("one column a clock", 8, 1, 1, 14, 2), ("the same, chroma", 4, 1, 1, 10, 2)]


def run(n, c1, c0, T, L, stripe, stripes):
    wr, rd, starts = {}, [], []
    t = 0; seq = []                                          # (row or None, line filtered or None, end of a stripe)
    y = 0
    for s in range(stripes):
        pushes = range(y - 3, y + stripe + 3)
        lines = [(k, k - 2 if i >= 4 else None, k - 3 if i >= 6 else None) for i, k in enumerate(pushes)]
        for i, (k, row, ln) in enumerate(lines):
            seq.append((row, ln, "end" if i == len(lines) - 1 else ""))
        y += stripe
    gen = 0; busy0 = 0; last = 0
    for row, ln, what in seq:
        if row is None: t += 1; continue
        for p in range(n + 2): wr[1, gen, row, p] = t + (p + 3 - 1) // c1 + D           # last column p + 3, first column read 1
        if row & 1:
            assert t >= busy0, "radius 2 still busy"
            for p in range(n + 2): wr[0, gen, row, p] = t + (p + 4) // c0 + D
            busy0 = t + -(-(n + 6) // c0)
        assert -(-(n + 4) // c1) <= T
        if ln is not None: starts.append((t, gen, ln))
        t += T
        # empty: the last line's beats and the pipeline
        last = t - T + OFF[0] + n // L + FOUT
        if what == "end":
            t = max(t, last) + UNIT; gen += 1
    for t0, g, ln in starts:
        for b in range(n // L):
            for p in range(b * L, b * L + L + 2):
                for r in (ln - 1, ln, ln + 1):
                    rd.append((t0 + OFF[0] + b, 1, g, r, p))
                    if r & 1: rd.append((t0 + OFF[0] + b, 0, g, r, p))
    return wr, rd, t


def rows_needed(wr, rd, ps):
    """the fewest rows of a ring, rows in the order they are formed, so that no position is overwritten before its last read"""
    order = sorted({k[1:3] for k in wr if k[0] == ps}); idx = {k: i for i, k in enumerate(order)}
    lastrd = {}
    for t, p, g, r, q in rd:
        if p == ps: lastrd[g, r, q] = max(t, lastrd.get((g, r, q), 0))
    for n in range(1, 9):
        if all(wr[(ps, *order[idx[g, r] + n], q)] >= t for (g, r, q), t in lastrd.items() if idx[g, r] + n < len(order)): return n


def main():
    print("design              columns a clock r1/r2  squares  a2/b2 lanes  clocks a row | filter starts after  rows kept r1/r2 | clocks a line, all lines counted: 64-line superblocks  128  no bands")
    for name, n, c1, c0, T, L in DESIGNS:
        stripe = 64 if n == 8 else 32
        for off in range(1, 40):
            OFF[0] = off; wr, rd, _ = run(n, c1, c0, T, L, stripe, 3)
            if all(wr[p, g, r, q] < t for t, p, g, r, q in rd): break
        assert L * T >= n, "line filter too slow"
        r1, r0 = rows_needed(wr, rd, 1), rows_needed(wr, rd, 0)
        per = []
        free = run(n, c1, c0, T, L, stripe, 20)[2] / (20 * stripe)
        band = 4 + 2 * T + UNIT + OFF[0] + n // L + FOUT - T       # engine empty at the column's end, unit read, 4 + 2 lines again
        for k in (1, 2): per.append(free + band / (k * stripe))
        print(f"{name:20s} {c1}/{c0:<20d} {3 * c1 + 5 * c0:3d} {c1 + c0:10d} {T:12d}      | {off:6d} {r1:14d}/{r0:<10d} | {per[0]:6.2f} {per[1]:6.2f} {free:6.2f}")


main()
