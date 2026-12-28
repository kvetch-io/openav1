# Fault runs: does a block's bench notice a wrong block?

`tools/fault_run.py` (AV1-28, 2026-12-27) puts a few hundred single faults into one block, runs the block's own bench on
each, and lists the ones the bench did not notice, sorted by RTL line. [mutation-survey.md](mutation-survey.md) asked the
same question with 52 mistakes written by hand; this asks it by machine, for one block at a time.

    python tools/fault_run.py fc_out                     # the bench of tb/runner.py fc_out: 400 faults, seed 1
    python tools/fault_run.py fc_out --again             # the bench was changed: only the faults it missed
    python tools/fault_run.py --changed main -j 8        # before a merge: every block of tb/faults/blocks.txt whose RTL differs from main

The full list of options is `--help`. Results are in `build/faults_<block>/`: `report.txt`, and `results.tsv` with the input
sequence behind every "visible".

## What it does

1. Yosys reads the block as it is synthesised, removes the logic nothing depends on (otherwise a third of the faults would sit in
   it), and draws the faults over the whole block: a bit at a cell's pin inverted, stuck at 0 or 1, or flipped by a neighbour.
   All of them go into one netlist; the environment variable `MUT` says which one is live.
2. The bench runs on the RTL, and then on the netlist without a fault. Both must pass, or no fault is run. One Verilator build.
3. The bench runs once a fault and is stopped at its first failure, or as "hung" at four times the clean run's time plus 10 s.
4. For the faults the bench missed, a solver (bitwuzla) compares the block with and without the fault.

| answer | meaning |
|---|---|
| visible | an input sequence exists that shows a difference, and it is printed. A gap in the bench, or an input or an output that never matters: read it |
| harmless | proven by induction over the clock: no input sequence shows a difference. The only answer that is a proof |
| unseen | no difference within N clocks of a reset (`--depth`). **Not a proof**: one may exist later |
| open | the solver ran out of time; the report says how many clocks it got through |

Before its answers are used, the solver is asked about six faults the bench did catch. If it calls one of them harmless, the
comparison is wrong and the tool stops. If it finds none of them visible, which happens with the large arithmetic blocks (too many clocks, or
too hard), it is asked whether the wrapper's conditions can hold together at all, and the tool stops if they cannot. That is not a formality: the first
version of `tb/faults/fc_out.v` had a condition no input could meet, and "proved" all 50 missed faults harmless in two seconds.

`tb/faults/<block>.v` says what the block may assume of its inputs (`ok`) and what of an output counts (`see_<output>`: write
data only with a write enable). A condition that is too strict hides a gap. Each one in there states a rule the RTL's
header or its user gives.

A new block needs a bench `tb/runner.py` knows, a line in `tb/faults/blocks.txt`, and usually a `tb/faults/<block>.v`.

## What it does not see

- A fault is one bit at one pin. A wrong rule, a missing case or a wrong picture of the specification is not among them, and
  a bench with a wrong reference passes them all. A block whose faults are all caught is a block whose *bench looks at everything*.
- The RTL's own `$fatal` checks are not in the netlist (`SYNTHESIS` is defined). A fault only they would report counts as missed.
- 400 faults are a sample. Another `--seed` draws others.
- A block is taken alone. That its neighbours keep the conditions in `tb/faults/` is checked by the decoder's own suites.

## The blocks run so far

