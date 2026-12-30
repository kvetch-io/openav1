#!/usr/bin/env python3
"""pic_slots.py <build dir>: rtl/pic_slots.sv itself, the books of the final picture's ring (K60-266 step D), for every picture and any speed of the
filter chain and the flush: k-induction with sby on the RTL as it stands. (That the rules are enough, and never stand still, is
tb/formal/strip_slots.py's; here it is that the counters, tables and the late `hold` keep them.)

The chain, as fc_top is: luma's CDEF starts the block column at cd_col (two 4x4 columns) in a clock without `hold`; cd_col moves on four clocks later at the
earliest, and the next may start in that clock. Planes send only columns that came through it, each plane in the columns' order, some segments a
column, all of them before the band ends. The flush gives back at most what lies in the strips given to it.

  owns    a segment of a plane lies in a unit whose slot is free of older units: at most NS slots from the oldest one kept to its own
  place   that slot is the number of slots before the unit, modulo NS
  given   when a strip is given, every plane is past its last unit, or the band is over
  whole   when a band is over and `closed`, just its units have been given
Controls, planted in the text: a strip given on luma alone, a hold one slot late, a hold without its margin."""
import re, subprocess, sys
from pathlib import Path
R = Path(__file__).resolve().parents[2]; B = Path(sys.argv[1]).resolve(); B.mkdir(parents=True, exist_ok=True); ok = True
CHK = """module chk #(parameter int NS = 11, STRIP = 512, CW = 10, SR = 0)
  (input logic clk, input logic a_go, a_end, a_cd, a_mv, a_two, input logic [2:0] a_seg, a_more, input logic [2:0] a_free,
   input logic i_mono, input logic [5:0] i_n, input logic [3:0] i_d, input logic [4:0] i_den);
    localparam int SU = STRIP / 128;
    typedef logic [CW:0] col_t; typedef logic [6:0] cnt_t;
    logic init = 1'b1; always_ff @(posedge clk) init <= 1'b0;
    logic mono; logic [5:0] n; logic [4:0] den; logic [3:0] d;        // the picture: any, kept. Its band has 32 n - 2 d columns
    always_ff @(posedge clk) if (init) begin mono <= i_mono; n <= i_n; den <= i_den; d <= i_d; end
    always_ff @(posedge clk) if (init) assume (i_n >= 1 && 32'(i_n) <= (1 << (CW - 5)) && (SR == 0 ? i_den == 8 : (i_den > 8 && i_den <= 16)));
    logic [2:0] on; assign on = mono ? 3'b001 : 3'b111;
    // ---- the chain
    logic run, bt, idle; logic [2:0] gap; col_t cd, sta;             // run: in a band; bt: its units have two slots; cd: cd_col; sta: columns started
    col_t pos [3];                                                    // a plane's column
    logic hold, strip, closed, go, fin; logic [2:0][3:0] in_slot; logic [2:0] seg, frees, done; logic [2:0][CW-1:0] col;
    col_t ocol, ncol, up_y, up_c; logic [CW+6:0] u1, un;              // columns behind the upscaler and before it; columns that may have come out
    assign ocol = {n, 5'd0} - {d, 1'b0};
    assign un = ((CW+7)'(ocol) * (CW+7)'(8) + (CW+7)'(den) - 1'b1);
    logic [CW+6:0] unq; assign unq = un / (CW+7)'(den);
    assign ncol = (SR == 0) ? ocol : (col_t'(unq) + 1'b1) & ~col_t'(1);
    assign u1 = ((CW+7)'(sta) * (CW+7)'(den) + (CW+7)'(7)) >> 3;
    assign up_y = (sta >= ncol || (SR != 0 && u1 > (CW+7)'(ocol))) ? ocol : (SR == 0) ? sta : col_t'(u1);
    assign up_c = (up_y + 1'b1) >> 1;
    assign go = a_go && !run && closed && !init;
    always_comb for (int p = 0; p < 3; p++) begin
        col[p] = CW'(pos[p]);
        done[p] = !on[p] || ((p == 0) ? pos[p] >= ocol : pos[p] >= (ocol >> 1));
        seg[p] = a_seg[p] && run && !done[p] && ((p == 0) ? pos[p] + col_t'(2) <= up_y : pos[p] < up_c);
    end
    assign fin = a_end && run && (&done);
    // ---- the books, kept apart from the block's
    cnt_t base, freed, given; logic [5:0] st, su; logic [3:0] bm;     // slots before this band (bm: modulo NS), given back, in the strips given; the next strip's first unit
    function automatic cnt_t sl(input logic [5:0] u); return bt ? {u, 1'b0} : cnt_t'(u); endfunction      // slots of that many units
    function automatic logic [3:0] md(input logic [3:0] b, input cnt_t a); return 4'((8'(b) + 8'(a)) % 8'(NS)); endfunction
    assign frees = (cnt_t'(a_free) <= given - freed) ? a_free : 3'd0;
    assign su = (bt && SU > 1) ? 6'(SU / 2) : 6'(SU);
    pic_slots #(.NS(NS), .STRIP(STRIP), .CW(CW)) dut (.clk, .rst(init), .mono, .n_unit(n), .use_sr(SR != 0), .sr_denom(den), .band_go(go), .band_end(fin), .band_twos(a_two),
        .cd_col(cd), .hold, .in_valid(seg), .in_col(col), .in_slot, .strip, .closed, .free(frees));
    always_ff @(posedge clk) if (init) begin
        run <= 1'b0; bt <= 1'b0; idle <= 1'b0; gap <= '0; cd <= '0; sta <= '0; base <= '0; bm <= '0; freed <= '0; given <= '0; st <= '0;
        for (int p = 0; p < 3; p++) pos[p] <= '0;
    end else begin
        if (gap != '0) gap <= gap - 1'b1;
        if (go) begin run <= 1'b1; bt <= a_two; cd <= '0; sta <= '0; idle <= 1'b0; gap <= 3'd4; for (int p = 0; p < 3; p++) pos[p] <= '0; end
        else if (run) begin
            if (idle && a_cd && !hold && cd < ncol) begin sta <= cd + col_t'(2); idle <= 1'b0; gap <= 3'd2; end
            if (!idle && gap == '0 && a_mv) begin cd <= sta; idle <= 1'b1; end
        end
        for (int p = 0; p < 3; p++) if (seg[p] && !a_more[p]) pos[p] <= pos[p] + ((p == 0) ? col_t'(2) : col_t'(1));
        if (fin) begin run <= 1'b0; base <= base + sl(n); bm <= md(bm, sl(n)); end
        if (dut.st_go) begin given <= given + sl((st + su >= n) ? n - st : su); st <= (st + su >= n) ? '0 : st + su; end
        freed <= freed + cnt_t'(frees);
    end
    logic [2:0][5:0] u;                                              // the unit of a plane's column
    always_comb for (int p = 0; p < 3; p++) u[p] = (p == 0) ? 6'(pos[p] >> 5) : 6'(pos[p] >> 4);
    logic [5:0] us; assign us = 6'((up_y - 1'b1) >> 5);              // the last unit CDEF has gone into
    cnt_t lead_s, lead_u [3]; assign lead_s = base + sl(us + 1'b1) - freed;
    always_comb for (int p = 0; p < 3; p++) lead_u[p] = base + sl(u[p] + 1'b1) - freed;
    cnt_t gb; assign gb = run ? base : dut.fin ? base - sl(n) : base;
    always_ff @(posedge clk) if (!init) begin
        for (int p = 0; p < 3; p++) if (seg[p]) begin
            assert (lead_u[p] <= cnt_t'(NS));                                                                // owns
            assert (in_slot[p] == md(bm, sl(u[p])));                                                         // place
        end
        if (dut.st_go) for (int p = 0; p < 3; p++) if (on[p]) assert (!run || u[p] >= st + su);              // given
        if (!run && closed) assert (given == base && st == '0);                                              // whole
        // what is true in every state reached (makes the four inductive)
        assert (n >= 1 && 32'(n) <= (1 << (CW - 5)) && (SR == 0 ? den == 8 : (den > 8 && den <= 16)) && bm < 4'(NS));
        assert (dut.base == base && dut.freed == freed && dut.st_u == st && st < n && (dut.twos == bt) && !(run && dut.fin));
        assert (given == gb + sl(st) && given - freed <= cnt_t'(NS));
        assert (cd[0] == 1'b0 && cd <= ncol && (sta == cd || sta == cd + col_t'(2)) && sta <= ncol && (!idle || sta == cd) && (sta == cd || cd < ncol));
        assert (!run || sta == '0 || lead_s <= cnt_t'(NS));                                                      // owns
        assert (run || base - freed <= cnt_t'(NS));
        if (run) for (int p = 0; p < 3; p++) begin
            if (p == 0) assert (pos[0][0] == 1'b0 && pos[0] <= up_y); else assert (pos[p] <= up_c && pos[p] <= (ocol >> 1));
            assert (!on[p] || dut.u[p] == u[p] || (u[p] == dut.u[p] + 1'b1 && ((p == 0) ? pos[p][4:0] == '0 : pos[p][3:0] == '0)));
            assert (!on[p] || (pos[p] != '0 || dut.u[p] == '0));
            assert (!on[p] || (dut.u[p] < n && dut.u[p] >= st && dut.s[p] == md(bm, sl(dut.u[p]))));
        end
        if (!run) for (int p = 0; p < 3; p++) assert (!on[p] || (dut.u[p] == '0 && dut.s[p] == bm));
        cover (hold && idle && run && base != '0);
        cover (!run && closed && base != '0 && freed == base);
    end
endmodule
"""
def check(what, got, want):
    global ok; ok &= got == want; print(f"{'ok  ' if got == want else 'FAIL'} {what}: {got}", flush=True)

