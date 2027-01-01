# What a find_mv_stack call costs, and reading ahead (K60-209)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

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

## Measured: the Nocturne frame

NocturneDance-aom-ra-1t frame 41 again with the counters (branch `k60-209` `60040de`, run `k209-noct-f41` 2026-12-20,
PASS, 4,491,225 clocks as before; `tools/mvs_calls.py --engine 0 ~/logs/k94/k209-noct-f41.syntax.csv` on atium):
11,201 calls, 1,468,787 busy clocks, **131.1 a call** (133.1 as blk_syntax waits).

| group | clocks | share | a call |
|---|---:|---:|---:|
| temporal candidates | 746,073 | 50.8 % | 66.6 |
| spatial reads | 373,321 | 25.4 % | 33.3 |
| sort | 130,313 | 8.9 % | 11.6 |
| phase setup | 112,010 | 7.6 % | 10.0 |
| fixed | 100,654 | 6.9 % | 9.0 |
| extra search | 6,416 | 0.4 % | 0.6 |

- Temporal: 10.60 positions a call, 9.30 read for the first list, 3.21 for the second (a third of the calls are
  compound: `M_GM_A` 1.33 a call), 7.90 added. Half of every call.
- **mv_mem reads by scan phase, a call**: row -1 1.06, col -1 1.06, top-right 0.97, top-left 0.98, row -3 1.06,
  col -3 1.06, row -5 1.05, col -5 1.06. A scan reads one position; a second position happens in about one scan of
  seventeen. So the reader predicts "the scan ends after its first position" and restarts on the rare continuation;
  the walk at the smallest step is not needed.
- Sort is 11.6 clocks a call here (6.0 on the small streams): more candidates found.
- Calls by length (16-clock classes; share, running share): two groups, single-reference calls around 80 to 127 and
  a tail to 270.

```
 64    47   0.4 %   0.4 %      160   909   8.1 %  80.5 %
 80  2574  23.0 %  23.4 %      176   444   4.0 %  84.5 %
 96  3376  30.1 %  53.5 %      192   530   4.7 %  89.2 %
112  1429  12.8 %  66.3 %      208   742   6.6 %  95.8 %
128   305   2.7 %  69.0 %      224   362   3.2 %  99.1 %
144   379   3.4 %  72.4 %      240    90   0.8 %  99.9 %
                               256    14   0.1 % 100.0 %
```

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
   clocks of latency once per continuation, what every position costs today. Chosen on the Nocturne figures above
   (1.06 reads a scan); the alternative, walking every scan at its smallest step and skipping what the previous entry
   covers, would issue up to 16 reads for a scan that nearly always needs one.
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

Cost on the chip: no memory change; the valid bits of the two pipelines, the reader's phase and offset, and the
scan geometry decoded from the phase twice (the scan in use, the scan being read).

Measured (`bin/chip_synth.sh mv_stack`, Nangate45, the module as its own top with `repair_timing`, before layout;
atium `~/chip/k209/mv_stack-{before,after}`, 2026-12-20; the bar is 3.03 ns):

| | needed | clock | cells | area |
|---|---:|---:|---:|---:|
| before (`8674f0b` tree) | 1.998 ns | 500 MHz | 35,748 | 51,538 um2 |
| read-ahead (`c71dc10`) | 2.085 ns | 480 MHz | 36,167 | 52,049 um2 |

+1.0 % area (about 0.6 k NAND2-equivalents), +0.087 ns. The worst path moved: before, the global motion sum
(`g_p3` to `gmv_row`); now `gbig1_q` to `st0_col[0]`, the candidate into the stack. Both far inside the bar.

Verification: outputs are bit for bit the same, so `tb/test_mv_stack.py` (fuzz against `tile_model.find_mv_stack`)
is the first rung, then the inter suites, the nightly, the gate-level replay. The result is reported as measured
clocks a call from the same counters on the same streams and on the Nocturne frame, and that frame's clocks.

## Result (as built, `c71dc10`)

(Since K60-41 `M_SORT_END`, `M_EX_NEXT`, `M_CTX`, `M_DONE` and the `M_GM_*` states are gone and a call takes 28 clocks;
since K60-231 the spatial reads begin with the block, before `start`, into a store of eight entries, and it takes 23.3:
docs/tile-engine-loop.md.)

One state uses the scans' entries (`M_SCAN`), one covers the temporal adds (`M_TPL`); `M_PH`, `M_ISSUE`, `M_WAIT`,
`M_WAIT2`, `M_PROC` and the nine `M_TPL_*` states are gone. A slot goes out for every scan, also one the block does not
have or whose position is outside the tile (one clock, nothing used). The simulation stops if an entry arrives outside
`M_SCAN` or a temporal candidate is added outside `M_TPL`.

| run | calls | clocks a call before | after |
|---|---:|---:|---:|
| `tb/test_mv_stack.py`, 200 seeds, against the model (PASS) | 5,854 | 79.5 | 37.2 |
| small inter streams in the decoder (`k209-s1` / `k209-s3`, both PASS) | 841 | 104.7 | 36.0 |

Small streams, a call after: scan slots 10.5, temporal 8.2, fixed 8.0, sort 6.0, extra search 3.4. Their tile rows:
inter_obmc_8bit frame 7 65,382 -> 50,647 clocks, frame 6 30,404 -> 27,639, frame 4 33,569 -> 31,364; the frames where
reconstruction sets the pace move by 70 to 560 clocks. The Nocturne frame: to be added when its run ends.

Not proposed: a wider mv_mem word or a second read port. The measurement above gives no reason for it; it would be
looked at again only if long side-by-side scans dominate on real 4K streams.
