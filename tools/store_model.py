#!/usr/bin/env python3
"""How deep must the row store and the final-picture ring be? (K60-240, docs/chip-memory-size.md)

Reads whole-decoder simulation logs (tb/test_dec_host_inter.py through bin/whatif_frame.sh: the [win] and [rate]
lines of dec_top) and replays each frame's superblocks through a small queue model:

  reconstruction  superblock i takes the clocks the log shows between its start and the moment the next superblock's
                  start is offered (the clocks it stood held are left out);
  filter chain    band r takes the clocks its [rate] line shows, spread evenly over the superblock columns;
  row flush       row r takes the clocks between its row_final and flush_done. (Logs of builds before K60-266: with the slot ring there is no row_final a row.)

  today           the chain starts band r when row r is reconstructed; reconstruction may start row R when the chain has
                  finished row R - rows (rows = 2 for 128-pixel superblocks, 4 for 64); band r waits until row r - W2 is flushed.
  columns         the chain may filter column c of band r when superblock (r, c) is reconstructed; the store is a ring of
                  D superblocks: superblock i starts when the chain has finished superblock i - D.

The replay of "today" is printed beside the clocks the log itself shows: how far the model can be trusted.
usage: store_model.py [--w2 N] <log> ...
"""
import re, sys, os
PS = 10000                                                      # the bench's clock: 10 ns, the log's times in ps

