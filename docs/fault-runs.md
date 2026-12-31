# Fault runs: does a block's bench notice a wrong block?

`tools/fault_run.py` (AV1-28, 2026-12-27) puts a few hundred single faults into one block, runs the block's own bench on
each, and lists the ones the bench did not notice, sorted by RTL line. [mutation-survey.md](mutation-survey.md) asked the
same question with 52 mistakes written by hand; this asks it by machine, for one block at a time.

    python tools/fault_run.py mv_mem                     # the bench of tb/runner.py mv_mem: 400 faults, seed 1
    python tools/fault_run.py mv_mem --again             # the bench was changed: only the faults it missed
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
comparison is wrong and the tool stops (unless the fault acts only outside the wrapper's `used`, see below: then another one is asked). If it finds none of them visible, which happens with the large arithmetic blocks (too many clocks, or
too hard), it is asked whether the wrapper's conditions can hold together at all, and the tool stops if they cannot. That is not a formality: the first
version of `tb/faults/fc_out.v` had a condition no input could meet, and "proved" all 50 missed faults harmless in two seconds.

`tb/faults/<block>.v` says what the block may assume of its inputs (`ok`) and what of an output counts (`see_<output>`: write
data only with a write enable). A condition that is too strict hides a gap. Each one in there states a rule the RTL's
header or its user gives. `used` is for a rule the decoder keeps for one build of the block while the bench goes beyond it (`sr_stream`: the segment size that goes with NL).
`tools/fault_run.py --selftest` (nightly: `fault_controls`) tries what may stop a run and what may not, with verdicts made up; `--controls 8,48` asks about faults of your choice.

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
| fc_out | 400 | 331 of 400 | 370 | 19 | 1 | 4 | 6 | 12 min |
| pic_flush with strips (2026-12-30) | 400 | 339 of 400 | 352 | 24 | 0 | 3 | 21 | |
| pic_flush, rows (until K60-266) | 400 | 344 of 400 | 359 | 23 | 1 | 4 | 13 | 47 min |
| ibc_fetch | 400 | 357 of 400 | 375 | 21 | 0 | 3 | 1 | 8 min |
| ibc_valid | 300 | 248 of 300 | 254 | 27 | 0 | 19 | 0 | 3 min |
| ibc_here | 200 | no bench | 178 | 22 | 0 | 0 | 0 | 1 min |
| cdf_store, cdf_rows | 398 | 203 of 300, in coef_top | 387 | 3 | 0 | 8 | 0 | 2 min |
| axi_rd_guard | 300 | 262 of 300 | 294 | 3 | 0 | 3 | 0 | 3 min |
| reg_tap | 300 | 289 of 300 | 289 | 11 | 0 | 0 | 0 | 4 min |
| msac | 400 | 316 of 400 | 357 | 23 | 7 | 4 | 9 | 14 min |
| coef_rd (in coef_top)* | 397 | 321 of 397, in coef_top | 341 | 28 | 0 | 14 | 14 | 38 min |
| fc_rstore | 300 | 280 of 299 | 288 | 11 | 0 | 1 | 0 | 19 min |
| mv_mem | 300 | 257 of 300 | 265 | 17 | 12 | 0 | 6 | 15 min |
| mf_band | 399 | 172 of 199, in mv_stack_tb | 369 | 26 | 0 | 0 | 4 | 4 min |
| edge_line | 200 | 185 of 200 | 186 | 14 | 0 | 0 | 0 | 2 min |
| cdef_row | 200 | 176 of 200 | 192 | 6 | 1 | 0 | 1 | 4 min |
| lf_filt | 200 | 167 of 200 | 184 | 16 | 0 | 0 | 0 | 3 min |
| cfl | 200 | 180 of 200 | 183 | 9 | 1 | 2 | 5 | 8 min |
| ipred | 200 | 160 of 200 | 163 | 22 | 0 | 3 | 12 | 27 min |
| mc_filt* (before K60-292; now below) | 200 | 173 of 200 | 180 | 5 | 0 | 15 | 0 | 27 min |
| itx2d, itx_row* (now below) | 200 | 175 of 200, bench half changed | 178 | 11 | 0 | 11 | 0 | 21 min |
| itx_unr | 200 | 183 of 200 | 185 | 11 | 3 | 0 | 1 | 7 min |
| cdf_save | 300 | new, 281 | 283 | 15 | 0 | 2 | 0 | 4 min |
| cdf_gather | 200 | new | 177 | 4 | 0 | 19 | 0 | 5 min |
| cdf_pick | 200 | new | 174 | 4 | 2 | 20 | 0 | 3 min |
| ev_store | 300 | 291 of 300 | 294 | 5 | 0 | 1 | 0 | 2 min |
| tile_fetch | 398 | 349 of 398 | 369 | 21 | 1 | 1 | 6 | 40 min |
| rf_axi_mux | 299 | 276 of 299 | 290 | 3 | 0 | 6 | 0 | 5 min |
| pic_ring with pic_slots (2026-12-30) | 299 | 240 of 299 | 253 | 15 | 0 | 22 | 9 | |
| pic_ring, rows (until K60-266) | 199 | 171 of 199 | 175 | 8 | 0 | 10 | 6 | 20 min |
| warp_setup | 200 | 151 of 200 | 167 | 16, and 17 by state | 0 | 0 | 0 | 11 min, and the states |
| recon_top, by replay | 200 | 77, one stream | 150 | not asked | | | | hours, see its section; not in the sum |
| all | 8190 | | 7496 | 421 | 29 | 160 | 84 | 359 min |

\* the full run, and then the last few faults with `--again` after one more change of the bench.
"Before" is the bench as it was on 2026-12-26 with an earlier draw of faults for some blocks, so compare it roughly; for pic_flush it is the bench in batch 32.
fc_out, pic_flush, ibc_fetch, fc_rstore, edge_line, cdef_row and lf_filt were run again on 2026-12-28 with 10-bit samples (K60-247),
four workers; for the last three "before" is the bench on 34139cd. Part of the change in fc_out, pic_flush, ibc_fetch and fc_rstore is in
`tb/faults/`: a mask still counted 12 bits a sample, and rules were missing.
The five arithmetic blocks (cfl to itx_unr) are built as the decoder builds them (`blocks.txt`), with three workers on a machine under load.

**After K60-292** (new RTL, so other faults were drawn): `lf_filt` 190 of 200 caught, 9 harmless, 1 visible; `mc_filt` 170 of 199, 25 unseen, 4 harmless. The visible one is the lowest bit
of the narrow filter's upper clamp at 10 bits. The bench does not draw samples that reach it; that the RTL is right there is proven ("Narrowed arithmetic").
None of these 25 lies on a line K60-292 changed. Five are in the tap registers in front of the changed multipliers, one in the clamp behind the blend; that the new ones do what the old ones did for every
register content is proven (`mc_filt_taps_hw8_2`). The rest are run control, scaled and warp positions, the sample picks and valid bits.

