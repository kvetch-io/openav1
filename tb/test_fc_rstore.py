"""rtl/fc_rstore.sv (the chain's row store: a block-organised mirror of reconstruction's frame-memory writes, a slot for each of the
last 16 superblocks of 128 or 64 of 64) against a plain picture kept by the test. Superblock rows are written one after another as
reconstruction writes them (aligned groups of four with lane enables: whole groups, single samples, pairs; samples written twice), in
a random order inside the row and for all planes; after each row random blocks of that row and of older rows that still have their
slots are read back through the band interface (row0 + bk_row) and compared, all planes at once and one at a time.
After a row's groups, writes of an aligned run of 16 samples with one enable a sample (we16, K60-139) go over parts
of it, alone or beside a chroma-lane write when the run is luma.
Reconstruction's own read port (rc_*, K60-254) is read all along: while the row is written (the answer two clocks
after the request, with every write of an earlier clock and none of a later one) and while the chain reads blocks of
other rows in other banks, single samples, groups of four and runs of 16 of which some groups are not asked for; killed requests must
leave the chain alone. Not asked: a word in the clock it is written in (reconstruction never does; the memory's own check stops on it).
Every superblock row lies somewhere else in the widest picture's columns (AV1-28), and the place of its column 0 (wbase) goes with it.
Env: RS_SEED, RS_ROWS (superblock rows beyond what the slots hold, default 3), RS_W (luma width, default 144), RS_SUB, RS_WHOLE (the
parameters SUB and WHOLE of the build: with SUB = 0 the formats 4:4:4 and 4:2:2 too)."""
import os
import random
import cocotb
from px import PMASK, PW
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer

NETLIST = "TS_NETLIST" in os.environ       # tools/fault_run.py: the ports for dec_top's simulation-only comparison are not there


