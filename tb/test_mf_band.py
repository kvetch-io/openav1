"""rtl/mf_band.sv against a table and the model's mv_projection (spec 7.9.3) (AV1-28): entries at any address, written while
others are read, with something else on the write port whenever nothing is written; seven distances from -128 to 127, new ones
between two frames; vectors and distances often at the ends of their ranges, projections next to a tie or the clip; reads one a clock or with gaps, each answered three
clocks later, reference 7 (none) and positions without a vector among them. Env: MB_READS (40000), MB_SEED."""
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

sys.path.insert(0, str(Path(__file__).resolve().parent))
import av1_tables as T                                 # noqa: E402
import seq_model as sm                                  # noqa: E402
from host_regs import mf_dst_word, mf_ent               # noqa: E402

projection = next(c.__dict__["mv_projection"].__func__ for c in vars(sm).values() if isinstance(c, type) and "mv_projection" in c.__dict__)


@cocotb.test()
async def against_the_model(dut):
    rng = random.Random(int(os.environ.get("MB_SEED", "1"))); total = int(os.environ.get("MB_READS", "40000"))
    R, C = 1 << int(dut.MFL2R.value), 1 << int(dut.MFL2C.value); top = 1 << len(dut.rd_y8)
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    n = dict(reads=0, none=0, empty=0, clipped=0, beside=0)
    table = {}                                          # (row, column) modulo the band -> (vector, distance)
    dut.we.value = 0; dut.rd_en.value = 0; dut.dst_dist.value = 0
    comp = lambda: rng.choice([rng.randint(-4095, 4095), rng.randint(-4095, 4095), rng.randint(-40, 40), 4095, -4095, 0])
    def hard(den):
        """A component whose projection toward one of the references lies next to a tie of the rounding, or next to the clip"""
        k = abs(max(-31, min(31, rng.choice(dst))) * T.Div_Mult[den])
        if k and rng.random() < 0.5 and 16383 * 16384 // k < 4095:
            v = 16383 * 16384 // k + rng.randint(-1, 2)
        else:
            v = min((rng.randint(1, 4095) for _ in range(80)), key=lambda v: abs(v * k % 16384 - 8192))
        return rng.choice([-1, 1]) * min(4095, v)

    def entry():
        mv, den = plain()
        return ((hard(den), hard(den)), den) if den and rng.random() < 0.3 else (mv, den)
    plain = lambda: ((comp(), comp()), rng.choice([0, 1, 1, 2, 31, rng.randint(1, 31), rng.randint(1, 31)]))
    anywhere = lambda: (rng.randrange(top), rng.randrange(top))
    while n["reads"] < total:
        dst = [rng.choice([rng.randint(-128, 127), rng.randint(-34, 34), rng.randint(-34, 34), -128, -32, -31, 31, 32, 127]) for _ in range(7)]
        dut.dst_dist.value = mf_dst_word(dst)
        due = [None] * 3; landing = None; known = []
        for i in range(2003):
            last = i >= 2000                            # the answers still under way, nothing new
            we = not last and rng.random() < 0.4; w = anywhere(); e = entry()
            dut.we.value = int(we); dut.w_y8.value, dut.w_x8.value = w; dut.w_ent.value = mf_ent(*e) if e[1] else rng.getrandbits(26) << 5
            q = rng.choice(known) if known and rng.random() < 0.8 else anywhere(); q = (q[0] % R + R * rng.randrange(top // R), q[1] % C + C * rng.randrange(top // C))
            at = (q[0] % R, q[1] % C); ref = rng.randrange(8)
            re = not last and at in table and at != landing and rng.random() < 0.8     # never an entry still in the write register
            dut.rd_en.value = int(re); dut.rd_y8.value, dut.rd_x8.value = q; dut.rd_ref.value = ref
            await RisingEdge(dut.clk); await Timer(1, "ns")
            due.append((at, ref, table[at]) if re else None)
            landing = None
            if we:
                landing = (w[0] % R, w[1] % C); table[landing] = e; known = known[-30:] + [w]; n["beside"] += re
            due.pop(0); a = due[0]
            if a:
                at, ref, (mv, den) = a; ok = den != 0 and ref != 7
                assert int(dut.rd_valid.value) == ok, f"{at} toward {ref}: valid {int(dut.rd_valid.value)}, entry {mv}, {den}"
                n["reads"] += 1; n["none"] += ref == 7; n["empty"] += den == 0
                if ok:
                    want = projection(mv, dst[ref], den); got = [dut.rd_row.value.to_signed(), dut.rd_col.value.to_signed()]
                    assert got == want, f"{at} toward {ref}: {mv} * {dst[ref]} / {den} = {got}, the model says {want}"
                    n["clipped"] += 16383 in map(abs, want)
    assert all(v > total // 100 for v in n.values()), n
    dut._log.info(f"OK: {n}")
