#!/usr/bin/env python3
"""dq_clip.py <build dir>: px_pkg::dq_clip, a dequantised coefficient clipped for the transform, is the absolute value shifted, negated back and compared with both limits (K60-317).
For every product of 38 bits, the four shifts (the decoder uses 0 to 2) and both bit depths, in one step of SAT: nothing has a state.
Controls that must fail: no step towards 0, the step without the lowest bit, the lower limit of 8 bits for 10, a product whose lower 24 bits are 0."""
import shutil, subprocess, sys
from pathlib import Path
Y = Path(shutil.which("sby")).resolve().parent / "yosys"     # the tool suite's, which has the slang plugin: the system's, first in the nightly's path, has none
R = Path(__file__).resolve().parents[2]; B = Path(sys.argv[1]).resolve(); B.mkdir(parents=True, exist_ok=True)
ok = True
(B / "pair.sv").write_text("""module dq_clip_was import px_pkg::*; (input logic signed [37:0] x, input logic [1:0] sh, input logic ten, output logic [RESW-1:0] o);
    logic [23:0] mag, low; logic signed [20:0] lim; logic signed [24:0] v;
    always_comb begin
        mag = (x < 0) ? 24'(-x) : 24'(x);
        low = mag >> sh;
        lim = 21'sd1 <<< (ten ? 17 : 15);
        v = (x < 0) ? -$signed({1'b0, low}) : $signed({1'b0, low});
        if (v < -25'(lim)) o = RESW'(-25'(lim));
        else if (v > 25'(lim) - 25'sd1) o = RESW'(25'(lim) - 25'sd1);
        else o = RESW'(v);
    end
endmodule
module dq_clip_is import px_pkg::*; (input logic signed [37:0] x, input logic [1:0] sh, input logic ten, output logic [RESW-1:0] o);
    assign o = dq_clip(x, sh, ten);
endmodule
""")
src = (R / "rtl/px_pkg.sv").read_text()
def prove(name, a=None, b=None):
    s = src
    if a: assert s.count(a) == 1, (s.count(a), a); s = s.replace(a, b)
    (B / f"{name}.sv").write_text(s)
    (B / f"{name}.ys").write_text(f"plugin -i slang\nread_slang --single-unit -D SYNTHESIS {name}.sv pair.sv --top dq_clip_was --top dq_clip_is\nproc\nopt\n"
                                  "miter -equiv -flatten -make_assert dq_clip_was dq_clip_is m\nhierarchy -top m\nsat -prove-asserts -verify m\n")
    p = subprocess.run([str(Y), f"{name}.ys"], cwd=B, capture_output=True, text=True); out = p.stdout + p.stderr; (B / f"{name}.log").write_text(out)
    return "PROVED" if p.returncode == 0 and "no model found: SUCCESS!" in out else "FAILS" if "model found: FAIL!" in out else f"NO VERDICT rc={p.returncode}"
def check(what, got, want):
    global ok; ok &= got == want; print(f"{'ok  ' if got == want else 'FAIL'} {what}: {got}", flush=True)
check("dq_clip is the absolute value, its shift and the two comparisons", prove("real"), "PROVED")
check("control, no step towards 0", prove("c_step", "lo = s[17:0] + 18'(up);", "lo = s[17:0];"), "FAILS")
check("control, the lowest bit not looked at", prove("c_bit", "(sh != 2'd0 && x[0]) || ", ""), "FAILS")
check("control, 8 bits not told apart below", prove("c_ten", "(ten || (&s[16:15]))", "1'b1"), "FAILS")
check("control, lower 24 bits of 0", prove("c_zero", "if (neg && x[23:0] == 24'd0) dq_clip = '0;\n        else if", "if"), "FAILS")
print("OK: {dq_clip: proved}" if ok else "dq_clip: FAILED"); sys.exit(0 if ok else 1)
