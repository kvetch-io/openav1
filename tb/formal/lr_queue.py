#!/usr/bin/env python3
"""lr_queue.py <build dir>: the restoration units' records on their way from the tile engines to mi_store, 8 bits a clock
(rtl/lr_send.sv, rtl/lr_merge.sv; K60-277), for every stream.

1. engine: lr_syntax with lr_send, the inputs free: no record while the one before is being sent, none changes on its way.
           Cover: a record that waits; two records four clocks apart, the closest there are, without waiting.
2. merge:  1, 2 and 4 engines, records of any kind at any time the sender allows, resets at any time: no record ends while the
           one before still waits (abc pdr: unbounded in time); every byte is in its place and every record comes out as it
           went in (k-induction, from the same invariants).
3. stress: the same modules in simulation, all engines at the shortest distance at once and at random, resets in the middle of
           records: every record once, whole, in its engine's order. Controls: a sender that does not wait, and records of
           three bytes back to back from four engines, must each be stopped by the design's own check."""
import re, subprocess, sys
from pathlib import Path
R = Path(__file__).resolve().parents[2]; B = Path(sys.argv[1]).resolve(); B.mkdir(parents=True, exist_ok=True)
ok = True
P = [R / "rtl" / f for f in ("px_pkg.sv", "cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "syn_pkg.sv")]
S, M = R / "rtl/lr_send.sv", R / "rtl/lr_merge.sv"
(B / "engine.sv").write_text("""module engine import syn_pkg::*; import cdf_map_pkg::*; (input logic clk, input logic rst, input hdr_t hdr, input logic tile_start, tile_swap, start, sb128, sq_done,
    input logic [MIW-1:0] r, c, input logic [3:0] sq_sym);
    logic v, hold, lr_v; lr_rec_t rec, was; logic [7:0] lr_d; logic [2:0] age = 3'd7;
    lr_syntax #(.TPE(2)) u (.clk, .rst, .hdr, .tile_start, .tile_swap, .start, .r, .c, .sb128, .busy(), .done(), .lr_done(v), .lr_rec(rec), .hold, .sq_go(), .sq_addr(), .sq_n(), .sq_kind(), .sq_done, .sq_sym);
    lr_send s (.clk, .rst, .v, .rec, .hold, .lr_v, .lr_d);
    logic init = 1'b1, h = 1'b0, waited = 1'b0;               // 9: S_EMIT
    always_ff @(posedge clk) begin
        init <= 1'b0; if (init) assume (rst);
        h <= hold && !rst && !init; was <= rec; waited <= (u.st == 5'd9) && hold;
        age <= (rst || init) ? 3'd7 : v ? 3'd1 : (age == 3'd7) ? age : age + 3'd1;
        if (!init && !rst) begin
            if (h) begin assert (!v); assert (rec == was); end
            if (v) assert (age >= 3'd4);
            cover (waited);
            cover (v && age == 3'd4 && !waited);
        end
    end
endmodule
""")
(B / "merge.sv").write_text("""module merge import syn_pkg::*; #(parameter int TE = 4) (input logic clk, input logic rst, input logic [TE-1:0] v, input lr_rec_t rec [TE]);
    logic [TE-1:0] hold, lr_v, idle; logic [7:0] lr_d [TE]; logic lr_done; lr_rec_t lr_rec;
    for (genvar e = 0; e < TE; e++) begin : g_s
        lr_send s (.clk, .rst, .v(v[e]), .rec(rec[e]), .hold(hold[e]), .lr_v(lr_v[e]), .lr_d(lr_d[e]));
    end
    lr_merge #(.TE(TE)) u (.clk, .rst, .lr_v, .lr_d, .lr_done, .lr_rec, .idle);
    logic init = 1'b1; logic [TE-1:0] h = '0; lr_rec_t was [TE];
    for (genvar e = 0; e < TE; e++) begin : g_a               // what `engine` proves of lr_syntax
        always_ff @(posedge clk) was[e] <= rec[e];
        always_comb if (!init && !rst && h[e]) assume (rec[e] == was[e]);
    end
    always_ff @(posedge clk) begin init <= 1'b0; h <= (rst || init) ? '0 : hold; if (init) assume (rst); end
    always_comb if (!init && !rst) for (int e = 0; e < TE; e++) assume (!(h[e] && v[e]));
`ifndef DATA
    always_comb if (!init && !rst) for (int e = 0; e < TE; e++) assert (!(u.last[e] && u.have[e] && !u.turn[e]));
`else
    function automatic lr_rec_t kept(input lr_rec_t r);       // what a record of its kind carries
        kept = r; if (r.lr_type != 2'd1) kept.wiener = '0; if (r.lr_type != 2'd2) begin kept.sgr_set = '0; kept.xqd = '0; end
    endfunction
    lr_rec_t due [TE], out; logic out_v = 1'b0;
    for (genvar e = 0; e < TE; e++) begin : g_p
        always_ff @(posedge clk) begin
            if (u.last[e]) due[e] <= kept(rec[e]);
        end
        always_comb if (!init && !rst) begin
            assume (!(u.last[e] && u.have[e] && !u.turn[e]));                       // proved above
            assert (u.g_e[e].n == g_s[e].s.n - 3'(g_s[e].s.last == 3'd3 && g_s[e].s.n == 3'd3));      // both ends count alike, but for the rest
            assert (g_s[e].s.n == 3'd0 || g_s[e].s.n <= g_s[e].s.last);
            assert (g_s[e].s.n == 3'd0 || h[e] || g_s[e].s.n == g_s[e].s.last);
            for (int i = 0; i < 7; i++) if (3'(i) < u.g_e[e].n) assert (u.g_e[e].g[55 - 8 * i -: 8] == g_s[e].s.all[63 - 8 * i -: 8]);
            if (u.have[e]) begin
                assert (u.w[e][63:42] == {due[e].lr_type, due[e].plane, due[e].unit_row, due[e].unit_col});
                if (due[e].lr_type == 2'd1) assert (u.w[e][41:0] == due[e].wiener);
                if (due[e].lr_type == 2'd2) assert (u.w[e][41:22] == {due[e].sgr_set, due[e].xqd});
                assert (due[e] == kept(due[e]));
            end
        end
    end
    always_ff @(posedge clk) begin
        out_v <= !rst && !init && |u.have;
        for (int e = TE - 1; e >= 0; e--) if (u.have[e]) out <= due[e];
        if (!init && !rst) begin assert (lr_done == out_v || h == '0 && !out_v); if (out_v) assert (lr_done && lr_rec == out); end
    end
`endif
endmodule
""")
(B / "stress.sv").write_text("""module stress import syn_pkg::*; #(parameter int TE = 4, parameter int WAIT = 1, parameter int RAW = 0, parameter int N = 200000) ();
    logic clk = 0, rst = 1; always #1 clk = ~clk;
    logic [TE-1:0] v, hold, sv, lv, idle; logic [7:0] sd [TE], ld [TE]; lr_rec_t rec [TE], o; logic o_v;
    for (genvar e = 0; e < TE; e++) begin : g_s lr_send s (.clk, .rst, .v(v[e]), .rec(rec[e]), .hold(hold[e]), .lr_v(sv[e]), .lr_d(sd[e])); end
    assign lv = RAW != 0 ? {TE{!rst}} : sv;                    // RAW: bytes 0 without end, records of three bytes with nothing between
    always_comb for (int e = 0; e < TE; e++) ld[e] = RAW != 0 ? 8'd0 : sd[e];
    lr_merge #(.TE(TE)) u (.clk, .rst, .lr_v(lv), .lr_d(ld), .lr_done(o_v), .lr_rec(o), .idle);
    lr_rec_t q [TE][$]; int total = 0, out = 0, mode, cuts = 0, close = 0, held = 0, all4 = 0, age [TE]; logic [TE-1:0] h;
    always @(posedge clk) h <= rst ? '0 : hold;                // as lr_syntax sees it: `hold` of the clock before
    always @(negedge clk) begin
        if (!rst && o_v && RAW == 0) begin
            automatic int e = int'(o.unit_row[8:7]);
            if (e >= TE || q[e].size() == 0) $fatal(1, "stress: a record of engine %0d that nobody sent", e);
            if (o != q[e][0]) $fatal(1, "stress: engine %0d: %h came out, %h went in", e, o, q[e][0]);
            void'(q[e].pop_front()); out++;
        end
        mode = (total / 4000) % 4;                             // 0: all together, no filter; 1: all kinds, at once when allowed; 2: near that; 3: sparse
        if (rst) begin rst = 0; v = '0; end
        else if (total < N && $urandom_range(2999) == 0 && WAIT != 0) begin
            rst = 1; v = '0; cuts += int'(!(&idle)); for (int e = 0; e < TE; e++) begin total -= q[e].size(); q[e].delete(); age[e] = 99; end
        end else begin
            for (int e = 0; e < TE; e++) begin
                age[e]++; held += int'(h[e]);
                v[e] = (total < N) && (!h[e] || WAIT == 0) && (mode < 2 || $urandom_range(mode == 2 ? 3 : 15) == 0);
                if (v[e]) begin
                    rec[e] = '0; {rec[e].unit_row, rec[e].unit_col, rec[e].plane} = {2'(e), 7'($urandom), 9'($urandom), 2'($urandom)};
                    rec[e].lr_type = mode == 0 ? 2'd0 : 2'($urandom_range(2));
                    if (rec[e].lr_type == 2'd1) rec[e].wiener = {$urandom, 10'($urandom)};
                    if (rec[e].lr_type == 2'd2) {rec[e].sgr_set, rec[e].xqd} = 20'($urandom);
                    q[e].push_back(rec[e]); total++; close += int'(age[e] == 4); age[e] = 0;
                end
            end
            all4 += int'(&v);
        end
        if (total >= N && out >= total && &idle && !o_v) begin
            if (cuts < 20 || close < 1000 || all4 < 100) $fatal(1, "stress: too few cases: %0d resets in a record, %0d pairs four clocks apart, %0d times all at once", cuts, close, all4);
            $display("STRESS PASS: %0d engines, %0d records in and out, %0d resets in the middle, %0d pairs four clocks apart, %0d times all engines at once, %0d clocks held", TE, out, cuts, close, all4, held); $finish;
        end
    end
    initial begin v = '0; for (int e = 0; e < TE; e++) begin age[e] = 99; rec[e] = '0; end #8000000 $fatal(1, "stress: records missing"); end
endmodule
""")
def run(name, cmd):
    p = subprocess.run(cmd, cwd=B, capture_output=True, text=True); (B / f"{name}.log").write_text(p.stdout + p.stderr); return p.returncode, p.stdout + p.stderr
def sby(name, top, files, mode, engine, depth, chp=""):
    (B / f"{name}.sby").write_text(f"[options]\nmode {mode}\n" + (f"depth {depth}\n" if depth else "aigsmt none\n") + f"[engines]\n{engine}\n[script]\nplugin -i slang\nread_slang --single-unit -D SYNTHESIS --top {top} {chp} {' '.join(f.name for f in files)}\nprep -top {top}\n[files]\n" + "\n".join(map(str, files)) + "\n")
    rc, out = run(name, ["sby", "-f", f"{name}.sby"]); v = re.findall(r"DONE \((\w+)", out); return v[-1] if v else f"NO VERDICT rc={rc}"
def check(what, got, want):
    global ok; ok &= got == want; print(f"{'ok  ' if got == want else 'FAIL'} {what}: {got}", flush=True)
g = P + [R / "rtl/lr_syntax.sv", S, B / "engine.sv"]
check("engine: a record waits for the one before and stands still (k-induction)", sby("engine_prove", "engine", g, "prove", "smtbmc bitwuzla", 10), "PASS")
check("engine: it does wait, and four clocks apart needs no waiting (cover)", sby("engine_cover", "engine", g, "cover", "smtbmc bitwuzla", 60), "PASS")
q = P + [S, M, B / "merge.sv"]
for te in (1, 2, 4):
    check(f"merge, {te} engines: no record ends while one waits (pdr)", sby(f"merge{te}_room", "merge", q, "prove", "abc pdr", 0, f"-G TE={te}"), "PASS")
    check(f"merge, {te} engines: every record comes out as it went in (k-induction)", sby(f"merge{te}_data", "merge", q, "prove", "smtbmc bitwuzla", 6, f"-D DATA -G TE={te}"), "PASS")
for te, par, want in ((4, "", "STRESS PASS"), (2, "", "STRESS PASS"), (1, "", "STRESS PASS"), (4, "-GWAIT=0", "a record while the one before is being sent"), (4, "-GRAW=1", "a record ends while the one before still waits")):
    n = f"stress{te}{par.replace('=', '').replace('-G', '_')}"
    rc, out = run(n + "_build", ["verilator", "--binary", "--timing", "--assert", "-DHELD_JUNK", "-Wno-fatal", "-Wno-lint", "--top-module", "stress", f"-GTE={te}", *par.split(), "--Mdir", n, *map(str, P + [S, M]), "stress.sv"])
    rc, out = run(n, [str(B / n / "Vstress")]) if rc == 0 else (rc, "build failed")
    print("     " + " | ".join(l.strip() for l in out.splitlines() if "STRESS" in l or "atal" in l or "failed" in l)[:420])
    check(f"stress, {te} engines {par}" + (" (control: must be stopped)" if par else ""), want if want in out else "not seen", want)
print("OK: {lr_queue: proved}" if ok else "lr_queue: FAILED"); sys.exit(0 if ok else 1)
