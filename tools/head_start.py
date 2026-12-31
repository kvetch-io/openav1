#!/usr/bin/env python3
"""head_start.py <perf dir> <stream.ivf | directory of streams>... [--table FILE] [--mhz 330] [--pool N] [--cap 40] [--all] [--csv FILE]
head_start.py --selftest

The one rule for the clock a clip needs so that no picture is late (K60-286; chip_scoreboard.py and chip_budget.py use its
functions). It replaced chip_buffer.py, which spread the hidden frames evenly over the shown ones and so found too little.
Printed per clip: the share of its time the decoder needs at --mhz with a head start of 0, 1 and 2 pictures (330 MHz = 5.5 M
clocks a frame at 60 pictures a second; over 1.00: pictures late), and the clock in MHz that would just do for 0, 2, 4 and 8.
The clip's own frame rate is the IVF header's.

  Head start k: the display shows output picture p (0, 1, ...) from (1 + k + p) picture periods after the decoder starts on
      the first frame, and until the next one. k = 0 is no buffering: the first frame has one period. k is a TIME, not
      a count of finished pictures: how many are finished when the display starts depends on the hidden frames.
  Hidden frames (show_frame = 0) cost their clocks where they are decoded and are due when a later show_existing_frame
      puts them out; a picture put out twice is due the first time.
  Spatial layers: the shown pictures of one temporal unit are one picture in several sizes and share a display time; a player
      shows the highest. The lower ones cost their clocks like hidden frames. "shown" counts display times.
  Frame buffers (--pool): a frame takes one from its first clock until no reference slot holds it and its last showing is
      over; a frame that finds none free waits. The pool holds the 8 references, the frame being decoded, the picture
      on the display and the finished ones waiting: 10 + k is enough for any stream. Default: the larger of 12
      (tools/host/decode.py's) and 10 + k. Nothing in the RTL counts buffers: they are DRAM addresses the host gives.
  Clocks of a frame: C_sum - P_late of <perf dir>/recon_<stream>.csv (docs/pace-counters.md "Whole pictures"): its loads, and
      from START to the last write's answer, without the host's gaps. A file from before K60-302 has no C_sum; then it is
      T_tile_busy - P_late, without the loads and the way of the last rows through the filters to DRAM, which reads low
      (some 0.12 M clocks a frame, up to 0.27 M in a clip's mean): "counted" in the output says how many clips were
      read which way. A file without P_late (images before u250-b33) is read as if no byte came late, one without
      T_tile_busy by the block FSM's clocks, gap included.
  loop: the share at a head start of 2 when the clip is played twice without a break: a key frame in the middle of a
      stream, where the decoder is only as far ahead as the pool let it get.
--table: a card run's lines (bin/ctc_card.sh's last.txt); streams that are not bit-exact there are listed and left out.
Printed are the clips late or above 0.80 at a head start of 1 and the one with the largest need at 4; --all prints every one."""
import argparse
import csv
import glob
import os
import re
import sys
import types

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def stream(path):
    """(the clip's script, coded frames, display times, frame rate of the IVF header, bytes)"""
    sys.path.insert(0, os.path.join(ROOT, 'tb'))
    import obu_parser
    data = open(path, 'rb').read()
    d = obu_parser.Decoder(); d.feed_ivf(data)
    ops, shown = script(d.frame_headers), d.shown_frames()
    if [s for _, _, s in ops if s is not None] != shown:
        raise ValueError(f'{path}: the order of the shown pictures differs from obu_parser.py')
    ops = layers(ops, d.frame_headers)
    return ops, len(d.frames), sum(s is not None for _, _, s in ops), int.from_bytes(data[16:20], 'little') / int.from_bytes(data[20:24], 'little'), len(data)


def frame_clocks(rows):
    """each coded frame's clocks from the rows of a recon csv (the docstring's "Clocks of a frame")"""
    if whole(rows):
        return [int(r['C_sum']) - int(r.get('P_late') or 0) for r in rows]
    if 'T_tile_busy' in rows[0]:
        return [int(r['T_tile_busy']) - int(r.get('P_late') or 0) for r in rows]
    return [sum(int(v) for k, v in r.items() if k.startswith('B_')) for r in rows]


def whole(rows):
    """Do the rows count whole pictures (loads, tiles and what follows the last tile)?"""
    return all(r.get('C_sum') for r in rows)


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


def layers(ops, headers):
    """The script with one display time a temporal unit: of its shown layers only the highest is put out (K60-299)."""
    top = {}
    for (_, _, s), h in zip(ops, headers):
        if s is not None:
            top[h.unit] = max(top.get(h.unit, 0), h.spatial_id)
    return [(c, fl, s if s is not None and h.spatial_id == top[h.unit] else None) for (c, fl, s), h in zip(ops, headers)]


def twice(ops, clocks):
    n = len(clocks)
    return ops + [(None if c is None else c + n, fl, None if s is None else s + n) for c, fl, s in ops], clocks * 2