**coef_rd after K60-292**, 399 faults: 354 caught, 18 harmless, 26 unseen, 1 visible. That one was a 64x64 transform with a one-dimensional type, which the syntax does not have; the solver's
wrapper now knows (`tb/faults/coef_rd.v`). Two of the unseen were a hole: the bench never had a small block wait at a nearly full coefficient store, so `cq_room` could promise too much.
It now lets blocks of every size wait at a store as full as it may be, and checks `cq_room` in every clock before phase B: 356 of 399 caught, 18 harmless, 25 unseen, and of 40 faults on `cq_room` alone all but
12, which only change bits that are shifted out or that another bit covers. By reading the code the others change no coefficient:

| line | why nobody sees it |
|---|---|
| 160 `cq_free` bit 2 | shifted out: a block has 16 entries at least |
| 203, 241, 295 (two) | a bit that is never set |
| 211 | written again in the next state |
| 217 | not read: no coefficient follows the last |
| 230 (two), 295, 435 | a size or a state that does not exist |
| 237, 531, 536, 539, 548, 593, 602 | a register that is written again before it is read |
| 295 (two), neighbours 2 and 3 | the place of a neighbour outside the block never holds a level: `tools/level_window.py` counts it. Neighbours 0 and 1 do need the check |
| 318 | saturated: the context ends at 6 |
| 475 | unreachable: the DC sign is always the first visit |
| 525, a write during reset | `lev_ok` says which words count, and `start_b` clears it before the first read; after a reset the state is idle, so `start_b` comes first |
| `sram_1r1w` 29 | the output changes after its clock; recon_top reads it only in the clock after the pop |

**Cuts 3, 4 and 7.** `ipred`: 197 faults, 162 caught, 20 harmless, 11 open, 4 unseen. Two of the unseen are in the upper half of the new store's bypass, which
nobody reads: that row leaves a clock later, when the memory has the word. The visible one was a gap: the bench never changed the parameters while a block ran, as recon_top does when the next block waits. It does now, two clocks after every start, and catches it. `sr_stream`: below.

