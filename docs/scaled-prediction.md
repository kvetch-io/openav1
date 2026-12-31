# Prediction from a picture of another size: what it cost, and the change (K60-299, K60-300)

**Built on 2026-12-30: changes A and B. On 2026-12-31: change C, for blocks predicted from two references.** The sections from "The paper" on are the paper of 2026-12-29 / 30 that
led to A and B: "today" and "now" in them mean before these.

## Two references a block: change C (2026-12-31)

**On the card with C all five clips with two references a block hold 4K60: @@MAX_MHZ@@ MHz at most, slowest picture @@MAX_WORST@@ M clocks** (table below).

With A and B alone, 4K pictures predicted from scaled references held 5.5 M clocks **only with one reference a block**. On the card (`u250-b39-eb990c1c`) a clip at denominator 12 took 6.85 M clocks a picture in
the mean and 8.02 M at worst (`C_picture`); clips at 9 and 16 took 5.07 and 4.04 M at worst.

**The cause is the second reference, not the denominator** (counters and a block census of all pictures). The clip at 12 has 1.72 references a luma sample in the mean, the other two 0.79 and 0.99 and
no compound block. Its 8 inter pictures below 1.1 references took 3.50 M, its 38 above 1.8 took 7.67 M. The luma filter's horizontal side was busy for 84 % of the
picture: it took one word a clock, for each reference anew.