def sby(name, mode, depth, cut=None, **par):
    rtl = (R / "rtl/pic_slots.sv").read_text()
    if cut: assert rtl.count(cut[0]) == 1, cut[0]; rtl = rtl.replace(*cut)
    (B / f"{name}.sv").write_text(rtl + CHK); g = " ".join(f"-G {k}={v}" for k, v in par.items())
    (B / f"{name}.sby").write_text(f"[options]\nmode {mode}\ndepth {depth}\n[engines]\nsmtbmc bitwuzla\n[script]\nplugin -i slang\nread_slang -D SYNTHESIS --top chk {g} {name}.sv\nprep -top chk\n[files]\n{B / name}.sv\n")
    p = subprocess.run(["timeout", "3000", "sby", "-f", f"{name}.sby"], cwd=B, capture_output=True, text=True); (B / f"{name}.log").write_text(p.stdout + p.stderr)
    v = re.findall(r"DONE \((\w+)", p.stdout)
    if not v: return f"NO VERDICT rc={p.returncode}"
    if v[-1] != "FAIL": return v[-1]
    # found only by a counterexample from the start: a solver that dies, or an induction that does not close, must not count
    t = re.search(r"counterexample trace: (\S+)", p.stdout)
    a = re.search(r"failed assertion \S+ at \S+?\.sv:(\d+)\.", p.stdout)
    if not (mode == "bmc" and t and a and (B / t[1]).stat().st_size): return "FAIL"
    m = re.search(r"// (\w+)$", (B / f"{name}.sv").read_text().split("\n")[int(a[1]) - 1]); return f"found by {m[1] if m else 'line ' + a[1]}"