**`sr_stream`**, 200 faults (NL = 2, a chroma plane's build): the first run caught 156 and left six the solver could show. All six are caught now:

| fault | what it does | why the bench missed it | could it change a picture? |
|---|---|---|---|
| 28, 149, 178, in `busy` | busy is low while lines are inside, or high without one | the bench never read `busy` | yes: `fc_plane` ends a band by it. The boundary lines' upscaler has nothing else that waits for it; too early and the next band's start drops its lines, never low and the band does not end |
| 148, `act` stuck at 1 | the stage stays busy after a band | the same | the band does not end |
| 46, `w_lo + 6` without bit 7 | no more columns are taken from the 123rd on: the stage stops | NL = 2 and 1 only had pictures up to 320 samples; `sr_stream_wide` is luma's build | the decoder hangs |
| 186, a bit in the upper half of a 4-sample segment | that half should be 0 | not compared | no: `lr_bstore` does not store it, `lr_stream` passes it on with `out_n4` = 1. Checked all the same |

The bench now compares `busy` in every clock, runs bands that bring no line, has a picture of 2,100 to 4,096 samples in every 20th band at every rate, and compares the step and the first position with the model for 600 widths
(the division takes 64 clocks, far beyond the solver's 8). The RTL passed all of it as it is. Luma's first wide band is at denominator 9: two faults at the window's sample 21, read with a tap that is not 0 only by a step near 1, had been missed.

**The 27 faults left "unseen", one by one** (12 of the 200 at NL = 2, seed 1; 15 of the 200 at NL = 4, luma's build, seed 2). Three are caught now, one of them a gap of the bench;
15 are proven harmless by the solver; 7 are shown over every width; two (14 and 2) rest in part on reading. *Shown* is a solver's proof or every case tried with the fault in place; *from reading* is the code and nothing else.

| faults (NL = 2) | faults (NL = 4) | verdict | reason |
|---|---|---|---|
| | 56 | **gap, caught now** | a sample of the window read only if a column starts at the window's sample 2 and its last tap is 14 samples on; there it changes the picture. Bench: `corner`, the smallest picture for each of the eight places |
| 192, 23 | | caught now, the tool was at fault | they select two words of a one-hot multiplexer. The netlist's text let the first one win, which was the right one; gates give the OR of both. `fault_run.py` builds it as AND-OR now, for every block |
| 72, 100 | 131, 138, 145 | shown, solver | a column number or `max_x` has no such bit: at most 512 columns, `max_x` below 4,096 |
| | 55 | shown, solver | `dv_cnt` ends at 31 |
| 60 | 66 | shown, solver | `sr_err`, `dv_num`: changed only after their last use |
| 62, 105, 120 | 46 | shown, solver | `r_j`, `s_l`, `s_pos`: changed only in states that do not read them, and set again before one does |
| | 143 | shown, solver | `r_b` is 0 already when it is set to 0 |
| | 121 | shown, solver | the window's fourth column, which only 4-sample segments have; luma never does |
| | 166 | shown, solver | a column's end does not look at `r3_v`; in luma a line is two beats, so `r4_v` is high whenever that would matter. No clock changes either |
| 63, 137, 196 | 22, 51, 128, 190 | shown, all 37,552 pairs of widths | arithmetic of the step and the first position. The faulty netlist gives the model's values for every pair of plane widths of pictures 16 to 4,096 wide at every denominator. (That nothing else reads these registers is from reading) |
| 14 | | order: from reading and tried; no clock-exact proof possible | the only one that moves clocks, below |
| | 2 | half shown, half from reading | the first tap's clamp at `max_x`. Shown for all widths: no sample inside the picture has one of its first four taps beyond `max_x`. From reading: samples right of the picture are not used: `lr_stream` filters with the last one inside (`nv`), and what it leaves right of the picture in the frame memory `ref_fetch` replaces by the picture's edge |

**Fault 14, a clock less a column.** The end of a column waits for `r4_v` high instead of low, which is the clock before. The lines and their order are the same (the bench, with holds, does not see it; the next column's lines cannot
overtake, one enable moves the whole pipeline, and the taps are read before `r4`). What could depend on the clock is `fc_plane`: restoration copies the boundary lines out of `lr_bstore` without asking whether they are there. So it was tried in the
chain, with the fault in every upscaler: `fc_plane_sr`, `fc_top_sr` and `fc_top_sr_odd` pass. **How much room there is**, with the boundary lines' upscaler held back at the end of every column: 16 clocks a column pass in all three, 48 stop
`fc_plane_sr`, 96 all three, each time by `fc_plane`'s own check ("before it is written"). One clock is far inside that.
**What bounds it in every picture**: nothing can hold back the boundary lines alone (a block goes to CDEF and to `lr_bconv` in the same clock, and `u_srb`'s output is never held), so only the two upscalers' rates count. `tools/boundary_room.py`
(nightly: `boundary_room`) works them out for every height up to 2,304 from the NL in the RTL: at least 16 clocks a column in 4:2:0 chroma, 32 in luma; chroma's picture lines at NL = 4 would leave none. Measured in `fc_top` on pictures
of 512 x 72, from the write of a line to its first read: at least 48 clocks in luma and 107 in chroma, more when the block copy's reads are refused at random. Held back by 16 clocks a column nothing changes, by 24 chroma has 49 left, 40 stop it.

The bench also got bands whose input is slower than the output (85 % gaps): a fault in `w_hi` (52, NL = 4) that starts a column before its input is there had been caught or missed by the luck of the seed. The suite `sr_stream_widths`
runs all pairs of widths. Now: NL = 2 173 caught, 23 harmless by the solver, 4 as above; NL = 4 164, 31 and 5.

**How the solver got further.** From any state at all, a counter may stand where it never stands. `tb/faults/<block>.v` may now name signals inside the block (`// state:`), say what holds in every state (`inv`) and when a register is
not read (`free_<register>`). `fault_run.py` proves `inv` first and stops if it does not hold; then a fault is harmless if two states that differ in free registers only stay so and give the same outputs. `sr_stream` is the first block with one.
Tried against the faults the bench catches, all 337 of the two runs: the proof calls seven harmless, and all seven act only on the other segment size (the bench gives both builds both sizes, `fc_plane` gives luma's build only segments of 8 samples
and a chroma plane's only 4). With the size left free it calls none of them harmless; with the bench held to the build's own size (154 and 160 caught) it calls none of the caught ones harmless. The bench keeps both sizes: held to one it misses 13 faults more.
So the size is no longer part of `ok` but a rule of its own, `assign used = ...`: what the decoder keeps for this build and the bench does not. A control that is harmless with it and not without it is
named as outside, and another caught fault is asked in its place; one that is harmless either way still stops the tool. Tried with all seven as controls: none stops it. An eighth turned up, 70 at NL = 2 (the upper half of a
stored segment, which only 8-sample segments have; the plain induction finds it, the seven were counted with the state proof). Without the rule 164 is visible in 8 clocks, the others are only no longer proven harmless.

**The other blocks with AND-OR multiplexers** (2026-12-30). The change can alter a verdict only for a fault at the select of a one-hot multiplexer or in the logic between it and the registers before it. `axi_rd_guard`, `ibc_fetch`, `ibc_valid`,
`rf_axi_mux`, `cdf_store`, `cdf_rows`, `cdf_gather`, `ev_store`, `fc_rstore` and `pic_ring` have no such multiplexer, `msac` and `tile_fetch` no drawn fault in that place: their lists stand and were not rerun for it. Of `coef_rd`'s 8 such faults 7 are caught
and one is harmless, `ipred`'s 10 are all caught: what those blocks missed is not among them. `pic_flush` has none there either; its faults are run with K60-266 D. The rest was run whole:

| block | faults | caught | newly caught by the tool | newly caught by a new case | what is left |
|---|---|---|---|---|---|
| cdf_save | 300 | 283 | 0 | | 15 harmless, 2 unseen |
| cdf_pick | 200 | 176 | 2 (39, 100: two words selected at once) | | 4 harmless, 20 unseen |
| cfl | 200 | 183 | 0 | | 9 harmless, 1 visible, 2 unseen, 5 open |
| msac | 400 | 357 | 0 | 400 | 20 harmless, 6 visible, 9 unseen, 8 open |
| itx2d (ITX_UNROLL=1) | 200 | 183 | 1 (197) | 61, 99, 155, 190 | below |
| mc_filt (HW8=2) | 199 | 173 | 0 | 115, 132, 152 | below |

**Gaps closed.** The RTL passes every new case; each fault below fails the bench now and passed it before.

| fault | what it does | the new case | could it change a picture? |
|---|---|---|---|
| itx2d 61 | row 12 is lost if the last row with a coefficient is 13 | the last coefficient in every row of the larger sizes, and one in the row before | yes |
| itx2d 155 | a bit of a DC coefficient that stands alone | a lone coefficient for each of its bits | yes |
| itx2d 99, 190 | `t_less`, the clocks a block saves | the bench never read `t_less` and `t_dc` | no, clocks only |
| itx2d 13 | a bit of a product in ADST4 | twelve dense 4x4 blocks. It had been caught by the luck of the random stream, and the cases above moved the stream | yes |
| msac 400 | "the data ran out" is raised a little early or not at all | a symbol that takes 8 or 9 bits with 9 to 12 left in the tile | a good stream could be refused, or a bad one not |
| mc_filt 115 | the row counter of a scaled run goes on turning while the output FIFO is full | `scaled_run_stalls`: a scaled run behind a full FIFO | yes |
| mc_filt 152 | a tap bit is taken from the ports after the start | the ports say something else from the clock after the start | yes: recon_top may set up the next run |
| mc_filt 132 | a bit of the third word of a scaled run's window | steps just below 2:1 with the sharp filter, unblended | yes, by one before rounding in the case found |

**What is left in these blocks.** None can change a picture or stop the decoder. *From reading*, but where it says otherwise:

- **cdf_save**: bit 60, which `cdf_pick` always gives as 0 (118); a beat counter that runs on in wide rows and is back at 0 after four groups (226).
- **cdf_pick**: all 20 are the held output in clocks without a request.
- **cfl**: held read data (26, 42); bits that never change (65, 130, 145); `py` is 0 there (117); the visible one acts only during reset (162); only 4:4:4 has it, and the next run writes over it (167).
- **msac**: `in_ready` and `in_eos` with no bytes on offer (219, 261); a start during S_INIT, or a reset (223, 250, 251); a lost end mark costs one clock, for `in_eos` stays up (332); the rest are held registers, constant bits and reset values. Five
  "visible" ones about `resp_cdf` were the wrapper's fault: since K60-286 a literal raises `resp_wb_valid` with no table row (`tb/faults/msac.v`).
- **itx2d**: a hold in one state (7); rows beyond the height (86, 97); held registers nobody reads (89, 91, 104); lanes beyond the width, which are 0 (115); a class that comes out the same (168); an index UNROLL does not use (171).
- **mc_filt**: 65, 114 and 137 are samples of the scaled window that their lane and tap never pick: *shown* by going through every step up to 2,048, every start fraction and 16 groups (65: sample 16 on a read, lane 0 tap 6; 114: samples 0 to 3 on a read and 0 to 7 without, lane 1 tap 2; 137: 4 to 7 on a read and 8 to 11 without, lane 0 tap 7).
  Tap bits the narrowed multipliers do not look at (21, 50, 169), or that a 6-bit warp tap or the last two bits of a warp position do not have (24, 182); a bit that drops out of a 5-bit offset (88); registers loaded while nobody uses them (19, 83, 110, 129, 193);
  held outputs without their valid (118, 147, 177); a write during reset (5); a counter that ends at 15 all the same (153); a clip that decides the same at 255 and 1,023 (168). Two move clocks only (119, 190: 8x8 blocks not chained).

**A fault run that cannot start** ends with an error, but three (`cdf_save`, `cdf_gather`, `cdf_pick`) had not started since K60-277 and nobody had asked: yosys does not read a `$fatal` in a clocked
block of their bench's top. `tools/fault_run.py --benches` starts every line of `blocks.txt` as far as fault 0; it is the nightly suite `fault_benches`, five minutes with four at a time.

## The gaps, and what closed them

No run showed a bug in the RTL. What the benches did not look at before, by block:

- **pic_ring, pic_slots** (K60-266): `hold`, `strip`, `closed` in every clock, noise on inputs that do not count, all denominators; its own section below.
- **pic_ring** (rows): `busy`, also in a reset; and rows of 64 lines in the slots of 128, which the decoder's build has when the stream is so. The
  superblock size now changes with every picture (`PR_SB128=2`). The misses of the first run are read below, one by one.
- **fc_out** (gone since K60-265): positions of the output bursts, `busy`, the exact clock of the hold, the overflow flag, reset in the middle.
- **pic_flush with strips** (K60-266): half strips at full width, a full beat buffer, a reset between two rows; its own section below.
- **pic_flush** (rows): the `beats` counter, `busy` and `pending` while rows are in hand, address bits 12 to 27 and carries into them,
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
- **warp_setup**: `busy`; a reset in the middle; the inputs of the other mode (they were 0); determinants of 0, 1 to 3 and below 0; sums, vectors and
  centres larger than its samples gave; parameters at the limits of the shear's validity. It looked at everything `done` gives, but only for matrices near the
  identity. The new cases found no fault in the arithmetic, and one false alarm: a `$fatal` of the RTL's that did not except a reset.
- **edge_line**: the select outputs in clocks without a request.
- **lf_filt**: the two-stage build was looked at exactly one clock after the line, so a register that turned round at every clock was right
  again. Differences that are a threshold and one bit more, and steps across the edge of about `blimit`.
- **cdef_row**: neighbours that differ in one bit, a clamp that binds, and terms of 32 and more. Random samples rarely have any of them.
- **ibc_fetch**: a reset on the very clock of a copy's last read. A `done` left over from it goes into the next frame. The ordinary decoder
  suites that ran with that fault passed; `dec_host_bad_ibcreset` is the test for it.
- **cfl**: a start late after the last luma sample, luma far to the right of and below what is available, resets in the middle.
- **ipred**: `busy` (never looked at), the DC average of 2:1 and 4:1 blocks near the top of the range, upsampled edges in every small size.
- **mc_filt**: `busy`, `v_active`, `out_wait` (never looked at, and recon_top schedules by them), values that over- and undershoot the
  range (blocks of only the two extreme values). The bench drew its patches from an unseeded generator, so two runs were not the same test.
- **itx2d**: the clamp between the two passes in every lane (lanes 32 to 63 only a 64x32 block can bring there), every coefficient of the
  32x32 used at least once a size, `busy`, a gap between the last coefficient and the start.
- **itx_unr**: 1,440 random vectors a program clamp about half of DCT64's and ADST16's Hadamard outputs, and no more. One vector is now
  aimed at each end of each clamp (1,034 of 1,160; for the other 126, all in DCT64, no legal input was found), and at the largest value of each butterfly.

## What is left, and why

Read against the source, line by line for the "visible", more quickly for the 118 "unseen" and "open": none of them looked like a wrong
picture, but that is a reading and no proof.

- **An order or a clock nobody depends on** (the "visible"): fc_out may serve the planes in any order; msac may raise `in_ready`
  or `req_ready` a clock earlier, or after the end of the data; pic_flush may ask for a burst or end an empty row a few clocks
  sooner; mv_mem writes a value twice, or one that a later row overwrites, and the row counts of odd columns are
  asked for only where a wrong one says the same.
- **Inputs that never come**: one group of chroma at an odd column split over two clocks in fc_out (4:2:0 has one group, 4:4:4
  always two); one-dimensional transform types above 16x16 in coef_rd.
- **Bits a value never reaches**: the high bits of counters, msac's window behind the end of the data, the reset values of
  registers that are loaded before they are used. The solver calls most of these unseen or open, because it is not told the reason.
- **Rows the decoder cannot make** (pic_flush): one before the first frame start, one below the picture. Why not, and what the host must keep
  to for it: [picture-flush.md](picture-flush.md). The RTL checks both in simulation.
- **A read nobody looks at**: fc_rstore may read one memory more than reconstruction asked for (`re_b`). Its data is not selected; the
  solver finds no difference in 8 clocks, once it is told in which clock the data counts (bounded, not a proof). `lf_feed.sv` takes the
  chain's block exactly one clock after its read (`rq_v`), and twelve decoder suites pass with the fault.
- **cdef_row's visible one**: a bit of a term that is 32 or more (line 42). Aimed pictures have not hit it.
- **One bit among a thousand**: coef_rd has a flag for each of 1,024 positions, and half a minute of blocks does not
  use each flag in every way. A larger `COEF_TRIALS` finds more. The flags are all made by one line of RTL.
- **tile_fetch** (K60-121): the first run on the final registers missed 7 visible faults. Reading them, and then the 16 a second run left
  unproven, gave the bench its test `corners`, a tile of 128 KB (`TF_LONG=1`) and the checks for room, turns, asking in time and nothing after an error.
  Twelve of the 16 are caught now (rerun alone; the other 382 stand from the run before, whose bench did the same rows with fewer checks). Four are left,
  harmless by reading, not proven: `lane_en` in `a_none` (a lane without a tile is not armed, and only an armed lane asks or ends), the reset
  value of `dead` (every start clears it), `m_lq` in the clock of a start, and the buffer's read word while nothing is read (both are used
  only in the clock after a read). `--map-mem 32`: with the arrays of pointers kept as memories, Yosys' SMT2 writer sees a loop
  from one lane's pointer through the choice of the lane to another's.
- **msac** and **tile_fetch** with the padding count and the address window (K60-282, 2026-12-28, the table's rows): no fault in msac's new lines is
  left but proven ones. The visible one of tile_fetch holds a lane's end of stream back for a clock while another lane's word comes in: later, not wrong.
  axi_rd_guard was run again with its new output `drain` (K60-121): the same figures.
- **rf_axi_mux** (K60-121; its bench existed and was in no nightly suite): the bench did not ask for an address to be taken as soon as there is room, never had
  one burst alone, and left nine address bits at 0. Of the six unseen, three need an answer nobody asked for and one 126 bursts owed at once (64 is the limit): by reading.
- **ibc_valid's unseen** are as good as proven: the block has one register stage, so four clocks from any input show all it can do.

### ipred, the run on the RTL of K60-274

199 faults with 300 blocks a run: 160 caught, 21 proven harmless, 18 left. The nightly's seed 3 (750 blocks) catches one of them (124: the top bit of the
edge filter's length, needed only by an edge of 129 samples; test_ipred.py now aims at 64x64 blocks with such an edge). None of the others was noticed in
3,000 blocks more, each for a reason that lies in the format or in where the value goes. **From reading the RTL and the netlist, not proven.** Where a reason
is about what arrives or what a mode reads, ipred asserts it in simulation, so every suite checks it ("asserted"); the rest is structure. The first run of the
assertions refuted one reason as it was written first (123: with upsampling the second above sample may be entry -1):

| fault | why it cannot show | |
|---|---|---|
| 85, sum_a4, bit 4 of the partial sum if lane 2 is outside the row | an aligned group of 4 lies inside a row or outside, never both. The solver's sequences ("visible") began a block on edges written for another size, then on a row that never had its index 0, so the sum kept what was there before the reset. (The message of commit f51bfb5 gives another explanation, edges written past the row; it is wrong.) Rules in tb/faults/ipred.v now: one size a set, each side in order from 0 and whole; with them the solver finds no difference in 10 clocks | asserted |
| 15, 134: px bits 0 and 1; 149: wh bit 0 | positions in a row are multiples of 4, so are the sides' sums | asserted |
| 28: lane 3 of a group write into bank 0 | a group's index is a multiple of 4, so lane 3 always goes to bank 1 | asserted |
| 64: byte enables for a group of one sample | groups are 4, 8 or 16 samples | asserted |
| 82: taps of a sixth filter-intra mode | there are five | asserted |
| 56: upsampling at an angle difference of 0 | 90 and 180 degrees go from S_SETUP to S_PIX, past the upsampler | asserted |
| 143, 167: write address bits 6 and 4 of set 1 | a bank of set 1 has 9 entries; bits 4 and up of the address are not connected | structure |
| 177: bit 8 of an edge address in the filter | the highest entry is 130 (an edge of at most 129 samples) | asserted |
| 43: bit 5 of the filter's sample k - 2 | from k = 3 on that sample comes from the history registers, the read is not used | asserted |
| 71, 112: the address of a read the mode does not use | not read: a lane evaluated with those reads inverted gives the same pixel | asserted |
| 48, 123: address bits in the copy of pred_addr that S_SETUP uses for the first position | it counts only for a block that goes straight to S_PIX, so nothing is upsampled: the second above index is then not negative (123); the left index is at most 2 (48) | asserted |
| 168: an address bit past the end of the above edge, in the copy for the first position behind the edge passes | row 0 does not get there: at most 4 of at least 7, upsampled 7 of 14 | asserted |

## Narrowed arithmetic

A fault run says whether a bench notices a wrong block. For a change that only takes bits away there is a stronger question, and it can
be answered: is there any legal input for which the narrow block gives something else than the wide one? `tools/equiv_width.py` (K60-247)
asks a solver that, for the block at an older commit against the block in the work tree:

    python tools/equiv_width.py --list
    python tools/equiv_width.py --old b4efc7a --plant cdef_row      # and once with an error planted, which must be found

The old block gets the new one's inputs, widened. Outputs and registers of the same name must agree, clock by clock.

(For a change that must not alter the circuit at all, `tools/rtl_same.py <module> <git ref>` compares the two as graphs, in seconds and without rules.)

**What makes an input legal is written by hand**, in the block's case in the script, with the place in the specification or in the RTL it
comes from. That is the weak spot: a rule that is too tight hides a real difference. So keep the rules few, take them from the
specification and not from the new width, and use `--plant`. A planted error that is found shows that the comparison sees something; it
does not show that the rules are right.

**Two ways to ask.** A short pipeline without feedback is run from zeroed registers for as many clocks as it is deep (`lat`). A block with a
state machine is cut at its registers: they hold any value, and one clock later both sides must agree again (`cut`). This covers any length
of run, but the registers may then hold values they never have. A difference found that way is first a question (`--show` prints the
example): either a fact about the registers is missing (`inv`, assumed and not proven) or the block is wrong.

**What it cannot do.** Products by constants (the rotations of `itx_unr`) are mostly not answered in any useful time.
For such a block the suites have to do.

**What it gave for K60-247** (12 to 10 bits a sample; old b4efc7a, new 30984c4). The three numbers are asked / proven / left out. "Equal"
stands only where nothing is left out. Each case is run twice more with an error planted, once in the arithmetic and once far from it, in a
valid, a select or an enable (not `itx_unr_rot`: an error planted says nothing about a proof that did not end):

| case | registers | outputs | memories | result | planted errors |
|---|---|---|---|---|---|
| `lf_filt_luma_pipe0` | none | 2 / 2 / 0 | none | equal | rounding of the narrow filter: found; `mod` flag of one line: found |
| `lf_filt_luma_pipe1` | 5 / 5 / 0 | 2 / 2 / 0 | none | equal | same: found; same: found |
| `lf_filt_chroma_pipe0` | none | 2 / 2 / 0 | none | equal | same: found; same: found |
| `lf_filt_chroma_pipe1` | 5 / 5 / 0 | 2 / 2 / 0 | none | equal | same: found; same: found |
| `cdef_row` | 19 / 19 / 0 | 2 / 2 / 0 | none | equal | a constraint's negation: found; output valid, a clock early: found |
| `lr_wiener_h` | 3 / 3 / 0 | 2 / 2 / 0 | none | equal | rounding: found; output valid not cleared by reset: found |
| `lr_wiener_v` | 3 / 3 / 0 | 2 / 2 / 0 | none | equal | rounding: found; output valid not cleared by reset: found |
| `itx_row` | none | 1 / 1 / 0 | none | equal | rounding: found; one lane of the identity: found |
| `cfl` | 191 / 191 / 0 | 7 / 7 / 0 | none | equal | sign of a rounding: found; byte enables: found |
| `ipred` | 830 / 830 / 0 | 8 / 8 / 0 | none | equal | the DC's 1/3: found; `busy`: found |
| `itx_unr` | 532 / 532 / 162 | 1 / 1 / 0 | none | equal where asked | overflow test of the clamp: found; `dx1` for one program: found |
| `itx_unr_rot` | 162 / 15 / 532 | 0 / 0 / 1 | none | no answer for 147 of 162 questions | not run |
| `mc_filt` | 305 / 305 / 0 | 21 / 21 / 0 | 20 / 20 / 0 | equal | rounding of the prediction: found; valid of the third stage: found |

`itx_unr` is one block in two cases: the registers one leaves out are those of the other. **It is not formally proven**: for 147 of the 162
registers behind a rotation the solver gave no answer in 30 minutes, for none of them a difference. (An earlier version of the script, with
the reset held at 0, had 63 of the 162 equal and 99 without an answer.) For these registers the unit suites, the generator's own check of
the sums (`check_sums`) and a replay stand in: old and new engine side by side on 1.15 million vectors of the full range, all seven
programs, every stored output the same. That is a test and not a proof.

`cdef_row` and `lr_wiener_*` are proven with one lane (`N=1`): the lanes are copies. The run of `mc_filt` with both planted errors takes an
hour and 12 GB, the others together well under that.

Resets are free inputs in every case. **What is assumed and not proven by the tool:**

| case | assumed | where it comes from |
|---|---|---|
| `mc_filt` | a lane's eight products add up to 240 samples at most | the largest sum of absolute taps: 240 over all 96 of the specification's `Subpel_Filters`, 222 over all 193 of `Warped_Filters`; calculated over all of them |
| `ipred` | the DC sum is at most that of full-scale samples on the sides the block has; an edge sum at most that of the samples read so far; two weights add up to 256 or 32 | 7.11.2.5, 7.11.2.4, 7.11.2.6 |
| `cfl` | block size 16 to 1024 samples; the running sum at most 1024 values of 4092 | 7.11.5: a value is at most 4 times a sample |
| `itx_unr` | a rotation of two 18-bit values is never -2^18 | the rotation's gain is at most 1.42; calculated |
| `mc_filt_taps_*` | the two distance weights add up to 16; a warp filter is one of the 193 | 7.11.3.15; 7.11.3.5. Both stop a simulation where they do not hold |
| `mv_stack_gm*` | elements 2 to 5 of a global-motion model are even and at most 8,192 from their default | 5.9.25 |
| `blk_warp_sample*` | the block's size and that of the neighbour's record are among the 22 | the bitstream has no other |
| `lf_filt`, `cdef_row`, `lr_wiener_*`, `itx_row` | only the ranges of the inputs (`legal`) | the sections named in the cases |

**What it gave for K60-292** (the cuts of [gate-census.md](gate-census.md); old ea0157c). Each case again with planted errors, all found:

| case | registers | outputs | memories | result | planted errors |
|---|---|---|---|---|---|
| `blk_warp_sample` | 11 / 11 / 460 | 0 / 0 / 61 | 0 / 0 / 10 | equal where asked | the position above right four times as far: found (by the rule of the scan); one bit less for `ls_dx`: found |
| `blk_warp_sample_products` | 14 / 14 / 457 | 0 / 0 / 61 | 0 / 0 / 10 | equal where asked | the wrong factor: found |
| `blk_warp_sample_dropped` | 14 / 14 / 457 | 0 / 0 / 61 | 0 / 0 / 10 | equal where asked | none planted: nothing is taken from the sample |
| `mv_stack_gm` | 156 / 156 / 4 | 24 / 24 / 0 | none | equal where asked | a sum off by one: found |
| `mv_stack_gm_products` | 4 / 4 / 156 | 0 / 0 / 24 | none | equal where asked | a factor off by one: found |
| `lf_filt_luma_pipe0` | 22 / 22 / 0 | 2 / 2 / 0 | none | equal | rounding: found; `mod` flag: found |
| `lf_filt_luma_pipe1` | 27 / 27 / 0 | 2 / 2 / 0 | none | equal | rounding: found; `mod` flag: found |
| `lf_filt_chroma_pipe0` | 4 / 4 / 0 | 2 / 2 / 0 | none | equal | rounding: found; `mod` flag: found |
| `lf_filt_chroma_pipe1` | 9 / 9 / 0 | 2 / 2 / 0 | none | equal | rounding: found; `mod` flag: found |
| `mc_filt_taps_hw8_2` | 622 / 622 / 0 | 21 / 21 / 0 | 20 / 20 / 0 | equal | rounding of the blend: found; a subpel tap one bit narrower: found; the copy on a negative tap: found |

`mc_filt` is built with HW8=2: that case is proven whole, the blend included. HW8=0 is proven without the blend, whose text is the same. HW8=1 was not asked; its unit suites pass.

Three things were needed that K60-247 did not need, all described at the head of the script:

- **Sums put together in another way** (`lf_filt`) are asked about one word at a time (`wires`), and alone: between `push` and `pop` the solver does not simplify
  first, and `opt -full` had cut the adders into pieces. What had no answer in 90 seconds then takes a few.
- **A product with a narrower operand** (`mv_stack`) is decided at once when the register is written with its free bits only (`form`). That it has this form is
  the proven `hold` of the case before it.
- **A table read past its end** (`mc_filt`, warp filters 193 to 255) is any value, and another one in each copy. Both copies get 0 there (`same`); the RTL stops a
  simulation that reads there.

`coef_rd`'s 128 places for the levels instead of 1,024 are another design, not narrower arithmetic. There the proof is an enumeration, `tools/level_window.py`: all scan tables, every
number of coefficients, every read. In simulation the whole map runs beside it and every read is compared (`$fatal` LEVEL WINDOW). Three planted
faults, each stopped by it: `TS_PLUSARGS="+lw_fault=1"` (the coefficient being decoded is not masked), `2` (half the places), `3` (old levels not cleared).

Two differences the solver reported were none, and show how to read it. `itx_unr` keeps a 19th bit for an ADST's negated value and a DCT ignores it;
the solver set it against the sign, which a DCT cannot. `ipred`'s `wh` was free, though it is loaded with `w` and `h`. Both are rules now that the tool
proves itself (`hold`). A register that nobody reads in some mode goes into `dead`: old and new get values of their own there, so that it is proven that
nobody reads it.
- **The arithmetic blocks**: fraction bits a final `>> 12` drops (one wrong result in some thousand); bits that are constant because sizes and
  offsets are multiples of four; registers inverted while nobody reads them; multiplexers a later priority overrides. itx2d's clamp
  to the row range in the DC-only path could never act (removed with K60-279), nor bit 16 in the test of itx_unr's negative clamp.
- **itx_unr's three "visible" do not occur**: it has no reset, so the solver starts from any register contents, also from ones that contradict
  each other (two of them), and it is not told that a butterfly's result must fit the range (7.13.2's conformance rule; the third needs 238,312 at an input where 185,363 is the most).

## recon_top

It has no bench of its own, and a decoder run for every fault is too slow. So `tools/recon_replay.py` (AV1-31) replays its ports: one decoder run a stream writes
them down clock by clock, and recon_top alone is driven with the recorded inputs, every output compared in every clock (an address or data only
with its enable). That is stricter than the picture: a word one clock late counts as caught.

    python tools/recon_replay.py                 # record every stream of tb/faults/recon_streams.json, then 200 faults, the missed ones on the next recording
    python tools/recon_replay.py --record        # the recordings only
    python tools/recon_replay.py --faults        # the faults only

**The recordings are not in git and are void after any change of recon_top**, whose clocks they hold: the script makes them again and refuses
old ones. The list of streams says what each one is for. The faults are drawn anew as well, so the numbers below belong to 7ef2451.

Costs, on a busy machine: all 19 recordings 12 minutes with five workers (400 MB, build not counted); the netlist 2.5 and its build 7.6 minutes; 200 faults on the
first recording 57 minutes with three workers; 52 faults on one of the last ones 6 minutes with five. The whole has not been run in one go.

200 faults (seed 1): **150 caught, 50 left**, none of which can give a wrong picture as far as reading shows. Nine recordings chosen by the tools they use
caught 136 (the first one alone 81). Of the 64 others, reading said that 14 could show, each by a stimulus those recordings did not have; a search through
the Argon streams with the syntax model found a frame for each, and ten more recordings catch all 14. The 14 were run on these; the 50 only on the last of them.
(The first reading had said 17. For three no frame turned up, and a second reading showed why: they are among the 35 below.)

What could show, and the stimulus it took. These were gaps in the recordings; the RTL without a fault passes them all:

| what the fault changes | stimulus | caught by |
|---|---|---|
| motion of the fourth neighbour above of an overlapped block (`b.sh.obmc`) | such a block, 64 wide | obmc4 |
| order hint of BWDREF, bit 5; a distance, bit 1 | distance weights with BWDREF, hints of more than 5 bits | distance |
| the distance to a picture in the past | distance weights with one reference in the past, two different predictions | past |
| level of V's quantiser matrix in segment 4 | segments with levels of their own | qmseg |
| `gm_params` of LAST2, GOLDEN (2) and BWDREF, four bits | a global warp from each, whose position lies inside the picture | globals, golden, gmrefs |
| list 1's warp parameter 1 | a compound block whose second reference is warped by global motion | list1 |
| `wr_n[3]`: the mode map is not written for a block 32 wide | a directional block beside a smooth one of that width | smooth32 |
| column 19 always available above right | 128 superblocks, 4 wide directional blocks | smooth32 |
| column 27 never available; the last column of the picture never available above right | a 4 wide directional block there, on the first row of a superblock that is not the picture's first | col27 |

**Cannot show, by the netlist** (11): no output is behind the bit (5: a palette size bit and two record bits in copies nobody reads them from, the
upper half of the above block's mode byte), or only the counters behind `perf_val` are (6).

**Cannot show, by reading** (35; not proven, and not asserted in the RTL):

| what the fault changes | why it cannot show |
|---|---|
| a bank's address bit and a compare in loops that Yosys unrolled: `mk_waddr` line 1459, `obmc_mask`'s i = 5 in lane 0 | that copy of the loop never selects the bank; lane 0 of a group of 4 has positions that are multiples of 4 |
| bit 1 of `aro`, 3 of `qadd_x_r`, 0 of `mk_yoff` and `yb`, 3 of a reference's stride | always 0: runs of 16 samples start at multiples of 4 and 16, the wedge offsets are even, a copy's first line is a multiple of 32, a stride is a multiple of 64 (the driver's rule, rtl/dec_host.sv) |
| bit 3 of `mc_sr`, 5 of `sc_ci`, 5 of `ld_col_p`, 5 of `lim_x`, 10 of a row above row 0 | out of range: at most 4 strips, 32 coefficient rows, 32 columns; a flag beyond a superblock's limit is never asked for |
| `b.uvmode` in the states of motion compensation, `ci` in R_IP_W, `t` in R_IDLE, `cq_k` outside R_CFL_L, `sc_mb0` in a strip that is neither warped nor scaled, `w_delta` after the start, `ep_side` without `ep_valid`, `ob_a3_m` during reset | nobody reads it there, or it is loaded again before it is read |
| `cur_slot` against slot 2 and slot 1 in `prev_done` | 2 differs from 0 and 1 whichever way bit 0 is; a block that also waits for its own slot finds it empty |
| `mm_we` inverted, `ftq_uv` written in row 1 as well | the same value is written a clock later, before anyone reads it; the same value twice |
| `mk_wdata` of a bank that the same clock does not write | not written |
| B_MC_II for B_MC_PL when bit 1 of the state is 0 | both have it set |
| `patch_n` of the block copy's loader 2 more | words behind the row's end, which the filter does not read |
| `r_l` as 1, and the direct write of 4 samples off | the first list of a masked pair has no output; in 4:2:0 every direct run is wide (chroma units of 2 samples go through the chroma lane) |
| bit 5 of the mode byte at column 4 | the chroma modes are read at odd columns only (4:2:0) |
| list 1's warp parameters flipped while list 0's are written, or while the set-up runs (2) | they are loaded again before the block's second list is used, or it is not used |
| list 0's parameter 2 flipped while bit 8 of list 1's parameter 0 is set | never set: list 1 is warped by global motion only, whose translation is a multiple of 1024 |
| a constant bit tied to the same constant (2) | the same circuit |

**Cannot show in what the decoder takes** (4): two bits in the 4:2:2 branch of the masked blend (4:2:2 is flagged as unsupported), and `mc_ibad` stuck at 0
(2), which only turns the picture grey for a block copy the format forbids.

The solver is no help here (the script does not ask it): with the whole block and a depth of 4 clocks it answered "unseen" to all six faults the replay had caught.

## A state machine's unread values: `tools/fault_states.py` (K60-290)

The induction above asks for registers that stay equal in both copies whatever the state. A sequential block has many values that nobody reads in a given state: the
default of a multiplexer, a register before it is loaded, one bit of a held register that a fault turns round every clock and that is right again whenever it is
used. For these faults the answer was "unseen", and a person had to read the RTL.

    python tools/fault_states.py warp_setup --map-mem 8        # after tools/fault_run.py warp_setup, on what it left

It keeps a set of equal registers for every state. `tb/faults/<block>.keys` names the state register and what else tells two situations apart (`key`), and gives facts
about the block (`inv`), which are proven first. The start is a clock of reset from any state. It answers "harmless" or says where the proof failed, which is not
a proof of a difference. Four faults that the bench caught are tried first, and none of them may come out harmless.


A run costs the block's build and (faults x the bench's own time) / workers; a fault is mostly noticed early, so a check that is quick
and wide belongs at the start of a bench (in pic_flush that and longer tests together brought the runs from 44 to 29 minutes). The table's times are with six workers on a
busy machine, solver included: about three hours for the first 16 blocks, from one minute to three quarters of an hour (recon_top: see there).
The most memory six workers took was 8.5 GB (`--base-gb 10` for ramq).

**When: once for every changed block, before it is merged.**

    python tools/fault_run.py --changed main -j 8

This runs the blocks of `tb/faults/blocks.txt` whose files differ from main, and names the changed files that have no entry. Read every
"visible"; close it in the bench, or say in the commit why it does not matter. While working on a bench, `--again` is enough, but it
does not retest what was caught before: finish with a full run. (One fault of fc_out was caught halfway and is missed by the final bench.)

Not in the nightly: a block that did not change gives the same answer every night. The benches it improved are in the nightly.

A block without a bench of its own is better given a small one than run through the whole decoder, where every fault costs a
decoder simulation: the three new benches take seconds, and their fault runs one to four minutes.

## pic_ring with slots, and pic_slots: gaps and what is left (K60-266, 2026-12-30)

The ring of 128-column slots and the books in `rtl/pic_slots.sv` are new RTL: 299 faults, seed 1, at FBX=9 with 6 slots and strips of 128 (`tb/faults/blocks.txt`). First run: 240 caught, 59 missed.

**Gaps in the bench, closed:**
- **`hold`, `strip` and `closed` were only used, never compared.** A hold raised in every second clock, or a unit too early, cost time and passed. The bench now has a model of the books and compares all three in every clock.
- `band_twos` stood still behind the band's start, so taking it at any clock passed; it carries noise now. So do chroma's unused upper samples and the planes that send nothing.
- Denominators of super-resolution: 9, 13 and 16 only. Now all from 9 to 16; one rounding fault shows at 15 alone.

**Gaps in the solver's wrapper, closed:** segments in the clock of a start, and a chroma group written before the one to its left. The first cannot come (`dec_host` takes no start while a frame is busy), the second is not the chain's order. Both had made faults "visible" that no decoder can meet.

Now **253 caught, 46 missed: 0 visible, 15 proven harmless, 22 without a difference in 14 clocks, 9 in 6**. The last two are no proofs, so all 31 were read in the netlist. None can change a picture:

| fault | what it does | why no picture changes |
|---|---|---|
| 12, 31, 114, 217, 237, 274 | an address bit of one slot flipped | write and read share the address register and the flip is one-to-one |
| 256 | `c_a` loads in every clock | no memory is enabled in the extra ones |
| 2, 76, 131, 186, 188, 203 | a slot is read without a request | the word asked for has been taken by then; a write still goes first |
| 268 | an even group of chroma is written into the odd half too | the odd group comes after it and overwrites it |
| 7, 120 | `r_s1` changes while it holds | it is used one clock after it is loaded, never later |
| 127, 152 | the reset does not stop a write (127) or a read (152) already on its way | nothing written before a reset is read behind it |
| 104, 160, 238 | need bit 7 of a chroma line or bit 3 of a slot | a chroma line in a unit ends at 127, a slot at 5 |
| 78, 116 | `next_slot`: bit 4 of the sum; bit 2 of the subtraction's input when bit 1 is 0 | the sum ends at 7, and the subtraction counts for 6 and 7 only |
| 1, 24, 54, 84, 200, 275 | upper bits of unit numbers and of `need` | four units at this width; `need` ends at 14. **At 4K they do count:** the suite `pic_ring_4k` runs there, without faults |
| 100, 183 | `fin` falls with the first strip behind a band's end; or a strip up to the band's end clears it early | one strip is left at a band's end, never two: the others went when the last plane passed them |

## pic_flush with strips: gaps and what is left (K60-266, 2026-12-30)

400 faults, seed 1, with `PF_STRIP=512 PF_SB128=1`. First run: 339 caught, 61 missed, three of them visible.

**Gaps in the bench, closed.** All but the first are in the test `corners`:
- The bus never waited for `awvalid` or `wvalid` before it raised its ready. AXI allows that, so one memory speed does it now (fault 261).
- **Half strips far to the right.** A last band of more than 96 lines, with superblocks of 128, leaves in strips of 256. No picture had such a
  band beyond the first few strips, so nine faults in the strip edges, slots and their counts passed (26, 91, 151, 160, 223, 300, 342, 344, 352).
- 65,536 beats in one picture (209), a soft reset between the two rows that a last strip answers for (282), and addresses four bursts ahead of the
  beats (293: only slower, so nothing else would notice).
- The first version of `corners` had last bands of 97 lines. They leave in half strips but never reach a unit's second slot. `bin/strip_faults.sh`
  showed that: its planted fault 5 passed. Now one picture has 97 lines there, the other two more than 110.

**Gaps in the solver's wrapper, closed:** planes that end above a band's first line, and more strips than the picture has. `dec_host` makes only 4:2:0,
and `dec_top` gives each strip once. These had made 252 and 283 "visible".

Now **352 caught, 48 missed: 0 visible, 24 proven harmless, 3 without a difference in 16 clocks, 21 in 6**. The last two are no proofs, so all 24 were
read in the netlist. None can change a picture in this build:

| fault | what it does | why no picture changes |
|---|---|---|
| 4, 31, 48, 84, 255, 298, 302 | an entry of the table of strip edges, for edge 17 or higher | 4,096 columns have 16 edges of 256 |
| 100, 369 | need 32 or more beats owed | at most 19: four in the buffer and a burst of 16 |
| 357 | needs a burst of more than 32 beats | a strip's line has at most 16. **Without strips it counts:** the suites `pic_flush_unit` and `pic_flush_8bit` run there, without faults |
| 175, 229, 275, 338 | upper bits of beats and lines | a line has at most 128 beats, a picture 4,096 lines |
| 393 | bit 0 of an address | always 0: bases and strides are multiples of 64 |
| 237 | bit 2 of a slot number after the wrap | the reader steps by one or two slots, so it wraps to 0 or 1 |
| 252, 283 | a strip without beats, or without lines in a plane | never with 4:2:0 |
| 227 | the pairs of a whole line | with strips the next state overwrites them |
| 41 | bit 3 of the pairs in a beat | at most 7 unless packed, and packed beats are ended by another term |
| 90 | the samples of a tail beat while no tail waits | they are loaded again before they are used |
| 194 | writes bit 10 of a 16-bit sample too often | it is 0 in every sample of 10 bits, and in the empty beat |
| 205 | `idle` without looking at the queue of bursts | a burst in the queue is also unanswered, and `idle` looks at that |
| 265 | `quit_q` may be set in a reset | gone one clock later; a reset is longer |

## pic_ring: the misses of the first run, each one (K60-284, 2026-12-28)

The first run (200 faults, seed 1, slots of 64 lines) had 38 misses: 14 proven harmless, 21 "visible", 3 "unseen". It had no
`tb/faults/pic_ring.v`, so "visible" meant any difference on `rd_data`, also in a clock nobody reads for. Now that file says what a right
picture is: any one place of the picture, once written and until its slot is taken by another row, is read back as written. Asked
that, the solver finds **no difference in 10 clocks** for 21 of the 24 (6 clocks for number 194) and proves two (94, 163) harmless. 10 clocks are no proof, so
each was also read in the netlist. **None can give a wrong picture:**

| fault | what it does | why no picture changes |
|---|---|---|
| 5, 18, 98, 109, 131, 181, 185 | `c_a` of one slot: an address bit is flipped by another one | writes and reads of the slot share the address register, and the flip is one-to-one: every word has a place of its own, only another one |
| 21, 130 | `c_a`'s input: a bit inverted | the same |
| 35, 186 | `c_a`'s input: a bit flipped by another one | the same |
| 108 | `r_v1` stuck at 1 | the plane and slot of the last read are copied again in clocks without a read; after a read they are what they should be |
| 112 | the input of `r_v1` stuck at 1 | the same |
| 80 | `r_s1` loses a bit while it holds | it is used one clock after it is loaded, and never later |
| 30 | `c_a` loses bit 6 while it holds | the same: an enable comes only in the clock after a load |
| 61 | `c_a` loads in every clock | in the extra clocks no memory is enabled |
| 64, 69, 189 | a luma slot (64, 189) or the even bank of a chroma slot (69) is read in clocks without a request | the word asked for has been taken by then; the write enable is a signal of its own. With 189 a segment sent in the clock before a reset is still written: after a reset the decoder starts a new picture |
| 194 | a slot reads for every plane's and every clock's address | its output counts only when plane and slot were asked for, and a write still goes first |
| 12, 57 | the read register of one memory changes a bit when that memory is written | its word was taken one clock after the read; the write comes later |
| 94, 163 | the read of plane 3 shows plane 2 (94) or plane 1 (163) | there is no plane 3 (proven) |

The run in the table above is with slots of 128 lines, as in the decoder: each luma slot is then two memories a bank, and the logic that chooses
between them is in the netlist for the first time. It had 4 "visible" (79, 161, 171: rows of 64 lines; 146: `busy` in a reset); the bench now catches
all four. Of its 16 without a proof, 6, 10, 12, 19, 40, 41, 62, 81, 90, 126, 132, 134, 164, 172, 174 and 194 are of the same kinds as above.
