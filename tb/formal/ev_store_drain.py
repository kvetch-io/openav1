#!/usr/bin/env python3
"""ev_store_drain.py <build dir>: the deep store of a tile engine (rtl/ev_store.sv, K60-291) never overflows and never stops for good.

For every stream of an engine that keeps the store's contract (superblock starts and block records are pulses, at most one of each between
two transform records; a transform record waits for tx_ack; a record has 0 to 4 extension words), at any time, from every state the store
can reach, with tile starts and resets at any time:
1. nothing is pushed into a full memory;
2. a transform record that waits is taken after at most EVQ_DEPTH + XRQ_DEPTH + 4 clocks in which the reader takes, whichever clocks those are.
By k-induction with the store's bookkeeping as invariants: as many records as events of kind 1, as many words as the records ask for, and the
bound itself as t + what is left <= N, where what is left is an event a clock and a clock more for every extension word after a record's first.
At small depths; the rules do not know the depth. Controls that must fail: a bound of 4 clocks, room for one word instead of four, and
a store that takes three words of a record with four, which then stands before a word that never comes.
The memory is a copy of sram_1r1w kept in one register, so that the invariants can read it.
What this does not say: that the reader takes. rec_fifo takes while its window has room, and reconstruction works off what is complete."""
import re, subprocess, sys
from pathlib import Path
R = Path(__file__).resolve().parents[2]; B = Path(sys.argv[1]).resolve(); B.mkdir(parents=True, exist_ok=True)
ok = True
(B / "sram.sv").write_text("""module sram_1r1w #(parameter int DW = 8, AW = 5, parameter bit BLOCK = 0, COLLIDE = 0) (input logic clk, we, input logic [AW-1:0] wa, input logic [DW-1:0] wd,
    input logic re, input logic [AW-1:0] ra, output logic [DW-1:0] rd);
    logic [(DW << AW) - 1:0] m;
    always_ff @(posedge clk) begin if (we) m[DW * wa +: DW] <= wd; if (re) rd <= m[DW * ra +: DW]; end
endmodule
""")
(B / "drain.sv").write_text("""module drain import syn_pkg::*; #(parameter int EVQ = 8, BRQ = 2, XRQ = 8, N = EVQ + XRQ + 4) (input logic clk, rst, flush, sb_start, blk_info, tx_done, out_ready,
    input logic [BREC_1-1:0] rec_w);
    localparam int EA = $clog2(EVQ), BA = $clog2(BRQ), XA = $clog2(XRQ), MW = $bits(brec_m_t), PW = $bits(tx_rec_t);
    logic tx_ack, out_valid, out_xv, any; logic [1:0] kind; logic [EA:0] ev_count; logic [BA:0] br_count; logic [XA:0] x_count;
    ev_store #(.EVQ_DEPTH(EVQ), .BRQ_DEPTH(BRQ), .XRQ_DEPTH(XRQ)) u (.clk, .rst, .flush, .sb_start, .sb_r('0), .sb_c('0), .blk_info, .rec_w, .tx_done, .tx_rec('0), .tx_ack, .x_wait(),
        .out_valid, .out_ready, .out_kind(kind), .out_sb_r(), .out_sb_c(), .out_blk_e(), .out_blk_m(), .out_xv, .out_xk(), .out_x(), .out_tx(), .any, .ev_count, .br_count, .x_count);
    logic init = 1'b1, sb_was = 1'b0, blk_was = 1'b0, held = 1'b0; logic [7:0] t = 8'd0;
    brec_m_t m; assign m = brec_m_t'(rec_w[MW-1:0]);
    always_ff @(posedge clk) begin
        init <= 1'b0;
        if (init || rst || flush) begin sb_was <= 1'b0; blk_was <= 1'b0; held <= 1'b0; t <= 8'd0; end
        else begin
            sb_was <= !tx_ack && (sb_was || sb_start); blk_was <= !tx_ack && (blk_was || blk_info);
            held <= tx_done && !tx_ack;
            t <= (tx_done && !tx_ack) ? t + 8'(out_ready) : 8'd0;
        end
    end
    always_comb begin
        if (init) assume (rst);
        assume ($onehot0({sb_start, blk_info, tx_done}));
        if (sb_was) assume (!sb_start);
        if (blk_was) assume (!blk_info);
        if (held && !rst && !flush) assume (tx_done);
        if (blk_info) assume (m.xn <= 3'(BREC_XMAX));
    end
    // the store's books. Event i and record i are the i-th oldest in the memories, behind those in the output registers
    logic [7:0] recs, words, extra; logic [1:0] ki; logic [2:0] ni; logic good;
    always_comb begin
        recs = 8'(u.e_ov && kind == 2'd1); words = u.b_ov ? 8'(u.b_q.xn) - 8'(u.xk) : 8'd0; good = 1'b1;
        extra = (u.b_ov && u.b_q.xn != 3'd0) ? 8'(u.b_q.xn) - 8'(u.xk) - 8'd1 : 8'd0;
        for (int i = 0; i < EVQ; i++) begin
            ki = u.u_ev.m[(PW + 2) * EA'(u.erp + EA'(i)) + PW +: 2];
            if (i < int'(ev_count)) begin recs += 8'(ki == 2'd1); if (ki == 2'd3) good = 1'b0; end
        end
        for (int i = 0; i < BRQ; i++) begin
            ni = u.u_br.m[MW * BA'(u.brp + BA'(i)) + MW - 3 +: 3];
            if (i < int'(br_count)) begin words += 8'(ni); extra += (ni != 3'd0) ? 8'(ni) - 8'd1 : 8'd0; if (ni > 3'(BREC_XMAX)) good = 1'b0; end
        end
    end
    logic [7:0] left; logic wait_f;                           // wait_f: an empty output register that is filled in this clock
    assign wait_f = (!u.e_ov && ev_count != '0) || (!u.b_ov && br_count != '0) || (!u.x_ov && x_count != '0);
    assign left = 8'(ev_count) + 8'(u.e_ov) + extra;
`ifndef BARE                                                  // the controls are judged by the claims alone
    always_comb if (!init) begin
        assert (good && (!u.e_ov || kind != 2'd3));
        assert (u.ewp == EA'(u.erp + EA'(ev_count))); assert (u.bwp == BA'(u.brp + BA'(br_count))); assert (u.xwp == XA'(u.xrp + XA'(x_count)));
        assert (recs == 8'(br_count) + 8'(u.b_ov));
        assert (words == 8'(x_count) + 8'(u.x_ov) + 8'(u.x_due));
        assert (!u.b_ov || u.b_q.xn <= 3'(BREC_XMAX)); assert (u.x_due <= 3'(BREC_XMAX));
        assert (u.xk == 2'd0 || (u.e_ov && kind == 2'd1 && u.b_ov && 3'(u.xk) < u.b_q.xn));
        assert (u.x_due == 3'd0 || blk_was);
        assert (8'(ev_count) <= 8'(EVQ - 2) + 8'(sb_was) + 8'(blk_was));
        assert (8'(br_count) <= 8'(BRQ - 1) + 8'(blk_was));
        assert (8'(x_count) + 8'(u.x_due) <= 8'(XRQ - BREC_XMAX) + (blk_was ? 8'(BREC_XMAX) : 8'd0));
        assert (t == 8'd0 || held);
        // a waiting clock with a reader takes an event or a word, or brings a word that is still due, or fills a register that was empty
        assert (t + left + ((u.x_due != 3'd0) ? 8'(u.x_due) + 8'd1 : 8'(wait_f)) <= 8'(N));
    end
`endif
    always_comb if (!init && !rst && !flush) begin
        assert (!(sb_start || blk_info || tx_ack) || ev_count != (EA + 1)'(EVQ));
        assert (!blk_info || br_count != (BA + 1)'(BRQ));
        assert (u.x_due == 3'd0 || x_count != (XA + 1)'(XRQ));
        assert (t <= 8'(N));
    end
`ifdef COVERS
    always_ff @(posedge clk) if (!init && !rst && !flush) begin
        cover (tx_done && !tx_ack && u.x_due == 3'd0 && x_count > (XA + 1)'(XRQ - BREC_XMAX) && ev_count < (EA + 1)'(EVQ - 2) && br_count != (BA + 1)'(BRQ));
        cover (tx_done && !tx_ack && br_count == (BA + 1)'(BRQ));
        cover (tx_done && !tx_ack && ev_count >= (EA + 1)'(EVQ - 2));
        cover (tx_ack && t == 8'(8));
    end
`endif
endmodule
""")
P = [R / "rtl" / f for f in ("px_pkg.sv", "cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "syn_pkg.sv")] + [B / "sram.sv"]
src = (R / "rtl/ev_store.sv").read_text()
def variant(name, a=None, b=None):
    s = src
    if a: assert s.count(a) >= 1, a; s = s.replace(a, b)
    (B / f"ev_store_{name}.sv").write_text(s); return B / f"ev_store_{name}.sv"
def sby(name, dut, mode, depth, opts=""):
    files = [*P, dut, B / "drain.sv"]
    (B / f"{name}.sby").write_text(f"[options]\nmode {mode}\ndepth {depth}\n[engines]\nsmtbmc bitwuzla\n[script]\nplugin -i slang\nread_slang --single-unit -D SYNTHESIS --top drain {opts} "
                                   + " ".join(Path(f).name for f in files) + "\nprep -top drain\n[files]\n" + "\n".join(map(str, files)) + "\n")
    p = subprocess.run(["sby", "-f", f"{name}.sby"], cwd=B, capture_output=True, text=True); out = p.stdout + p.stderr; (B / f"{name}.log").write_text(out)
    v = re.findall(r"DONE \((\w+)", out); return v[-1] if v else f"NO VERDICT rc={p.returncode}"
def check(what, got, want):
    global ok; ok &= got == want; print(f"{'ok  ' if got == want else 'FAIL'} {what}: {got}", flush=True)
real = variant("real")
for e, b, x in ((8, 2, 8), (16, 4, 8), (16, 2, 16)):
    check(f"events {e}, records {b}, words {x}: no overflow, a waiting transform record is taken (k-induction)", sby(f"drain_{e}_{b}_{x}", real, "prove", 4, f"-G EVQ={e} -G BRQ={b} -G XRQ={x}"), "PASS")
check("it does wait for each of the three memories, and once for 8 clocks (cover)", sby("cover", real, "cover", 60, "-D COVERS"), "PASS")
check("control, a bound of 4 clocks", sby("c_bound", real, "bmc", 40, "-D BARE -G N=4"), "FAIL")
check("control, room for one word", sby("c_room", variant("room", "XRQ_DEPTH - BREC_XMAX)", "XRQ_DEPTH - 1)"), "bmc", 40, "-D BARE"), "FAIL")
check("control, a fourth word that never comes", sby("c_dead", variant("dead", "x_due <= blk_info ? in_m.xn :", "x_due <= blk_info ? ((in_m.xn == 3'd4) ? 3'd3 : in_m.xn) :"), "bmc", 60, "-D BARE"), "FAIL")
print("OK: {ev_store_drain: proved}" if ok else "ev_store_drain: FAILED"); sys.exit(0 if ok else 1)