if __name__ == "__main__":
    for t, o in (("strips of 512", {}), ("strips of 256", dict(STRIP=256)), ("strips of 128, 6 slots", dict(STRIP=128, NS=6)), ("strips of 512, super-resolution", dict(SR=1))):
        check(f"pic_slots, {t}: a segment's slot is its own, a strip is whole (k-induction)", sby("p_" + re.sub(r"\W+", "_", t), "prove", 6, **o), "PASS")
    small = dict(NS=2, STRIP=128, CW=6)                       # two units at most, so that an error can be reached clock by clock
    check("the small one: no counterexample", sby("small", "bmc", 80, **small), "PASS")
    for f, by, t, a, b in (("luma", "given", "a strip is given on luma alone", "past[p] = !on[p] || u[p]", "past[p] = p != 0 || u[p]"), ("late", "owns", "the hold comes a slot late", "hold <= need > 7'(NS);", "hold <= need > 7'(NS + 1);"),
                       ("margin", "owns", "the hold looks at the block column that cd_col shows, not at the one behind it", "(CW+2)'(cd_col) + (CW+2)'(3)", "(CW+2)'(cd_col) + (CW+2)'(1)")):
        check(f"control: {t}", sby(f, "bmc", 80, (a, b), **small), f"found by {by}")
    print("OK: {pic_slots: proved}" if ok else "pic_slots: FAILED"); sys.exit(0 if ok else 1)
