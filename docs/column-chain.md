# The filter chain by superblock columns (K60-257, step 7 of docs/chip-memory-size.md)

_Design on paper, 2026-12-26, branch `k60-257-chain`, on RTL 2ac5016 (contains batch 30). No product RTL. Decided before: strips of 512 luma
samples, 10 usable superblocks, no split beats, on the new flush engine (docs/column-flush.md, docs/picture-flush.md)._

**Measured** = simulation of the RTL. **Read** = from the RTL. **Computed**, **modelled** (`tools/chain_model.py`), **assumed** as they say.
"Superblock" is 128 x 128 here; a store holds four times as many of 64 x 64. r, c = superblock row and column, i = its number in raster order.

## Result

**Steps A and B are built, and B is a go** (2026-12-26). In whole 4K frames B takes 1.5 to 3.7 % fewer clocks than rows, pictures identical, also in three frames with restoration
(simulated, section 7). It costs about 3 kNAND2 and no memory. **K60-32's faster restoration should come before steps C to F**: until then the small stores make a frame with
self-guided units slower (section 5).

What follows was modelled before B was built. The full schedule, with the small stores, costs no speed in any of the 39 frames
modelled: -2.14 % clocks over four 4K frames with measured chain times (worst frame -0.94 %), -0.71 % over 35 older logs (worst -0.04 %). Both are against
rows **with** the new flush engine. None of the 39 uses restoration; section 5 has three that do. The schedule takes 39.6 Mbit off the chip (computed). The gain is modelled, and too small to be the reason; the memory is.

1. **As the product runs it, reconstruction works in raster order over the whole picture width, whatever the tiles.** So the chain can follow it column by
   column and has nothing to wait for at a tile edge. Some of our own benches decode tile columns in turn; they must change first (section 2).
2. **The chain needs little change.** Its stages already take a band column by column with valid / ready between them. New are: a gate at its
   input, a gate at its output, and superblock counters in place of row counters.
3. **Memory: 31.4 Mbit instead of the guessed 29**, from 71.0 (computed, two tiles an engine; the 29 counted one, which is 1.6 of the difference). 5.3 of it
   are line stores as wide as the picture.
4. **Four things the short plan had missed**, each with an answer below: the strips are shifted up by 19 lines; the picture's last band is higher than a slot;
   block-copy frames would deadlock on that shift; reconstruction may start a block of the next superblock before any hold sees it.

## 1. What each filter reads, and how far it lags

Read from `lf_stream`, `cdef_stream`, `sr_stream`, `lr_stream`. Reach in samples of the plane; "col" is a column of 4x4 blocks.

| stage | left | right | above | below | side information |
|---|---|---|---|---|---|
| Deblocking, luma | reads 7, changes 6 | the same | 7 / 6 | 7 / 6 | level, size, skip, reference of the block itself; the left and upper neighbour's as 8 bits |
| Deblocking, chroma | 3 / 2 | 3 / 2 | 3 / 2 | 3 / 2 | the same, at the odd luma row and column |
| CDEF, both | 2 | 2 | 2 | 2 | skip flags of the 8x8 block, `cdef_idx` of its 64x64; chroma: luma's direction and decision |
| Super-resolution | 3 to 4 | 4 | 0 | 0 | none |
| Restoration, both | 3 | 3 | 3 (deblocked lines at a stripe edge) | 3 (the same) | the record of the unit the column is in |

**No stage reads side information of the superblock to the right.** Only samples are read there. So superblock (r, c) can be filtered as far as its samples go
once it is complete, and its last columns follow when (r, c + 1) is.

**Lag, from the column read to the column sent**

| | deblocking | CDEF | restoration | together | in luma samples | measured |
|---|---:|---:|---:|---:|---:|---:|
| luma, cols | 3 | 1 to 2 | 2 | 6 to 7 | 24 to 28 | **16 to 19 cols, 64 to 76** |
| chroma, cols | 3 | 1 | 1 | 5 | 40 | **12 cols, 96** |