| block | faults | caught before | caught now | harmless (proven) | visible | unseen | open | time |
|---|---|---|---|---|---|---|---|---|
| fc_out | 400 | 331 of 400 | 365 | 20 | 3 | 6 | 6 | 12 min |
| pic_flush* | 400 | 344 of 400 | 354 | 16 | 4 | 4 | 22 | 46 min |
| ibc_fetch | 400 | 357 of 400 | 378 | 16 | 0 | 6 | 0 | 8 min |
| ibc_valid | 300 | 248 of 300 | 254 | 27 | 0 | 19 | 0 | 3 min |
| ibc_here | 200 | no bench | 178 | 22 | 0 | 0 | 0 | 1 min |
| cdf_store, cdf_rows | 398 | 203 of 300, in coef_top | 387 | 3 | 0 | 8 | 0 | 2 min |
| axi_rd_guard | 300 | 262 of 300 | 294 | 3 | 0 | 3 | 0 | 3 min |
| reg_tap | 300 | 289 of 300 | 289 | 11 | 0 | 0 | 0 | 4 min |
| msac | 400 | 316 of 400 | 350 | 28 | 5 | 2 | 15 | 12 min |
| coef_rd (in coef_top)* | 397 | 321 of 397, in coef_top | 341 | 28 | 0 | 14 | 14 | 38 min |
| fc_rstore | 299 | 280 of 299 | 286 | 12 | 0 | 0 | 1 | 18 min |
| mv_mem | 300 | 257 of 300 | 265 | 17 | 12 | 0 | 6 | 15 min |
| mf_band | 399 | 172 of 199, in mv_stack_tb | 369 | 26 | 0 | 0 | 4 | 4 min |
| cfl | 200 | 180 of 200 | 183 | 9 | 1 | 2 | 5 | 8 min |
| ipred | 200 | 160 of 200 | 163 | 22 | 0 | 3 | 12 | 27 min |
| mc_filt* | 200 | 173 of 200 | 180 | 5 | 0 | 15 | 0 | 27 min |
| itx2d, itx_row* | 200 | 175 of 200, bench half changed | 178 | 11 | 0 | 11 | 0 | 21 min |
| itx_unr | 200 | 183 of 200 | 185 | 11 | 3 | 0 | 1 | 7 min |
| all | 5493 | | 4999 | 287 | 28 | 93 | 86 | 255 min |

\* the full run, and then the last few faults with `--again` after one more change of the bench.
"Before" is the bench as it was on 2026-12-26 with an earlier draw of faults for some blocks, so compare it roughly; for pic_flush it is the bench in batch 32. The five arithmetic blocks are built as the decoder builds them (`blocks.txt`), with three workers
on a machine under load.

## The gaps, and what closed them

No run showed a bug in the RTL. What the benches did not look at before, by block:

- **fc_out**: positions of the output bursts, `busy`, the exact clock of the hold, the overflow flag, reset in the middle.
- **pic_flush**: the `beats` counter, `busy` and `pending` while rows are in hand, address bits 12 to 27 and carries into them,
  pictures wider than 420 or higher than 150 samples, some lengths of a line's last beat (21 bytes among them), the number of bursts.
- **ibc_fetch**, **ibc_valid**, **axi_rd_guard**: values beside the limits (tiles at the last column, vectors near ±2^14, far
  vectors to the right), handshakes a clock early, results held while nobody takes them.
- **msac**: symbols one after the other on both tile engines, and a probability boundary next to the held value, where the
  last bits of the comparison decide: a fault there gave a wrong symbol and passed. The bench was in no nightly suite.
- **coef_rd** (through coef_top): Golomb lengths above 6, the error for a length without an end, the transform types only
  inter blocks have (V/H ADST and FLIPADST), and bytes that come slower than they are used. With the bytes always there, a symbol
  of the end-of-block position takes an even number of clocks, and a counter that flipped back and forth while it waited was
  right each time somebody looked. With a slow feed it gives 81 for 84.
- **fc_rstore**: chroma through both read ports. The bench's header said so, and it did not happen. Columns anywhere in the
  widest picture.
- **mv_mem**: walks anywhere in 8192 rows and columns, not only near the origin.
- **cdf_store / cdf_rows**, **ibc_here**, **mf_band** had no bench of their own: `tb/test_cdf_store.py`,
  `tb/test_ibc_here.py`, `tb/test_mf_band.py` are new, small, and in the nightly unit suites.
- **reg_tap**: nothing.
- **cfl**: a start late after the last luma sample, luma far to the right of and below what is available, resets in the middle.
- **ipred**: `busy` (never looked at), the DC average of 2:1 and 4:1 blocks near the top of the range, upsampled edges in every small size.
- **mc_filt**: `busy`, `v_active`, `out_wait` (never looked at, and recon_top schedules by them), values that over- and undershoot the
  range (blocks of only the two extreme values). The bench drew its patches from an unseeded generator, so two runs were not the same test.
- **itx2d**: the clamp between the two passes in every lane (lanes 32 to 63 only a 64x32 block can bring there), every coefficient of the
  32x32 used at least once a size, `busy`, a gap between the last coefficient and the start.