@cocotb.test()
async def fc_rstore_vs_picture(dut):
    rng = random.Random(int(os.environ.get("RS_SEED", "1")))
    more = int(os.environ.get("RS_ROWS", "3")); W = int(os.environ.get("RS_W", "144"))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("we", "be", "wplane", "wx", "wy", "wdata", "we_c", "we_d", "row0", "bk_re", "bk_row", "bk_col", "bk_slot", "wbase", "sb128", "ssx", "ssy", "rc_ph", "we16", "be16", "wplane16", "wx16", "wy16", "wdata16", "rc_re", "rc_r16", "rc_col", "rc_plane", "rc_x", "rc_y", "rc_kill"):
        if s != "row0" or not NETLIST: getattr(dut, s).value = 0
    await ClockCycles(dut.clk, 2); await Timer(1, "ns")
    stats = dict(taken_back=0, chroma_on_a=0, wide=0, wide_with_lane=0, writes=0, partial=0, blocks=0, old_rows=0, together=0, second=0, lane=0, lane_with_luma=0, rc_writing=0, rc_chain=0, rc_killed=0, held=0, beside=0, runs=0, longest=0, rc_after_write=0, rc_col=0)
    sub, whole = int(os.environ.get("RS_SUB", "1")), int(os.environ.get("RS_WHOLE", "0"))
    slw = len(dut.bk_slot) // 3
    for ssx, ssy, sb in ((1, 1, 64), (1, 1, 128)) if sub else ((1, 1, 64), (1, 0, 64), (0, 0, 64), (1, 1, 128), (0, 0, 128)):
        dut.ssy.value = ssy; dut.ssx.value = ssx; dut.sb128.value = int(sb == 128)
        nw = (W + sb - 1) // sb                               # superblocks in a row
        places = 1 << (slw if sb == 64 else slw - 2)
        keep = min(places // nw, 1 << (len(dut.wy) - (6 if sb == 64 else 7)))          # rows whose slots are all still theirs
        n_sb = min(keep + more, (1 << len(dut.wy)) // sb)
        span = 1 << (len(dut.wx) - (6 if sb == 64 else 7))    # superblock columns of the widest picture
        for s in ("we", "we_c", "we_d", "we16", "bk_re", "rc_re"):
            getattr(dut, s).value = 0
        await ClockCycles(dut.clk, 3); await Timer(1, "ns")
        pw = [W, W >> ssx, W >> ssx]; sbh = [sb, sb >> ssy, sb >> ssy]
        base = {}                                             # the slot column 0 of a row would have
        def slot(r, x, p):
            return ((r * span if whole else base[r]) + (x << (ssx if p else 0)) // sb) % places
        def words(p, y, g, n=1):
            return {(p, y, g + i) for i in range(n)}
        written = set()                                       # the words (groups of four) written in this clock
        pic = [dict() for _ in range(3)]                      # (y, x) -> sample
        rcq = []                                              # reconstruction's reads in flight: [clocks to go, plane, x, y, r16, expected]

        def rc_ask(p, x, y, r16, kill=False):
            """A read request with the writes now on the ports; what the picture holds after them is NOT yet visible
            to it, so the caller asks before it books the clock's writes."""
            col = not r16 and rng.random() < 0.4              # the last column of the 4x4 block instead (the left edge's read)
            if col:
                x |= 3; y &= ~3
            dut.rc_col.value = int(col)
            dut.rc_re.value = 1; dut.rc_r16.value = int(r16); ph = rng.choice([15, 15, 8, 1, 6, 12]) if r16 else 15; dut.rc_ph.value = ph; dut.rc_plane.value = p; dut.rc_x.value = x; dut.rc_y.value = y
            n, x0 = (16, x & ~15) if r16 else (4, x & ~3)
            if col:
                rcq.append([2, p, x, y, "col", None if kill else [pic[p].get((y + i, x)) for i in range(4)], {w for i in range(4) for w in words(p, y + i, x // 4)}]); stats["rc_col"] += not kill
                return
            rcq.append([2, p, x, y, r16, None if kill else [pic[p].get((y, x0 + i)) if not r16 or ph >> (i // 4) & 1 else None for i in range(n)], words(p, y, x0 // 4, n // 4)])

        async def clk():
            """A clock; then the answers due. A read of a word written in this clock is taken back."""
            if rcq and rcq[-1][0] == 2 and rcq[-1][6] & written:
                rcq.pop(); dut.rc_re.value = 0; stats["taken_back"] += 1
            written.clear()
            await RisingEdge(dut.clk); await Timer(1, "ns")
            dut.rc_re.value = 0
            dut.rc_kill.value = int(any(q[0] == 2 and q[5] is None for q in rcq))
            await Timer(1, "ns")
            for q in rcq:
                q[0] -= 1
            while rcq and rcq[0][0] == 0:
                (_, p, x, y, r16, e, _) = rcq.pop(0)
                if e is None:
                    continue
                v = int(dut.rc_rcol.value) if r16 == "col" else int(dut.rc_rdata16.value) if r16 else int(dut.rc_rdata4.value)
                for i, w in enumerate(e):
                    assert w is None or (v >> (PW * i)) & PMASK == w, f"sb{sb} ssy{ssy} reconstruction's read, plane {p} x {x} y {y} r16 {r16}: sample {i} = {(v >> (PW * i)) & PMASK}, written {w}"
                if not r16 and e[x & 3] is not None:
                    assert int(dut.rc_rdata.value) == e[x & 3], f"rc_rdata plane {p} x {x} y {y}"
        X = {}                                                # where in the widest picture each superblock row's columns lie
        for r in range(n_sb):
            X[r] = sb * rng.randrange(span - nw + 1); base[r] = (r * nw - X[r] // sb) % places
            dut.wbase.value = sum(base[q] << (slw * (q % 4)) for q in range(max(0, r - 3), r + 1))
            XP = lambda rr, p: X[rr] >> (ssx if p else 0)          # the same in the plane's samples
            todo = []
            for p in range(3):
                for y in range(r * sbh[p], (r + 1) * sbh[p]):
                    for g in range(pw[p] // 4):
                        kind = rng.random()
                        if kind < 0.7:
                            todo.append((p, y, g, 0xF))
                        elif kind < 0.85:
                            todo.append((p, y, g, 0x3)); todo.append((p, y, g, 0xC))
                        else:
                            for i in rng.sample(range(4), 4):
                                todo.append((p, y, g, 1 << i))
                        if rng.random() < 0.1:
                            todo.append((p, y, g, rng.randrange(1, 16)))   # a second write over some of the samples
            # reconstruction's order is not raster: shuffle, keeping the writes to one group in their order
            keyed = {}
            for i, t in enumerate(todo):
                keyed.setdefault(t[:3], []).append(t)
            groups = list(keyed.values()); rng.shuffle(groups)
            # Two streams of writes a clock: reconstruction's (port a) and the chroma lane's
            # (port c, with its second word d: chroma planes only). In a cycle in which the lane writes, port a writes
            # luma or nothing; chroma groups also come through port a in cycles without the lane.
            lum = [t for grp in groups for t in grp if t[0] == 0]
            chr_ = [t for grp in groups for t in grp if t[0] != 0]

            def drive(t, first, second=None):
                """One write on a port pair: first = (we, be, plane, x, y, data) signal names, second (the chroma lane's) likewise, of the same plane and line."""
                (p, y, g, be) = t
                d = [rng.getrandbits(PW) for _ in range(4)]
                getattr(dut, first[0]).value = 1; getattr(dut, first[1]).value = be; getattr(dut, first[2]).value = p
                getattr(dut, first[3]).value = XP(r, p) + 4 * g + rng.randrange(4); getattr(dut, first[4]).value = y
                written.update(words(p, y, XP(r, p) // 4 + g))
                getattr(dut, first[5]).value = sum(v << (PW * i) for i, v in enumerate(d))
                for i in range(4):
                    if (be >> i) & 1:
                        pic[p][(y, XP(r, p) + 4 * g + i)] = d[i]
                stats["writes"] += 1; stats["partial"] += be != 0xF
                if second and g + 1 < pw[p] // 4 and rng.random() < 0.3:          # the second write of a cycle: the next group, all lanes
                    d2 = [rng.getrandbits(PW) for _ in range(4)]
                    getattr(dut, second[0]).value = 1; written.update(words(p, y, XP(r, p) // 4 + g + 1)); getattr(dut, second[1]).value = XP(r, p) + 4 * (g + 1); getattr(dut, second[2]).value = sum(v << (PW * i) for i, v in enumerate(d2))
                    for i in range(4):
                        pic[p][(y, XP(r, p) + 4 * (g + 1) + i)] = d2[i]
                    stats["second"] += 1

            A = ("we", "be", "wplane", "wx", "wy", "wdata")
            C = ("we_c", "be_c", "wplane_c", "wx_c", "wy_c", "wdata_c"); D = ("we_d", "wx_d", "wdata_d")
            last = None
            while lum or chr_:
                for sig in ("we", "we_c", "we_d"):
                    getattr(dut, sig).value = 0
                # reconstruction reads something of the row it is writing (what is there before this clock's writes);
                # often near the last write, to meet it in the write register
                if rng.random() < 0.6:
                    if last and rng.random() < 0.5:
                        (p, y, g) = last; stats["rc_after_write"] += 1
                    else:
                        p = rng.randrange(3); y = rng.randrange(r * sbh[p], (r + 1) * sbh[p]); g = rng.randrange(pw[p] // 4)
                    kill = rng.random() < 0.1
                    rc_ask(p, XP(r, p) + 4 * g + rng.randrange(4), y, rng.random() < 0.4, kill); stats["rc_writing"] += 1; stats["rc_killed"] += kill
                last = (lum or chr_)[0][:3]
                if chr_ and rng.random() < 0.5:                   # (with luma all written, chroma comes through port a too)
                    drive(chr_.pop(0), C, D); stats["lane"] += 1
                    if lum and rng.random() < 0.7:
                        drive(lum.pop(0), A); stats["lane_with_luma"] += 1
                else:
                    on_a = not lum or (chr_ and rng.random() < 0.1); stats["chroma_on_a"] += bool(on_a); drive((chr_ if on_a else lum).pop(0), A)
                await clk()
                if rng.random() < 0.1:
                    for sig in ("we", "we_c", "we_d"):
                        getattr(dut, sig).value = 0
                    dut.wdata.value = rng.getrandbits(4 * PW)
                    await clk()
            dut.we_c.value = 0; dut.we_d.value = 0
            dut.we.value = 0
            # writes 16 samples wide over parts of the row: any plane alone, or luma beside a chroma-lane write
            for _ in range(80):
                p = rng.randrange(3); y = rng.randrange(r * sbh[p], (r + 1) * sbh[p]); run = rng.randrange(pw[p] // 16)
                be16 = rng.choice([0xFFFF, rng.randrange(1, 1 << 16), 0xF << (4 * rng.randrange(4)), 0x00FF, 0x0FF0])
                d16 = [rng.getrandbits(PW) for _ in range(16)]
                dut.we16.value = 1; dut.be16.value = be16; dut.wplane16.value = p; written.update(words(p, y, XP(r, p) // 4 + 4 * run, 4)); dut.wx16.value = XP(r, p) + 16 * run + rng.randrange(16); dut.wy16.value = y
                dut.wdata16.value = sum(v << (PW * i) for i, v in enumerate(d16))
                for i in range(16):
                    if (be16 >> i) & 1:
                        pic[p][(y, XP(r, p) + 16 * run + i)] = d16[i]
                stats["wide"] += 1
                dut.we_c.value = 0; dut.we_d.value = 0
                if p == 0 and rng.random() < 0.5:
                    pc = rng.randrange(1, 3)
                    drive((pc, rng.randrange(r * sbh[pc], (r + 1) * sbh[pc]), rng.randrange(pw[pc] // 4), rng.randrange(1, 16)), C, D)
                    stats["wide_with_lane"] += 1
                await clk()
            dut.we16.value = 0; dut.we_c.value = 0; dut.we_d.value = 0
            # one clock for the write register to empty: the chain reads a band only after its reconstruction is over, and
            # the store stops the simulation on a read of a word still in that register
            await clk()
            # read back: bands = this row and older rows that are still inside every plane's ring
            for back in sorted({0, 1, 2, 3, keep - 1, rng.randrange(keep)}):
                rr = r - back
                if rr < 0 or back >= keep:
                    continue
                near = back <= 3                               # reconstruction's own reads go three rows up at most
                if not NETLIST: dut.row0.value = (rr * sb) // 4
                for _ in range(40):
                    which = rng.choice([[0], [1], [2], [0, 1, 2], [0, 1, 2]])
                    req = {}
                    # a read of the row reconstruction is in, beside or right before the chain's in an older one; and one that
                    # is killed, of the chain's own rows
                    if back and rng.random() < 0.6:
                        p = rng.randrange(3); y = rng.randrange(r * sbh[p], (r + 1) * sbh[p])
                        rc_ask(p, XP(r, p) + rng.randrange(pw[p]), y, rng.random() < 0.5); stats["rc_chain"] += 1
                    elif near and rng.random() < 0.3:
                        p = rng.randrange(3); rc_ask(p, XP(rr, p) + rng.randrange(pw[p]), rng.randrange(rr * sbh[p], (rr + 1) * sbh[p]), rng.random() < 0.5, True); stats["rc_killed"] += 1
                    asked = None
                    if near and rng.random() < 0.4:                     # reconstruction's read lands with the chain's, in the chain's own rows: it has the bank, the chain asks again
                        p = rng.randrange(3); y = rng.randrange(rr * sbh[p], (rr + 1) * sbh[p])
                        await clk()
                        x = XP(rr, p) + rng.randrange(pw[p]); rc_ask(p, x, y, rng.random() < 0.5); await clk(); asked = (p, y, x)
                    for p in which:
                        req[p] = (rng.randrange(sbh[p] // 4), XP(rr, p) // 4 + rng.randrange(pw[p] // 4))
                    dut.bk_slot.value = sum(slot(rr, 4 * req[p][1], p) << (slw * p) for p in which)
                    steady = asked is None and not rcq and rng.random() < 0.7        # the slot a clock before the request, or with it: then the chain may be told to wait for a read in another bank
                    if steady:
                        await clk()
                    dut.bk_re.value = sum(1 << p for p in which)
                    dut.bk_row.value = sum(req[p][0] << (6 * p) for p in which)
                    cw = len(dut.bk_col) // 3
                    dut.bk_col.value = sum(req[p][1] << (cw * p) for p in which)
                    await Timer(1, "ns")
                    again = int(dut.bk_hold.value) & int(dut.bk_re.value)
                    if asked:
                        p, y, x = asked
                        same = p in which and slot(rr, x, p) % 4 == slot(rr, 4 * req[p][1], p) % 4
                        assert again == (same << p) or not same and not whole and again == 1 << p, f"bk_hold {again:03b}: reconstruction reads plane {p} line {y}, the chain {req} of superblock row {rr}"
                        stats["held"] += same; stats["beside"] += not again
                    await clk()
                    while again:
                        if rcq:                                # a read of reconstruction's comes now and may take the bank of a plane that has its data: all planes ask again
                            again = int(dut.bk_re.value)
                        dut.bk_re.value = again
                        await Timer(1, "ns")
                        more_ = int(dut.bk_hold.value) & again
                        await clk()
                        again = more_
                    dut.bk_re.value = 0
                    if not rcq and rng.random() < 0.3:         # the data is held while no read is asked (reconstruction's may come into the same bank), whatever the address
                        dut.bk_row.value = rng.getrandbits(18); dut.bk_col.value = rng.getrandbits(cw * 3); dut.bk_slot.value = rng.getrandbits(3 * slw)
                        await clk()
                    got = int(dut.bk_data.value)
                    for p in which:
                        br, bc = req[p]
                        y0 = rr * sbh[p] + 4 * br
                        v = (got >> (16 * PW * p)) & ((1 << 16 * PW) - 1)
                        for l in range(4):
                            for c in range(4):
                                g = (v >> (PW * (4 * l + c))) & PMASK
                                e = pic[p][(y0 + l, 4 * bc + c)]
                                assert g == e, f"sb{sb} ssy{ssy} plane {p} superblock row {rr} (read after row {r}): sample ({y0 + l}, {4 * bc + c}) = {g}, written {e}"
                        stats["blocks"] += 1
                    # reconstruction in the chain's bank for many clocks in a row: the chain
                    # asks all the while, is told no exactly as long as they last, and has its block in the first gap
                    if near and rng.random() < 0.1:
                        p = rng.randrange(3); br = rng.randrange(sbh[p] // 4); bc = XP(rr, p) // 4 + rng.randrange(pw[p] // 4)
                        line = rr * sbh[p] + 4 * br
                        ys = range(rr * sbh[p], (rr + 1) * sbh[p]); xs = [x for x in range(XP(rr, p), XP(rr, p) + pw[p]) if slot(rr, x, p) % 4 == slot(rr, 4 * bc, p) % 4]
                        n = rng.choice([rng.randrange(1, 12), rng.randrange(12, 60), 200])
                        dut.bk_slot.value = slot(rr, 4 * bc, p) << (slw * p); await clk()
                        rc_ask(p, rng.choice(xs), rng.choice(ys), rng.random() < 0.5); await clk()
                        dut.bk_re.value = 1 << p; dut.bk_row.value = br << (6 * p); dut.bk_col.value = bc << (cw * p); dut.bk_slot.value = slot(rr, 4 * bc, p) << (slw * p)
                        wait = 0
                        while True:
                            more = wait + 1 < n
                            if more:
                                rc_ask(p, rng.choice(xs), rng.choice(ys), rng.random() < 0.5)
                            await Timer(1, "ns")
                            no = (int(dut.bk_hold.value) >> p) & 1
                            assert no == (wait < n), f"plane {p}: bk_hold {no} after {wait} clocks of {n}"
                            await clk()
                            if not no:
                                break
                            wait += 1
                        dut.bk_re.value = 0
                        v = (int(dut.bk_data.value) >> (16 * PW * p)) & ((1 << 16 * PW) - 1)
                        for i in range(16):
                            assert (v >> (PW * i)) & PMASK == pic[p][(line + i // 4, 4 * bc + i % 4)], f"after a wait of {wait} clocks: plane {p} block ({br}, {bc}) sample {i}"
                        stats["runs"] += 1; stats["longest"] = max(stats["longest"], wait)
                    stats["old_rows"] += back > 0; stats["together"] += len(which) == 3
    assert stats["chroma_on_a"] > 1000 and stats["wide"] > 1000 and stats["wide_with_lane"] > 100 and stats["old_rows"] > 50 and stats["together"] > 50 and stats["partial"] > 1000 and stats["rc_writing"] > 10000 and stats["rc_after_write"] > 1000 and stats["rc_chain"] > 500 and stats["held"] > 200 and stats["beside"] > 200 and stats["runs"] > 50 and stats["longest"] >= 150 and stats["rc_killed"] > 500 and stats["rc_col"] > 2000, stats
    dut._log.info(f"OK: {stats}")