The first columns are what the filters **need** (read from the RTL). The last is the most that was **in flight** at once: the queues between the stages fill
too. How far the lag shrinks when the input stops was not measured. Counting with the larger figure, a superblock of 128 is final when the next one is read, one
of 64 when the next **two** are. Super-resolution adds up to 24 samples (read, not measured). The rules in section 4 count columns that have left;
only the store sizes depend on the lag, and they have the room.

**At a column edge** nothing new is kept: the columns in flight sit in the stages' own column buffers (5, 6, 6 and 4 a plane), which exist.

**At the row above**: line stores as wide as the picture. They stay as they are, because band r + 1 starts after band r ends.

| line store, 4096 wide, all planes | lines, luma / chroma | Mbit at 12 bits, chroma at half width | at 10 bits, as built since K60-247 |
|---|---|---:|---:|
| deblocking `ctx_mem`, and the upper edge's 8 bits | 8 / 8 | 0.80 | 0.67 |
| CDEF `ctx_mem` | 12 / 12 | 1.18 | 0.98 |
| restoration `cy_mem` (6 lines of history, 3 of samples; the history is 14 samples wide for 8 of luma, 10 for 4 of chroma) | 9 / 9 | 1.55 | 1.29 |
| restoration, 4 stripe boundaries of 4 lines | 16 / 16 | 1.57 | 1.31 |
| `edge_line`, for intra prediction | 1 / 1 | 0.20 | 0.16 |
| **new:** skip flags of 4 rows, `cdef_idx` of one row (luma's directions are kept already, in `fc_top`) | | 0.01 | 0.01 |
| **sum** | | **5.31** | **4.42** |

The new line is needed because CDEF filters the last 8 lines of the band above, whose block information has then left the store.

## 2. In which order superblocks leave reconstruction

- **Read:** there is one reconstruction stage. `tile_engines` merges the queues of all engines in front of it: superblock row by superblock row, tile columns from
  left to right, for the tile columns the host starts **together**.
- `TPE = 2` changes which engine a column waits for, not the order. The simulation stops on any superblock out of raster order (`tile_engines`).
- **Measured, batch 30's own nightly** (a3b6b67), every superblock start in the logs:

| suites | superblocks | tile edges crossed inside a row | restarts at (0, 0), a new frame | other steps back |
|---|---:|---:|---:|---:|
| `dec_host` (62 logs) | 6,600 | 1,612 | 313 | **0** |
| `dec_top` with several engines (3 logs) | 215 | 125 | 10 | **0** |
| other `dec_top` (50 logs) | 4,096 | 52 | 198 | **7** |

- **The 7 are real: tile columns decoded one after the other, top to bottom.** They are in `argon_features`, `corpus_full_rtl` and `dec_inter_lr`: one engine, memory for the
  whole picture (`FRAME_WIN` = 0), and a bench that starts one tile at a time. With a store of 10 superblocks that order would stop for good. A window
  build with one engine already refuses such pictures. These three suites must move to `dec_host`, or to a build with enough engines, before step F.

- **Waits at a tile edge:** 3,393 hand-offs in small pictures waited 1,210 clocks of 37 million; at 2160p with 8 columns, 132 hand-offs waited 0
  (measured 2026-12-24, docs/eight-columns.md).

**The worst legal layouts**

| layout | effect |
|---|---|
| 8 columns, the most level 5.1 allows | none on the order |
| columns of very different width, down to one superblock | none on the order; the busiest engine sets the pace, as today |
| many tile rows (8 x 4 is usual on YouTube) | reconstruction pauses until the host starts the next tile row; the chain finishes what is there |
| more than 8 columns | already refused (`win_unsup`) |
| the host starts the columns of a tile row one by one | would stop for good after 10 superblocks; today it stops after a few rows. To be refused: more than one column with `eng_mask` = 0 |

**When is a superblock complete?** Not when the next one starts. The transform side may pass the start while predictions of skipped blocks are still being
written.
**Measured, four 4K frames, 3,570 superblocks:** the last write came before the next start was taken every time, usually 1 to 5 clocks before, up to 41,282; never
after. The same in three small frames. That is a finding, not a guarantee: the RTL does not promise it, so the marker of section 4 stays.

**How evenly does the chain spread its clocks?** This was the model's weakest assumption.
**Measured in the same four 4K frames:** evenly. The dearest superblock took 1.02 to 1.03 times its row's average, and the model gives the same result with an even share (within
0.04 %). **But none of the four uses restoration, and two have CDEF off.** YouTube's 4K streams never use restoration; other encoders do at 4K, some in every frame
(docs/4k60-budget.md). A line of a segment (8 luma or 4 chroma samples) takes 27 to 29 clocks in luma and 31 to 33 in chroma in a self-guided unit (docs/sgr-rate.md, K60-32)
and 1.2 to 1.4 in a Wiener unit, so such rows can be very uneven. How much would
that hurt? Modelled, with each row's clocks shared out differently, against the new flush:

