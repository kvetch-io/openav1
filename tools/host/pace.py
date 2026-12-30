#!/usr/bin/env python3
"""pace.py <recon.csv> [<recon.csv> ...] [--frames]

Which side sets the pace of each frame, and what late tile bytes cost, from the card's pace counters (decode.py
--perf-tiles P --perf-recon R on an image that has them; docs/pace-counters.md). Of every frame's tile clocks
(T_tile_busy):
  late     lost because an engine had no bytes: the host computer's doing. `clean` = tile clocks - late is the figure to
           compare between runs and images, and to size the chip with.
  engines  the busiest engine's own clocks, summed over the tile rows: with everything behind the engines free of cost the
           frame would take these. Pace = the engines' when they are 95 % of `clean` or more, else shared.
  behind   clean - engines: AT MOST this can be saved by anything behind the engines (prediction, transforms, filters,
           flush, reference memory) together.
  whole    (host software since K60-302) loads + picture, less late: what a frame of the display's time is held against.
           `tail` is the part of it after the last tile. docs/pace-counters.md "Whole pictures".
What FASTER ENGINES would save has no counter: W_nothing_offered is no bound for it. In simulation ideal engines saved
770 k clocks of NocturneDance frame 5 where it read 463 k (records that come late also cost the look-ahead between
blocks), and 1.9 k of a small frame where it read 3.6 k. So a frame that is not the engines' says "shared": what is
behind them holds it up, and faster engines may still help.
--frames prints a line a frame; without it a line a file. A file without the counters is refused by name."""
import argparse
import csv
import sys

SHARE = 0.95


def split(tag, r):
    g = lambda k: int(r[k])
    tile, late, eng = g("T_tile_busy"), g("P_late"), g("P_engines")
    clean = tile - late
    f = dict(tag=tag, tile=tile, late=late, clean=clean, engines=eng, behind=clean - eng, paced=eng >= SHARE * clean)
    if r.get("C_sum"):
        f.update(load=g("C_load"), picture=g("C_picture"), tail=g("C_tail"), whole=g("C_sum") - late, slack=g("C_slack"))
    return f


def summary(fr):
    t = {k: sum(f[k] for f in fr) for k in ("tile", "late", "clean", "engines", "behind")}
    n = len(fr); c = t["clean"] or 1
    worst = max(fr, key=lambda f: f["late"])
    ep = [f for f in fr if f["paced"]]
    return (f"pace, {n} frames, {t['tile']:,} tile clocks: late bytes {t['late']:,} ({100 * t['late'] / (t['tile'] or 1):.2f} %, most {worst['late']:,} in {worst['tag']}); "
            f"without them {t['clean']:,}, of which the engines' own {t['engines']:,} ({100 * t['engines'] / c:.1f} %); at most {t['behind']:,} ({100 * t['behind'] / c:.2f} %) to save behind the engines; "
            f"engines set the pace of {len(ep)} frames, {100 * sum(f['clean'] for f in ep) / c:.1f} % of the clocks")


def pictures(fr):
    """The line on whole pictures, or None where the file has none."""
    if not all("whole" in f for f in fr):
        return None
    n = len(fr); top = max(fr, key=lambda f: f["whole"]); m = lambda k: sum(f[k] for f in fr) // n
    heavy = sorted(fr, key=lambda f: f["clean"])[-max(1, n // 10):]
    return (f"whole pictures, a frame in the mean: loads {m('load'):,} + START to the last answer {m('picture'):,} (after the last tile {m('tail'):,}, most {max(f['tail'] for f in fr):,}, "
            f"in the heaviest tenth {sum(f['tail'] for f in heavy) // len(heavy):,}); less late bytes {m('whole'):,}, most {top['whole']:,} in {top['tag']}, "
            f"{sum(f['whole'] > 5.5e6 for f in fr)} over 5.5 M; at most {max(f['slack'] for f in fr):,} of a frame's are the host's asking")


def read(path):
    rows = list(csv.DictReader(open(path)))
    if not rows or "P_engines" not in rows[0]:
        sys.exit(f"pace: {path} has no pace counters (P_ columns): an image from before them, or no frames")
    return [split(r["frame"], r) for r in rows]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("recon", nargs="+"); ap.add_argument("--frames", action="store_true")
    a = ap.parse_args()
    for p in a.recon:
        fr = read(p)
        if a.frames:
            print(f"{'tile clocks':>12} {'late':>10} {'clean':>12} {'engines':>12} {'behind':>10} {'%':>5}  pace     {'load':>9} {'tail':>9} {'whole':>12}")
            for f in fr:
                c = f["clean"] or 1
                print(f"{f['tile']:12,} {f['late']:10,} {f['clean']:12,} {f['engines']:12,} {f['behind']:10,} {100 * f['behind'] / c:5.1f}  "
                      f"{'engines' if f['paced'] else 'shared ':7}  " + (f"{f['load']:9,} {f['tail']:9,} {f['whole']:12,}" if "whole" in f else f"{'-':>9} {'-':>9} {'-':>12}") + f"  {f['tag']}")
        print(f"{p}: {summary(fr)}")
        if pictures(fr): print(f"{p}: {pictures(fr)}")


if __name__ == "__main__":
    main()
