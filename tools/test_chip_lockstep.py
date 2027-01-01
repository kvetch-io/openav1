#!/usr/bin/env python3
"""The verdicts and exit statuses of chip_lockstep.py and chip_collide.py: 1 only for a difference that was seen, 2 when nothing was judged."""
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import chip_lockstep as cl     # noqa: E402

END = "LOCKSTEP: 5000 clocks, %d with differences -> %s\n"
CASES = [("equal", END % (0, "PASS"), 0, True), ("differs, given up: the bench fails too", "LOCKSTEP: clock 9: x is 1 in the netlist, 0 in the RTL\n" + END % (200, "FAIL"), 1, False),
         ("differs, bench content", END % (3, "FAIL"), 0, False), ("differs, then stopped", "LOCKSTEP: clock 9: x is 1 in the netlist, 0 in the RTL\n", 1, False),
         ("equal so far, bench failed", END % (0, "PASS"), 1, None), ("no build", "%Error: x\n", 1, None), ("too short", "LOCKSTEP: 10 clocks, 0 with differences -> FAIL\n", 0, None), ("empty", "", 0, None)]
n = 0
for name, text, rc, want in CASES:
    got = cl.judge(text, rc); assert got is want, f"{name}: {got}, not {want}"; n += 1
for x, want in (((True, True), True), ((True, None), None), ((None, False), False), ((True, False), False)):
    assert cl.both(*x) is want, x; n += 1
with tempfile.TemporaryDirectory() as d:
    for tool, more in (("chip_lockstep.py", []), ("chip_collide.py", [d + "/w"])):        # a run directory without a netlist
        os.makedirs(d + "/chip", exist_ok=True)
        rc = subprocess.run([sys.executable, f"{HERE}/{tool}", d + "/chip", *more], capture_output=True).returncode; assert rc == 2, f"{tool}: rc {rc}"; n += 1
    names, raw = d + "/ports_names.tsv", d + "/raw"
    open(names, "w").write("m\tdec_host.u.a\toutput\t1\nm\tdec_host.u.b\toutput\t1\n"); open(d + "/ports_left.txt", "w").write("0 ports\n")
    for text, want in (("same\t0\t2000\nend\t1\t2000\n", True), ("1\t7\t1\t-1\t0\nsame\t0\t2000\nend\t1\t2000\n", False), ("1\t7\t1\t9\t1\n", False), ("", None), ("end\t0\t0\n", None)):
        open(raw, "w").write(text); lines, got = cl.port_report(d, raw, "out.tsv"); assert got is want, (text, got, lines); n += 1
print(f"OK: {{lockstep_verdicts: {n} cases}}")
