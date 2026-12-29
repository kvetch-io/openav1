#!/usr/bin/env python3
"""ring_rules.py <build dir>: dec_top's row counters keep the rules the single port of fb2 rests on (rtl/pic_ring.sv, K60-265), for every
picture height, every speed of the chain and of the DRAM, a soft reset at any clock and any frame behind another.

The counters' statements are cut out of rtl/dec_top.sv as they stand (a statement that is no longer there stops this script) and set
between a free chain and a free flush (sby, abc pdr: unbounded in time). What the two may do is assumed, and each assumption is checked in
every simulation of dec_top by a $fatal:
  chain   band r writes rows r - 1 and r only, between its start and its done; a segment is a clock on its way
  flush   reads only rows released and not reported flushed; reports a row only when it has been released, one after the other
  host    a frame starts when the frame before has left, or after a soft reset (dec_host refuses it otherwise, ERR bit 13)
Proved: 1. no write into a released row; 2. none into a slot whose last row has not left; and so 3. never a read and a write in one slot
in one clock. Controls: with the chain let go a row early, or a row released a band early, the solver must find the clash; and the ring
must be seen full, with a read and a write in one clock."""
import re, subprocess, sys
from pathlib import Path
R = Path(__file__).resolve().parents[2]; B = Path(sys.argv[1]).resolve(); B.mkdir(parents=True, exist_ok=True); ok = True
src = (R / "rtl/dec_top.sv").read_text()

def cut(*starts):
    """the statements that begin like this, each once in dec_top, to the end of their line without its comment"""
    out = []
    for s in starts:
        hit = [l for l in src.splitlines() if l.strip().startswith(s)]
        assert len(hit) == 1, f"{len(hit)} lines of dec_top.sv begin with: {s}"
        out.append(re.sub(r"\s*//.*", "", hit[0]))
    return "\n".join(out)
DEC1 = cut("function automatic logic [SBW-1:0] dec1(")
COMB = cut("assign rel_upto_c =", "assign hold_fc =")
FREE = cut("if (rst || frame_start) begin fb2_free <=", "else begin fb2_free <=")
REL = re.search(r"        row_final <= 1'b0;\n        if \(rst \|\| frame_start\) begin\n(.*?)\n    end\n", src, re.S); assert REL, "row_final's process not found"
GO, DONE = cut("if (!fc_pend && !fc_busy && fc_ok) begin"), cut("if (fc_pend && fc_done) begin fc_pend <=")
END = cut("if (rows_seen && !tile_busy && (fc_next >= n_rows)")
assert re.search(r"fc_ok = \(fc_next < n_rows\) && !hold_fc && \(", src), "fc_ok has changed"