| a row's clocks | 4 frames, all / worst | 35 logs, all / worst |
|---|---:|---:|
| even | -2.15 / -0.92 % | -0.71 / -0.04 % |
| stretches of 256 samples in turn 0.3 and 1.7 times the average | -1.47 / -0.82 | -0.64 / -0.03 |
| all in the left half | +0.32 / +1.63 | -0.02 / **+23.9** |
| all in the right half | +0.61 / +1.74 | +0.12 / **+20.7** |

Units that alternate do no harm. A row with all its work in one half does, where the frame has no time to spare: today's whole rows even that out, a store of
10 superblocks cannot. The last two lines are limits, not real frames.

## 3. Special cases

| case | what happens | answer |
|---|---|---|
| **The shift.** The filters finish a band 19 luma and 15 chroma lines above its end | strips aligned to superblock rows would be final a whole row later, and the store would be a row again | **the strips are shifted too**: lines 128 r - 19 to 128 r + 108. Any line can start a burst, so the DRAM figures stand |
| **The last band** has those 19 lines on top: 112 + 19 = 131 at 2160 lines | more than a slot of 128 | in that band only, a superblock takes two slots and strips are 256 wide |
| First band | 19 lines fewer | none |
| Super-resolution | the output has up to twice as many columns | the store behind the chain counts **output** columns; strips are 512 output samples; the chain is held at a column, not at a superblock |
| Frame narrower than a strip | a strip ends at the row's end | none. A frame one superblock wide has 10 rows in the store before the filters |
| Last column | no right neighbour | as today: the stages run on by themselves when the band's columns end |
| 64 x 64 superblocks | 40 and 44 slots of 64 lines | the slot number counts superblocks; the memory is the same |
| Block copy | see below | the chain passes samples **without** the shift |
| Reset, damaged stream | every counter is cleared at `rst` and at the frame's start | none; the flush keeps its own promise (AV1-21) |

**Block-copy frames.** All filters are off, but the samples still go through the chain, and the shift would stop the decoder: the source of a copy may be
the last 19 lines of a superblock to the left, which would reach DRAM only with the next row. So in these frames every band is passed as if it were first *and*
last: no lines are held back, none are carried. `lr_stream` takes its last line from the picture's height in a last band, so it needs one more input. Then the rule is:

- the source is in one of the last 9 superblocks: read the store;
- it is older: read DRAM. Superblock i starts only when superblock i - 10 **is** there (answered).

