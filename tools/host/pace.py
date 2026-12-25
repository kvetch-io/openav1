#!/usr/bin/env python3
"""pace.py <recon.csv> [<recon.csv> ...] [--frames]

Which side sets the pace of each frame, and what late tile bytes cost, from the card's pace counters (decode.py
--perf-tiles P --perf-recon R on an image that has them; docs/pace-counters.md). Of every frame's tile clocks
(T_tile_busy):
  late     lost because an engine had no bytes: the host computer's doing. `clean` = tile clocks - late is the figure to
           compare between runs and images, and to size the chip with.
  engines  the busiest engine's own clocks, summed over the tile rows: with everything behind the engines free of cost the
           frame would take these. Pace = the engines' when they are 95 % of `clean` or more.
  behind   clean - engines: AT MOST this can be saved by anything behind the engines (prediction, transforms, filters,
           flush, reference memory) together.
  starved  W_nothing_offered inside the tile rows less late: AT MOST about this can be saved by faster engines. An upper
           figure: the blocks taken before are still in work in many of these clocks.
--frames prints a line a frame; without it a line a file. A file without the counters is refused by name."""
import argparse
import csv
import sys

SHARE = 0.95


def split(tag, r):
    g = lambda k: int(r[k])
    tile, late, eng = g("T_tile_busy"), g("P_late"), g("P_engines")
    clk = sum(int(v) for k, v in r.items() if k.startswith("B_"))
    clean = tile - late
    return dict(tag=tag, clk=clk, tile=tile, late=late, clean=clean, engines=eng, behind=clean - eng,
                starved=max(0, g("W_nothing_offered") - (clk - tile) - late), paced=eng >= SHARE * clean)


def summary(fr):
    t = {k: sum(f[k] for f in fr) for k in ("tile", "late", "clean", "engines", "behind", "starved")}
    n = len(fr); c = t["clean"] or 1
    worst = max(fr, key=lambda f: f["late"])
    ep = [f for f in fr if f["paced"]]
    return (f"pace, {n} frames, {t['tile']:,} tile clocks: late bytes {t['late']:,} ({100 * t['late'] / (t['tile'] or 1):.2f} %, most {worst['late']:,} in {worst['tag']}); "
            f"without them {t['clean']:,}, of which the engines' own {t['engines']:,} ({100 * t['engines'] / c:.1f} %); at most {t['behind']:,} ({100 * t['behind'] / c:.2f} %) to save behind the engines, "
            f"about {t['starved']:,} ({100 * t['starved'] / c:.1f} %) at most with faster engines; engines set the pace of {len(ep)} frames, {100 * sum(f['clean'] for f in ep) / c:.1f} % of the clocks")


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
            print(f"{'tile clocks':>12} {'late':>10} {'clean':>12} {'engines':>12} {'behind':>10} {'%':>5} {'starved':>10} {'%':>5}  pace")
            for f in fr:
                c = f["clean"] or 1
                print(f"{f['tile']:12,} {f['late']:10,} {f['clean']:12,} {f['engines']:12,} {f['behind']:10,} {100 * f['behind'] / c:5.1f} {f['starved']:10,} {100 * f['starved'] / c:5.1f}  "
                      f"{'engines' if f['paced'] else 'behind'}  {f['tag']}")
        print(f"{p}: {summary(fr)}")


if __name__ == "__main__":
    main()