def parse(fn):
    pops, bands, finals, fdone, end, start, cols, sb = [], {}, {}, [], None, None, None, None
    n_rows = None; td = None
    for ln in open(fn, errors="replace"):
        if "[win]" not in ln and "[rate]" not in ln: continue
        m = re.search(r"t=(\d+)", ln)
        if not m: continue
        t = int(m.group(1)) // PS
        if "frame_start" in ln: pops, bands, finals, fdone = [], {}, {}, []; start = t; n_rows = int(re.search(r"n_rows (\d+)", ln).group(1))
        elif "sb_pop row" in ln:
            m = re.search(r"sb_pop row (\d+) \(prev", ln)          # (the simulator's and the test's output share the file: a
            if m: pops.append((t, int(m.group(1))))              # line now and then is cut by the other's)
        elif "band start row" in ln: pass
        elif "row_final" in ln: finals[int(ln.split("row_final")[1].split()[0])] = t
        elif "flush_done" in ln: fdone.append(t)
        elif "tile_done" in ln: td = t
        elif re.search(r"band (\d+): (\d+) clocks, (\d+) x (\d+) luma", ln):
            m = re.search(r"band (\d+): (\d+) clocks, (\d+) x (\d+) luma", ln)
            bands[int(m.group(1))] = int(m.group(2)); w = int(m.group(3))
            if m.group(1) == "0": cols, sb = w, int(m.group(4))
        elif "frame_done rel_next" in ln: end = t
    if None in (end, cols, td) or len(bands) != n_rows or start is None: return None
    nc = -(-cols // sb)
    # merge the prints of a held start (one a clock) into one event: first offered, really taken
    ev = []
    for t, r in pops:
        if ev and ev[-1][2] == r and t - ev[-1][1] == 1: ev[-1][1] = t
        else: ev.append([t, t, r])
    # a start whose line was cut: the longest gap of its row is split in two
    lost = nc * n_rows - len(ev)
    if lost < 0 or lost > 0.03 * nc * n_rows: return dict(bad=f"{len(ev)} superblock starts, expected {nc}x{n_rows}")
    for r in range(n_rows):
        while sum(1 for e in ev if e[2] == r) < nc:
            k = max((i for i in range(len(ev)) if ev[i][2] == r), key=lambda i: (ev[i + 1][0] if i + 1 < len(ev) else td) - ev[i][1])
            mid = (ev[k][1] + (ev[k + 1][0] if k + 1 < len(ev) else td)) // 2
            ev.insert(k + 1, [mid, mid, r])
    if len(ev) != nc * n_rows: return dict(bad="superblock starts do not add up")
    s = [(ev[i + 1][0] if i + 1 < len(ev) else td) - ev[i][1] for i in range(len(ev))]
    held = sum(e[1] - e[0] for e in ev)
    # (a build without the flush lines, or before the wide flush of K60-37: the rate of today's 512-bit flush, 8 samples a
    # clock: 93,271 clocks for 3840 x 128, read from the logs that have it)
    std = 93271 * cols * sb // (3840 * 128)
    fl = [fdone[r] - max(finals[r], fdone[r - 1] if r else 0) for r in range(n_rows)] if len(fdone) >= n_rows and len(finals) == n_rows else [std] * n_rows
    return dict(nc=nc, nr=n_rows, sb=sb, s=s, b=[bands[r] for r in range(n_rows)], fl=fl, t0=ev[0][0] - start, end=end - start, held=held)

def today(f, w2=3, rows=None):
    nc, nr = f["nc"], f["nr"]; rows = rows or (2 if f["sb"] == 128 else 4)
    t = f["t0"]; ce = [0] * nr; fd = [0] * nr; hold = 0; cp = 0; fp = 0
    fl = f["fl"] or [0] * nr
    for r in range(nr):
        if r >= rows and ce[r - rows] > t: hold += ce[r - rows] - t; t = ce[r - rows]
        t += sum(f["s"][r * nc:(r + 1) * nc])
        st = max(t, cp, fd[r - w2] if r >= w2 else 0)
        cp = ce[r] = st + f["b"][r]
        for q in ([r - 1] if r else []) + ([r] if r == nr - 1 else []):     # band r makes row r - 1 final (the last: both)
            fp = fd[q] = max(cp, fp) + fl[q]
    return cp, hold

def columns(f, D, w2=3):
    nc, nr = f["nc"], f["nr"]; n = nc * nr
    ce = [0] * n; t = f["t0"]; cp = 0; hold = 0; fp = 0; fd = [0] * nr; fl = f["fl"] or [0] * nr
    for i in range(n):
        r, c = divmod(i, nc)
        if i >= D and ce[i - D] > t: hold += ce[i - D] - t; t = ce[i - D]
        t += f["s"][i]
        st = max(t, cp)
        if c == 0 and r >= w2: st = max(st, fd[r - w2])
        cp = ce[i] = st + f["b"][r] / nc
        if c == nc - 1:
            for q in ([r - 1] if r else []) + ([r] if r == nr - 1 else []): fp = fd[q] = max(cp, fp) + fl[q]
    return cp, hold

def strips(f, D, F, over=1.0):
    """columns(), and the final picture leaves by superblock column too: the ring behind the chain holds F superblocks, the
    flush takes a column's share of the row's measured flush clocks times `over`."""
    nc, nr = f["nc"], f["nr"]; n = nc * nr
    ce = [0] * n; fe = [0] * n; t = f["t0"]; cp = fp = 0
    for i in range(n):
        r = i // nc
        if i >= D: t = max(t, ce[i - D])
        t += f["s"][i]
        st = max(t, cp)
        if i >= F: st = max(st, fe[i - F])
        cp = ce[i] = st + f["b"][r] / nc
        fp = fe[i] = max(cp, fp) + over * f["fl"][r] / nc
    return cp

if __name__ == "__main__":
    a = sys.argv[1:]; w2 = 3
    if a and a[0] == "--w2": w2 = int(a[1]); a = a[2:]
    Ds = (2, 4, 8, 16, 32, 64)
    print(f"{'log':34s} {'sb':>3s} {'log clk':>9s} {'today':>9s} {'err%':>6s} | today with fb2 of 2 rows | columns: change against 'today' in %, D = " + " ".join(map(str, Ds)) + " | 2 rows for every superblock size; columns + strips of 512 samples; the same, flush 10 % slower")
    tot = [0.0] * (len(Ds) + 5); worst = [-99.0] * (len(Ds) + 4)
    for fn in a:
        f = parse(fn)
        name = os.path.basename(fn).replace("whatif-", "").replace(".log", "")
        if not f or "bad" in f: print(f"{name:34s} skipped: {f and f['bad']}"); continue
        m, _ = today(f, w2)
        r2 = today(f, 2)[0]
        cs = [columns(f, D, w2)[0] for D in Ds]
        extra = [today(f, w2, 2)[0], strips(f, 4 if f["sb"] == 128 else 16, 4 if f["sb"] == 128 else 16), strips(f, 4 if f["sb"] == 128 else 16, 4 if f["sb"] == 128 else 16, 1.1)]
        d = [100 * (r2 / m - 1)] + [100 * (c / m - 1) for c in cs]
        print(f"{name:34s} {f['sb']:3d} {f['end']:9d} {m:9.0f} {100 * (m / f['end'] - 1):6.2f} | {d[0]:6.2f} | " + " ".join(f"{x:6.2f}" for x in d[1:]) + " | " + " ".join(f"{100 * (x / m - 1):6.2f}" for x in extra) + f"   chain {sum(f['b'])} flush/row {sum(f['fl'])//len(f['fl']) if f['fl'] else 0} held {f['held']}")
        tot[0] += m
        for k, x in enumerate([r2] + cs + extra): tot[k + 1] += x
        worst = [max(p, q) for p, q in zip(worst, d + [100 * (x / m - 1) for x in extra])]
    if tot[0]:
        print("all frames, sum of clocks         ", " ".join(f"{100 * (x / tot[0] - 1):6.2f}" for x in tot[1:]))
        print("worst frame                       ", " ".join(f"{x:6.2f}" for x in worst))
