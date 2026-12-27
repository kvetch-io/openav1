#!/usr/bin/env python3
"""lr_queue.py <build dir>: the loop-restoration record queues of tile_engines (g_lrn) cannot overflow, for every stream.

1. gap:   lr_syntax (the whole module, its inputs free) never gives two records less than GAP = 4 clocks apart. An engine
          has one lr_syntax, also with TPE = 2.
2. bound: the merge, cut out of rtl/tile_engines.sv as it stands, with records at any times that keep the gap: no queue
          ever holds more than BOUND records (sby, abc pdr: unbounded in time), and BOUND - 1 is refuted.
3. stress: the same text in simulation, every engine at the shortest gap at once and at random: every record comes out once,
          in its engine's order. Control: without the gap the design's own overflow $fatal must stop it.
Unit sizes, superblock size, planes and superres change how many records come, not how fast: they do not enter."""
import re, subprocess, sys
from pathlib import Path
R = Path(__file__).resolve().parents[2]; B = Path(sys.argv[1]).resolve(); B.mkdir(parents=True, exist_ok=True)
GAP, BOUND, ok = 4, {2: 1, 4: 1}, True
src = (R / "rtl/tile_engines.sv").read_text()
m = re.search(r"    end else begin : g_lrn\n(.*?)\n    end\nendmodule", src, re.S); assert m, "g_lrn not found in tile_engines.sv"
PORTS = "input logic clk, input logic rst, input logic [TE-1:0] e_lr_done, input lr_rec_t e_lr_rec [TE], output logic lr_done, output lr_rec_t lr_rec"
(B / "lr_merge.sv").write_text("typedef logic [REC-1:0] lr_rec_t;\n".replace("REC", "20") +
    f"module lr_merge #(parameter int TE = 4, parameter int EW = $clog2(TE)) ({PORTS});\n{m.group(1)}\nendmodule\n")
(B / "gap.sv").write_text(f"""module gap import syn_pkg::*; import cdf_map_pkg::*; (input logic clk, input logic rst, input hdr_t hdr, input logic tile_start, tile_swap, start, sb128, sq_done,
    input logic [MIW-1:0] r, c, input logic [3:0] sq_sym);
    logic lr_done; logic [2:0] age = 3'd7;
    lr_syntax #(.TPE(2)) u (.clk, .rst, .hdr, .tile_start, .tile_swap, .start, .r, .c, .sb128, .busy(), .done(), .lr_done, .lr_rec(), .sq_go(), .sq_addr(), .sq_n(), .sq_kind(), .sq_done, .sq_sym);
    logic init = 1'b1;
    always_ff @(posedge clk) begin
        init <= 1'b0; if (init) assume (rst);
        age <= (rst || init) ? 3'd7 : lr_done ? 3'd1 : (age == 3'd7) ? age : age + 3'd1;
        if (!init && !rst && lr_done) begin assert (age >= 3'd{GAP}); cover (age == 3'd{GAP}); end
    end
endmodule
""")
(B / "bound.sv").write_text(f"""module bound #(parameter int TE = 4, parameter int BOUND = 2) (input logic clk, input logic rst, input logic [TE-1:0] d);
    lr_rec_t rec [TE]; for (genvar e = 0; e < TE; e++) assign rec[e] = '0;
    lr_merge #(.TE(TE)) u (.clk, .rst, .e_lr_done(d), .e_lr_rec(rec), .lr_done(), .lr_rec());
    logic init = 1'b1; logic [2:0] age [TE]; logic [3:0] fill [TE];
    always_comb for (int e = 0; e < TE; e++) fill[e] = u.lq_w[e] - u.lq_r[e];
    always_ff @(posedge clk) begin
        init <= 1'b0; if (init) assume (rst);
        for (int e = 0; e < TE; e++) begin
            age[e] <= (rst || init) ? 3'd{GAP} : d[e] ? 3'd1 : (age[e] == 3'd{GAP}) ? age[e] : age[e] + 3'd1;
            if (!init && d[e]) assume (age[e] == 3'd{GAP});
            if (!init && !rst) begin assert (fill[e] <= 4'(BOUND)); end
        end
    end
endmodule
""")
(B / "stress.sv").write_text(f"""module stress;
    parameter int TE = 4; parameter int GAP = {GAP}; parameter int N = 200000;
    logic clk = 0, rst = 1; always #1 clk = ~clk;
    logic [TE-1:0] d; lr_rec_t rec [TE]; logic o_v; lr_rec_t o;
    lr_merge #(.TE(TE)) u (.clk, .rst, .e_lr_done(d), .e_lr_rec(rec), .lr_done(o_v), .lr_rec(o));
    int age [TE], sent [TE], got [TE], total = 0, out = 0, mode = 0;
    always @(negedge clk) if (!rst) begin
        if (o_v) begin
            automatic int e = int'(o[19:18]);
            if (int'(o[17:0]) != (got[e] & 'h3ffff)) $fatal(1, "stress: engine %0d record %0d came out as %0d", e, got[e], o[17:0]);
            got[e]++; out++;
        end
        mode = (total / 4000) % 3;                             // 0: all together at the shortest gap, 1: random phases near it, 2: sparse
        for (int e = 0; e < TE; e++) begin
            age[e]++; d[e] = (total < N) && (age[e] >= GAP) && (mode == 0 || $urandom_range(mode == 1 ? 3 : 15) == 0);
            if (d[e]) begin rec[e] = {{2'(e), 18'(sent[e])}}; sent[e]++; total++; age[e] = 0; end
        end
        if (total >= N && out == total) begin $display("STRESS PASS: %0d engines, gap %0d, %0d records in and out", TE, GAP, out); $finish; end
    end
    initial begin d = '0; for (int e = 0; e < TE; e++) begin age[e] = 9; sent[e] = 0; got[e] = 0; end repeat (4) @(posedge clk); @(negedge clk) rst = 0; #4000000 $fatal(1, "stress: records missing"); end
endmodule
""")
def run(name, cmd):
    p = subprocess.run(cmd, cwd=B, capture_output=True, text=True); (B / f"{name}.log").write_text(p.stdout + p.stderr); return p.returncode, p.stdout + p.stderr
