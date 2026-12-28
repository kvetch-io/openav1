#!/usr/bin/env python3
"""head_start.py <perf dir> <stream.ivf | directory of streams>... [--mhz 330] [--pool 12] [--head 0,1,2] [--cap 40] [--all] [--csv FILE]
head_start.py --selftest

How much of its time the decoder needs so that no picture is late, per clip, by the display's head start (K60-286).
1.00 = just in time at --mhz (330 MHz = 5.5 M clocks a frame at 60 pictures a second); more is late, and the figure times
--mhz is the clock that would do. The clip's own frame rate is the IVF header's.

  Head start k: the display shows output picture p (0, 1, ...) from (1 + k + p) picture periods after the decoder starts on
      the first frame, and until the next one. k = 0 is no buffering: the first frame has one period. k is a TIME, not
      a count of finished pictures: how many are finished when the display starts depends on the hidden frames.
  Hidden frames (show_frame = 0) cost their clocks where they are decoded and are due when a later show_existing_frame
      puts them out; a picture put out twice is due the first time. They are NOT spread evenly over the shown ones, as
      tools/chip_buffer.py and need.txt do.
  Frame buffers (--pool): a frame takes one from its first clock until no reference slot holds it and its last showing is
      over; a frame that finds none free waits. The pool holds the 8 references, the frame being decoded, the picture
      on the display and the finished ones waiting: 10 + k is enough for any stream, 12 (tools/host/decode.py's default)
      for k = 2. Nothing in the RTL counts buffers: they are DRAM addresses the host gives.
  Clocks of a frame: T_tile_busy - P_late of <perf dir>/recon_<stream>.csv (docs/pace-counters.md): without the host's gap
      between frames, and without the frame's start and the last rows' way to DRAM.
  loop: the worst figure, at the largest head start listed, when the clip is played twice without a break: a key frame in
      the middle of a stream, where the decoder is only as far ahead as the pool let it get.
  pool: the smallest pool that is in time at a head start of 1 (- : none is, up to 32).
Only the late clips and those above 0.80 at a head start of 1 are printed, and the worst; --all prints every clip."""
import argparse
import csv
import glob
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def script(headers):
    """[(coded frame or None, refresh flags, the frame shown or None)] in decode order, from obu_parser's headers."""
    out, slots, k = [], [None] * 8, 0
    for h in headers:
        key = h.frame_type == 0
        if h.show_existing_frame:
            f = slots[h.frame_to_show_map_idx]
            flags = 0xFF if key else 0
            out.append((None, flags, f))
        else:
            f, flags = k, 0xFF if key and h.show_frame else h.refresh_frame_flags
            out.append((k, flags, k if h.show_frame else None))
            k += 1
        slots = [f if flags >> i & 1 else s for i, s in enumerate(slots)]
    return out


def twice(ops, clocks):
    n = len(clocks)
    return ops + [(None if c is None else c + n, fl, None if s is None else s + n) for c, fl, s in ops], clocks * 2


def in_time(ops, clocks, period, k, pool, scale):
    """True when every output picture is finished by its time, with frame clocks times scale."""
    last, p = {}, 0                                  # when each frame's last showing ends
    for _, _, s in ops:
        if s is not None:
            p += 1
            last[s] = (1 + k + p) * period
    t, p, slots, held = 0.0, 0, [None] * 8, set()
    for c, flags, s in ops:
        if c is not None:
            busy = set(slots)
            ends = sorted(last.get(f, 0.0) for f in held if f not in busy and last.get(f, 0.0) > t)
            fixed = len(busy - {None})
            if fixed >= pool:
                return False                         # the references alone fill the pool
            over = fixed + len(ends) - (pool - 1)    # so many showings must end before a buffer is free
            if over > 0:
                t = ends[over - 1]
            held = {f for f in held if f in busy or last.get(f, 0.0) > t} | {c}
            t += clocks[c] * scale
        f = c if c is not None else s
        slots = [f if flags >> i & 1 else x for i, x in enumerate(slots)]
        if s is not None:
            if t > (1 + k + p) * period * (1 + 1e-9):
                return False
            p += 1
    return True


def need(ops, clocks, period, k, pool):
    """The share of its time the decoder needs: the largest slow-down of the clock that is still in time, inverted."""
    lo, hi = 0.0, 1.0                                # hi: a scale that is late
    if not in_time(ops, clocks, period, k, pool, 1e-6):
        return float('inf')
    while in_time(ops, clocks, period, k, pool, hi):
        lo, hi = hi, hi * 2
        if hi > 1e6:
            return 0.0
    while hi - lo > 1e-4 * hi:
        m = (lo + hi) / 2
        lo, hi = (m, hi) if in_time(ops, clocks, period, k, pool, m) else (lo, m)
    return 1 / hi


