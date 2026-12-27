#!/usr/bin/env python3
"""How fast the arithmetic decoder takes tile bytes, and what buffer a lane needs before a memory of a given latency
(K60-121, docs/tile-bytes.md). Reads byte traces of tb/byte_probe.sv (BYTE_PROBE=1).

  tile_bytes.py rate <trace> ...            the most bytes taken in any window of 16 .. 65536 clocks
  tile_bytes.py rtl <trace> ... [--lat ..] [--buf ..] [--word 8,4]     the same as rtl/tile_fetch.sv does it, an output register of 8 (or 4) bytes a lane
  tile_bytes.py buf <trace> ... [--lat 40,120,240,480,1000] [--buf 128,256,512,1024,2048] [--burst 64]
                                            clocks a tile gets longer, by a replay

The replay: a lane asks for its next burst as soon as the buffer has room for all of it, any number under way; the burst's last byte is
there <lat> clocks later, and its bytes are used from then on (none before). A byte that comes late moves everything after it by as
much: nothing else is there to hide it, so the clocks lost are an upper bound for the whole decoder. The first burst's wait is counted apart."""
import argparse
import sys


def tiles(path):
    """The tiles of a trace, each its bytes' clocks from the tile's start, without the clocks the bench was late. The file
    may still be growing: a last line without its end is left out."""
    out, cur, off = [], None, 0
    for ln in open(path):
        if not ln.endswith("\n"):
            break
        a = ln.split()
        if a[0] == "I":
            cur = []; out.append(cur); t0 = int(a[1]); off = 0
        else:
            off += int(a[1]); cur.append(int(a[0]) - t0 - off)
    return [t for t in out if t]


def rate(ts, w):
    best = 0
    for t in ts:
        j = 0
        for i, x in enumerate(t):
            while t[j] <= x - w:
                j += 1
            best = max(best, i - j + 1)
    return best


def replay(t, lat, buf, burst):
    """(clocks before the first byte, clocks lost after it, stops, longest stop)"""
    n, late, first, stops, longest = len(t), 0, 0, 0, 0
    slots, took = buf // burst, []                            # took[k]: when burst k's last byte left the buffer
    for k in range(0, (n + burst - 1) // burst):
        ask = 0 if k < slots else took[k - slots]
        i = k * burst
        wait = ask + lat - (t[i] + late)
        if wait > 0:
            late += wait
            if k == 0:
                first = wait
            else:
                stops += 1; longest = max(longest, wait)
        took.append(t[min(n, i + burst) - 1] + late)
    return first, late - first, stops, longest


def replay_rtl(t, lat, buf, wb, addr=0):
    """The same through rtl/tile_fetch.sv as it works, for one lane: 8-byte words, a line (to its end in memory) asked for when 8
    words are free, a word free when the last of its pieces of wb bytes is taken out, the next piece two clocks after the last
    byte of the one before. lat: from the address on the bus to its first beat, a beat a clock. (first wait, clocks lost after it)"""
    n, words, late, first = len(t), buf // 8, 0, 0
    off = addr & 7
    total = (off + n + 7) // 8
    free_at, come = [], []                                    # word k: when it left the buffer; when it was written
    asked, port, bus = 0, 0, 0
    at = -10**9                                               # when the last byte before was taken
    i = 0
    while i < n:
        w = (off + i) // 8
        while w >= len(come):                                 # ask for lines until the word is on its way
            line = min(8 - ((addr >> 3) + asked) % 8, total - asked)
            room = asked - (words - 8)                        # so many words must have left before
            ask = max(port, free_at[room - 1] + 1 if room > 0 else 0)
            port = ask + 2
            for b in range(line):
                bus = max(bus + 1, ask + lat + b); come.append(bus)
            asked += line
        have = max(come[w] + 1, at + 1)                       # read out of the buffer in this clock at the earliest
        if off + i + (wb - (off + i) % wb) >= 8 * (w + 1) or i + (wb - (off + i) % wb) >= n:
            free_at.append(have)
        ready = have + 2
        for i in range(i, min(n, i + wb - (off + i) % wb)):
            if ready > t[i] + late:
                late += ready - t[i] - late
                if i == 0:
                    first = late
            at = t[i] + late
            ready = at + 1
        i += 1
    return first, late - first


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("what", choices=("rate", "buf", "rtl"))
    ap.add_argument("trace", nargs="+")
    ap.add_argument("--lat", default="40,120,240,480,1000")
    ap.add_argument("--buf", default="128,256,512,1024,2048")
    ap.add_argument("--burst", type=int, default=64)
    ap.add_argument("--word", default="8", help="rtl: bytes a lane's output register holds; 8 is the block, 4 the variant that was measured and not taken")
    a = ap.parse_args()
    for f in a.trace:
        ts = tiles(f)
        if not ts:
            sys.exit(f"{f}: no tile in it")
        nb, nc = sum(map(len, ts)), sum(t[-1] - t[0] + 1 for t in ts)
        print(f"{f.split('/')[-1]}: {len(ts)} tiles, {nb} bytes in {nc} clocks, {nb / nc:.3f} bytes a clock")
        if a.what == "rate":
            for w in (16, 32, 64, 128, 256, 512, 1024, 4096, 16384, 65536):
                r = rate(ts, w)
                print(f"  {w:6} clocks: at most {r:6} bytes, {r / w:.3f} a clock")
            continue
        if a.what == "rtl":
            for lat in map(int, a.lat.split(",")):
                for b in map(int, a.buf.split(",")):
                    x = {wb: sum(replay_rtl(t, lat, b, wb, 5 * k)[1] for k, t in enumerate(ts)) for wb in map(int, a.word.split(","))}
                    print(f"  latency {lat:5}, {b} bytes: " + "  ".join(f"{8 * wb}-bit words {v} ({100 * v / nc:.3f} %)" for wb, v in x.items()))
            continue
        for lat in map(int, a.lat.split(",")):
            row = []
            for b in map(int, a.buf.split(",")):
                r = [replay(t, lat, b, a.burst) for t in ts]
                row.append(f"{b}: {sum(x[1] for x in r)} ({100 * sum(x[1] for x in r) / nc:.2f} %, {sum(x[2] for x in r)} stops)")
            print(f"  latency {lat:5}: " + "  ".join(row))
