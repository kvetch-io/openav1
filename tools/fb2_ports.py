#!/usr/bin/env python3
"""fb2_ports.py <fb2_probe.txt[.gz]> ...: can fb2 run with one read and one write port at clk? (docs/chip-floorplan.md, K60-236)

fb2_probe.txt is written by tb/fb2_probe.sv (FB2_PROBE=1 TS_PLUSARGS=+fb2_trace): every segment the filter chain sends and every access to fb2,
by clock. fb2 is taken as two banks, the even and the odd groups of four samples (x / 4), each with one read and one write a clock.
  as dealt    today's fc_out unchanged: clocks in which both writes, or both reads, meet in one bank; also with V's banks swapped
  bank deal   a fc_out that gives each bank the first plane, in turns, that has a group for it: how full its FIFOs get,
              against the 40 entries that raise out_hold today (64 deep, hold below 24 free), and the clocks a segment waits
  one port    clocks in which one memory of 2,048 words is read and written: 0 means that single-port memories would do.
              By picture lines: two lines a whole ring apart share a memory and are not counted"""
import collections
import gzip
import sys

F = [2, 2, 2, 12, 12, 12, 3, 2, 2, 2, 12, 12, 12, 12, 2, 2, 2, 12, 12, 12, 12]
S = [sum(F[i + 1:]) for i in range(len(F))]


def lines(p):
    for l in (gzip.open if p.endswith('.gz') else open)(p, 'rt'):
        t = l.split()
        if len(t) == 2:                                       # the last line may be cut
            v = int(t[1], 16); yield int(t[0]), [(v >> s) & ((1 << w) - 1) for s, w in zip(S, F)]


def deal(segs, last):
    """segs: clock -> [(plane, first column, groups)]. Two banks, one group each a clock"""
    q = [collections.deque() for _ in range(3)]; deep = [0] * 3; rr = 0; wait = collections.Counter(); left = 0; k = 0; end = 0
    ck = sorted(segs)
    t = ck[0] if ck else 0
    while k < len(ck) or left:
        if not left:
            t = max(t, ck[k])
        free = [True, True]
        for i in range(3):
            p = (rr + i) % 3
            if q[p]:
                g = q[p][0][1]
                for c in list(g):
                    if free[(c ^ (p == 2)) & 1]:
                        free[(c ^ (p == 2)) & 1] = False; g.remove(c)
                if not g:
                    wait[t - q[p].popleft()[0]] += 1; left -= 1
        if k < len(ck) and ck[k] == t:                        # in the FIFO from the next clock on
            for p, c, n in segs[t]:
                q[p].append((t, [c + i for i in range(n)])); left += 1
            k += 1
        deep = [max(a, len(b)) for a, b in zip(deep, q)]
        rr = (rr + 1) % 3; t += 1; end = t
    return deep, wait, end


def main():
    print('| run | clocks with a write | with two | in one bank | the same, V swapped | clocks with a read | in one bank | hold clocks | bank deal: deepest FIFO Y, U, V | longest wait | one memory read and written |\n|---|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|')
    for p in sys.argv[1:]:
        c = collections.Counter(); segs = {}; end = 0; pend = {}
        for t, v in lines(p):
            n4, col, hold = v[0:3], v[3:6], v[6]
            (re, rp1, rp0, rx1, rx0, ry1, ry0), (we, wp1, wp0, wx1, wx0, wy1, wy0) = v[7:14], v[14:21]
            s = [(2 - i, col[i], n4[i]) for i in range(3) if n4[i]]
            if s:
                segs[t] = s
            c['hold'] += hold != 0
            w = [x for i, x in enumerate(((wp0, wx0, wy0), (wp1, wx1, wy1))) if we >> i & 1]
            r = [x for i, x in enumerate(((rp0, rx0, ry0), (rp1, rx1, ry1))) if re >> i & 1]
            c['w'] += bool(w); c['w2'] += len(w) == 2; c['r'] += bool(r)
            if len(w) == 2:
                c['wsame'] += (w[0][1] ^ w[1][1]) & 1 == 0
                c['wswap'] += (w[0][1] ^ (w[0][0] == 2) ^ w[1][1] ^ (w[1][0] == 2)) & 1 == 0
            if len(r) == 2:
                c['rsame'] += (r[0][1] ^ r[1][1]) & 1 == 0
            # a memory: 2,048 words of one bank = 4 lines of luma at 512 groups a line, 8 of chroma
            mem = lambda x: (x[0], (x[1] ^ (x[0] == 2)) & 1, x[2] >> (3 if x[0] else 2))
            c['rw'] += bool(w) and bool(r)
            c['one'] += bool({mem(x) for x in w} & {mem(x) for x in r})
        d, wt, _ = deal(segs, end)
        print(f"| {p.split('/')[-1].split('.')[0]} | {c['w']:,} | {c['w2']:,} | {c['wsame']:,} | {c['wswap']:,} | {c['r']:,} | {c['rsame']:,} | {c['hold']:,} | {d[0]}, {d[1]}, {d[2]} | {max(wt, default=0)} | {c['one']:,} of {c['rw']:,} |")


main()