def late(ops, clocks, period, k, pool, scale):
    """The last frame decoded before the first picture that is late, with frame clocks times scale; None: none is late."""
    last, p = {}, 0                                  # when each frame's last showing ends
    for _, _, s in ops:
        if s is not None:
            p += 1
            last[s] = (1 + k + p) * period
    t, p, slots, held, at = 0.0, 0, [None] * 8, set(), 0
    for c, flags, s in ops:
        if c is not None:
            busy = set(slots)
            ends = sorted(last.get(f, 0.0) for f in held if f not in busy and last.get(f, 0.0) > t)
            fixed = len(busy - {None})
            if fixed >= pool:
                return c                             # the references alone fill the pool
            over = fixed + len(ends) - (pool - 1)    # so many showings must end before a buffer is free
            if over > 0:
                t = ends[over - 1]
            held = {f for f in held if f in busy or last.get(f, 0.0) > t} | {c}
            t += clocks[c] * scale
            at = c
        f = c if c is not None else s
        slots = [f if flags >> i & 1 else x for i, x in enumerate(slots)]
        if s is not None:
            if t > (1 + k + p) * period * (1 + 1e-9):
                return at
            p += 1
    return None


def in_time(*a):
    return late(*a) is None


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


def need_mhz(ops, clocks, fps, k, pool=None):
    """The clock in MHz at which no picture is late."""
    return need(ops, clocks, 1e6 / fps, k, pool or max(12, 10 + k))