def module(comb):
    return f"""module ring #(parameter int SBW = 7, parameter int FRAME_WIN2 = 3) (input logic clk, rst, frame_start, input logic [SBW-1:0] n_in,
    input logic row_ok, over, rows_seen, tile_busy, flush_done, w_v, w_hi, r_v, input logic [SBW-1:0] r_row);
    localparam int FRAME_URAM = 1;
    logic [SBW-1:0] n_rows, fc_next, rel_upto, rel_next, rel_upto_c, flushed_cnt, fb2_free, row_final_idx, w_row, w1_row;
    logic seq_active, fc_go, fc_pend, fc_done, fc_busy, fc_ok, hold_fc, row_final, frame_busy, frame_done, frame_done_lvl, act, w1_v, init = 1'b1;
{DEC1}
{comb}
    assign fc_ok = (fc_next < n_rows) && !hold_fc && row_ok;
    assign fc_busy = act;
    always_ff @(posedge clk) begin
{FREE}
    end
    always_ff @(posedge clk) begin
        row_final <= 1'b0;
        if (rst || frame_start) begin
{REL.group(1)}
    end
    always_ff @(posedge clk) begin
        fc_go <= 1'b0; frame_done <= 1'b0;
        if (rst) begin seq_active <= 1'b0; frame_busy <= 1'b0; frame_done_lvl <= 1'b0; fc_pend <= 1'b0; fc_next <= '0; end
        else if (frame_start) begin seq_active <= 1'b1; frame_busy <= 1'b1; frame_done_lvl <= 1'b0; fc_pend <= 1'b0; fc_next <= '0; end
        else if (seq_active) begin
{GO}
{DONE}
{END}
                seq_active <= 1'b0; frame_busy <= 1'b0; frame_done <= 1'b1; frame_done_lvl <= 1'b1;
            end
        end
    end
    // the chain: at work from fc_go to its done; done once no segment is on its way
    assign w_row = (w_hi || fc_next == '0) ? fc_next : fc_next - SBW'(1);
    always_ff @(posedge clk) begin
        init <= 1'b0; fc_done <= 1'b0;
        if (rst || frame_start) begin act <= 1'b0; w1_v <= 1'b0; end
        else begin
            if (fc_go) act <= 1'b1;
            w1_v <= w_v; w1_row <= w_row;
            if (act && over && !w_v && !w1_v) begin act <= 1'b0; fc_done <= 1'b1; end
        end
        if (frame_start) n_rows <= n_in;
        if (init) assume (rst); else begin
            assume (!frame_start || (!rst && !seq_active && !fc_pend && flushed_cnt == rel_next && n_in != '0 && 32'(n_in) <= 64));
            assume (!w_v || act);
            assume (!flush_done || (!rst && flushed_cnt < rel_next && !(r_v && r_row == flushed_cnt)));
            assume (!r_v || (!rst && r_row >= flushed_cnt && r_row < rel_next));
            if (!rst) begin
                rule1: assert (!(w1_v && w1_row < rel_next));
                rule2: assert (!(w1_v && 32'(w1_row) >= 32'(flushed_cnt) + FRAME_WIN2));
                port:  assert (!(w1_v && r_v && (32'(w1_row) % FRAME_WIN2) == (32'(r_row) % FRAME_WIN2)));
                full:  cover (w1_v && r_v && 32'(w1_row) == 32'(r_row) + FRAME_WIN2 - 1);
                next:  cover (frame_done_lvl && frame_start && 32'(fc_next) > FRAME_WIN2);
            end
        end
    end
endmodule
"""
def sby(name, text, mode, engine, depth=0):
    (B / f"{name}.sv").write_text(text)
    (B / f"{name}.sby").write_text(f"[options]\nmode {mode}\n" + (f"depth {depth}\n" if depth else "aigsmt none\n") + f"[engines]\n{engine}\n[script]\nplugin -i slang\n"
                                   f"read_slang -D SYNTHESIS --top ring {name}.sv\nprep -top ring\n[files]\n{B / name}.sv\n")
    p = subprocess.run(["sby", "-f", f"{name}.sby"], cwd=B, capture_output=True, text=True); (B / f"{name}.log").write_text(p.stdout + p.stderr)
    v = re.findall(r"DONE \((\w+)", p.stdout)
    if v and v[-1] == "FAIL" and not re.search(r"was asserted in frame \d+|counterexample trace", p.stdout): return "FAIL WITHOUT A COUNTEREXAMPLE"   # a solver that died finds nothing
    return v[-1] if v else f"NO VERDICT rc={p.returncode}"
def check(what, got, want):
    global ok; ok &= got == want; print(f"{'ok  ' if got == want else 'FAIL'} {what}: {got}", flush=True)
def planted(a, b):
    assert COMB.count(a) == 1, f"no longer in dec_top: {a}"; return module(COMB.replace(a, b))
check("the three rules, any time (pdr)", sby("prove", module(COMB), "prove", "abc pdr"), "PASS")
check("a full ring read and written in one clock, a frame behind a frame (cover)", sby("cover", module(COMB), "cover", "smtbmc bitwuzla", 60), "PASS")
check("control: the chain starts a row early", sby("early_chain", planted("- FRAME_WIN2 >= 32'(fb2_free)", "- FRAME_WIN2 > 32'(fb2_free)"), "prove", "abc pdr"), "FAIL")
check("control: a row released a band early", sby("early_row", planted(": dec1(fc_next)", ": fc_next"), "prove", "abc pdr"), "FAIL")
print("OK: {ring_rules: proved}" if ok else "ring_rules: FAILED"); sys.exit(0 if ok else 1)