This hold costs little at depth 10 and a lot below (modelled as if our 35 frames allowed block copy, against the old flush: -0.65 % at depth 10; +0.06 % with a worst
frame of +23 % at 8; +3.3 % and +65 % at 6). **So block copy, not speed, is what sets 10.**
With 10 superblocks on the chip, 82 % of the 23,331 copies of the desktop clip's first frame read DRAM, against 57 % with two whole rows (counted).
That is about 1.6 M clocks for all copies, against 1.4 M in docs/no-fb0.md (modelled with that note's tool) and 11 M today.

## 4. What holds whom

Counters, all in raster order, cleared at the frame's start:

| | counts |
|---|---|
| `Rn` | superblocks complete |
| `Rd` | superblocks read by the chain, the slowest plane |
| `Out[p]` | output columns that have left plane p, as superblock columns of 128 |
| `Fl` | output columns whose strip the flush has read |
| `Dn` | the same, answered by DRAM (used for block copy and for the end of the frame) |

| who | may go on when | replaces |
|---|---|---|
| reconstruction starts superblock i, **or takes a block of it early** | i - `Rd` < 10; block-copy frames also i - `Dn` < 10 | `hold_rs`, `hold_rc` |
| the chain reads a column of superblock i | i < `Rn` | "the row is decoded" |
| restoration of plane p starts an output column in slot u | u - `Fl` < 11 (last band: two slots each) | `hold_fc` |
| the flush takes a strip | all planes' `Out` are past its right edge | `row_final` |

- **The early take.** `rec_fifo` offers a block of the *next* superblock before that one's start is at the head. Its comment says why this was safe: every hold
  acted on a row, and the early take never leaves the row. With a hold for each superblock, the offer itself must wait.
- **Completion** needs a marker of its own: the head has passed the next start (or the queue is empty at the tile row's end), no block of superblock i waits in
  prediction, and the block-information writers are idle. One bit a held block record is enough (`NBQ` = 4).

**Why it cannot stop for good.** Suppose nothing moves. DRAM answers everything it was sent, so the flush is waiting for a strip s, with everything before s
read. Strips are at most 4 slots wide and the store has 11.

1. Some plane p has not passed the right edge of s. Its next column lies in s, so its slot is free, and p is **not** held at its output. It waits for input.
2. If p waits for luma's directions, luma is behind p. Luma then has not passed s either, so take luma as p. Luma waits for no other plane.
3. So p has read all complete superblocks and needs superblock j = `Rn`. Reconstruction must be held there: j - `Rd` >= 10. So the slowest plane q has 10
   superblocks it could read and does not.
4. q can only be held at its output. Then it is at least 11 slots past the start of s. But p is ahead of q at the input, by at least those superblocks, so p has the input
   for every column of s and one superblock more. That contradicts 1.
5. Block copy: superblock i waits for the strip of i - 10. That strip ends at i - 7 at the latest and is final when i - 6 is read (at 64: i - 33 and i - 31). All of these are complete before i.

The conditions behind it, in superblocks. "Enough" is an upper bound: it counts the chain's whole lag, rounded up to superblocks:

| | enough, 128 | there | enough, 64 | there |
|---|---:|---:|---:|---:|
| store after the filters: strip + lag + 1 | 6 (7 with super-resolution) | 11 | 11 (12) | 44 |
| the same in the last band (two slots each, strips of 256) | 4 (5) | 5 | 7 (8) | 22 |
| store before the filters | 3 | 10 | 4 | 40 |
| the same, block copy: strip + lag + 1 | 6 | 10 | 11 | 40 |

**In the shadow of step A the last band needs less** (simulated, `bin/col_shadow.sh`). With super-resolution by two at 128, 8 slots (4 superblocks) go through and 7 stand still: luma has to be less than
one superblock ahead of chroma, not two. In a picture two superblocks wide 4 slots go through and 3 stand still. The real chain's lag can differ from the shadow's, so the 11 slots stay.
The frame-state writer and the reference reads wait for nothing in this
list. **The proof is on paper; step A below puts the counters and these conditions into every simulation.**

### What step 7 makes unnecessary

| planned work | with step 7 |
|---|---|
| **`fb2` as a ring of 288 lines** (17.7 instead of 23.6 Mbit) | **unnecessary.** The store after the filters is 2.7 Mbit. Build it only if step 7 is dropped or far off |
| `fb2` with one read and one write a bank (K60-236) | stays: same two banks by x[2] and plane |
| K60-254, a second read port on the row store | stays. Its four banks by row become banks by slot: reconstruction is in slot i, the chain at most in i - 1. With two banks, even and odd, they meet at times; the chain then waits a clock |
| K60-255: skip the margin, copy rows of 16, **three planes in flight from DRAM** | stays, and matters more (82 % of the copies). The three fetches are finished before the block is, so they add no wait to section 4 |
| K60-255: hold at a row's start, chain pause by row bank | **unnecessary**: replaced by the block-copy hold above |
| K60-256, `fb0` deleted | must come first |
| `mi_store` with 128 rows (built) | shrinks to 11 superblocks |

Reconstruction also reads the column left of a superblock, which is in the slot before. A copy of that column (2.6 kbit, as `edge_line` for the row above) keeps
it out of the chain's banks.

## 5. The numbers again

**Clocks, modelled** (10 slots before, 11 after, strips of 512 and 256 in the last band, 0.9 clocks lost a line, 24,400 clocks a frame charged for reads the strips
delay; baseline: whole rows with the new flush engine)

| frame | superblock | measured today | model of today, old flush | with the new flush | columns | against the new flush |
|---|---:|---:|---:|---:|---:|---:|
| UEQSkaqrMZA 3 | 64 | 1,635,126 | 1,628,599 | 1,612,188 | 1,597,035 | **-0.94 %** |
| A2NO7BWFt8M 0 (8 x 4 tiles, `TPE` = 2) | 128 | 3,239,634 | 3,198,437 | 3,198,437 | 3,130,350 | **-2.13 %** |
| A2NO7BWFt8M 4 (the same) | 128 | 2,701,199 | 2,678,846 | 2,678,846 | 2,622,683 | **-2.10 %** |
| NocturneDance 5 | 128 | 3,088,790 | 3,084,718 | 3,084,718 | 2,997,490 | **-2.83 %** |

| variant | 4 frames, all / worst | 35 logs, all / worst |
|---|---:|---:|
| **as proposed** | **-2.14 / -0.94 %** | **-0.71 / -0.04 %** |
| reads cost nothing | -2.78 / -0.95 | -1.18 / -0.34 |
| 8 slots before the filters | -2.08 / -0.94 | -0.69 / -0.04 |
| 6 slots | -2.02 / -0.94 | -0.68 / -0.04 |
| **9 slots after the filters** instead of 11 | -0.94 / +0.01 | -0.58 / -0.04 |
| 14 after the filters | -2.28 / -1.22 | -0.73 / -0.04 |
| strips of 256 (128 in the last band), same read cost | -2.05 / +0.28 | -0.70 / -0.04 |
| 2.0 clocks lost a line instead of 0.9 | -1.74 / +1.29 | -0.64 / +0.65 |

- **The store after the filters is the one not to shrink**; the one before could lose 2 to 4 slots for less than 0.15 % if there were no block copy (section 3).
- **The clocks lost a line matter most.** At 2.0 the chain-limited frame gets slower. So the packer's skip stage must not cost a clock a line.
- The replay of today is 0.1 to 1.3 % below the measurement, most in the frames with four tile rows. The percentages compare model with model.

### Frames with restoration

**Restoration at K60-32's planned speed takes these frames out of the chain's hands, and then columns beat rows by 1 to 2 %.** At today's speed the small stores of steps C to F can cost
a natural frame about 4 %. Whether a frame makes 1/60 s (5.5 M clocks at 330 MHz) is decided by reconstruction and the tile engines in all three frames below, not by the order of the filters.

**Frames with a 4K run of their own.** M clocks, rows / columns with the small stores. Reconstruction and chain times are the frame's own, measured in simulation; no frame can end before its
busiest tile engine does (`tools/lr_uneven.py --own --engine`). The replay of the measured rows is within 0.3 to 0.7 %.

| frame | S in Y / U / V | clocks a line, luma / chroma | rows | columns | change |
|---|---:|---:|---:|---:|---:|
| split picture, q50, frame 0 | 10 / 0 / 0 | today: 27.5 / 30.9 | 5.50 | 5.38 | -2.2 % |
| | | 8 / 8 | 5.41 | 5.29 | -2.2 % |
| | | planned: 4.7 / 6.5 | 5.40 | 5.29 | -2.0 % |
| mixed picture, q50, frame 0 | 17 / 5 / 0 | today: 27.5 / 30.9 | 10.84 | 10.78 | -0.6 % |
| | | 8 / 8 | 10.63 | 10.47 | -1.5 % |
| | | planned: 4.7 / 6.5 | 10.60 | 10.47 | -1.2 % |
| natural clip, q36, frame 1 | 4 / 0 / 0 | today: 27.5 / 30.9 | 4.47 | 4.64 | **+3.9 %** |
| | | 8 / 8 | 4.40 | 4.31 | -2.0 % |
| | | planned: 4.7 / 6.5 | 4.38 | 4.31 | -1.8 % |

"S" = self-guided units. All figures modelled; the measured ones are in section 7.

- **Step B alone does not lose on the natural frame** (-3.3 % measured): its stores still hold whole rows. The +3.9 % comes with the small ones.
- **The drawn frames end when their single tile engine does** (5.29 and 10.47 M). No order of the filters and no faster filter gets below that.

**Frames without a run of their own: too low, for the order of size only.** Unit maps are real (`tools/lr_census.py`), times are borrowed from three other 4K frames. Where both exist,
**borrowed times gave totals too low by 22 to 29 % (split), by about half (mixed) and by 26 to 43 % (natural)**. The change from rows to columns can have the wrong sign.

| frame, **times borrowed** | S in Y / U / V | clocks a line | rows, M | columns, M |
|---|---:|---:|---:|---:|
| natural clip, q36, frame 0 | 0 / 0 / 10 | today | 6.40 to 6.85 | 6.36 to 6.78 |
| | | planned | 2.72 to 3.21 | 2.66 to 3.14 |
| mixed picture, q20, frame 0 | 0 / 29 / 26 | today | 15.04 to 15.11 | 14.90 to 14.92 |
| | | planned | 3.41 to 3.86 | 3.27 to 3.72 |
| mixed picture, q35, frame 1 | 83 / 0 / 0 | today | 20.40 to 20.47 | 20.28 to 20.29 |
| | | planned | 4.02 to 4.36 | 3.91 to 4.23 |

- **Withdrawn:** "at the planned speed all 14 frames with self-guided units fit in 1/60 s". That rested on borrowed times; the mixed frame needs 10.47 M whatever the filter does.
- **Chroma counts, and one plane holds up the others.** The three planes run side by side, and a superblock is read when its slowest plane has read it.
  A clock figure is for one line of a segment, 8 samples in luma and **4 in chroma**. So a 256 x 256 chroma unit costs more than twice a luma unit: 0.51 M clocks against 0.23 M today.
- **Measured by K60-32** (`tb/test_lr_rate.py`, `lr_stream` alone, superblocks of 128, all lines counted): 27.5 in luma, 30.9 in chroma; with superblocks of 64 28.6 and 33.2. The engine takes
  24 in both planes; most of the rest is the extra lines of a stripe. **Not modelled:** waits of chroma for luma's CDEF directions, and what a Wiener unit costs (1.2 to 1.4 clocks a line, taken as hidden behind the other filters).
- **What limits slow frames on the card** (measured with the counters of image u250-b31-537943f, 165 clips, 9,980 frames, 2026-12-26). 100 frames took more than 5.5 M clocks in reconstruction. Of these, 18 are over
  by the busiest tile engine alone, 47 by the transform side's work alone (prediction from the picture itself, residuals, adding), 7 of them by both, and 42 by neither of these two. Of the 42, 17 are inter frames of one clip
  (PierSeaSide with film grain) limited by warped prediction: 0.57 clocks a warped luma sample against 0.07 for an ordinary one (fit over 32 frames).
- **The two drawn frames are limited by their single tile engine,** which works for 95 % of the frame. **In the natural key frame measured** (`waterfall` q36 frame 0, 2 tiles, 8.9 M clocks) reconstruction limits
  first, mostly intra prediction and its edges, but its busier engine alone (7.15 M) would also miss 1/60 s. No order of the filters and no faster filter changes that.
- The natural clip is `waterfall` from the SVT Open Content Video Test Suite 2022 (CC BY 4.0) and is not in the repository. The drawn pictures come from `tools/gen_y4m_scene.py`.

**Memory** (chip configuration after steps 1 to 6: 69.4 Mbit in docs/chip-floorplan.md, which counts one tile an engine)

| | now | step 7 | |
|---|---:|---:|---|
| before the filters | 15.73 | 2.46 | 10 slots of 245,760 bits |
| after the filters | 23.59 | 2.70 | 11 slots; one holds the packed samples waiting for the next strip |
| `mi_store` | 6.75 | 1.30 | 11 superblocks 0.51, restoration records for the whole height 0.79 |
| second tile an engine (`TPE` = 2, in the decoder since batch 31) | 1.62 | 1.62 | a second working copy of the CDFs 1.48, input queues 0.14 |
| line stores, tile engines, everything else | 23.31 | 23.32 | |
| **sum** | **71.0** | **31.4** | **39.6 less** (computed) |

**Widths are mixed in this sum:** the two big stores and `edge_line` at 10 bits, the chain's line stores at 12, as built. At 10 bits they save 0.9 more, not
counted here.

Could shrink later (computed, not designed): the records, kept for the whole height because syntax runs ahead without a limit (BUG-76). Level 5.1 allows 2,176
units of 64 x 64 in a picture and the store has 4,096 entries a plane: 0.42 instead of 0.79 if the units are numbered one after the other.

_Memory table checked against the floorplan helper's list of memories, 2026-12-26; its corrections are in._

## 6. In which order to build it

Every step leaves a decoder that passes all suites bit for bit. Before: `fb0` gone (K60-256), 10-bit samples (K60-247), the flush engine (K60-263).

| step | change | what it proves |
|---|---|---|
| **A** (built) | counters, the completion marker, the conditions of section 4: in simulation only | the marker is never early; the holds would never have stopped the decoder |
| **B** (built) | the chain starts a band with its first superblock (gate in `lf_feed`). Stores keep their size | **the clocks.** Go, section 7 |
| **C** | strips from today's `fb2`: shifted, 512 wide, counted by strip; skip stage in the packer | memory bit for bit the same; strips on the card |
| **D** | `fb2` becomes 11 slots; gate at restoration's output; two slots in the last band | -20.9 Mbit |
| **E** | block copy: no shift, the hold on DRAM, sources from slots or DRAM | desktop clips bit for bit |
| **F** | row store of 10 slots, `mi_store` of 11, the early take's hold, copy of the left column | -18.5 Mbit |

- E comes before F: from F on, a copy's old rows are no longer on the chip.
- **What E has to beat:** with K60-255 (branch `k60-255-ibc`, d70171f) copies wait **2,748,771 of 8,529,835 clocks** in a 4K desktop frame (23,331 copies, superblocks of 128;
  measured in simulation by that branch's author, table in its `docs/no-fb0.md`). 28 % of the wait is for the chain, 19 % for rows not released yet, 24 % for the flush before it sent the line
  and 28 % after. Strips should shorten the last three. But more copies will read DRAM than today (now 38,946 of 70,089 plane fetches read only DRAM), so the whole frame's
  clocks are to be compared, not the wait alone. `rtl/ibc_here.sv` decides there which rows are on the chip; it would need the column.
- **Suites:** the streams with several tile columns of `argon_features`, `corpus_full_rtl` and `dec_inter_lr` run in `dec_host_tilecols` and `dec_host_ibc` now, with all engines side by side and
  their pictures also compared with dav1d's or the Argon md5. The other 26 streams of the three suites move at the start of step D. The refusal of several tile columns with `eng_mask` = 0 comes in F, with a test.
- **New streams needed:** heights where the last band is 1 to 19 lines over a slot; widths of 1 to 5 superblocks with super-resolution; 8 columns of which seven are one
  superblock wide; block copy from the last lines of the superblock 256 samples to the left.
- **Chip check** at B, C, D and F. The packer's skip stage is synthesised in C before the design is called final.

## 7. Step B as built

The chain starts a band with its first complete superblock (`sb_marker`, the gate in `lf_feed`). The stores keep their size.

**When both want one bank of the row store, reconstruction gets it** and the chain asks again the next clock (`bk_hold`). The store sets no limit to that wait; it lasts while reconstruction reads that bank.
The bank compare must sit at the edge of the store beside the chains: feed register to compare and back is 1.31 ns of gates (synthesised, Nangate45), 1.69 to 1.84 with two crossings
of the s70 plan (computed); beside the farthest memory V would need 3.19 of 3.03 ns.

**Clocks of whole 4K frames, simulated on the chip's configuration, all pictures identical**

| frame | rows | step B | change | clocks a bank was given away | worth at most |
|---|---:|---:|---:|---:|---:|
| UEQSkaqrMZA 27 | 1,607,936 | 1,584,168 | -1.48 % | 0 | 0 |
| 4thTTlsnjFo 41 | 1,792,452 | 1,750,680 | -2.33 % | 48,124 | 1.4 % |
| split picture, q50, frame 0 | 5,495,772 | 5,310,193 | -3.38 % | 75,505 | 0.5 % |
| natural clip, q36, frame 1 | 4,494,192 | 4,344,581 | -3.33 % | 183,942 | 1.3 % |
| mixed picture, q50, frame 0 | 10,958,570 | 10,556,329 | -3.67 % | 115,268 | 0.8 % |

Measured before batch 32 and the end of `fb0` were merged in. On the merged RTL 4thTTlsnjFo 41 takes 1,750,695 clocks, 15 more, with the same 48,124 given away; one luma request waited 256 clocks there, the longest.

"Worth at most": no order beats the slowest of tile engine, reconstruction and filter chain, each alone. **Banks by slot instead of by row could win back no more than that, so they are decided in step F**, where the slots come.

**Chip check** (Nangate45, against batch 32 with `fb0` out): `fc_rstore` 0.742 to 0.691 ns, `lf_feed` 1.845 to 1.847, `fc_plane` luma 2.237 to 2.228 and chroma 2.208 to 2.241; none counts as slower. `sb_marker` 0.637 ns, 1.0 kNAND2.
`dec_top` and `recon_top` were not synthesised for it.

## What could make it wrong

- The small stores (steps C to F) exist only as a model. B's own forecast was wrong once: -12 % for the split frame, because waits for the tile engine were counted as work that can overlap.
- None of the 39 frames has restoration, super-resolution or block copy. Section 5 has three frames with restoration on their own times; the rest there is on borrowed ones, far too low.
- Read costs of the strips are charged as an upper bound, with the card's controller. A chip's controller must group writes (docs/column-flush.md).
- The figures for self-guided units "today" are those of the first engine (about 30 clocks a line). K60-32 has replaced it: 4.6 to 4.8 clocks a line in luma, 6.4 to 6.8 in chroma (docs/sgr-rate.md, section 10).
- With the small stores chain and reconstruction are closer together; the bank conflicts counted in section 7 are those of whole rows.