def setter(ops, clocks, fps, k, pool=None):
    """The coded frame that sets the need: with a clock a little lower, the first late picture waits for it."""
    pool = pool or max(12, 10 + k)
    return late(ops, clocks, 1e6 / fps, k, pool, 1.001 / need(ops, clocks, 1e6 / fps, k, pool))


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
    # two layers a temporal unit, both with show_frame = 1: three display times of 1 + 3 M, not six
    head = [types.SimpleNamespace(frame_type=0 if i == 0 else 1, show_existing_frame=0, show_frame=1, refresh_frame_flags=1 << i % 2, unit=i // 2, spatial_id=i % 2) for i in range(6)]
    two = layers(script(head), head)
    t('two layers: the upper ones are put out', float([s for _, _, s in two] == [None, 1, None, 3, None, 5]), 1.0)
    t('two layers of 1 and 3 M: 4 M a period', need(two, [1.0, 3.0] * 3, MF, 0, 32), 4 / 5.5)
    for h in head: h.unit, h.spatial_id = h.unit * 2 + h.spatial_id, 0
    t('the same frames without layers: six display times, the second is due after 4 M in two', need(layers(script(head), head), [1.0, 3.0] * 3, MF, 0, 32), 12 / 33)
    # a stream of the repository: frames 1 and 2 are hidden, frame 2 is put out after frame 4 (picture 3), 1 never
    ops, coded, shown, _, _ = stream(os.path.join(ROOT, 'streams/inter/mf_tall_8bit.ivf'))
    ok = [(c, s) for c, _, s in ops] == [(0, 0), (1, None), (2, None), (3, 3), (4, 4), (None, 2)] + [(i, i) for i in range(5, 9)]
    bad += not (ok and (coded, shown) == (9, 8))
    print(f"{'ok   ' if ok else 'WRONG'} mf_tall_8bit.ivf: {coded} coded, {shown} shown, frames 1 and 2 hidden, 2 shown after 4")
    c = [2.0, 6.0, 3.0, 1.0] + [1.0] * 5
    t('its picture 1 waits for frames 0 to 3, 12 M clocks in two periods of a 60th', need_mhz(ops, [x * 1e6 for x in c], 60, 0), 360)
    t('with a head start of 2, in four', need_mhz(ops, [x * 1e6 for x in c], 60, 2), 180)
    t('and frame 3 sets it', setter(ops, [x * 1e6 for x in c], 60, 2), 3)
    r = [{'T_tile_busy': '10', 'P_late': '3', 'B_IDLE': '20', 'B_WR': '1'}, {'T_tile_busy': '5', 'P_late': '0', 'B_IDLE': '9', 'B_WR': '0'}]
    t('clocks of a counter row', frame_clocks(r)[0], 7)
    t('without P_late', frame_clocks([{'T_tile_busy': '10', 'B_IDLE': '20'}])[0], 10)
    t('without T_tile_busy', frame_clocks([{'B_IDLE': '20', 'B_WR': '1'}])[0], 21)
    t('a whole picture: loads and picture, less the late bytes', frame_clocks([dict(r[0], C_sum='19', C_picture='15')])[0], 16)
    t('one frame without it: the clip by its tile clocks', frame_clocks([dict(r[0], C_sum='19'), r[1]])[0], 7)
    if not bad:
        print('OK: {head_start: 22 cases}')
    return bad


def main():
    if '--selftest' in sys.argv:
        sys.exit(1 if selftest() else 0)
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('perf'); ap.add_argument('streams', nargs='+'); ap.add_argument('--table')
    ap.add_argument('--mhz', type=float, default=330); ap.add_argument('--pool', type=int)
    ap.add_argument('--cap', type=float, default=40)
    ap.add_argument('--all', action='store_true'); ap.add_argument('--csv')
    a = ap.parse_args()
    shares, clocks = (0, 1, 2), (0, 2, 4, 8)
    ivf, left, rows, full = {}, [], [], 0
    for s in a.streams:
        for f in ([s] if s.endswith('.ivf') else glob.glob(s + '/*.ivf')):
            ivf.setdefault(os.path.basename(f)[:-4], f)
    exact = None
    if a.table:
        exact = set()
        for line in open(a.table):
            m = re.search(r'^(\S+) .*identical (\d+) other 0 of \d+ coded frames, (\d+) shown', line)
            if m and m.group(2) == m.group(3):
                exact.add(m.group(1))
            elif line.strip() and not line.startswith(('#', 'CTC')):
                left.append('not bit-exact: ' + line.split()[0])
    for f in sorted(glob.glob(a.perf + '/recon_*.csv')):
        n = os.path.basename(f)[6:-4]
        if exact is not None and n not in exact:
            continue
        r = list(csv.DictReader(open(f)))
        if n not in ivf or not r:
            left.append(f"{n} ({'no stream' if r else 'no counters'})"); continue
        ops, coded, shown, fps, size = stream(ivf[n])
        if len(r) != coded:
            left.append(f'{n} ({len(r)} counted frames, {coded} in the stream)'); continue
        c = frame_clocks(r); full += whole(r)
        v = [need_mhz(ops, c, fps, k, a.pool) / a.mhz for k in shares]
        q = [need_mhz(ops, c, fps, k, a.pool) for k in clocks]
        lp = need_mhz(*twice(ops, c), fps, 2, a.pool) / a.mhz
        rows.append((n, fps, size * 8 * fps / shown / 1e6, coded, shown, sum(c) / len(c) / 1e6, max(c) / 1e6, v, lp, q))
    k4 = clocks.index(4)
    rows.sort(key=lambda x: -x[9][k4])
    print(f'share of the time needed at {a.mhz:g} MHz by head start k (over 1.00: pictures late), and the MHz at which none is late (tools/head_start.py)')
    print(f'{"stream":30} {"fps":>5} Mbit/s coded shown mean M worst M ' + ' '.join(f'{"k=" + str(k):>5}' for k in shares) + '  loop | MHz ' + ' '.join(f'{"k=" + str(k):>4}' for k in clocks))
    for i, x in enumerate(rows):
        if a.all or i == 0 or x[7][1] > .8:
            print(f'{x[0]:30} {x[1]:5.4g} {x[2]:6.1f} {x[3]:5} {x[4]:5} {x[5]:6.2f} {x[6]:7.2f} ' + ' '.join(f'{u:5.2f}' for u in x[7]) + f' {x[8]:5.2f} |     ' +
                  ' '.join(f'{u:4.0f}' for u in x[9]) + (f'  >{a.cap:g}' if x[2] > a.cap else ''))
    for what, sel in ((f'inside {a.cap:g} Mbit/s', [x for x in rows if x[2] <= a.cap]), ('over all', rows)):
        if sel:
            for j, k in enumerate(shares):
                w = max(sel, key=lambda x: x[7][j])
                print(f'{what}, head start {k}: {sum(x[7][j] > 1 for x in sel)} of {len(sel)} clips late at {a.mhz:g} MHz; worst {w[7][j]:.2f} {w[0]} ({w[2]:.1f} Mbit/s, {w[1]:.4g} fps)')
            print(f'worst at k=4 {what}: {sel[0][9][k4]:.0f} MHz {sel[0][0]} ({sel[0][2]:.1f} Mbit/s)')
    if rows:
        print(f'counted: {full} of {len(rows)} clips by whole pictures (loads, and START to the last write answered)' +
              (f'; {len(rows) - full} by tile clocks only, which read low' if full < len(rows) else ''))
    if left:
        print(f'not counted: {len(left)}: ' + ', '.join(left[:6]))
    if a.csv:
        with open(a.csv, 'w') as o:
            o.write('stream,fps,mbit_s,coded,shown,mean_mclk,worst_mclk,' + ','.join(f'share_k{k}' for k in shares) + ',share_loop_k2,' + ','.join(f'mhz_k{k}' for k in clocks) + '\n')
            for x in rows:
                o.write(','.join(map(str, [x[0], round(x[1], 3), round(x[2], 2), *x[3:5], round(x[5], 3), round(x[6], 3), *(round(u, 4) for u in x[7]), round(x[8], 4), *(round(u, 1) for u in x[9])])) + '\n')


if __name__ == '__main__':
    main()
