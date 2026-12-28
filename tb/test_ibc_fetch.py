"""Fuzz the block copy loader (rtl/ibc_fetch.sv) against a plain picture: random copies (every luma and chroma size, any
start column, half samples in x, any row range), back to back or with gaps, the patch buffers busy at random. Checks that
every word the filter reads is written once with the picture's samples in the columns it uses (mc_filt's geometry:
word 0 at x0, or at x0 - 3 with a half sample), that done comes with a request's last write, that no more than the reads
its columns need are made, that a waiting request is taken the clock after the last read of the one before, and none while its
patch buffer is still read. Now and then a reset in the middle of requests: nothing of them may come out after it.
Env: IF_REQS (default 3000), IF_SEED."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, FallingEdge

from px import PMASK, PW


def sample(p, x, y):
    return (x * 2654435761 ^ y * 40503 * 65537 ^ p * 977) >> 7 & PMASK


@cocotb.test()
async def ibc_fetch_vs_picture(dut):
    rng = random.Random(int(os.environ.get("IF_SEED", "1")))
    n_req = int(os.environ.get("IF_REQS", "3000"))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.rst.value = 1; dut.req_valid.value = 0; dut.buf_busy.value = 0; dut.fb_rdata16.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst.value = 0
    W, H = 1 << len(dut.fb_x), 1 << len(dut.fb_y)
    todo, given, open_, pipe = n_req, None, [], [None, None]
    st = {"requests": 0, "half": 0, "samples": 0, "reads": 0, "writes": 0, "clocks": 0, "busy_waits": 0, "back_to_back": 0}
    after_last = False; reads_left = 0; idle = 0; st["resets"] = 0
    while todo or given or open_:
        if open_ and rng.random() < 0.01:                     # one clock is enough: the reads on their way are forgotten
            dut.rst.value = 1; dut.req_valid.value = 0
            for _ in range(rng.choice([1, 1, 2, 5])):
                await RisingEdge(dut.clk); await FallingEdge(dut.clk)
                dut.fb_rdata16.value = rng.getrandbits(16 * PW)
            dut.rst.value = 0; todo += given is not None; given = None; open_ = []; pipe = [None, None]; after_last = False; reads_left = 0; idle = rng.choice([0, 5]); st["resets"] += 1
        # drive at the falling edge
        if given is None and todo:
            if idle:
                idle -= 1
            else:
                w, h = rng.choice([4, 8, 8, 8, 16, 32, 64]), rng.choice([4, 8, 8, 16, 32, 64])
                hx = rng.random() < 0.25
                lo = rng.randrange(3, 3 + h); hi = rng.randrange(lo + 1, 4 + h + (rng.random() < 0.3))
                if rng.random() < 0.6:
                    lo, hi = 3, 3 + h
                x0 = rng.choice([0, W - w - hx, rng.randrange(W - w - hx + 1), rng.randrange(W - w - hx + 1), rng.randrange(W - w - hx + 1)])
                given = dict(p=rng.randrange(3), x0=x0, y0=rng.randrange(H - h - 1), w=w, hx=int(hx), lo=lo, hi=hi, buf=rng.randrange(2))
                g = given
                dut.req_plane.value = g["p"]; dut.req_x0.value = g["x0"]; dut.req_y0.value = g["y0"]; dut.req_w.value = w; dut.req_hx.value = g["hx"]
                dut.req_r_lo.value = lo; dut.req_r_hi.value = hi; dut.req_buf.value = g["buf"]
        dut.req_valid.value = int(given is not None)
        busy = rng.randrange(4) if rng.random() < 0.15 else 0
        dut.buf_busy.value = busy
        await ReadOnly()
        st["clocks"] += 1
        ready = int(dut.req_ready.value)
        if given is not None and after_last and not (busy >> given["buf"] & 1):
            assert ready, "a waiting request is not taken behind the last read"
            st["back_to_back"] += 1
        assert not ready or not busy >> int(dut.req_buf.value) & 1, "ready with the request's patch buffer still being read"
        after_last = False
        # the read port: two clocks later
        rd = None
        if int(dut.fb_re.value):
            p, x, y = int(dut.fb_plane.value), int(dut.fb_x.value), int(dut.fb_y.value)
            assert x % 16 == 0
            rd = sum(sample(p, x + i, y) << (PW * i) for i in range(16)); st["reads"] += 1
            reads_left -= 1; assert reads_left >= 0, "more reads than the request needs"
            after_last = reads_left == 0
        # patch writes
        if int(dut.patch_we.value):
            assert open_, "a patch write of a request that a reset ended"
            r = open_[0]; st["writes"] += 1
            row, w4, n = int(dut.patch_row.value), int(dut.patch_w4.value), int(dut.patch_n.value) + 1
            assert int(dut.patch_buf.value) == r["buf"] and w4 % 4 == 0
            dq = int(dut.patch_dq.value); y = r["y0"] + row - 3; x00 = r["x0"] - 3 * r["hx"]
            for k in range(n):
                assert (row, w4 + k) in r["need"], f"word {w4 + k} of row {row} written twice or not asked for: {r}"
                r["need"].remove((row, w4 + k))
                for i in range(4):
                    x = x00 + 4 * (w4 + k) + i
                    if r["x0"] <= x < r["x0"] + r["w"] + r["hx"]:
                        got = dq >> (PW * (4 * k + i)) & PMASK
                        assert got == sample(r["p"], x, y), f"{r}: row {row} x {x}: {got:x}, picture {sample(r['p'], x, y):x}"
                        st["samples"] += 1
        if int(dut.done.value):
            assert open_, "done for a request that a reset ended"
            assert not open_[0]["need"], f"done with {len(open_[0]['need'])} words missing: {open_[0]}"
            open_.pop(0)
        else:
            assert not open_ or open_[0]["need"], "the last word is written and no done"
        if given is not None and ready:
            g = given; nw = (g["w"] + 3) // 4 + 2 * g["hx"]
            g["need"] = {(r, k) for r in range(g["lo"], g["hi"]) for k in range(nw)}
            s = (g["x0"] - 3 * g["hx"]) % 16; one = s + g["w"] + 4 * g["hx"] <= 16
            reads_left = (g["hi"] - g["lo"]) * (1 if one else (nw + 3) // 4 + (s != 0))
            open_.append(g); given = None; todo -= 1; st["requests"] += 1; st["half"] += g["hx"]
            idle = rng.choice([0, 0, 0, 1, 7])
        elif given is not None and busy >> given["buf"] & 1:
            st["busy_waits"] += 1
        await RisingEdge(dut.clk)
        await FallingEdge(dut.clk)
        dut.fb_rdata16.value = pipe[0] if pipe[0] is not None else rng.getrandbits(16 * PW)
        pipe = [rd, None]
    assert min(st.values()) > 0, st
    print("OK:", st)