**Change C**, in `rtl/mc_filt.sv` with `HW8` = 2 (the chip's setting; `HW8` = 0 keeps the old horizontal pass):

- **Across:** a read takes eight words from any word on, as warped runs do, and makes two groups of four samples. The table of positions and its 16 clocks a run are gone.
- **Down, for a change of size:** four groups a clock, not one (in both settings).

Clocks of a 32x32 strip in the horizontal pass, **computed**: the old pass was held by the words it took in, not by the groups it made, so C is worth more than a factor of 2.

| denominator | before C | with C | full picture, one reference, before C | two references, before C | two references, with C |
|---|---:|---:|---:|---:|---:|
| 9 | 450 | about 158 | 3.24 M | 6.48 M | 2.27 M |
| 12 | 567 | about 158 | 3.06 M | 6.12 M | 1.71 M |
| 16 | 723 | about 158 | 2.93 M | 5.86 M | 1.28 M |

So before C all three are over 5.5 M with two references everywhere, by the horizontal side of the luma filter alone.

Whole 3840x2160 pictures, **measured** in the decoder simulation, M clocks from the first of the picture's loads to the last write's answer. One source (BoxingPractice, 8 bit), libaom with a look-ahead of 19:

| picture | references a luma sample | before C | with C | horizontal side busy, with C |
|---|---:|---:|---:|---:|
| denominator 12, frame 6 | 1.93 | 7.78 | **2.48** | 1.75 |
| denominator 9, frame 5 | 1.85 | 7.85 | **2.98** | 2.18 |
| denominator 9, frame 13 | 1.94 | not run | **3.13** | 2.31 |
| predicted wholly from other sizes (`--resize-mode=2`), frame 8 | 1.68 | 5.65 | **2.33** | 1.63 |

**On the card**, `@@IMAGE@@`, @@DATE@@: 60 pictures a clip, 3840x2160 (the last clip also in eight smaller sizes), every one identical to dav1d's. M clocks a picture (`C_picture`), and the clock needed with 4 pictures of buffer:

| clip (`~/ctc`) | Mbit/s | references a luma sample, mean | inter pictures over 1.8 | mean | worst | MHz |
|---|---:|---:|---:|---:|---:|---:|
| `BoxingPractice-sr12-8bit`, before C (`u250-b39-eb990c1c`) | 5.0 | 1.72 | 38 | 6.85 | 8.02 | 428 |
| `BoxingPractice-sr12-8bit` | @@SR12_MBIT@@ | 1.72 | 38 | @@SR12_MEAN@@ | @@SR12_WORST@@ | @@SR12_MHZ@@ |
| `BoxingPractice-sr9-lag19-8bit` | @@SR9B_MBIT@@ | 1.69 | 34 | @@SR9B_MEAN@@ | @@SR9B_WORST@@ | @@SR9B_MHZ@@ |
| `NocturneDance-sr9-lag19-10bit` | @@SR9N_MBIT@@ | 1.42 | 0 | @@SR9N_MEAN@@ | @@SR9N_WORST@@ | @@SR9N_MHZ@@ |
| `TimeLapse-sr16-lag19-10bit` | @@SR16_MBIT@@ | 1.66 | 33 | @@SR16_MEAN@@ | @@SR16_WORST@@ | @@SR16_MHZ@@ |
| `Boxing-aom-resize-lag19`, nine sizes | @@RESIZE_MBIT@@ | 1.70 | 29 | @@RESIZE_MEAN@@ | @@RESIZE_WORST@@ | @@RESIZE_MHZ@@ |

The references are counted from the streams' blocks, the clocks by the card. Only the clip at 12 ran before C. In the last clip only 4 of the full-size pictures have
more than 1.5 references, so it says little about full-size ones. All five are libaom's; no clip has denominator 10, 11, 13, 14 or 15.

- The four simulated pictures with C are identical to dav1d's, not only to our model's. Denominator 16 was not simulated with two references.
- **What limits a picture now** (in these simulated pictures) is still that side, busy for 70 to 74 % of it. Next to it the runs wait for their patch (0.87 to 1.44 M clocks): a scaled run starts only when its whole patch is in.
- **Size**, `mc_filt` in Nangate45, two numberings of the cells, after the timing repair: 326.3 / 324.8 -> 322.4 / 323.2 thousand um2, about 3,500 NAND2 less. The memories are the same.
- **Clock:** no loss that can be told from the mapping's scatter: 2.009 / 2.083 -> 2.086 / 2.061 ns needed with the wire model, before layout. The longest path is the compound blend before and after; the registers behind the new
  selection of samples need 1.41 ns at most.
- **Unscaled prediction** has the same clocks: `mc_filt`'s outputs are equal clock by clock (`MC_TRACE=1 MC_SCALED=0`).
- **Tests:** `tools/mc_rows_faults.sh` plants 22 mistakes now, seven of them across. `mc_filt` stops the simulation at a scaled run over 32x32 or with a step outside 64 .. 2048; the
  script starts six such runs, one limit passed in each. A scaled run now puts a quarter of the entries into the output FIFO, so both benches send an unscaled run ahead of it; without that no output row was ever
  held up in a clock without a read.

## Changes A and B, as built

Two changes in `rtl/mc_filt.sv`:

- **A:** a scaled run reads each row of the filter's intermediate strip once for a group of four samples; the seven rows before it stay in the window.
- **B:** a run scaled across only (every super-resolution run) takes the unscaled vertical pass, four groups a clock.

Whole 4K frames in the decoder simulation, all bit-exact. M clocks; "whole" is from the first of the frame's loads to the last write's answer, as the 60 pictures a second need it:

| frame | tiles, before | tiles, A | tiles, A + B | **whole, A + B** |
|---|---:|---:|---:|---:|
| super-resolution, denominator 9 (`sr_NocturneDance_9`, frame 1) | 14.87 | 5.02 | 4.73 | **4.76** |
| super-resolution, denominator 16 (`sr_TimeLapse_16`, frame 1) | 9.01 | 3.73 | 3.65 | **3.68** |
| back to 3840x2160 from a 3/4 reference (a 4-picture encode with `cover_enc.c`, frame 3) | not simulated; such frames took about 17 on the card | 3.38 | 3.38 | **3.41** |

- **All three are under the 5.5 M, with one reference a block** (with two, see above), that a 330 MHz chip has at 60 pictures a second; the first by 13 %. They are single frames: other streams may be heavier. The third is a light one (4,748 blocks, 5,854 bytes). The clips of
  the table "What it would do to the clips" have not been run on the card with the change.
- With A the luma filter's vertical side is busy for 2.28 M clocks of the first frame, 13.21 M before. The horizontal side, 3.78 M in both, is the longer one now.
- **Size**, `mc_filt` in Nangate45: 299.9 -> 299.1 thousand um2 of cells, no change beyond what the mapping moves by itself.
- **Clock:** no loss that can be told from the mapping's own scatter. Needed time before the timing repair, with the wire model, for the RTL and three rewordings of one line that mean the same: 2.171 to 2.266 ns before, 2.199 to
  2.255 ns with A + B. (Another start of yosys's numbers, or another clock target, gives this block the same cells and says nothing.) The longest path is the compound blend before and after; paths from the new row
  counter's position have 2.1 ns to spare at 3.03 ns, before layout.
- **Unscaled prediction** has the same clocks: `mc_filt`'s outputs clock by clock, and every counter of 18 frames of three clips in the decoder.
- **Tests:** `tb/test_mc_rows.py` checks the samples and the exact clocks of every scaled run and counts the cases of "The bench" below. `tools/mc_rows_faults.sh` planted 15 mistakes, which it must see.

# The paper

Measured figures say so; gate counts are guesses.

**In short:** a picture predicted wholly from another size takes 17 M clocks, three times its share. A change of size in mid-stream does that once and is covered
by a head start of 2 pictures at 106 MHz. Two spatial layers at 4K do it in part in every picture and need 361 MHz with a head start of 2. A change in the control of one state machine would bring
that to about 171 MHz.

## What it costs today

Measured on the card (`u250-b36-f325a4e`) with two clips that change size at almost every picture: a 3840x2160 picture predicted from
another size takes 17 to 18 M clocks, against the 5.5 M a 330 MHz chip has at 60 pictures a second.

The vertical pass of `rtl/mc_filt.sv` sets it. In state `V_RUNS` it reads the eight filter rows of **every** output row anew, for one group of four
samples: 8 clocks for 4 samples. Unscaled runs (`V_RUN4`) stream the rows through a window and make 16 samples a clock. So a
scaled luma sample costs 2 clocks a reference: 8.29 M x 2 = 16.59 M, and the card counted 16,580,493 vertical clocks in such a frame.

The horizontal pass (`H_RUNS`) is slow too, a word and a group a clock, but it already keeps its window. For a 32x32 strip, by a
model of the two state machines:

| reference against the picture | step | horizontal | vertical now | vertical with the change | slower pass, now -> then |
|---|---|---|---|---|---|
| half as wide and high | 512 | 256 | 2,048 | 312 | 2,048 -> 312 (6.6x) |
| 3/4 | 768 | 336 | 2,048 | 312 | 2,048 -> 336 (6.1x) |
| 4/3 | 1365 | 666 | 2,048 | 392 | 2,048 -> 666 (3.1x) |
| twice | 2048 | 1,294 | 2,048 | 560 | 2,048 -> 1,294 (1.6x) |

The last two rows matter least: the picture is then itself 9/16 or 1/4 of the full size.

## The smallest change

Let the vertical pass keep its window as well: go through a group's strip rows once, read a row only when the next output row needs it, and make an
output row whenever its last tap row is in. When the step is under 1024 some output rows need no new row and take a clock without a read, as `h0_rd` = 0 does
in the horizontal pass.

- `V_RUNS`: a row-read counter in place of the tap counter `vt`, and a "read" flag beside `v0_v`.
- The window `vwin` is there: seven rows, and the eighth is the read register `srd_q1`. Today the window shifts the clock after every read. It must shift
  when the next row is loaded, so that an output row without a read still finds all eight. `srd_q1` has an enable; it needs the "read" flag in it,
  and so do the lines that fill it with noise in simulation.
- The parked first prediction of a compound (`pdr_q1`) goes by output rows, not strip rows: it keeps an enable of its own.
- The eighth row, the taps (`subpel_tap` by the output row's phase), the products and the sums stay as they are. No multiplier is added.
- Tests: the scaled runs of `mc_filt_unit` and `mc_lane_*` in all builds, `dec_host_inter_argon`, the Argon streams on the card (422 of the 638 have scaled references).

A full 4K picture from a 3/4 or half-size reference, one reference a block: 16.6 M filter clocks -> about 2.7 M. The filter was idle for 1.6 M clocks of that frame;
if they stay, about 4.3 M in all, below 5.5 M. Two references a block double the filter part.

Gates: a guess of 1 to 4 k NAND2 for the luma and the chroma filter together, of about 0.75 M in the two. Not synthesised; the clock path of the window's enable is
to be looked at.

**Not worth it now:** running all four lane sets in the vertical pass as well. The horizontal pass, or the output at a word a clock, is then the limit; only the
half-size case gains, 312 -> 256.

## What it would do to the clips

Measured now; "then" is a model on the card's counters of each frame (the scaled vertical clocks saved, never more than would leave the horizontal pass in front), not a
simulation. The clock in MHz at which no picture is late, with a head start of 0 / 2 / 4 / 8 pictures; a spatial layer has no display time of its own:

| clip | now | then | worst frame, M clocks | frames over 5.5 M |
|---|---|---|---|---|
| Boxing8-once-3of4 | 274 / 106 / 96 / 92 | 274 / 92 / 88 / 83 | 17.12 -> 4.57 | 2 -> 0 of 120 |
| Boxing8-L2T1 | 1,090 / 363 / 218 / 160 | 269 / 151 / 148 / 144 | 17.23 -> 3.55 | 1 -> 0 of 240 |
| Nocturne8-L2T2 | 965 / 361 / 287 / 255 | 305 / 171 / 159 / 154 | 15.34 -> 4.35 | 17 -> 0 of 240 |
| Nocturne8-aom-resize (a change at almost every picture) | 464 / 449 / 434 / 408 | 136 / 132 / 128 / 120 | 17.07 -> 4.02 | 44 -> 0 of 60 |

A video call cannot have a head start of 4: each picture of it is 17 ms of delay.

## Super-resolution: the same path, another condition

2026-12-30. The question: 4K inter frames with super-resolution took 9.0 and 14.9 M clocks in the whole-decoder simulation (K60-292, `docs/gate-census.md`). Does the change above cover them?

**In short:** the cause is confirmed. With the change, the frame at denominator 16 comes to about 4.0 M clocks and holds 5.5 M. The frame at denominator 9 is **not
shown to hold it**: 4.5 to 6.1 M, by how far ahead the model lets blocks run. For super-resolution alone a simpler condition does a little better.

### The cause (read in the RTL, then simulated)

The reference is stored upscaled, so the step across is 1024 x denominator / 8: 1152 at 9, 2048 at 16. The step down is exactly 1024. `mc_filt` takes a run as scaled when **either** step
is not 1024 (`p_scaled`), and a scaled run always goes to `V_RUNS`. That state reads eight rows for each output row, though the rows need no scaling at all.

One run at a time in a bench of the filter alone, samples equal to the model's. A 32x32 strip:

| step across / down | horizontal side busy | vertical side busy | of it in `V_RUNS` |
|---|---:|---:|---:|
| 1024 / 1024 | 79 | 84 | 0 |
| 1152 / 1024 (denominator 9) | 450 | 2,054 | 2,048 |
| 1536 / 1024 (denominator 12) | 567 | 2,054 | 2,048 |
| 2048 / 1024 (denominator 16) | 723 | 2,054 | 2,048 |

In both frames every inter block (7,275 and 16,101) is predicted from a scaled reference.

### Two ways out

- **A, the change above** (keep the window): 7 clocks more than the output rows for each group. It covers size changes and super-resolution.
- **B, a simpler condition**: when the step down is 1024, send the run to `V_RUN4`, the unscaled vertical pass, which takes four groups a clock. The filter's phase is then
  the same for every row, the strips lie in the same memory in the same order, and that state already has the taps for it. It is a change of the condition, not of the window. It does nothing for a size
  change, where both steps differ. Not simulated.

### The model against the simulation, without a change

Each strip's clocks by the rules the bench confirmed, for the frame's own blocks and vectors. Sums over the frame, **model = simulated counter to the clock**, on both frames:

| counter | denominator 16 | denominator 9 |
|---|---:|---:|
| luma filter, horizontal side busy | 3,284,714 | 3,780,097 |
| luma filter, vertical side busy | 8,209,600 | 13,214,958 |
| chroma lane, horizontal side busy | 2,276,994 | 3,131,962 |
| chroma lane, vertical side busy | 4,173,020 | 6,749,832 |
| patch writes | 537,847 | 609,526 |
| output words, luma | 1,019,384 | 1,638,192 |

The frame's length needs the order of events too. It comes from the rules of `tools/mc_whatif.py events` with its standard constants, and two additions: a scaled run waits for its whole patch, and an intra block waits for all blocks before
it. One setting is open: how many blocks run ahead. The tool's standard is 2. The simulated build holds 4 block records (`NBQ` = 4), but later ones wait behind transform records.

| M clocks | denominator 16 | denominator 9 |
|---|---:|---:|
| **simulated** | **9.007** | **14.866** |
| model, 2 blocks | 9.007 (+0.0 %) | 14.893 (+0.2 %) |
| model, 4 blocks | 8.455 (-6.1 %) | 13.592 (-8.6 %) |

So 2 fits both frames. Part of that fit may be chance, since the RTL allows more; the figures with 4 are therefore given as well.

### With a change (modelled, not simulated)

| M clocks a frame | denominator 16: 2 blocks / 4 blocks | denominator 9: 2 blocks / 4 blocks |
|---|---:|---:|
| A | 4.01 / 3.49 | **6.08** / 4.53 |
| B | 3.82 / 3.43 | 5.55 / 4.35 |
| B, and the horizontal side's 16 set-up clocks a strip cut to one a group | 3.73 / 3.31 | 5.39 / 4.14 |

**5.5 M, with one reference a block:** denominator 16 holds with either change. Denominator 9 does not in the setting that fits today's clocks best, with A by 0.6 M and with B by 0.05 M; with 4 blocks ahead it does.
Only a simulation of the changed filter can settle it. These are two frames, each the first after a key frame, in one tile.

### What remains after it

- **The horizontal side** is then the longest: 3.28 and 3.78 M clocks busy, one word and one group a clock. Neither A nor B touches it.
- **Small blocks:** the frame at 9 has 18,237 luma strips. Each pays 21 clocks of set-up and drain in the horizontal side, and each block about 60 in the block state machine.
- **The fetch** is not the limit: its writer works 0.54 and 0.61 M clocks.
- **Restoration** is a pass of its own: 2.29 M clocks with Wiener everywhere, 4.85 M self-guided (`docs/gate-census.md`).
- **Key frames** have no motion filter, so nothing here helps them: 5.64 M (denominator 16, simulated) is over 5.5 M already; 4.60 M at denominator 9.

The simulated streams are the 3-picture encodes `sr_TimeLapse_16.ivf` and `sr_NocturneDance_9.ivf`, not the 60-picture clips of `~/ctc/superres`, whose frame 1 has other blocks (5,240 and 15,148).

## How often it happens

- **A size change in mid-stream.** `Boxing8-once-3of4` and `Nocturne8-once-1of2` (libaom, one-pass constant rate) go down once and come back once in 120
  pictures. The first picture after each change is predicted wholly from the other size; **no** block of any later picture is, although up to five
  reference slots still hold the old size. So one change is one slow picture: 17 M clocks are 52 ms at 330 MHz. Encoders with more references a block may differ.
- **Spatial layers** (L2T1, L2T2, 2:1). The first upper picture is wholly scaled. Later ones: 4 % of the luma in `Boxing8-L2T1` (at most 9 %); in
  `Nocturne8-L2T2` 25 % (at most 39 %) in every second picture, 7 % in the others. This cost comes back in every picture.
- **In encoders, by their public sources and documents.** libaom: resize is off by default; the dynamic mode works in one-pass constant rate only and decides over windows
  of 3 s or more. SVT-AV1: dynamic resize only in one-pass constant-rate low delay; it calls the random mode a debugging aid. WebRTC: its full SVC modes refer to the
  lower layer in every upper picture, the `_KEY` modes only at key frames; a new size of a single-layer stream makes it initialise the encoder again, which we take to
  mean a key frame. How often sites send such layers at 4K: no figure found.

The decoder takes the layer streams (operating point 0 has all layers). It outputs every layer's picture; the host software has no step yet that shows only the highest.

## The bench, if it is built

`mc_filt_unit` already draws scaled runs against the model: steps 64 to 2048 on each axis, any phase, units of 2 to 64, 8 and 10 bit, single and compound, back to back
with random holds. It does not say which of the cases below it met. So: count them and fail at zero, and add a directed test for those that chance seldom gives.

What the vertical pass can do wrong, each to be counted at the check of its output:

1. **Rows read between two output rows:** 0 (step under 1024), 1, 2 (step over 1024); runs of 0 (step 64: up to 16 output rows from one window); a step of exactly 1024 down with a scaled
   step across, and the reverse; 512, 2048 and 1365, where the pattern is regular.
2. **Starts:** the first output row of a run and of each later group, after the eight rows that fill the window; start phase 0 and 1023. A group must not see rows of the group
   before: neighbouring groups with 0 and full scale.
3. **Ends:** the last output row with and without a read; the next run begins at once, scaled after unscaled, unscaled after scaled, warp after scaled.
4. **Smallest strip:** 2x2 at step 64, 8 strip rows, one group: the last horizontal write is then only just ahead of the read.
5. **Stalls:** the output FIFO full (`v_hold`, `out_wait`) on a clock with a read and an output, with only a read, with only an output, and for several clocks.
6. **Samples:** 8 and 10 bit; the four filter kinds and the 4-tap ones; full-scale checkerboards, so that sums reach their limits.
7. **Compound:** list 0 parked and list 1 scaled, both scaled by different steps, one scaled and one not; average, distance weights, masks (`pair`). The parked row must follow the
   output row, also when no strip row is read.
8. **Chroma:** units 2 wide and 2 high; the bench has one filter build for both planes, so also `mc_lane_*`, which runs the planes with their own steps.
9. **Not scaled:** block copy, warp and all unscaled runs must not change by a clock. `MC_TRACE=1 MC_SCALED=0` gives a digest of the ports clock by clock: equal before and after.

Beyond the comparison of samples:

- **Clocks:** a scaled run's vertical clocks without holds are exactly, for each group, 8 to the first output row, then 1 for each further one, or 2 where it moves on
  by two strip rows. A slip here is the gain lost, and no picture would show it.
- **Mutations** that must each fail the bench: the window shifts on every clock; the "read" flag left out of `srd_q1`'s enable; the position not reset at a new group; the parked
  row read with the strip row; one row too few read at a step over 1024.
- **Super-resolution** (step down 1024, across 1152 to 2048) is a case of its own under 1 and 9, also if only condition B is built; one frame of `sr_NocturneDance_9.ivf` in the whole decoder decides 5.5 M.
- **Then:** `mc_filt_*` and `mc_lane_*` in all builds with ten times the usual iterations; `dec_host_inter_argon`; one picture of `Boxing8-once-3of4` and of
  `Nocturne8-L2T2` in the decoder bench; the netlist replay; Nangate45 synthesis of `mc_filt` before and after for gates and clock; on the card the 638 Argon
  streams, the six clips with scaled references, and clips without any, whose clocks may not rise.
