#!/usr/bin/env python3
"""gate_powerup.py [--clocks 160] [--seeds 1,2,3,4,5,6]: does a reset reach every register behind the gate on the decoder's clock, asleep or not?  (K60-289, docs/chip-idle.md)

(TS_NOCHECK: the RTL's own checks fire at time 0, on random registers before any clock.) The resets are synchronous, so the gated clock must run while rst is up, whatever the gate's own registers hold at power-up. One build of dec_host with every
register random at the start (TS_XINIT) and the full trace; tb/test_dec_host_gateup.py holds aresetn low, lets the decoder idle, and holds it low again.
  1  same seed, gate asleep at time 0 against gate held open: every traced signal of dec_top equal just before every clock edge of the first reset?
  2  the same in the second reset, which finds the decoder asleep: from which clock on are they all equal?
  3  different seeds: a signal is "taken" by the reset once it is the same whatever it was before. After how many clocks does no further one become so?
     What still differs then has no reset. Names of one bit or few, valid and busy flags among them, are listed: those are worth a look."""
import argparse, os, re, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
a = argparse.ArgumentParser(); a.add_argument("--clocks", type=int, default=160); a.add_argument("--seeds", default="1,2,3,4,5,6"); a.add_argument("--fault", default="", help="+gate_drop=7: the gate does not see the reset; must end with an error"); a.add_argument("--out", default="build/gate_powerup")
a = a.parse_args(); R = a.clocks; IDLE = 40
out = (ROOT / a.out); out.mkdir(parents=True, exist_ok=True)
CFG = dict(REG_COPIES="1", TE="2", TPE="2", SB128="1", HW8="2", RCH2="1", REF_RING="8", PK10="1", FBX="9", FBY="9", ITX_LANES="2", ITX_UNROLL="1", FRAME_URAM="1", FRAME_WIN="5", FRAME_WIN2="3",
           TS_BUILD_TAG="gateup", WAVES="1", WAVE_FMT="vcd", TS_NOCHECK="1", UP_RST=str(R), UP_IDLE=str(IDLE))


def run(name, seed, asleep, plus):
    d = out / name
    env = {**os.environ, **CFG, "TS_XINIT": str(seed), "GATE_ASLEEP": str(asleep), "TS_PLUSARGS": plus, "TS_TEST_DIR": str(d)}
    if name != "build":
        env["TS_RUN_ONLY"] = "1"
    else:
        env["TS_BUILD_ONLY"] = "1"
    r = subprocess.run([sys.executable, "tb/runner.py", "dec_host", "test_dec_host_gateup"], cwd=ROOT, env=env, capture_output=True, text=True)
    (out / f"{name}.log").write_text(r.stdout + r.stderr)
    if r.returncode:
        sys.exit(f"gate_powerup: {name} ended with {r.returncode}, see {out / name}.log\n{(r.stdout + r.stderr)[-1500:]}")
    if name != "build":
        print(f"{name}: " + re.search(r"asleep before.*", r.stdout)[0])
        return next(d.rglob("*.vcd"))


def trace(vcd):
    """[{signal of u_dec: value}] just before each rising edge of the free clock (10 k + 7 ns)."""
    name, scope, vals, snaps = {}, [], {}, []
    unit = 1
    with open(vcd, errors="replace") as f:
        for ln in f:
            w = ln.split(); ln = ln.lstrip()
            if ln.startswith("$scope"):
                scope.append(w[2])
            elif ln.startswith("$upscope"):
                scope.pop()
            elif ln.startswith("$var"):
                if "u_dec" in scope:
                    name.setdefault(w[3], ".".join(scope[scope.index("u_dec"):] + ["".join(w[4:-1])]))
            elif ln.startswith("$timescale"):
                unit = {"ps": 1000, "ns": 1}[re.search(r"[pn]s", ln)[0]]
            elif ln.startswith("$enddefinitions"):
                break
        nxt = 7 * unit
        for ln in f:
            c = ln[0]
            if c == "#":
                while int(ln[1:]) >= nxt:
                    snaps.append(dict(vals)); nxt += 10 * unit
            elif c in "01xz":
                k = ln[1:].strip()
                if k in name: vals[k] = c
            elif c == "b":
                v, k = ln[1:].split()
                if k in name: vals[k] = v
    return name, snaps


def differ(x, y, k):
    return {n for n, v in x[1][k].items() if y[1][k].get(n) != v}


run("build", 1, 0, "")
seeds = [int(s) for s in a.seeds.split(",")]
opened = trace(run("open", seeds[0], 0, "+gate_open"))
asleep = [trace(run(f"asleep{s}", s, 1, f"{a.fault} +gate_hold=4")) for s in seeds]
nm = opened[0]
print(f"{len(nm)} traced signals of dec_top")
if len(nm) < 10000 or len(opened[1]) < 2 * R + IDLE - 1:
    sys.exit("%Error: the trace does not hold the decoder")
# the gated clock itself is a signal of the trace: just before an edge it is low in both
bad = [k for k in range(R + 1) if differ(opened, asleep[0], k)]
print(f"1  power-up, gate asleep against open, {R} clocks of reset: " + (f"DIFFERENT before clock {bad[0]}: {[nm[n] for n in sorted(differ(opened, asleep[0], bad[0]))[:5]]}" if bad else "every signal equal before every edge"))
# when is a signal of the first reset the same for every start, for good?  settle[n]: the first edge from which on it is, None: never
settle = {}
prev = [set() for _ in range(R + 1)]
for k in range(R + 1):
    for i in range(1, len(asleep)): prev[k] |= differ(asleep[0], asleep[i], k)
last = {}
for k in range(R + 1):
    for n in prev[k]: last[n] = k
QUIET = 24                                                   # a signal must have been the same for so many edges before it counts as taken
end = {n for n, k in last.items() if k > R - QUIET}
hist = {}
for n in nm:
    if n not in end: hist.setdefault(last.get(n, -1) + 1, []).append(n)
taken = set(nm) - end
b2 = R + IDLE
d2 = [len(differ(opened, asleep[0], b2 + k) & taken) for k in range(R)]
last2 = max((k for k, d in enumerate(d2) if d), default=-1) + 1
print(f"2  reset of a sleeping decoder, the {len(taken)} signals that a reset sets: different from the open one before edge 0, 1, ..: {d2[:12]}; all equal after {last2} clocks")
last3 = max(hist)
print(f"3  random starts ({len(seeds)} seeds): signals by the clocks of reset after which they no longer depend on the start: " + ", ".join(f"{k}: {len(hist[k])}" for k in sorted(hist)))
for k in sorted(hist)[-4:]:
    print(f"   after {k}: " + ", ".join(sorted(nm[n] for n in hist[k])[:6]))
(out / "no_reset.txt").write_text("\n".join(sorted(nm[n] for n in end)) + "\n")
flag = [nm[n] for n in end if re.search(r"(_v|valid|busy|pend|act|act_q|run|full|start|done|_we|req)(_[qr]\d?)?$", nm[n])]
print(f"   without a reset: {len(end)} (no_reset.txt), flags by name among them {len(flag)}: {sorted(flag)[:60]}")
ok = not bad and last2 < R and last3 < R
print("OK: " + str({"powerup_clocks": last3, "asleep_clocks": last2}) if ok else "%Error: the reset does not reach the decoder as it should"); sys.exit(not ok)
