# 4K60 budget: the clock the clips need against the clock the RTL reaches (standing figures of 2026-12-25, image u250-k8b29m90-32dbc94)

> **Correction, 2026-12-28 (K60-286): the "needs" and "margins" in the text below are too good, except where it says otherwise.** They
> were made with a rule that spread the hidden frames evenly over the shown ones (`tools/chip_buffer.py`, removed). In truth the hidden frames of a clip's first group are all decoded before its second
> picture can be shown. With each frame's clocks counted where the stream has it, the test set needs, in MHz:
>
> | pictures of head start, k | 0 | 1 | 2 | 3 | 4 | 8 |
> |---|---:|---:|---:|---:|---:|---:|
> | **batches 39 to 41 (eb990c1c, 55fb240b, eb8df9c1: the same figures), worst of the 154, whole frames (loads and last writes counted; the rows below end at the last tile)** | 673 | 448 | 336 | - | **224** | 165 |
> | streams of the 154 late at 330 MHz, batch 39, whole frames | 63 | 14 | 1 | - | 0 | 0 |
> | batch 39, worst of all 165, whole frames | 701 | 468 | 351 | - | 234 | 165 |
> | streams of the 165 late at 330 MHz, batch 39, whole frames | 73 | 22 | 5 | - | 0 | 0 |
> | **batch 37 (df569ef), worst of the 154** | 660 | 440 | 330 | - | **220** | 163 |
> | streams of the 154 late at 330 MHz, batch 37 | 61 | 11 | 1 (needs 330.1) | - | 0 | 0 |
> | batch 37, worst of all 165 | 696 | 464 | 348 | - | 232 | 163 |
> | streams of the 165 late at 330 MHz, batch 37 | 71 | 19 | 5 | - | 0 | 0 |
> | **batch 36 (f325a4e), worst of 154 streams within 40 Mbit/s** | 659 | 439 | 330 | 264 | **220** | 163 |
> | streams of the 154 late at 330 MHz, batch 36 | 60 | 11 | 0 (the worst needs 329.6) | 0 | 0 | 0 |
> | batch 36, worst of all 165 | 696 | 464 | 348 | 279 | 232 | 163 |
> | streams of the 165 late at 330 MHz, batch 36 | 70 | 18 | 4 | 0 | 0 | 0 |
> | batch 36, 4thTTlsnjFo | 351 | 234 | 175 | 140 | 117 | 108 |
> | batch 36, taras-YGehldC-PA | 387 | 258 | 193 | 155 | 129 | 108 |
> | batch 35 (717674e), worst of the 154 | 715 | 477 | 357 | 286 | **238** | 167 |
> | streams of the 154 late at 330 MHz, batch 35 | 68 | 12 | 1 | 0 | 0 | 0 |
> | batch 35, worst of all 165 | 788 | 525 | 394 | 315 | 263 | 171 |
> | streams of the 165 late at 330 MHz, batch 35 | 78 | 21 | 5 | 0 | 0 | 0 |
> | batch 35, 4thTTlsnjFo | 363 | 242 | 181 | 145 | 121 | 110 |
> | batch 35, taras-YGehldC-PA | 399 | 266 | 199 | 159 | 133 | 110 |
> | batch 34 (7ef2451), worst of the 154 | 726 | 484 | 363 | 290 | 242 | 167 |
> | batch 34, the even spread said | 598 | 299 | 217 | 181 | 178 | 167 |
> | streams of the 154 late at 330 MHz, batch 34 | 70 | 16 | 1 | 0 | 0 | 0 |
> | batch 34, worst of all 165 | 788 | 525 | 394 | 315 | 263 | 171 |
> | streams of the 165 late at 330 MHz, batch 34 | 80 | 25 | 6 | 0 | 0 | 0 |
> | batch 34, 4thTTlsnjFo | 383 | 255 | 191 | 153 | 128 | 112 |
> | batch 34, taras-YGehldC-PA | 437 | 291 | 219 | 175 | 146 | 114 |
> | 32dbc94, the image of the text below: within 40 Mbit/s | 815 | 543 | 407 | 326 | 272 | 166 |
> | 32dbc94, all 165 | 990 | 660 | 495 | 396 | 330 | 198 |
>
> Batch 36 against batch 35, frame by frame over the 165 streams: 2.9 % fewer clocks, first frames 8.0 % fewer. **13 frames in 12 streams
> are still above 5.5 M clocks** (25 in 22 before), 12 of them first frames; the largest is 10.78 M (PierSeaSide-aom-hi-sb64, 30 pictures a
> second), the largest at 60 pictures a second 8.40 M (TimeLapse-svt-p8-crf35). **Corrected on 2026-12-29 (K60-294):** four
> streams seemed 1.0 to 1.5 % slower than in batch 35. That was the measurement: between two tile rows of a frame the host read all counters, the filters caught
> up in that pause, and the pause is not in `T_tile_busy`. All 165 streams were measured again with a host that does not pause: the 79 streams
> with one tile row are the same, the 86 with several take 1.1 % more clocks (single streams up to 8 %, single small frames up to a third). Every figure in the table above and the 13 frames
> are unchanged. Older figures of streams with several tile rows, batch 35 and the 2.9 % here among them, still have the pause in them.
>
> **Streams of slow presets and rare tools (K60-299, 2026-12-29, batch 36's image, 60 pictures each, 15 of 15 bit-exact).** The 165 streams come from fast presets and hardly use
> overlapped, wedge or scaled blocks. MHz needed with 2 / 4 / 8 pictures of head start, mean and worst frame in M clocks:
>
> | stream, 3840x2160 at 60 | Mbit/s | mean | worst | k=2 | k=4 | k=8 |
> |---|---:|---:|---:|---:|---:|---:|
> | ReadySetGo, libaom speed 1, 10 bit | 23.3 | 3.09 | 5.71 | 389 | **260** | 171 |
> | FoodMarket2, libaom speed 2, 10 bit | 21.5 | 2.50 | 5.53 | 357 | 238 | 147 |
> | YachtRide, SVT-AV1 preset 3 | 25.3 | 2.52 | 3.62 | 227 | 152 | 138 |
> | Crosswalk, libaom speed 2 | 14.8 | 2.26 | 4.93 | 208 | 146 | 130 |
> | BoxingPractice, SVT-AV1 preset 2, 10 bit | 26.5 | 1.89 | 4.91 | 219 | 146 | 103 |
>
> At 330 MHz the first two need three pictures of head start. **4K60 is not met with references of another size (K60-300):** two streams whose resolution changes nearly every picture
> (9 sizes, 5 and 10 Mbit/s) take 17.1 and 18.1 M clocks for a 3840x2160 picture, 7.6 M in the mean; the one at 60 pictures a second needs 434 MHz at k = 4. **Batch 39 on the card (2026-12-31):** the same two streams take 4.12 and 5.01 M at worst, 2.3 M in the mean, and need 128 MHz at k = 4: met. With two references a block it was not met there: a super-resolution clip at denominator 12 needed 428 MHz (mean 6.85 M clocks, worst 8.02 M).
> **Batch 40 on the card (2026-12-31):** that clip needs 154 MHz (mean 2.41 M, worst 2.90 M), and the five clips with two references a block 181 MHz at most: met ([scaled-prediction.md](scaled-prediction.md)).
>
> The UVG clips, 176 encodes of 60 pictures, batch 37 (`~/ctc/uvg-u250-b37-df569ef`, all bit-exact): within 40 Mbit/s (168 encodes) 89 are late at 330 MHz
> without a head start, 10 with one picture, one with two (by less than 1 %); the worst needs 220 MHz at k = 4 (RiverBank-aom-ra-1t). Over all 176: 97, 12 and 2 late,
> worst 276 MHz (FlowerKids-aom-hi-sb64, 40.6 Mbit/s). Frames above 5.5 M clocks: 24, batch 36 had 26.
>
> The same 176 on batches 39 to 41 (`~/ctc/uvg-u250-b39-eb990c1c`, `uvg-u250-b40-55fb240b` and `uvg-u250-b41-eb8df9c1`, all bit-exact, the same figures), whole frames: within 40 Mbit/s 101 are late without a head start, 11 with one picture, one with two; the worst needs 224 MHz at k = 4
> (RiverBank-aom-ra-1t). Over all 176: 109, 13 and 2 late, worst 279 MHz (FlowerKids-aom-hi-sb64, 40.6 Mbit/s).
>
> **What these figures leave out (2026-12-30, K60-302): the loads before a frame and the time after its last tile.** The next frame can start only when the filters are done and
> the last write is answered (`prev_open` in `rtl/dec_host.sv`), and its CDF rows are loaded before its START. Neither is in the clocks above. What a frame is held against, 5.5 M clocks at
> 330 MHz, is **loads + START to the last answer**. MHz needed at k = 4 on batch 37's image, tile clocks only and whole:
>
> | stream or set | tile clocks only (the tables) | whole | the median tail of 115 simulations on every frame (as first published) |
> |---|---:|---:|---:|
> | 154 streams within 40 Mbit/s: TimeLapse-aom-ra-1t | 220.0 | 233.6 | 229.4 |
> | all 165: MINECRAFT-svt-scm | 232.1 | 238.3 | 241.5 |
> | UVG within 40 Mbit/s, 168: RiverBank-aom-ra-1t | 220.1 | 231.3 | 227.9 |
> | UVG, all 176: FlowerKids-aom-hi-sb64 | 276.5 | 282.7 | 284.3 |
> | ReadySetGo, libaom speed 1, the worst ordinary stream | 259.7 | **266.3** | 269.0 |
> | FoodMarket2, libaom speed 2 | 238.3 | 249.8 | 246.3 |
>
> **Rebuilt from means per stream, about 1 MHz of rounding, loads from one small simulated frame (8,751 clocks; 4K frames read 6,045 since)**. A stream's mean tail is the host's logged wait (steps of 0.1 ms, 9,000 clocks) plus the time it
> spent reading counters before that wait (62,000 clocks; for a stream that then hardly waits it is an upper limit), and every frame of the stream got that mean. The tails are 76,000 to 263,000 clocks a stream, 113,000
> in the median of the 165. Frames over 5.5 M clocks within 40 Mbit/s: 9 become 11 of 9,318. So 330 MHz holds with four pictures of head start; with two, the worst of the 154 needs 350 MHz.
> **Counted for every frame on batch 39's card run (2026-12-31):** TimeLapse 224, MINECRAFT 234, ReadySetGo 262, FoodMarket2 241 MHz. So the rebuilt figures above were 4 to 10 MHz too high.
>
> **Heavy frames have the shorter tail, and they set the MHz.** Where a frame is light the filters are behind when its last tile ends and still have bands to do; a heavy frame has kept them waiting, and only the last
> band and its flush are left. In simulation, batch 38's RTL in the image's configuration: ReadySetGo frame 0 (5.71 M tile clocks) has a tail of 81,736, RaceNight-aom-aq2-3x1 frame 0 (2.92 M) 86,064, its light frame 3
> (1.65 M) 133,508. In the 20 different whole frames of 3840 wide with 32 to 34 bands whose logs are still there (various commits), the ten above 3.6 M clocks have 81,727 to 133,469, the ten below 105,660 to 436,137. So a stream's mean
> gives its heavy frames too much rather than too little, and a "whole" above that rests on a mean over 133,000 is probably some MHz high (TimeLapse, RiverBank, FoodMarket2: means of 183,000 to 185,000).
>
> **What batch 37 costs (K60-266, F1).** It keeps reconstruction at most 64 superblocks of 64 (16 of 128) ahead of the filters, which saves 5.23 Mbit. Tile clocks of the same frames on the card, batch 36
> without the host's pause against batch 37, 21,419 frames of 355 clips, by their clocks on batch 36:
>
> | tile clocks of the frame | frames | sum | frames that lose over 1 % |
> |---|---:|---:|---|
> | under 1.6 M | 13,403 | +4.91 % | not counted |
> | 1.6 to 2 M | 4,228 | +1.02 % | 187 lose over 5 % |
> | 2 to 3 M | 3,083 | +0.42 % | 31 lose over 5 %, the largest +452,738 clocks |
> | 3 to 4 M | 424 | +0.07 % | 10 |
> | 4 to 5.5 M | 155 | -0.50 % | none |
> | over 5.5 M | 126 | -0.29 % | none |
>
> Part of this is only counted elsewhere: the wait for the filters used to come after the last tile, where nobody counted it. Whole pictures, START to the last write answered, simulated on
> f325a4e and df569ef: NocturneDance-svt-ld frame 5 takes the same time to the clock (1,636,186) although its tiles end 108,361 clocks later. **Part of it is a real loss:** YachtRide8-svt-p3-1x2 frame 5
> takes 3,395,664 clocks instead of 3,226,969, 5.2 % more. Its upper half is limited by the filters and its lower half by reconstruction; before, reconstruction built up a lead in the
> upper half and spent it in the lower one, and the lead is now capped. A frame near the 5.5 M limit could behave so too; none of the 281 above 4 M here does. The MHz needed in the tables above
> are those of batch 36 within 1 MHz.
>
> The UVG clips, 176 encodes of 60 pictures, batch 36 (`~/ctc/uvg-u250-b36-f325a4e-short`, all bit-exact): within 40 Mbit/s (168 encodes) 78 are late at 330 MHz
> without a head start, 10 with one picture, none with two; the worst needs 219 MHz at k = 4 (RiverBank-aom-ra-1t, 21.3 Mbit/s, 50 pictures a second). Over all
> 176: 86, 12 and 1 late, worst 275 MHz (FlowerKids-aom-hi-sb64, 40.6 Mbit/s, 50 pictures a second).
> Measured without the host's pause between tile rows (K60-294); with it 76 and 84 stood here, the 128 encodes with several tile rows read 1.7 % fewer clocks, and the frequencies were the same.
>
> The UVG clips, 176 encodes of 60 pictures, batch 35 (`~/ctc/uvg-u250-b35-717674e`, all bit-exact): within 40 Mbit/s (168 encodes) 82 are late at 330 MHz
> without a head start, 15 with one picture, 2 with two; the worst needs 240 MHz at k = 4 (RiverBank-aom-ra-1t, 21.3 Mbit/s, 50 pictures a second). Over all
> 176: 90, 17 and 3 late, worst 292 MHz (FlowerKids-aom-hi-sb64, 40.6 Mbit/s, 50 pictures a second).
>
> The UVG clips in full length (300 or 600 pictures, 48 encodes, 50 or 60 pictures a second, image u250-b33-30984c4,
> `~/ctc/uvg-whole-u250-b33-30984c4`): within 40 Mbit/s (30 encodes) 21 are late at 330 MHz without a head start, one with one picture, none
> with two; the worst needs 209 MHz at k = 4 (ShakeNDry-aom-hi-sb64, 38.1 Mbit/s). Over all 48: 39, 15 and 4 late, worst 364 MHz
> (FlowerKids-aom-hi-sb64, 45.0 Mbit/s, 50 pictures a second). The old rule, with every clip at 60, said 157 and 271.
>
> The worst stream within 40 Mbit/s is TimeLapse-aom-ra-1t (14.6 Mbit/s) up to k = 4. Margin (reach / need at k = 4), batch 35 with its reach
> of 446 MHz (typical corner, as every reach on this page): **1.87** within 40 Mbit/s, 1.70 over all, 3.36 on the two YouTube clips. Batch 34 (437 MHz): 1.81, 1.66, 3.00.
> With estimated wire lengths (OpenROAD's placement, no routing) batch 35 reaches 418 MHz at the typical corner: 2.391 ns, `~/chip/decoder-nangate45-5c83038-rc16` timed again on
> 2026-12-28 with the 74 net drivers OpenROAD's netlist had lost (416 MHz without them).
> **Two faults of the chip flow (K60-288):** the chip flow maps 59 memories of batch 35 to macros without write-through, where the RTL means the new word when it is
> read in the clock it is written. The netlist lacks that bypass: up to 0.13 M NAND2 by estimate, and its delay is in neither clock figure. The RTL, the
> simulations and the FPGA images are not affected. The netlist also failed
> against the RTL for a second reason: Yosys' `arith_tree`, in the version the flow is pinned to, got 8 of the 2,220 sums it makes wrong (counted
> exactly on f325a4e; all in the row address of chroma from luma's alpha). The step is removed; it brought next to nothing, and the 8 sums no measurable
> difference in size or clock. **Closed on 2026-12-29:** the netlist of f325a4e with
> both repaired ran beside the RTL for 1,640,258 clocks (29 frames, four streams) without a difference: 5.976 M NAND2, 2.212 ns (452 MHz) without wires, 2.362 ns (423 MHz) with
> estimated ones, both at the typical corner. Figures of earlier netlists keep both faults.
> For 32dbc94 (407 MHz, typical corner): 1.50, 1.23 and 2.13,
> where the text below has 2.30, 2.00 and 3.005.
> A head start of k means that picture p is due (1 + k + p) picture times after the decoder starts. The clocks are `T_tile_busy` less
> `P_late` (32dbc94 has no `P_late`), without the host's gap between frames; the even-spread row has the gap in. On the same clocks
> it would read 173 at k = 4. The tools count this way since batch 35, and `docs/checkpoints/chip.csv` is recomputed.

The goal is 4K at 60 pictures a second on the chip this RTL describes (2026-12-04). The FPGA card is the test bench:
it runs whole clips bit-exact and counts the clocks every frame takes. This document says what the budget is, where
it stands, and what sets it. It replaces the budget of 2026-11-13, which was written in samples a clock at the
card's 100 MHz; that text, with its FPGA resource counts, is in git at 7654384.

Every figure names where it was read. "Measured" is the card or a synthesis run; "bound" and "model" are not.

## The budget: two numbers and their ratio

- **Need**: the chip clock at which no picture of a clip is late, when the display starts k pictures after the
  decoder: output picture p is due (1 + k + p) picture times after the decoder starts (`tools/head_start.py`; its docstring has
  the whole rule). A frame's clocks are the card's counters, its loads and from START to the last write's answer where the host software counts them, else the tile clocks; the decoder runs flat out as long as a frame buffer is free. Hidden frames
  cost their clocks where they are decoded, so the first group of a clip, whose hidden frames all come before its second
  picture, sets most needs at small k; with a large k it is the mean frame x 60. 10 + k frame buffers are enough for any stream.
  `bin/ctc_card.sh` prints the needs after every card run (`need.txt`).
- **Reach**: the clock the whole decoder closes at in a process (`bin/chip_synth.sh decoder`, read by
  `tools/chip_scoreboard.py`). **Always at the typical corner** of the library (Nangate45: 1.10 V, 25 C). A chip is signed off at the slow corner, where its
  reach and its margin are smaller: [chip-corners.md](chip-corners.md).
- **Margin** = reach / need at k = 4. Proposed target (K60-28, 2026-12-05): 30 % to spare after layout. It does not say at which corner; the reach it is compared with is typical.

One command writes the row: `tools/chip_scoreboard.py --image <image> --append docs/checkpoints/chip.csv`.

## Where it stands (main 32dbc94, image u250-k8b29m90-32dbc94, Nangate45; read 2026-12-25)

| | k = 0 | k = 2 | k = 4 | k = 8 | mean frame | worst frame |
|---|---:|---:|---:|---:|---:|---:|
| 4thTTlsnjFo needs, MHz | 386 | 180 | 128 | 126 | 2.03 M clocks | 6.04 M |
| taras-YGehldC-PA needs, MHz | 285 | 159 | 136 | 134 | 2.19 M | 4.55 M |

(`docs/checkpoints/chip.csv`, row 32dbc94; both clips identical to the reference on the card, 240 and 250 pictures. The row
before it, 17b163d, read 395 / 168 / 128 / 125 and 288 / 164 / 139 / 137. Between the two: eight tile columns on four
engines (TPE = 2, K60-179, `docs/eight-columns.md`) and the tile engine's loop in fewer clocks (K60-231, `docs/tile-engine-loop.md`), which
these two clips hardly feel. The image runs at 90 MHz. The clocks were read a second time: in the first pass 4thTT was disturbed by
other work on the host, see the last point.)

- Reach, before layout, typical corner: **407 MHz** (392), set by `u_dec/u_rc/u_itx` (inverse transform); then luma deblocking at 427, 433 and 440. No
  endpoint misses 400 MHz (201 did); clk2x worst path 2.156 ns. Margin at k = 4 on these two clips: **3.005** (2.818).
- **The two halves of the margin are not quite the same decoder.** The card image takes two tile columns an engine (`TPE = 2`); the
  synthesis takes one (`TPE = 1`, `config.txt` of the run names no `TPE`; `bin/chip_synth.sh decoder` sets 2 since 2026-12-25, and chip.csv's last column says which a row is). At
  the commit where both were synthesised the difference was small: 391 against 392 MHz, +0.3 % logic, +1.6 Mbit
  (`docs/eight-columns.md`). It has not been measured at 32dbc94.
- Size: **7.734 M NAND2-eq (7.858), 386,601 flip-flops (381,146)**, SRAM 276.7 Mbit (274.3). The area of the memories is in
  neither figure; `docs/chip-memory-size.md` (K60-240, not on main yet) is the plan for them; its steps are in `docs/datasheet.md`.
- **The AOM test set, 60 frames a stream, 165 streams with the 8 x 4 tilings among them, every one identical to dav1d on the card.** Worst
  need at k = 4 inside the target's 40 Mbit/s: **177 MHz** (231 on 6009c0a, 283 on 17b163d), MINECRAFT with libaom's screen
  tools; margin **2.30**. Next inside it: Tango at 36 Mbit/s 174, FoodMarket2 with 8 x 4 tiles 172. Over all: 204 MHz, FoodMarket2 at
  40.5 Mbit/s, margin 2.00. Table: atium `~/ctc/all-u250-k8b29m90-32dbc94-merged/need.txt`.
- **Screen content no longer sets the need by a distance**: MINECRAFT takes 2.88 M clocks a frame (3.78), EuroTruck 2.19 M (2.75).
- **Outside the set, heavy intra block copy is slow** (K60-258): a synthetic 4K desktop with every frame intra takes 15.5 M clocks a
  frame, 11.2 M of them waiting for the copies' fetch, against 6.9 M for the same pictures coded without it. That clip would need
  about 819 MHz at k = 4; with copies on key frames only, 168 MHz. **Measured again on batch 40 (55fb240b, 2026-12-31): 268 MHz and 123 MHz**, mean 5.05 M and 1.63 M clocks a frame, both bit-exact. None of the streams above uses block copy much: libaom switches it
  off at `--cpu-used=5`, the setting they were made with (K60-250).
- Low-delay streams of light frames read up to 16 % more clocks than on 6009c0a (0.88 -> 1.02 M a frame at most in the mean); their need is far
  below the worst. Whether that is the decoder or the host is not known (K60-232).
- **The card's clocks depend on the host.** In this set 24 streams, run in the same four minutes, read up to 87 % slow; they are
  replaced by a second pass. It began 30 s after 12 suites started to compile at once. A higher priority for the host software changes nothing.
- Not in any figure: layout. Single blocks were placed at 9a5a3ff (`docs/chip-layout.md`), the decoder was not.

## What sets the need

`tools/chip_budget.py --image u250-k8b29m90-32dbc94` (output kept in atium `~/logs/chip-budget-k8b29m90-32dbc94.txt`). It
splits every frame's clocks into the buckets of `tools/host/perf_budget.py` and gives the need with one bucket
removed from every frame. These are bounds: they assume no other wait grows in the bucket's place. (The two YouTube
clips; what sets the test-set streams is in the section above.) How loose such a bound can be, MINECRAFT shows: 38 % by
its bucket, 0.26 % in truth. Whether the prediction rows below are near the truth is not known; on an image with the
pace counters `tools/host/pace.py` bounds everything behind the engines together (`docs/pace-counters.md`).

| need at k = 4 / k = 8, MHz | 4thTTlsnjFo | taras-YGehldC-PA | share of the clip's clocks |
|---|---|---|---|
| today | 128 / 126 | 136 / 134 | |
| reconstruction's own work gone | 88 / 84 | 64 / 62 | 40.6 % / 59.5 % |
| waits for inter prediction gone | 114 / 69 | 115 / 90 | 46.7 % / 32.9 % |
| waits for the syntax engines gone | 126 / 124 | 135 / 133 | 1.2 % / 0.4 % |
| idle clocks no counter names gone | 127 / 125 | 135 / 133 | 0.7 % / 0.4 % |
| mode-info writer, outside holds, tail (each) | 121 to 125 | 129 to 133 | 4.2 % or less each |

Which frames set it (the frame where cum clocks / ((i + 1 + k) T) is largest):

- **4thTT at k = 4 is the average of its first 152 frames** (work 39 %, prediction waits 48 %), at k = 8 of the whole
  clip. Its opening frames set only k = 0 and k = 2 (frame 0 alone 6.0 M clocks, work 96 %).
- **taras at k = 4 and k = 8 is the average of nearly the whole clip** (254 frames: work 60 %, prediction waits
  32 %).

The text from here to the end of this section was written on earlier images (7654384, b75c15e) and has not been
redone since.

So there are two different things to shorten:

1. **The mean frame**, which is what a long clip needs whatever the buffer. Light frames are not cheap, for two
   different reasons (`~/measure4k/recon_<clip>_u200-bac90-7654384.csv`, all six clips; read on that image, not redone on b75c15e):
   - **A hard floor of 1.50 M clocks, set by the filter chain.** The smallest frame of every clip is 1,500,679 to
     1,520,463 clocks, whatever the clip, and on those frames reconstruction is held by the chain's row store
     (`H_row_store` 27 to 32 % of the frame). Luma CDEF paces the chain (K60-31). 4thTT and taras touch this floor
     on 15 and 18 frames; the four lighter clips live on it (their mean frames are 1.61 to 1.98 M clocks, 149 to
     235 of about 250 frames under 1.6 M), so for such streams the chain's pace IS the need: about 100 to 120 MHz.
   - **Above the floor, light frames wait for inter prediction.** A 6.7 kB frame of 4thTT takes 2.04 M clocks with
     the transform side waiting for a prediction in 78 % of them and no hold; the smallest tenth of frames average
     1.65 M and 1.82 M. A block's prediction is a serial chain with two blocks in flight (`docs/mc-floor.md`).
2. **The heavy frames at a clip's start**, which are reconstruction work and syntax. Over 4thTT's first three
   frames the transform side's states are dequantisation 15.2 %, inverse transform 11.8 %, intra prediction 11.5 %,
   edge preparation 6.1 %, residual add 5.3 % of the clocks; over taras's first five, intra prediction 24.5 %,
   inverse transform 17.0 %, edge 12.4 %, add 11.2 %.

## The levers

The table of 2026-12-07 that stood here is in git at 8695cce. What became of its rows:

| lever | state on 32dbc94 |
|---|---|
| sign pass over the non-zero coefficients (K60-195) | in the RTL (`coef_rd`) |
| engines side by side (K60-176) | built as a deep store behind each engine (`rtl/ev_store.sv`, K60-202) |
| more than two blocks in flight | built: `NBQ = 4` (`docs/prediction-lookahead.md`) |
| block syntax: the MV stack wait, the clocks around `all_zero` | two rounds built (`docs/block-syntax-clocks.md`, `docs/tile-engine-loop.md`) |
| dequantisation, inverse transform, intra prediction | the unrolled transform (`docs/itx-fast.md`), faster intra (`docs/intra-throughput.md`) and the residual beside the prediction (`docs/recon-two-paths.md`) are in; they are still the largest share of the clocks (table above) |
| vertical sides not held while the transform side works (K60-194) | built on a branch, 0.4 %, not merged |
| the filter chain's pace, luma CDEF (K60-31, K60-120) | not checked for this revision |

Reach (typical corner): the slowest block is the inverse transform at 407 MHz, then luma deblocking at 427 (`chip.csv`). The tile
engine's paths that led this list on 2026-12-07 (370 and 386 MHz) are gone from it.

## Memory traffic

4K60 4:2:0 is 746.5 M samples a second (3840 x 2160 x 1.5 x 60). The picture is written once: 0.75 GB a second at
8 bits, 0.94 GB a second as packed 10-bit (51 samples in 64 bytes, `docs/packed-ref.md`). Reference reads are 2 to
3.4 times the samples written (the filters' margins and compound prediction): 1.5 to 2.5 GB a second at 8 bits, 1.9
to 3.2 GB a second packed 10-bit. That is arithmetic. **Measured** on the standing image, as a lower bound: 3.39 GB a second
for 4thTTlsnjFo and 3.15 for a-KVphGrfgQ (both packed 10-bit), 2.26 for taras-YGehldC-PA (8-bit), at 60 shown pictures a second; the
other clips and the source are in `docs/datasheet.md`. So the arithmetic range is too low at its top. The traffic does not depend on the decoder's clock; it sizes the DRAM interface.

## What the need figure leaves out

- A frame's clocks end when its last tile is done. The filter chain's tail behind the last block is not counted;
  its back-pressure is (the "held from outside" bucket: 0.6 % of the clocks of 4thTT and taras, but the whole
  floor of a light frame, above).
- The clocks are the card's, at 90 MHz with its DDR4 controller. A chip's memory has its own latency in clocks,
  which grows with the chip clock (`docs/chip-figures.md`).
- The ledger `chip.csv` has two clips. The other four YouTube clips are bit-exact too, and the test set's need is in its own table.
- The Annex E decoder model (K60-181) would state k properly; k = 4 is a working assumption.

## What real 4K streams look like (measured, small sample)

Headers of the first ~250 frames of nine YouTube 2160p AV1 videos, seven of them 60 fps
(`~/projects/openav1-4k60/` on the Pi: `yt_sample.sh`, `hdr_census.py`, the samples):

| tile columns x rows | superblock | videos |
|---|---|---|
| 4 x 1 | 64 | 5 |
| 8 x 1 | 64 | 1 |
| 8 x 4 | 128 | 3 |

- None is a single tile. The fewest tile columns is 4.
- The loop filter is on in nearly every frame for seven of the nine (0 of 255 and 66 of 255 frames in the other two).
- None of the nine uses loop restoration or super-res; six use CDEF in every frame (see the next section).
- Our 1080p scoreboard clip (`in_to_tree-aom.ivf`) has the loop filter **off in 428 of 548 frames** and is a single
  tile: it under-weights the filters and cannot show a tile-engine gain.
- Limits of this sample: one service, nine videos. libaom's default is one tile, so a single-tile 4K stream must
  decode correctly; it need not reach 60 fps.

## Which filters and how many tiles: more streams and the encoders themselves (measured 2026-11-13 evening)

Frame headers read with `~/projects/openav1-4k60/hdr_census2.py` (on the Pi; samples in `other/`, encodes in `enc2/`).

Real streams:

| source | samples | tiles | loop restoration | CDEF | super-res |
|---|---|---|---|---|---|
| YouTube 4K / 8K / 1080p, family A (sb64) | 9 | 2x1 (1080p), 4x1, 8x1 | never | allowed in all, non-zero in most frames of 8 | never |
| YouTube 4K / 8K, family B (sb128) | 8 | 8x4 | never | switched off for the whole stream | never |
| Bilibili (only 852x480 AV1 without a login) | 5 | 1x1 | in 12, 47, 63, 185 and 198 of 204 frames, Wiener and self-guided | non-zero in most frames | never |

What the software encoders write by default and at their speed settings (Debian 13 packages through ffmpeg: libaom
3.12.1, SVT-AV1 2.3.0, rav1e 0.7.1; 24 frames of an 8K sample scaled down to 4K and to 1080p, constant quality):

| encoder, setting | tiles at 4K | loop restoration at 4K (frames) | at 1080p | CDEF non-zero at 4K |
|---|---|---|---|---|
| libaom good, cpu-used 1 (ffmpeg default; 7 frames) | 1x1 | 1 of 7, Wiener | 1 of 7 | 6 of 7 |
| libaom good, cpu-used 4 | 1x1 | 6 of 26, Wiener and self-guided | 8 of 26 | 15 of 26 |
| libaom good, cpu-used 6 and 8 | 1x1 | none | none | 18 of 25 |
| libaom realtime, cpu-used 8 | 1x1 | none | none | 24 of 24 |
| SVT-AV1 presets 4, 6, 8 | 1x1 | 7, 10, 11 of 24, Wiener only | 10 of 24 | 17 to 20 of 24 |
| SVT-AV1 presets 10, 13 and ffmpeg's default | 1x1 | none | none | 0 of 24 |
| rav1e default, speed 4, speed 6 | 1x1 | 24 of 24 (switchable) | 24 of 24 | 24 of 24 |
| rav1e speed 10 | 1x1 | none | none | 24 of 24 |

Documented: SVT-AV1's parameter table lists restoration, CDEF and the deblocking filter as enabled by default and
the tile defaults as 0 ("default changes per resolution"); libaom's speed features switch both restoration filters
off in realtime mode and the self-guided one from speed 5 in good mode; the aomenc manual says restoration is on by
default except in realtime mode.

Readings:

- **Restoration is not used by YouTube at any resolution sampled, and it is used elsewhere**: by another service at
  low resolution, and at 4K by the slower settings of all three software encoders (a third of the frames with libaom
  and SVT-AV1, every frame with rav1e). SVT-AV1, the most used of them, wrote Wiener only.
- **Every software encoder writes a single tile at 4K unless told otherwise.** Tile engines multiply YouTube's
  streams; a 4K file someone encoded themselves is one tile and needs the whole rate from one engine.
- Super-res did not appear anywhere.
- Limits: 22 real streams from two services, one 24-frame clip per encoder setting, one version of each encoder.
  No data on Netflix, Meta or hardware encoders: a web search found no primary source that lists the tools they use.
