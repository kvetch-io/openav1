"""ev_store (rtl/ev_store.sv, K60-202): the deep event / block-record store between a tile engine and its event queue.
A producer that keeps the engine's contract (superblock starts and block records as pulses, at most one of each
between two transform records, a transform record held until tx_ack) against a consumer that stalls, streams and
dithers. Every event must come out once, in order, with its payload; a block record with its event part, its main word and
its 0 to 4 extension words, in order and numbered (K60-291).
The bench is built small (tb/runner.py: EVQ_DEPTH 16, BRQ_DEPTH 4, XRQ_DEPTH 8; ES_EVQ / ES_BRQ / ES_XRQ) and fails unless the event
and main memories were full (in another shape: one of them), the pointers wrapped many times, a transform record waited for each
memory and for a record's words still to come, events streamed one a clock, and a flush emptied a store that held events.
Env: ES_ITERS (default 60000 clocks), ES_SEED."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer

EVQ = int(os.environ.get("ES_EVQ", "16"))
BRQ = int(os.environ.get("ES_BRQ", "4"))
XRQ = int(os.environ.get("ES_XRQ", "8"))


@cocotb.test()
async def ev_store_fill_wrap(dut):
    seed = int(os.environ.get("ES_SEED", "1"))
    iters = int(os.environ.get("ES_ITERS", "60000"))
    rng = random.Random(seed)
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    BH, MW, XW, TXW, MIW = len(dut.rec_w), len(dut.out_blk_m), len(dut.out_x), len(dut.tx_rec), len(dut.sb_r)     # rec_w = {event part, main word}, xn on top of the main word
    for s in (dut.sb_start, dut.blk_info, dut.tx_done, dut.out_ready, dut.flush, dut.sb_r, dut.sb_c, dut.rec_w, dut.tx_rec):
        s.value = 0
    dut.rst.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0

    exp, got = [], []
    ops = []                      # the producer's pending pushes
    ev = {"pushes": 0, "takes": 0, "tx_wait_ev": 0, "tx_wait_br": 0, "ev_full": 0, "br_full": 0, "run_max": 0, "flushes": 0, "flushed": 0, "cut": 0, "tx_wait_x": 0, "tx_wait_due": 0, "x_full": 0}
    run = 0
    cons, cons_left, prod_fast, prod_left = "rand", 0, True, 0
    gap = 0
    words, evc, brc, xc = [], 0, 0, 0          # words: the extension words of the last record still to be driven
    out_words = []
    flush_at = {iters // 3, (2 * iters) // 3}

    def a_record():
        n = rng.choice((0, 0, 1, 2, 3, 4))
        first = rng.getrandbits(BH) & ~(7 << MW - 3) | n << MW - 3
        return first, tuple(rng.getrandbits(XW) for _ in range(n))

    def more_ops():
        if rng.random() < 0.3:
            ops.append(("sb", rng.getrandbits(MIW), rng.getrandbits(MIW)))
        ops.append(("blk", *a_record()))
        for _ in range(rng.choice((1, 1, 1, 2, 3, 6, 12))):
            ops.append(("tx", rng.getrandbits(TXW)))

    for cyc in range(iters + 4 * EVQ + 64):
        drain = cyc >= iters
        # ---- this clock's inputs
        dut.sb_start.value = 0; dut.blk_info.value = 0; dut.flush.value = 0
        due = bool(words)
        dut.rec_w.value = (rng.getrandbits(BH - XW) << XW | words.pop(0)) if words else a_record()[0]      # a record's words, in the clocks after it
        if cons_left == 0:
            cons, cons_left = rng.choice(("stall", "stall", "full", "full", "rand", "slow")), rng.randint(20, 300)
        cons_left -= 1
        if prod_left == 0:
            prod_fast, prod_left = rng.random() < 0.7, rng.randint(50, 400)
        prod_left -= 1
        ready = 1 if drain else {"stall": 0, "full": 1, "rand": int(rng.random() < 0.5), "slow": int(rng.random() < 0.05)}[cons]
        dut.out_ready.value = ready
        # and now and then a record is cut in two: a tile start or a reset in the clock of one of its words, or of its first part
        if cyc in flush_at or (not drain and rng.random() < (0.01 if due else 0.0005)):
            # a tile start: everything held is dropped, the producer starts over
            by_rst = rng.random() < 0.5              # (a record in the clock of a tile start: dropped, no word follows)
            (dut.rst if by_rst else dut.flush).value = 1; dut.tx_done.value = 0
            dut.blk_info.value = int(not due and (not by_rst or brc < BRQ - 1 and evc < EVQ - 1))      # (in a reset as well: an event and a record need room)
            ev["cut"] += due
            await ReadOnly()
            held = int(dut.ev_count.value) + int(dut.any.value)
            await RisingEdge(dut.clk)
            if got != exp[:len(got)]:
                raise AssertionError(f"before the flush at clock {cyc}: events out differ from events in")
            ev["flushes"] += 1; ev["flushed"] += int(held > 1)
            exp.clear(); got.clear(); ops.clear(); run = 0; words = []; out_words = []
            await Timer(1, "ns")
            dut.rst.value = 0; dut.flush.value = 0; dut.blk_info.value = 0; dut.rec_w.value = rng.getrandbits(BH)
            await ReadOnly()
            if int(dut.any.value) or int(dut.out_valid.value) or int(dut.ev_count.value) or int(dut.br_count.value) or int(dut.x_count.value):
                raise AssertionError(f"after the flush at clock {cyc}: the store is not empty")
            await RisingEdge(dut.clk)
            continue
        op = None
        if not drain:
            if not ops:
                more_ops()
            if gap > 0:
                gap -= 1
            else:
                op = ops[0]
        if op is None:
            dut.tx_done.value = 0
        elif op[0] == "sb":
            dut.tx_done.value = 0
            dut.sb_start.value = 1; dut.sb_r.value = op[1]; dut.sb_c.value = op[2]
        elif op[0] == "blk":
            dut.tx_done.value = 0
            dut.blk_info.value = 1; dut.rec_w.value = op[1]; words = list(op[2])
        else:
            dut.tx_done.value = 1; dut.tx_rec.value = op[1]
        # ---- what the store does with them
        await ReadOnly()
        evc, brc, xc = int(dut.ev_count.value), int(dut.br_count.value), int(dut.x_count.value)
        if int(dut.any.value) != int(len(exp) > len(got)):
            raise AssertionError(f"clock {cyc}: any {int(dut.any.value)} with {len(exp) - len(got)} events in the store")
        ev["ev_full"] += int(evc == EVQ); ev["br_full"] += int(brc == BRQ); ev["x_full"] += int(xc == XRQ)
        if evc > EVQ or brc > BRQ or xc > XRQ:
            raise AssertionError(f"clock {cyc}: counts {evc} / {brc} / {xc} above the depths")
        want = int(op is not None and op[0] == "tx" and evc < EVQ - 2 and brc < BRQ and xc > XRQ - 4)
        if int(dut.x_wait.value) != want:
            raise AssertionError(f"clock {cyc}: x_wait {int(dut.x_wait.value)} with {evc} events, {brc} block records, {xc} words")
        if op is not None:
            pushed = True
            if op[0] == "sb":
                exp.append((2, op[1], op[2]))
            elif op[0] == "blk":
                exp.append((1, op[1], op[2]))
            elif int(dut.tx_ack.value):
                exp.append((0, op[1]))
            else:
                pushed = False
                ev["tx_wait_ev"] += int(evc >= EVQ - 2); ev["tx_wait_br"] += int(brc == BRQ)
                ev["tx_wait_due"] += due; ev["tx_wait_x"] += int(not due and evc < EVQ - 2 and brc < BRQ and xc > XRQ - 4)
                if evc < EVQ - 2 and brc < BRQ and xc <= XRQ - 4 and not due:
                    raise AssertionError(f"clock {cyc}: a transform record refused with room ({evc} events, {brc} block records, {xc} words)")
            if pushed and op[0] == "tx" and due:
                raise AssertionError(f"clock {cyc}: a transform record taken before the last word of the record ahead of it")
            if pushed:
                ops.pop(0); ev["pushes"] += 1
                gap = 0 if prod_fast else rng.choice((0, 0, 1, 2, 5, 20))
        if int(dut.out_xv.value) and ready:
            if int(dut.out_xk.value) != len(out_words):
                raise AssertionError(f"clock {cyc}: extension word {int(dut.out_xk.value)} out, {len(out_words)} were taken")
            out_words.append(int(dut.out_x.value))
        if int(dut.out_valid.value) and ready:
            k = int(dut.out_kind.value)
            got.append((2, int(dut.out_sb_r.value), int(dut.out_sb_c.value)) if k == 2 else (1, int(dut.out_blk_e.value) << MW | int(dut.out_blk_m.value), tuple(out_words)) if k == 1 else (0, int(dut.out_tx.value)))
            out_words = []
            ev["takes"] += 1; run += 1; ev["run_max"] = max(ev["run_max"], run)
            if got[-1] != exp[len(got) - 1]:
                raise AssertionError(f"clock {cyc}: event {len(got) - 1} out is kind {got[-1][0]} {got[-1][1]:#x}, pushed kind {exp[len(got) - 1][0]} {exp[len(got) - 1][1]:#x}")
        else:
            run = 0
        await RisingEdge(dut.clk)

    if got != exp:
        raise AssertionError(f"{len(exp)} events pushed after the last flush, {len(got)} came out")
    dut._log.info(f"ev_store EVQ {EVQ} BRQ {BRQ} XRQ {XRQ} seed {seed}: " + ", ".join(f"{k} {v}" for k, v in ev.items()))
    need = {"pushes": 8 * EVQ * 8, "run_max": 8, "flushed": 2, "cut": 20, "tx_wait_due": 100}
    if (EVQ, BRQ, XRQ) == (16, 4, 8):     # the default shape: each memory binds at times
        need.update({"ev_full": 1, "br_full": 1, "tx_wait_ev": 1, "tx_wait_br": 1, "tx_wait_x": 1})
    miss = [f"{k} {ev[k]} < {v}" for k, v in need.items() if ev[k] < v]
    if not (ev["ev_full"] and ev["tx_wait_ev"]) and not (ev["br_full"] and ev["tx_wait_br"]):
        miss.append("neither memory was full with a transform record waiting")
    if miss:
        raise AssertionError("the stimulus did not reach: " + "; ".join(miss))
    dut._log.info(f"OK: {{'evq': {EVQ}, 'brq': {BRQ}, 'seed': {seed}, 'pushes': {ev['pushes']}, 'takes': {ev['takes']}, 'ev_full': {ev['ev_full']}, 'br_full': {ev['br_full']}, 'tx_wait_x': {ev['tx_wait_x']}, 'tx_wait_due': {ev['tx_wait_due']}, 'cut': {ev['cut']}}}")   # the nightly counts a bench by its OK line
