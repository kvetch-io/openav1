# What a find_mv_stack call costs, and reading ahead (K60-209)

Why: on a one-tile inter frame the tile engine, not reconstruction, sets the frame time. NocturneDance-aom-ra-1t
frame 41 (main `8674f0b`, NBQ = 4, `bin/whatif_frame.sh --card ... TS_PERF_SYN=1`): 4,491,225 clocks, of which the block
FSM spends 1,491,189 (33.2 %) in `S_MVS_W`, waiting for `mv_stack`. That frame has 11,201 calls (`S_MVS` clocks, one a
call): **133.1 clocks a call** as blk_syntax sees it.

## Measured: where a call's clocks go

`mv_stack` has a clock counter per state (`perf_st`, as blk_syntax's), read by `tb/test_dec_host_inter.py` with
`TS_PERF_SYN=1` into `syntax.csv` (fsm `mvs`); `tools/mvs_calls.py <syntax.csv>` prints the table. Calls = `M_DONE`
clocks: `M_DONE` is entered once a call and left the clock after (`M_DONE: begin done <= 1'b1; st <= M_IDLE; end`),
and `M_CTX` = `M_CLAMP` = `M_SEL` = `M_DONE` = 841 in the run below.

Small inter streams (inter2a_8bit 2 frames, inter_obmc_8bit 8 frames, branch `k60-209`, run `k209-s1` 2026-12-20,
PASS): 841 calls, 88,038 busy clocks, **104.7 clocks a call** inside mv_stack, 106.7 as blk_syntax waits (89,720
`S_MVS_W`; start and done are each a registered pulse). By frame 92 to 134 a call.

| group | states | clocks | share | a call |
|---|---|---:|---:|---:|
| temporal candidates | M_TPL_ISSUE / WAIT0 / CAP0 / PROC0 / ADD / ADV (+ the second list's three) | 38,554 | 43.8 % | 45.8 |
| spatial reads | M_ISSUE / M_WAIT / M_WAIT2 / M_PROC | 26,491 | 30.1 % | 31.5 |
| phase setup | M_PH | 8,410 | 9.6 % | 10.0 |
| fixed | M_GM_A/B/C, M_NEAR, M_CTX, M_CLAMP, M_SEL, M_DONE | 6,734 | 7.6 % | 8.0 |
| sort | M_SORT_END, M_SORT | 5,009 | 5.7 % | 6.0 |
| extra search | M_EXTRA, M_EX_*, M_FILL | 2,840 | 3.2 % | 3.4 |

States, largest first (clocks, share of busy, a call):

```
M_PH          8410   9.6 %  10.00      M_TPL_ADD     4598   5.2 %   5.47
M_TPL_ADV     7186   8.2 %   8.54      M_SORT_END    3189   3.6 %   3.79
M_TPL_ISSUE   7186   8.2 %   8.54      M_SORT        1820   2.1 %   2.16
M_ISSUE       6937   7.9 %   8.25      M_GM_A/B/C     843   1.0 %   1.00  (each; 2 compound calls)
M_TPL_CAP0    6523   7.4 %   7.76      M_NEAR/CTX/CLAMP/SEL/DONE  841  1.0 %  1.00  (each)
M_TPL_PROC0   6523   7.4 %   7.76      M_EX_ISSUE     736   0.8 %   0.88
M_TPL_WAIT0   6523   7.4 %   7.76      M_EX_WAIT/WAIT2/P0/P1/NEXT  342  0.4 %  0.41  (each)
M_PROC        6518   7.4 %   7.75      M_EXTRA        197   0.2 %   0.23
M_WAIT        6518   7.4 %   7.75      M_FILL         195   0.2 %   0.23
M_WAIT2       6518   7.4 %   7.75
```

What the figures say:

- **The scans are short.** 7.75 mv_mem reads a call over eight spatial scans (row -1, col -1, top-right, top-left,
  rows -3 / -5, cols -3 / -5): about one position a scan. A scan that reads several positions side by side is rare
  here, so reading several 4x4 entries in one memory access (a wider word or more ports) would buy little. What costs
  is that every read is alone: address, two clocks of memory, one register, one clock of use, and only then the next
  address. 4 clocks a position, plus a clock of M_PH between scans.
- **The temporal candidates cost more than the spatial ones**: 8.54 positions a call at 5 clocks (issue, wait,
  capture, project, advance) and a sixth for the 5.47 that are added. Their positions do not depend on what is read.
- Sort, the extra search and the fixed states together are 17 clocks a call.

Not yet known, and measured next (counters `perf_rd`, `perf_len`, fsm `mvs_rd` / `mvs_len`): reads per scan phase and
the distribution of call lengths on the Nocturne frame, whose calls are longer (133 against 107) and whose blocks are
a 4K encoder's, not a test stream's.

## Design: read ahead, use in order

The memories stay as they are (one read port each, mv_mem answering two clocks after the address, the motion field
band one). What changes is that addresses no longer wait for answers.

1. **Spatial reads issued back to back.** The first position of every scan depends only on the block (r, c, size),
   so the address generator walks them one a clock: row -1, col -1, top-right, then later top-left, row -3, col -3,
   row -5, col -5. Each address carries a tag down the three stages the read already has (wait, wait, `ent_q`):
   phase, and "first of its scan". The stack update is today's `M_PROC` logic on `ent_q`, one entry a clock, in the
   spec's order, so the stack, the weights and the FoundMatch folding (now done when a scan's last entry is used, not
   in M_PH) come out the same. The registers of timing rung 2b (the entry registered before the candidate compare)
   stay where they are.
2. **A scan that goes on** (`i + cand_len < end4`, known when its entry is used) drops the reads behind it and the
   generator restarts at the scan's next position, then continues with the following scans. That costs the three
   clocks of latency once per continuation, what every position costs today. If `perf_rd` on Nocturne shows long
   scans to be common, the generator instead walks the scan at its smallest step (1, 2 when far, 4 for 64-wide blocks)
   and positions the previous entry already covers are skipped as they arrive: no restart, at most 16 reads.
3. **Temporal reads in a stream.** Positions and their validity are known from the block alone: one address a clock
   into the band (two for a compound block, one per list), capture, project (`lower_prec` into `tc_*`), add: the
   stages of today (timing rung 7 keeps its register), each position following the last by one clock instead of five.
4. **The two memories overlap.** The band's reads start while the top-right read is in flight, so the first temporal
   candidate is ready the clock after M_NEAR; mv_mem's reads for top-left and the far scans start while the last
   temporal positions are in flight. The starts are timed from counts known in advance, so nothing read early has
   to be stored: no queue of entries (an `mv_ent_t` is 85 bits).
5. **Global motion (3 clocks a list) runs under the first reads' latency**; a compound block holds the first use
   until the second list's vector is there.
6. Sort, extra search, contexts and clamp are left alone in this step (17 clocks a call here). `M_CTX` and `M_CLAMP`
   read different registers and could share a clock; the extra search can use the same issue-ahead reader later.

Cost on the chip: no memory change; the tag registers (phase, first, valid, three stages), the generator's position
mux, a second small pipeline of tags for the band. To be measured, not assumed: block-level Nangate45 synthesis of
`mv_stack` before and after (clock and gates), per the chip-clock-before-merge rule.

Verification: outputs are bit for bit the same, so `tb/test_mv_stack.py` (fuzz against `tile_model.find_mv_stack`)
is the first rung, then the inter suites, the nightly, the gate-level replay. The result is reported as measured
clocks a call from the same counters on the same streams and on the Nocturne frame, and that frame's clocks.

Not proposed: a wider mv_mem word or a second read port. The measurement above gives no reason for it; it would be
looked at again only if long side-by-side scans dominate on real 4K streams.
