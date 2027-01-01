#!/usr/bin/env python3
"""add_clip.py <build dir>: px_pkg::add_clip, prediction + residual clipped to the sample, is the sum of RESW + 1 bits compared with 0 and with the largest sample (K60-317).
For every prediction, every residual of RESW bits and both bit depths, in one step of SAT: nothing has a state. Two things are taken for granted, and recon_top checks
them in simulation: the largest sample is 255 or 1023, and RESW is the residual's width there. In 8 bits the prediction is any PW bits, more than can come.
Controls that must fail: the carry left out of "below 0", the carry left out of "above", the 8-bit test left out."""
import shutil, subprocess, sys
from pathlib import Path
Y = Path(shutil.which("sby")).resolve().parent / "yosys"     # the tool suite's, which has the slang plugin: the system's, first in the nightly's path, has none
R = Path(__file__).resolve().parents[2]; B = Path(sys.argv[1]).resolve(); B.mkdir(parents=True, exist_ok=True)
ok = True
(B / "pair.sv").write_text("""module add_clip_was import px_pkg::*; (input logic [PW-1:0] p, input logic [RESW-1:0] r, input logic ten, output logic [PW-1:0] o);
    logic signed [RESW:0] sum; logic [PW-1:0] pix_max;
    assign pix_max = ten ? PW'(1023) : PW'(255);
    assign sum = $signed({1'b0, (RESW - PW)'(0), p}) + $signed({r[RESW-1], r});
    assign o = (sum < 0) ? PW'(0) : (sum > $signed({1'b0, (RESW - PW)'(0), pix_max})) ? pix_max : PW'(sum);
endmodule
module add_clip_is import px_pkg::*; (input logic [PW-1:0] p, input logic [RESW-1:0] r, input logic ten, output logic [PW-1:0] o);
    assign o = add_clip(p, r, ten);
endmodule
""")
src = (R / "rtl/px_pkg.sv").read_text()
def prove(name, a=None, b=None):
    s = src
    if a: assert s.count(a) == 1, (s.count(a), a); s = s.replace(a, b)
    (B / f"{name}.sv").write_text(s)
    (B / f"{name}.ys").write_text(f"plugin -i slang\nread_slang --single-unit -D SYNTHESIS {name}.sv pair.sv --top add_clip_was --top add_clip_is\nproc\nopt\n"
                                  "miter -equiv -flatten -make_assert add_clip_was add_clip_is m\nhierarchy -top m\nsat -prove-asserts -verify m\n")
    p = subprocess.run([str(Y), f"{name}.ys"], cwd=B, capture_output=True, text=True); out = p.stdout + p.stderr; (B / f"{name}.log").write_text(out)
    return "PROVED" if p.returncode == 0 and "no model found: SUCCESS!" in out else "FAILS" if "model found: FAIL!" in out else f"NO VERDICT rc={p.returncode}"
def check(what, got, want):
    global ok; ok &= got == want; print(f"{'ok  ' if got == want else 'FAIL'} {what}: {got}", flush=True)
check("add_clip is the sum and its two comparisons", prove("real"), "PROVED")
check("control, no carry in below 0", prove("c_under", "!((&r[RESW-1:PW]) && lo[PW])", "!(&r[RESW-1:PW])"), "FAILS")
check("control, no carry in above", prove("c_over", "((|r[RESW-1:PW]) || lo[PW])", "(|r[RESW-1:PW])"), "FAILS")
check("control, 8 bits not told apart", prove("c_ten", "(!ten && !under && lo[PW-1:PW-2] != 2'd0)", "1'b0"), "FAILS")
print("OK: {add_clip: proved}" if ok else "add_clip: FAILED"); sys.exit(0 if ok else 1)