def sby(name, top, files, mode, engine, depth, chp=""):
    (B / f"{name}.sby").write_text(f"[options]\nmode {mode}\n" + (f"depth {depth}\n" if depth else "aigsmt none\n") + f"[engines]\n{engine}\n[script]\nplugin -i slang\nread_slang --single-unit -D SYNTHESIS --top {top} {chp} {' '.join(f.name for f in files)}\nprep -top {top}\n[files]\n" + "\n".join(map(str, files)) + "\n")
    rc, out = run(name, ["sby", "-f", f"{name}.sby"]); v = re.findall(r"DONE \((\w+)", out); return v[-1] if v else f"NO VERDICT rc={rc}"
def check(what, got, want):
    global ok; ok &= got == want; print(f"{'ok  ' if got == want else 'FAIL'} {what}: {got}", flush=True)
g = [R / "rtl" / f for f in ("px_pkg.sv", "cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "syn_pkg.sv", "lr_syntax.sv")] + [B / "gap.sv"]
check(f"lr_syntax: records at least {GAP} clocks apart (k-induction)", sby("gap_prove", "gap", g, "prove", "smtbmc bitwuzla", 8), "PASS")
check(f"lr_syntax: {GAP} clocks apart happens (cover)", sby("gap_cover", "gap", g, "cover", "smtbmc bitwuzla", 24), "PASS")
q = [B / "lr_merge.sv", B / "bound.sv"]
for te, b in BOUND.items():
    a = f"-G TE={te} -G BOUND={b}"
    check(f"merge, {te} engines: never more than {b} of 8 waiting (pdr)", sby(f"bound{te}_prove", "bound", q, "prove", "abc pdr", 0, a), "PASS")
    # the bound is reached, and the proof above is not empty: one record less must be refuted
    check(f"merge, {te} engines: never more than {b - 1} is refuted", sby(f"bound{te}_tight", "bound", q, "prove", "abc pdr", 0, f"-G TE={te} -G BOUND={b - 1}"), "FAIL")
for te, gap, want in ((4, GAP, "STRESS PASS"), (2, GAP, "STRESS PASS"), (4, 1, "record queue holds")):
    n = f"stress{te}g{gap}"
    rc, out = run(n + "_build", ["verilator", "--binary", "--timing", "--assert", "-Wno-fatal", "-Wno-lint", "--top-module", "stress", f"-GTE={te}", f"-GGAP={gap}", "--Mdir", n, "lr_merge.sv", "stress.sv"])
    rc, out = run(n, [str(B / n / "Vstress")]) if rc == 0 else (rc, "build failed")
    print("     " + " | ".join(l.strip() for l in out.splitlines() if "[lrq]" in l or "STRESS" in l or "Fatal" in l or "failed" in l)[:420])
    check(f"stress, {te} engines, gap {gap}" + (" (control: must overflow)" if gap == 1 else ""), want if want in out else "not seen", want)
print("OK: {lr_queue: proved}" if ok else "lr_queue: FAILED"); sys.exit(0 if ok else 1)
