#!/usr/bin/env python3
"""rec_fifo_head.py <build dir> [<rec_fifo.sv of before>]: the event queue's head registers are the entry at the head (rtl/rec_fifo.sv, K60-317).

For every stream of events and every reader that pops only what is there, takes early only the record offered and clears early only the start offered, from every state,
with tile starts and resets at any time (in the clock of a push, a pop or an early take as well):
  kind, slot, taken, cleared early, superblock position and block record given at the head are those of the entry at the read pointer, whenever the queue holds one.
By induction over one clock: the claim is its own invariant, with the pointers' (wr = rd + count, count <= DEPTH). Depths 4 and 8; the rule does not know the depth.
With a second file: that module beside this one, same inputs: every output equal whenever it is valid, in every clock.
Controls that must fail: the four faults of +hd_fault, and both ways of taking an arriving record for the head's.
Reached (cover): a full queue that is popped, a pop and a push with one entry, each early write that hits the head, and a tile start on a queue with entries."""
import re, subprocess, sys
from pathlib import Path
R = Path(__file__).resolve().parents[2]; B = Path(sys.argv[1]).resolve(); B.mkdir(parents=True, exist_ok=True)
ok = True
PORTS = """.clk, .rst, .flush, .in_valid, .in_kind, .in_tile, .in_sb_r, .in_sb_c, .in_blk_e(brec_e_t'(in_e)), .in_blk_m(brec_m_t'(in_m)), .in_xv, .in_xk, .in_x, .in_tx(tx_rec_t'(in_t)), .ev_pop, .nb_pop, .nb_sb_ack,"""
OUTS = "in_ready ev_valid ev_kind ev_sb_r ev_sb_c ev_blk ev_tx ev_slot ev_taken n2_valid n2_tx n2_slot nb_valid nb_blk nb_slot nb_at_head nb_sb nb_sb_r nb_sb_c ev_sb_early".split()
TYPE = dict(ev_kind="logic [1:0]", ev_sb_r="logic [MIW-1:0]", ev_sb_c="logic [MIW-1:0]", nb_sb_r="logic [MIW-1:0]", nb_sb_c="logic [MIW-1:0]", ev_blk="blk_rec_t", nb_blk="blk_rec_t", ev_tx="tx_rec_t", n2_tx="tx_rec_t",
            ev_slot="logic [1:0]", n2_slot="logic [1:0]", nb_slot="logic [1:0]")