- **itx_unr**: 1,440 random vectors a program clamp about half of DCT64's and ADST16's Hadamard outputs, and no more. One vector is now
  aimed at each end of each clamp (1,034 of 1,160; for the other 126, all in DCT64, no legal input was found), and at the largest value of each butterfly.

## What is left, and why

Read against the source, line by line for the "visible", more quickly for the 130 "unseen" and "open": none of them looked like a wrong
picture, but that is a reading and no proof.

- **An order or a clock nobody depends on** (the "visible"): fc_out may serve the planes in any order; msac may raise `in_ready`
  or `req_ready` a clock earlier, or after the end of the data; pic_flush may ask for a burst or end an empty row a few clocks
  sooner; mv_mem writes a value twice, or one that a later row overwrites, and the row counts of odd columns are
  asked for only where a wrong one says the same.
- **Inputs that never come**: one group of chroma at an odd column split over two clocks in fc_out (4:2:0 has one group, 4:4:4
  always two); one-dimensional transform types above 16x16 in coef_rd.
- **Bits a value never reaches**: the high bits of counters, msac's window behind the end of the data, the reset values of
  registers that are loaded before they are used. The solver calls most of these unseen or open, because it is not told the reason.
- **One bit among a thousand**: coef_rd has a flag for each of 1,024 positions, and half a minute of blocks does not
  use each flag in every way. A larger `COEF_TRIALS` finds more. The flags are all made by one line of RTL.
- **ibc_valid's unseen** are as good as proven: the block has one register stage, so four clocks from any input show all it can do.

- **The arithmetic blocks**: fraction bits a final `>> 12` drops (one wrong result in some thousand); bits that are constant because sizes and
  offsets are multiples of four; registers inverted while nobody reads them; multiplexers a later priority overrides. itx2d's clamp
  to the row range in the DC-only path can never act, nor bit 16 in the test of itx_unr's negative clamp.
- **itx_unr's three "visible" do not occur**: it has no reset, so the solver starts from any register contents, also from ones that contradict
  each other (two of them), and it is not told that a butterfly's result must fit the range (7.13.2's conformance rule; the third needs 238,312 at an input where 185,363 is the most).

## recon_top

It has no bench of its own, and a decoder run a fault is too slow: 11 frames of 88x88 took about 16 minutes with the build, on a loaded machine.
What works is a replay: recon_top's ports are written down clock by clock in one decoder run, and then recon_top alone is driven with the
recorded inputs, and every output compared in every clock (data only with its enable). That is stricter than the picture. Measured on
`test8012` of the Argon profile 0 set (four frames, 51,360 samples, 116,409 clocks): 336 s for the recording with its build, 23 MB; 12 s a replay as RTL; as a
netlist with faults 141 s for Yosys, 311 s for the build, 61 s a run; 200 faults in 60 minutes with three workers, 1.8 GB.

**77 of 200 caught**. That figure is about the stream, not about recon_top: the missed lines are largely the tools four frames do not use
(wedge and difference masks, inter-intra, global motion, palette, segmentation, the counters). More recordings with `--again` would show what no stream reaches.
The prototype is on the branch `av1-30-recon-replay` and in no suite.

## Cost, and when to run it

A run costs the block's build and (faults x the bench's own time) / workers; a fault is mostly noticed early, so a check that is quick
and wide belongs at the start of a bench (in pic_flush that and longer tests together brought the runs from 44 to 29 minutes). The table's times are with six workers on a
busy machine, solver included: about three hours for the first thirteen blocks, from one minute to three quarters of an hour.
The most memory six workers took was 8.5 GB (`--base-gb 10` for ramq).

**When: once for every changed block, before it is merged.**

    python tools/fault_run.py --changed main -j 8

This runs the blocks of `tb/faults/blocks.txt` whose files differ from main, and names the changed files that have no entry. Read every
"visible"; close it in the bench, or say in the commit why it does not matter. While working on a bench, `--again` is enough, but it
does not retest what was caught before: finish with a full run. (One fault of fc_out was caught halfway and is missed by the final bench.)

Not in the nightly: a block that did not change gives the same answer every night. The benches it improved are in the nightly.

A block without a bench of its own is better given a small one than run through the whole decoder, where every fault costs a
decoder simulation: the three new benches take seconds, and their fault runs one to four minutes.
