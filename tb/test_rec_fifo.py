"""rec_fifo (rtl/rec_fifo.sv, K60-317): the window of events between a tile engine's store and reconstruction.
A producer and a reader that keep the module's contract and are otherwise free, against a list in Python: in every clock the head (kind, slot, taken, cleared early,
superblock position, transform record, block record), the event behind it, the block record offered early and the start passed for it must be the list's. The reader
does what recon_top may do: it pops a transform event or a start at any time, a block record only when it is taken already or is the one offered; it takes the record
offered, clears the start offered. Block records are drawn from a small set, so that a record is known again at the head and when it is offered.
The coincidences the decoder's streams seldom meet are counted, and a run that misses one fails (K60-317: +hd_fault=1, 2 and 4 went unseen through three decoder suites):
  take_next    taken early in the clock its entry becomes the head     clear_next   cleared early in the clock its entry becomes the head
  clear_head   cleared early while it stands at the head, no pop       push_last    an event pushed in the clock the only one is popped
Env: RF_ITERS (default 40000 clocks), RF_SEED, RF_DEPTH (tb/runner.py, 8). +hd_fault=1..4 (TS_PLUSARGS): each must be found (tools/nightly.sh rec_fifo_faults)."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

NBQ = 4


@cocotb.test()
async def rec_fifo_random(dut):
    seed = int(os.environ.get("RF_SEED", "1"))
    iters = int(os.environ.get("RF_ITERS", "40000"))
    depth = int(os.environ.get("RF_DEPTH", "8"))
    rng = random.Random(seed)
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    EW, MW, XW, TXW = len(dut.in_blk_e), len(dut.in_blk_m), len(dut.in_x), len(dut.in_tx)
    recs = [(rng.getrandbits(EW), rng.getrandbits(MW), [rng.getrandbits(XW) for _ in range(4)]) for _ in range(16)]
    seen_ev, seen_nb = {}, {}              # record number -> what came out for it
    ins = (dut.flush, dut.in_valid, dut.in_kind, dut.in_tile, dut.in_sb_r, dut.in_sb_c, dut.in_blk_e, dut.in_blk_m, dut.in_xv, dut.in_xk, dut.in_x, dut.in_tx, dut.ev_pop, dut.nb_pop, dut.nb_sb_ack)
    for s in ins:
        s.value = 0
    dut.rst.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    await Timer(1, "ns")
    dut.rst.value = 0
    q, slot = [], 0
    n = dict.fromkeys("pushes pops takes clears take_next clear_next clear_head push_last full full_pop rst_held flush_push n2 nb_far".split(), 0)
    op, words, row, tile = None, 0, 0, 0
    p_in = p_pop = p_take = p_clr = 0.5
    left = 0

    def same(what, got, want):
        if got != want:
            raise AssertionError(f"clock {cyc}: {what} is {got:#x}, should be {want:#x} ({len(q)} events held)")

    def known(seen, rec, got, what):
        if seen.setdefault(rec, got) != got:
            raise AssertionError(f"clock {cyc}: {what} is not record {rec}")

    for cyc in range(iters):
        if left == 0:
            left = rng.randint(20, 300)
            p_in, p_pop = rng.choice((0.1, 0.5, 1.0)), rng.choice((0.05, 0.3, 0.6, 1.0))
            p_take, p_clr = rng.choice((0.1, 0.5, 1.0)), rng.choice((0.1, 0.5, 1.0))
        left -= 1
        # ---- what stands at the outputs (none of them hangs on an input of the same clock)
        same("ev_valid", int(dut.ev_valid.value), int(bool(q)))
        same("in_ready", int(dut.in_ready.value), int(len(q) < depth))
        if q:
            h = q[0]
            same("the head's kind", int(dut.ev_kind.value), h["kind"]); same("the head's slot", int(dut.ev_slot.value), h["slot"])
            same("ev_taken", int(dut.ev_taken.value), int(h["kind"] == 1 and h["taken"])); same("ev_sb_early", int(dut.ev_sb_early.value), int(h["kind"] == 2 and h["done"]))
            if h["kind"] == 0:
                same("the head's transform record", int(dut.ev_tx.value), h["tx"])
            elif h["kind"] == 1:
                known(seen_ev, h["rec"], int(dut.ev_blk.value), "the head's block record")
            else:
                same("the head's row", int(dut.ev_sb_r.value), h["r"]); same("the head's column", int(dut.ev_sb_c.value), h["c"])
        if int(dut.n2_valid.value):
            k = 2 if len(q) > 1 and q[1]["kind"] == 1 and q[1]["taken"] else 1
            if len(q) <= k or q[k]["kind"] != 0 or q[0]["kind"] != 0:
                raise AssertionError(f"clock {cyc}: an event offered behind the head, and there is none")
            same("the transform record behind the head", int(dut.n2_tx.value), q[k]["tx"]); same("its slot", int(dut.n2_slot.value), q[k]["slot"]); n["n2"] += 1
        nb = sb = None
        if int(dut.nb_valid.value):
            nb = next((i for i, e in enumerate(q) if e["kind"] == 1 and not e["taken"]), None)
            if nb is None or sum(e["kind"] == 2 for e in q[:nb]) > 1 or sum(e["kind"] == 1 for e in q[:nb]) >= NBQ - 1:
                raise AssertionError(f"clock {cyc}: a block record offered, and none may be")
            same("the offered record's slot", int(dut.nb_slot.value), q[nb]["slot"]); same("nb_at_head", int(dut.nb_at_head.value), int(nb == 0))
            if q[nb]["whole"]:
                known(seen_nb, q[nb]["rec"], int(dut.nb_blk.value), "the block record offered")
            sb = next((i for i, e in enumerate(q[:nb]) if e["kind"] == 2 and not e["done"]), None)
            n["nb_far"] += nb > 2
        same("nb_sb", int(dut.nb_sb.value), int(sb is not None))
        if sb is not None:
            same("the passed start's row", int(dut.nb_sb_r.value), q[sb]["r"]); same("the passed start's column", int(dut.nb_sb_c.value), q[sb]["c"])
        # ---- the reader
        ack = sb is not None and rng.random() < p_clr
        take = nb is not None and nb > 0 and sb is None and rng.random() < p_take
        pop = bool(q) and (q[0]["kind"] != 1 or q[0]["taken"] or nb == 0) and rng.random() < p_pop
        dut.nb_sb_ack.value = int(ack); dut.nb_pop.value = int(take); dut.ev_pop.value = int(pop)
        # ---- the producer: a block record's words come before it and with it, one a clock
        if op is None and rng.random() < p_in:
            kind = rng.choice((0, 0, 0, 1, 1, 2)); op = {"kind": kind, "taken": False, "done": False, "r": 0, "c": 0, "tx": rng.getrandbits(TXW), "rec": rng.randrange(16), "whole": False}
            words = rng.choice((0, 0, 0, 1, 2, 4)) if kind == 1 else 0; op["whole"] = words == 4; op["words"] = words
            if kind == 2:
                if rng.random() < 0.2:
                    row, tile = rng.getrandbits(len(dut.in_sb_r)), rng.getrandbits(1)
                op["r"], op["c"], op["tile"] = row, rng.getrandbits(len(dut.in_sb_c)), tile
        ready = len(q) < depth
        for s in (dut.in_kind, dut.in_sb_r, dut.in_sb_c, dut.in_tx, dut.in_tile, dut.in_xk, dut.in_x, dut.in_blk_e, dut.in_blk_m):
            s.value = rng.randrange(3) if s is dut.in_kind else rng.getrandbits(len(s))      # what is not valid is anything
        valid = op is not None and words <= 1
        dut.in_valid.value = int(valid); dut.in_xv.value = int(op is not None and words > 0)
        if op is not None:
            e, m, x = recs[op["rec"]]
            if words > 0:
                dut.in_xk.value = op["words"] - words; dut.in_x.value = x[op["words"] - words]
            if valid:
                dut.in_kind.value = op["kind"]; dut.in_tx.value = op["tx"]; dut.in_blk_e.value = e; dut.in_blk_m.value = m
                if op["kind"] == 2:
                    dut.in_sb_r.value = op["r"]; dut.in_sb_c.value = op["c"]; dut.in_tile.value = op["tile"]
        push = valid and ready
        # ---- a reset with events held, or a tile start on an empty queue, in any such clock
        by_rst = rng.random() < 0.002
        flush = not by_rst and not q and rng.random() < 0.02
        dut.rst.value = int(by_rst); dut.flush.value = int(flush)
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        if by_rst or flush:
            n["rst_held"] += bool(q); n["flush_push"] += bool(flush and push)
            q.clear(); slot, op, words = 0, None, 0
            continue
        n["full"] += len(q) == depth; n["full_pop"] += len(q) == depth and pop
        n["push_last"] += push and pop and len(q) == 1
        n["take_next"] += take and pop and nb == 1
        n["clear_next"] += ack and pop and sb == 1
        n["clear_head"] += ack and not pop and sb == 0
        n["pushes"] += push; n["pops"] += pop; n["takes"] += take; n["clears"] += ack
        if take:
            q[nb]["taken"] = True
        if ack:
            q[sb]["done"] = True
        if pop:
            q.pop(0)
        if push:
            if op["kind"] == 1:
                slot = (slot + 1) % NBQ
            op["slot"] = slot; q.append(op); op = None
        elif op is not None and ready and words > 1:
            words -= 1
    if len(set(seen_ev.values())) != 16 or len(set(seen_nb.values())) != 16:
        raise AssertionError(f"of 16 block records {len(set(seen_ev.values()))} were told apart at the head, {len(set(seen_nb.values()))} when offered")
    miss = [k for k, v in n.items() if v == 0]
    if miss:
        raise AssertionError("the stimulus did not reach: " + ", ".join(miss))
    dut._log.info("OK: {" + f"'depth': {depth}, 'seed': {seed}, " + ", ".join(f"'{k}': {v}" for k, v in n.items()) + "}")   # the nightly counts a bench by its OK line