decl = lambda p: "".join(f"    {TYPE.get(o, 'logic')} {p}{o};\n" for o in OUTS)
conn = lambda p: ", ".join(f".{o}({p}{o})" for o in OUTS)
(B / "head.sv").write_text("""module head import syn_pkg::*; #(parameter int D = 4) (input logic clk, rst, flush, in_valid, in_tile, in_xv, ev_pop, nb_pop, nb_sb_ack, input logic [1:0] in_kind, in_xk,
    input logic [MIW-1:0] in_sb_r, in_sb_c, input logic [$bits(brec_e_t)-1:0] in_e, input logic [$bits(brec_m_t)-1:0] in_m, input logic [BREC_X-1:0] in_x, input logic [$bits(tx_rec_t)-1:0] in_t);
    localparam int A = $clog2(D);
""" + decl("") + f"    rec_fifo #(.DEPTH(D)) u ({PORTS} {conn('')});\n" + """    logic init = 1'b1; always_ff @(posedge clk) init <= 1'b0;
    always_comb begin
        if (init) assume (rst);
        assume (in_kind != 2'd3); assume (!ev_pop || ev_valid); assume (!nb_pop || nb_valid); assume (!nb_sb_ack || nb_sb);
    end
    always_comb if (!init) begin
        assert (u.count <= (A + 1)'(D)); assert (u.wr == A'(u.rd + A'(u.count)));
        if (ev_valid) begin
            assert (ev_kind == u.kind_q[u.rd]); assert (ev_slot == u.slot_q[u.rd]);
            assert (ev_taken == (u.kind_q[u.rd] == 2'd1 && u.taken_q[u.rd])); assert (ev_sb_early == (u.kind_q[u.rd] == 2'd2 && u.sbdone_q[u.rd]));
            if (ev_kind == 2'd1) assert (u.ev_q == u.blk_q[u.rd]);
            if (ev_kind == 2'd2) assert (ev_sb_r == u.sbr_q[u.rd] && ev_sb_c == u.sbc_q[u.rd]);
        end
    end
`ifdef BESIDE
""" + decl("w_") + f"    rec_was #(.DEPTH(D)) w ({PORTS} {conn('w_')});\n" + """    for (genvar g = 0; g < BREC_XMAX; g++) begin : g_sh                // the shared space's memories
        always_comb for (int i = 0; i < D; i++) if (init) assume (u.g_x[g].q[i] == w.g_x[g].q[i]); else assert (u.g_x[g].q[i] == w.g_x[g].q[i]);
    end
    always_comb if (init) begin                               // what no reset clears starts alike (the same unknown in both)
        assume (u.rd == w.rd && u.wr == w.wr && u.count == w.count && u.pslot == w.pslot && u.last_sbv == w.last_sbv && u.last_tile == w.last_tile && u.nb_q_valid == w.nb_q_valid && u.nb_sb_q == w.nb_sb_q);
        assume (u.last_sbr == w.last_sbr && u.nb_idx == w.nb_idx && u.nb_sbi == w.nb_sbi && u.nb_chg == w.nb_chg && u.nb_q == w.nb_q && u.nb_x == w.nb_x && u.ev_q == w.ev_q);
        for (int i = 0; i < D; i++) assume (u.kind_q[i] == w.kind_q[i] && u.taken_q[i] == w.taken_q[i] && u.sbdone_q[i] == w.sbdone_q[i] && u.srow_q[i] == w.srow_q[i]
            && u.slot_q[i] == w.slot_q[i] && u.sbr_q[i] == w.sbr_q[i] && u.sbc_q[i] == w.sbc_q[i] && u.blk_q[i] == w.blk_q[i] && u.tx_q[i] == w.tx_q[i]);
    end
    always_comb if (!init) begin
        assert (u.wr == w.wr && u.rd == w.rd && u.count == w.count && u.pslot == w.pslot && u.last_sbr == w.last_sbr && u.last_sbv == w.last_sbv && u.last_tile == w.last_tile);
        assert (u.nb_q_valid == w.nb_q_valid && u.nb_idx == w.nb_idx && u.nb_sb_q == w.nb_sb_q && u.nb_sbi == w.nb_sbi && u.nb_chg == w.nb_chg && u.nb_q == w.nb_q && u.nb_x == w.nb_x);
        assert (n2_valid == w_n2_valid && (!n2_valid || (n2_tx == w_n2_tx && n2_slot == w_n2_slot)));
        for (int i = 0; i < D; i++) begin
            assert (u.kind_q[i] == w.kind_q[i] && u.taken_q[i] == w.taken_q[i] && u.sbdone_q[i] == w.sbdone_q[i] && u.srow_q[i] == w.srow_q[i] && u.slot_q[i] == w.slot_q[i]);
            assert (u.sbr_q[i] == w.sbr_q[i] && u.sbc_q[i] == w.sbc_q[i] && u.blk_q[i] == w.blk_q[i] && u.tx_q[i] == w.tx_q[i]);
        end
        assert (ev_valid == w_ev_valid && in_ready == w_in_ready && nb_valid == w_nb_valid && nb_at_head == w_nb_at_head && nb_sb == w_nb_sb);
        if (nb_valid) assert (nb_blk == w_nb_blk && nb_slot == w_nb_slot);
        if (nb_sb) assert (nb_sb_r == w_nb_sb_r && nb_sb_c == w_nb_sb_c);
        if (ev_valid) begin
            assert (ev_kind == w_ev_kind && ev_slot == w_ev_slot && ev_taken == w_ev_taken && ev_sb_early == w_ev_sb_early);
            if (ev_kind == 2'd0) assert (ev_tx == w_ev_tx);
            if (ev_kind == 2'd1) assert (ev_blk == w_ev_blk && u.ev_q == w.ev_q);
            if (ev_kind == 2'd2) assert (ev_sb_r == w_ev_sb_r && ev_sb_c == w_ev_sb_c);
        end
    end
`endif
`ifdef COVERS
    logic go; assign go = !init && !rst && !flush;
    always_ff @(posedge clk) begin
        cover (go && !in_ready && ev_pop && in_valid);                                              // full, popped, and an event waits
        cover (go && u.count == (A + 1)'(1) && ev_pop && u.push && in_kind == 2'd1 && ev_kind == 2'd1);   // the only entry leaves as another comes
        cover (go && u.count == (A + 1)'(1) && ev_pop && u.push && in_kind == 2'd2 && ev_kind == 2'd2);
        cover (go && ev_pop && nb_pop && u.nb_idx == A'(u.rd + A'(1)));                             // the next head is taken early as it becomes the head
        cover (go && ev_pop && nb_sb_ack && u.nb_sbi == A'(u.rd + A'(1)));                          // ... is cleared early
        cover (go && !ev_pop && nb_sb_ack && u.nb_sbi == u.rd);                                     // the head is cleared early
        cover (!init && flush && u.count == (A + 1)'(D) && ev_pop);                                 // a tile start, a reset on a full queue
        cover (!init && rst && u.count > (A + 1)'(1) && u.push);
    end
`endif
endmodule
""")
P = [R / "rtl" / f for f in ("px_pkg.sv", "cdf_map_pkg.sv", "tx_tables_pkg.sv", "blk_tables_pkg.sv", "syn_pkg.sv")]
src = (R / "rtl/rec_fifo.sv").read_text()
def variant(name, a=None, b=None):
    s = src
    if a: assert s.count(a) == 1, (s.count(a), a); s = s.replace(a, b)
    (B / f"rec_fifo_{name}.sv").write_text(s); return B / f"rec_fifo_{name}.sv"
