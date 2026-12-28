#!/usr/bin/env python3
"""lr_poweron.py: tb/test_lr_poweron.py for a fixed list of starts, each its own simulation from one build (K60-32).
Without TS_XINIT Verilator starts every register at 0, which a chip does not. Built without the RTL's simulation checks (TS_NOCHECK): they
see the random inputs of time 0. The samples, the lines and the clocks decide. LR_POWERON=n: the first n starts (default 40)."""
import os, re, subprocess, sys
N = int(os.environ.get("LR_POWERON", "40")); STARTS = range(1, N + 1)
run = lambda **e: subprocess.run([sys.executable, "tb/runner.py", "lr_stream", "test_lr_poweron"], env=dict(os.environ, TS_NOCHECK="1", **e), capture_output=True, text=True)
b = run(TS_BUILD_ONLY="1", TS_XINIT="1")
if b.returncode:
    print((b.stdout + b.stderr)[-3000:]); sys.exit("lr_poweron: the build failed")
bad = []; sgr = 0
for s in STARTS:
    r = run(TS_RUN_ONLY="1", TS_XINIT=str(s)); t = r.stdout + r.stderr
    m = re.search(rf"START {s}: .*units_s (\d+)", t)
    if r.returncode or not m:
        w = re.search(r"%Fatal: .*|AssertionError: .*|%Error.*", t); bad.append(s); print(f"start {s}: {w[0][:220] if w else t[-600:]}", flush=True)
    else:
        sgr += int(m[1]) > 0; print(m[0], flush=True)
if bad:
    sys.exit(f"AssertionError: {len(bad)} of {N} starts wrong: {bad}")
print(f"OK: {{'starts': {N}, 'starts_sgr': {sgr}}}")