def selftest():
    MF = 5.5
    show = lambda i, fl=1: (i, fl, i)
    plain = [show(i, 0xFF if i == 0 else 1 << i % 8) for i in range(6)]
    bad = 0

    def t(what, got, want):
        nonlocal bad
        ok = abs(got - want) < 2e-3 * max(1, want)
        bad += not ok
        print(f"{'ok   ' if ok else 'WRONG'} {what}: {got:.3f}, by hand {want:.3f}")
    c = [11.0, 2.75, 2.75, 2.75, 2.75, 2.75]
    t('first frame of two periods, no head start', need(plain, c, MF, 0, 32), 2.0)
    t('the same, head start 1', need(plain, c, MF, 1, 32), 1.0)
    t('the same, head start 2', need(plain, c, MF, 2, 32), 2 / 3)
    # a slow frame in the middle: the three before it finish early if there are buffers to keep them in
    c = [1.0, 1.0, 1.0, 11.0, 1.0, 1.0]
    t('slow fourth frame, many buffers', need(plain, c, MF, 0, 32), 14 / 22)
    one = [show(i, 0xFF) for i in range(6)]          # every frame replaces all references
    t('slow fourth frame, 3 buffers: frame 3 starts when picture 0 is off the display', need(one, c, MF, 0, 3), 11 / 11)
    t('slow fourth frame, 2 buffers: it starts when picture 1 is off, a period to go', need(one, c, MF, 0, 2), float('inf')
      if not in_time(one, c, MF, 0, 2, 1e-6) else 11 / 5.5)
    # hidden: 0 shown, 1 hidden, 2 shown, then 1 put out. Picture 1 needs frames 0, 1 and 2 in two periods
    hid = [(0, 0xFF, 0), (1, 2, None), (2, 4, 2), (None, 0, 1), (3, 8, 3)]
    t('a hidden frame is paid where it is decoded', need(hid, [5.5, 5.5, 5.5, 1.0], MF, 0, 32), 1.5)
    t('its picture comes out later at no cost', need(hid, [1.0, 1.0, 1.0, 19.0], MF, 0, 32), 22 / 22)
    t('fewer buffers than references: never', float(need(plain, c, MF, 0, 1) == float('inf')), 1.0)
    o2, c2 = twice(one, [8.25] + [1.0] * 5)
    t('played twice, head start 1, 3 buffers: the second key frame has the time of one picture kept', need(o2, c2, MF, 1, 3), .75)
    if not bad:
        print('OK: {head_start: 10 cases}')
    return bad


def main():
    if '--selftest' in sys.argv:
        sys.exit(1 if selftest() else 0)
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('perf'); ap.add_argument('streams', nargs='+')
    ap.add_argument('--mhz', type=float, default=330); ap.add_argument('--pool', type=int, default=12)
    ap.add_argument('--head', default='0,1,2'); ap.add_argument('--cap', type=float, default=40)
    ap.add_argument('--all', action='store_true'); ap.add_argument('--csv')
    a = ap.parse_args()
    sys.path.insert(0, os.path.join(ROOT, 'tb'))
    import obu_parser
    ks = [int(x) for x in a.head.split(',')]
    ivf = {}
    for s in a.streams:
        for f in ([s] if s.endswith('.ivf') else glob.glob(s + '/*.ivf')):
            ivf.setdefault(os.path.basename(f)[:-4], f)
    rows, left = [], []
    for f in sorted(glob.glob(a.perf + '/recon_*.csv')):
        n = os.path.basename(f)[6:-4]
        r = list(csv.DictReader(open(f)))
        if n not in ivf or not r or 'P_late' not in r[0]:
            left.append(n); continue
        data = open(ivf[n], 'rb').read()
        d = obu_parser.Decoder(); d.feed_ivf(data)
        ops = script(d.frame_headers)
        if [s for _, _, s in ops if s is not None] != d.shown_frames() or len(r) != len(d.frames):
            left.append(f'{n} ({len(r)} counted frames, {len(d.frames)} in the stream)'); continue
        fps = int.from_bytes(data[16:20], 'little') / int.from_bytes(data[20:24], 'little')
        c = [int(x['T_tile_busy']) - int(x['P_late']) for x in r]
        period, shown = a.mhz * 1e6 / fps, len(d.shown_frames())
        v = [need(ops, c, period, k, a.pool) for k in ks]
        lp = need(*twice(ops, c), period, ks[-1], a.pool)
        pool = next((p for p in range(9, 33) if in_time(ops, c, period, 1, p, 1.0)), None)
        rows.append((n, fps, len(data) * 8 * fps / shown / 1e6, len(c), shown, max(c) / 1e6, v, lp, pool))
    at1 = ks.index(1) if 1 in ks else -1
    rows.sort(key=lambda x: -x[6][at1])
    head = ' '.join(f'{"k=" + str(k):>6}' for k in ks)
    print(f'share of the time needed at {a.mhz:g} MHz, {a.pool} frame buffers, by head start k (tools/head_start.py; over 1.00: pictures late)')
    print(f'{"stream":30} {"fps":>5} Mbit/s coded shown worst M {head}   loop pool')
    pr = lambda x: f'{x[0]:30} {x[1]:5.4g} {x[2]:6.1f} {x[3]:5} {x[4]:5} {x[5]:7.2f} ' + ' '.join(f'{u:6.2f}' for u in x[6]) + \
        f' {x[7]:6.2f} {x[8] or "-":>4}' + (f'  >{a.cap:g}' if x[2] > a.cap else '')
    for i, x in enumerate(rows):
        if a.all or i == 0 or x[6][at1] > .8:
            print(pr(x))
    for what, sel in ((f'inside {a.cap:g} Mbit/s', [x for x in rows if x[2] <= a.cap]), ('over all', rows)):
        for j, k in enumerate(ks):
            if sel:
                w = max(sel, key=lambda x: x[6][j])
                print(f'{what}, head start {k}: {sum(x[6][j] > 1 for x in sel)} of {len(sel)} clips late; worst {w[6][j]:.2f} {w[0]} ({w[2]:.1f} Mbit/s, {w[1]:g} fps)')
    if left:
        print(f'not read: {len(left)}: ' + ', '.join(left[:6]))
    if a.csv:
        with open(a.csv, 'w') as o:
            o.write('stream,fps,mbit_s,coded,shown,worst_mclk,' + ','.join(f'k{k}' for k in ks) + ',loop,pool\n')
            for x in rows:
                o.write(','.join(map(str, [x[0], x[1], round(x[2], 2), *x[3:5], round(x[5], 3), *(round(u, 4) for u in x[6]), round(x[7], 4), x[8] or ''])) + '\n')


if __name__ == '__main__':
    main()