def sby(name, dut, mode, depth, opts="", more=()):
    files = [*P, dut, *more, B / "head.sv"]
    (B / f"{name}.sby").write_text(f"[options]\nmode {mode}\ndepth {depth}\n[engines]\nsmtbmc bitwuzla\n[script]\nplugin -i slang\nread_slang --single-unit -D SYNTHESIS --top head {opts} "
                                   + " ".join(Path(f).name for f in files) + "\nprep -top head\n[files]\n" + "\n".join(map(str, files)) + "\n")
    p = subprocess.run(["sby", "-f", f"{name}.sby"], cwd=B, capture_output=True, text=True); out = p.stdout + p.stderr; (B / f"{name}.log").write_text(out)
    v = re.findall(r"DONE \((\w+)", out); return v[-1] if v else f"NO VERDICT rc={p.returncode}"
def check(what, got, want):
    global ok; ok &= got == want; print(f"{'ok  ' if got == want else 'FAIL'} {what}: {got}", flush=True)
real = variant("real")
for d in (4, 8): check(f"{d} entries: the head's registers are the entry at the head (induction)", sby(f"head_{d}", real, "prove", 2, f"-G D={d}"), "PASS")
if len(sys.argv) > 2:
    was = B / "rec_was.sv"; was.write_text(Path(sys.argv[2]).read_text().replace("module rec_fifo", "module rec_was"))
    for d in (4, 8): check(f"{d} entries: every valid output equals the module's of before, in every clock (induction)", sby(f"beside_{d}", real, "prove", 2, f"-D BESIDE -G D={d}", [was]), "PASS")
check("the corners are reached (cover)", sby("cover", real, "cover", 16, "-D COVERS"), "PASS")
for n, (what, a, b) in enumerate([
        ("an early take of the next head is missed", "|| (nb_pop && nb_idx == rd1 && hd_fault != 1)", ""),
        ("an early clear of the head is missed", "if (nb_sb_ack && nb_sbi == rd && hd_fault != 2) hd_sbdone <= 1'b1;", ""),
        ("an event that arrives as the only one leaves is missed", "assign in_hd = push && (ev_pop ? (wr == rd1) : (wr == rd))", "assign in_hd = push && (!ev_pop && wr == rd)"),
        ("an early clear of the next head is missed", "|| (nb_sb_ack && nb_sbi == rd1 && hd_fault != 4)", ""),
        ("the record that arrives as the only one leaves is missed", "assign wr_hd  = wr_blk && (ev_pop ? (wr == rd1) : (wr == rd));", "assign wr_hd  = wr_blk && !ev_pop && (wr == rd);"),
        ("the record that arrives at an empty queue is missed", "assign wr_hd  = wr_blk && (ev_pop ? (wr == rd1) : (wr == rd));", "assign wr_hd  = wr_blk && ev_pop && (wr == rd1);")], 1):
    check(f"control, {what}", sby(f"c_{n}", variant(f"c{n}", a, b), "bmc", 16), "FAIL")
print("OK: {rec_fifo_head: proved}" if ok else "rec_fifo_head: FAILED"); sys.exit(0 if ok else 1)
