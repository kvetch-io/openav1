# The filter chain by superblock columns (K60-257, step 7 of docs/chip-memory-size.md)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

_Design on paper, 2026-12-26, branch `k60-257-chain`, on RTL 2ac5016 (contains batch 30). No product RTL. Decided before: strips of 512 luma
samples, 10 usable superblocks, no split beats, on the new flush engine (docs/column-flush.md, docs/picture-flush.md)._

**Measured** = simulation of the RTL. **Read** = from the RTL. **Computed**, **modelled** (`tools/chain_model.py`), **assumed** as they say.
"Superblock" is 128 x 128 here; a store holds four times as many of 64 x 64. r, c = superblock row and column, i = its number in raster order.

## Result

**Steps C to F against the tree of 2026-12-28 (717674e): section 8.** It changes three things below: the order (`mi_store` first), the depth of the store before the filters
(16 slots proposed, not 10), and the block-copy rule (the DRAM hold must be one superblock tighter than the store).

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

**In the shadow of step A the last band needs less** (simulated with a shadow that is gone since D; the ring itself now shows it, `bin/slot_ring.sh`). With super-resolution by two at 128, 8 slots (4 superblocks) go through and 7 stand still: luma has to be less than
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

## 8. Steps C to F against today's tree (K60-266, 2026-12-28, on 717674e; no RTL)

**Proposal: F in two halves, and `mi_store` first.** Order: F1 (`mi_store` and the hold by superblock), C + D (`fb2`), E (block copy), F2 (row store). F1 saves 5.2 Mbit by itself,
needs neither C, D nor E, and puts the only step that can cost real clocks, the hold, on the real filter chain at once. All steps: **66.2 to 28.3 Mbit** with 16 slots (26.6 with 10).

### Memory, from the real list

Today: `mems.tsv` of `~/chip/decoder-nangate45-5c83038-rc16` (product options), 66.197 Mbit of SRAM. After: computed. N = slots before the filters, 16 (10 in brackets).

| memory | today, Mbit (macros) | F1 | C | D | E | F2 | what is left |
|---|---:|---:|---:|---:|---:|---:|---|
| `u_fb2` `pic_ring`, luma and chroma, two banks | 23.593 (144) | | same | **2.703** (66) | | | 11 slots of 245,760 bits |
| `u_rs` `fc_rstore`, three planes | 15.729 (768) | | | | | **3.932** (2.458) | N slots of 245,760 bits |
| `u_mi` lf_info (luma) | 3.539 (1) | **0.470** (0.304) | | | | | N + 1 superblocks of 27,648 bits |
| `g_mi[1,2]` lf_info (chroma) | 1.311 (2) | **0.174** (0.113) | | | | | 10,240 bits each |
| `u_mi` and `g_mi` `g_ph` (transform sizes) | 0.983 (48) | **0.131** (0.084) | | | | | 7,680 bits each |
| `u_mi` `sk` (skip flags for CDEF) | 0.131 (1) | **0.023** (0.016) | | | | | N + 2 superblocks and a line of 4 rows, 4 kbit |
| `u_mi` and `g_mi` `lr_units` | 0.786 (3) | same | | | | | whole height (BUG-76); 0.42 if numbered, own ticket |
| `edge_line` | 0.164 (4) | | | | | same | **must stay**, see below |
| line stores of the chain (`ctx_mem`, `cy_mem`, `u_bs`, `u_sra`, `u_srb`, directions, column buffers) | 5.81 | | | | | | as wide as the picture |
| tile engines, motion stores, reference path, transforms, the rest | 14.15 | | | | | | not touched |
| **sum** | **66.20** | **61.03** (60.75) | same | **40.14** (39.86) | same | **28.34** (26.59) | |

- **Area by the shape model** (`synth/chip/sram_lib.py`, no compiler behind it), memories only, 57.7 mm2 today: `fb2` 14.2 to 1.6; row store 19.0 to 3.1 at 16 slots (2.0 at 10). Small macros are
  worse per bit, and the row store's shape matters: today's one macro a sample lane would become 768 macros of 10 bits and 4.7 mm2. Words of four samples with a write mask make it 192 and 3.1.
- **16 slots instead of 10 cost 1.75 Mbit and 1.1 mm2.** They also make the slot number the low bits of the superblock count (64 for superblocks of 64) and give four banks of four slots; 10 is not a multiple of 4.
- **`edge_line` cannot go if F2 comes.** K60-274's note that it looks removable is right for today's store, which still holds the row above. A store of 10 or 16 superblocks does not.
- C and E save nothing. E adds a few counters. D adds 50 samples a plane waiting for the next strip (they stay in the last slot, already counted).

### One gap in the plan: who frees a slot of `mi_store`

Section 4 frees it with `Rd`, the superblocks `lf_feed` has read. **Read in the RTL:** skip flags and `cdef_idx` are not read by `lf_feed` but by `cdef_stream` at its own, later column (`rd2_col`, `cdr_col64`).
So `sk` and the `cdef_idx` registers need the CDEF's cursor or more slots (N + 2 at 128; the lag is up to 19 columns of 4, so 2 more of 64). The shadow of step A did not check this: it frees with `Rd` as well. `lf_info` and the transform
sizes are read by `lf_feed` only, so `Rd` is right for them. A fault for it belongs in F1's suite.

### Clocks

`tools/column_steps.py` (new) replays a frame on its own times. **How good it is:** for eleven current runs with step B it is within 0.5 % of the measured frame (K60-281's frames, all with superblocks of 64 and no restoration);
of the three frames with restoration two are 0.3 and 0.7 % below the measurement and **the split frame is 6.8 % below**, because its tile engine's waits are taken as reconstruction's work.

Percent of step B's clocks, modelled, restoration at K60-32's measured speed (4.7 / 6.6 clocks a line). Seven frames with a probe / 25 older logs; mean, worst:

| step | no restoration | maps of units laid over them (6 maps) | known how |
|---|---|---|---|
| F1, hold at 10 | +0.20, +1.4 / +0.10, +2.2 | +1.71, **+9.8** / +0.55, +5.5 | model; then measured by F1 itself |
| F1, hold at 16 | +0.11, +0.7 / +0.04, +1.1 | +0.65, **+4.0** / +0.29, +4.3 | the same |
| C | 0 to +0.5 | the same | the strips' read cost, 24,400 clocks a frame, an upper bound from the card's controller |
| D, 11 slots | +0.77, +1.3 / +0.73, +1.5 (with C's) | +0.43, +1.3 / +0.37, +1.5 | model |
| E | block-copy frames only, below | | counted and modelled |
| F2 | 0 beyond the hold; bank conflicts not modelled | | today at most 1.4 % could be won back (section 7) |
| **all, 16 slots** | +0.86, +1.5 / +0.75, +2.2 | +1.09, **+4.2** / +0.64, +4.8 | model |
| **all, 10 slots** | +0.95, +2.1 / +0.80, +3.3 | +2.13, **+10.2** / +0.90, +6.0 | model |

So C to F give back part of B's 1.5 to 3.7 %. The +10.2 % is the split frame (4.73 to 5.21 M in the model); without it the worst at 10 slots is +6.4 %.

**On the shared LPDDR4X with the reference cache** D and the hold cost nothing in the replay of frames 18, 19 and 41 (superblocks of 64): reconstruction waits for its references there, and the flush of whole rows ran at full
speed (measured). **Not known:** what strips cost on that memory. C measures it.

### A row with all its restoration in one half

**Step B's measurements do not cover it.** B still holds whole rows, and that evens a row out; and its frames had the first restoration engine. What is known now:

- **The +23.9 % is gone as a figure.** It put all of a row's clocks, of any kind, into one half. With real unit costs a superblock in self-guided units takes at most 9,626 clocks (128 lines x 16 segments x 4.7), and the others keep their own time.
- **The filter alone always keeps up:** 5.5 M clocks are 10,784 for each of 510 superblocks. One-sided rows cost clocks only where reconstruction is one-sided as well, or has no time to spare.
- **Scaled to reconstruction at 5.4 M** (32 frames x 6 maps): all steps push 21 of 192 replays over 5.5 M at 10 slots, 18 at 16; most by a few hundredths, at 10 slots by up to 0.35 M, at 16 by up to 0.21 M. Six of the 21 go over by the
  strips' charged read cost alone.
- **Real unit maps** (census, on five borrowed frames, at 10 / 12 / 14 / 16 slots): split q35 frame 1 (43 self-guided units, all in the left half) up to +5.4 / 4.8 / 4.5 / 4.4 %; mixed q35 frame 1 (83 of 120 units) +10.4 / 5.1 / 4.2 / 3.7 %;
  on their own times the three measured frames +0.2, +0.6 and +0.7 % at any depth.
- **The depth before the filters is what helps, not the one behind:** 14 instead of 11 behind changes 0.1 %.

**Hence 16 slots, and F1 first:** its hold runs on the real chain with `split_q35` frame 1 before anything else is rebuilt. If that says 12 is enough, the number is a parameter.

### Block copy

Frame 0 of the desktop clip, 3840 x 2160, 128, 23,331 copies. The frame takes 8.50 M clocks today (measured on 9da089f), so it misses 5.5 M with or without this.

| | today, two rows | 10 slots | 16 slots |
|---|---:|---:|---:|
| copies that read DRAM (counted) | 13,191 (57 %) | 19,063 (82 %) | 18,936 (81 %) |
| fetch clocks, a copy's planes one by one / three in flight (modelled) | 2.33 / 1.42 M | 2.96 / 1.64 M | 2.95 / 1.64 M |
| 64-byte beats asked for (computed) | 292,373 | 431,574 | 429,082 |
| of them to DRAM, with a 16 KB cache a port (replayed) | 165,629 | 232,789 | 231,539 |
| copies that find every line in the cache (replayed) | 33 % | 35 % | 35 % |

- **About +0.2 to 0.6 M clocks for the fetches, 3 to 7 % of this frame.** The cache takes 46 % of the beats, so DRAM sees fewer than today without it. It does not make up for the clocks: only a third of the copies avoid DRAM altogether.
- **Against it** stands today's wait for old rows, 2.75 M clocks, 47 % of it from whole rows as pieces (docs/no-fb0.md). Strips shorten that; by how much is not modelled. The new hold on DRAM costs something, also not known for this frame. **E is judged on the
  whole frame's clocks.**
- **The rule in section 3 has a hole.** A copy up to 128 wide can lie half in superblock i - 10 (gone) and half in i - 9 (perhaps not in DRAM yet). `recon_top` can split a copy by rows (`ibc_mixed`), not by columns. So the DRAM hold must be one tighter than the
  store: superblock i starts when i - (N - 1) is answered. Then a part that is not wholly on the chip is wholly in DRAM. At N = 10 that is a depth of 9, close to 8, where the old model had a worst frame of +23 %; at 16 it does not matter. A second reason for 16.
- **Two rules now carry correctness, not only speed,** because the cache may keep a line of the picture being written: a strip never splits a 64-byte beat, and `Dn` counts answered writes. The bound check `ref_cache_shadow` sees a break of either.
- Super-resolution and block copy never meet (AV1 allows block copy only when the upscaled width is the coded width).

### What can go wrong

| case | with C to F | answer |
|---|---|---|
| Four engines, two columns each | the arbiter gives one raster stream a superblock row; an engine that is ahead waits in its own queues, as today | nothing new. The hold counts that stream. A hold longer than the queues stops engines earlier: only F1's whole frames show it |
| Tile columns whose engines end at different times; the tile row's end | the last superblock has no next start | `sb_marker` has `rows_end` for it, built in B |
| Columns decoded one after the other | raster order is gone, the hold never ends | refuse several columns with `eng_mask` = 0 in **F1**, not in F2, with a test |
| Super-resolution | one coded superblock fills up to two slots behind | count output columns; last band two slots each: 8 went through in the shadow, 7 stood still |
| Frames without filters, lossless | samples pass the chain with the same shift | no special case; only block-copy frames get the unshifted form, in E |
| The last band is 1 to 19 lines over a slot; pictures of 1 to 5 superblocks width | two slots, short strips | new streams, listed in section 6 |
| Damaged stream | a tile that ends early still sends all its superblocks; one that never ends hangs today as well, and the host resets | counters cleared at reset and frame start |
| Soft reset in a strip | `pic_flush` keeps its promise per burst, not per row | `dec_host_quit` steps through every clock of a row's flush; it needs the same for strips |
| Context switch | only between frames, when the flush is empty (START is refused before) | the tail gets shorter: two strips instead of a row |
| `DMA_STATUS` counts rows, `frame_state_w` too | a row counts when all strips holding its lines are answered | keep the register's meaning, or the host changes |
| One port in `pic_ring` | its proof is about rows | the same three rules by slot: a strip is read only when every plane has left it, a slot is written only when its strip is read, and held samples keep the last slot. `tb/formal/strip_slots.py` and `pic_slots.py` |

**The suites need less moving than section 6 says.** The streams with several columns have moved already. What is left of `argon_features`, `corpus_full_rtl` and `dec_inter_lr` has one column, so it is in raster order. Those benches build `FRAME_URAM = 0`,
where the final picture goes into the simulation's own `frame_mem`, not into `pic_ring`; D does not touch them. They do need the gate by superblock that `FRAME_WIN = 0` switches off today, at F2. Proposed: leave them where they are, and run the 26 streams once on `dec_host` at D.

### Order and what each step has to show

| | change | saves alone | goes on if |
|---|---|---:|---|
| **1. F1** | the hold i - `Rd` < N for the start and the early take (the wires `col_hold_sb` / `col_hold_nb` are there); `mi_store` of N + 1 superblocks | **5.2 Mbit** | `split_q35` 1, split q50, natural q36 1 and the two YouTube frames, at 10, 12 and 16: 5.5 M held where it is held today |
| **2. C + D** | strips on today's `fb2` as a first commit (picture the same, clocks on the card's memory and on the shared LPDDR4X), then 11 slots | **20.9** | C's strips cost no more than 0.5 % on either memory; packer's skip stage synthesised |
| **3. E** | block copy unshifted, `Dn`, sources by superblock (built: section 11) | 0 | the desktop frame is not slower than 8.50 M |
| **4. F2** | row store of N slots, banks by slot | **11.8** | all suites; clocks as after F1. **Built, section 12** |

- **D does not need E.** As long as the row store holds whole rows, a copy that reads row r - 2 finds its last 19 lines in DRAM once band r - 1 is out, and nothing in that waits for the copy.
- **If only one step is ever built, it is C + D:** more than half of the saving, and no hold on reconstruction.
- F1 first costs little if the rest is dropped; it answers the open question before the large rebuild.

### Files shared with others at work (their branches as of today)

| file | our step | who else |
|---|---|---|
| `recon_top.sv` | **E** (`ibc_first`, `B_MC_STRIP2`, `B_MC_FETCH`, `rows_out`); F2 only if the left column gets a copy | **K60-274**: `k60-274-b36`, `-t`, now in the transform side and `rec_fifo`'s consumer (uncommitted). Different parts of the file, same file |
| `fc_rstore.sv` | **F2** | K60-274's step b put `rc_col` there (on main). F2 has to keep it; its reads are one more user of the banks |
| `edge_line.sv` | none | K60-274's idea of removing it: not with F2 |
| `rec_fifo.sv`, `itx2d.sv` | none (the hold on the early take sits in `dec_top`) | K60-274 |
| `tile_engines.sv` | F1: only the refusal of columns one by one, if not done in `dec_top` or `dec_host` | **K60-277**: `k60-277-narrow` rewrites the way of the restoration records there (`lr_send`, `lr_merge`, `lr_syntax`) |
| `mi_store.sv` | **F1**; its `lr_units` port stays | K60-277's records arrive at that port |
| `dec_top.sv` | F1, C, D, E, F2 | K60-277 (register copies); K60-274 when ports change |
| `dec_host.sv` | C (flush), D | K60-277 (register copies). Whoever is second merges by hand |
| `lf_feed`, `lf_stream`, `cdef_stream`, `lr_stream`, `lr_bconv`, `fc_plane`, `fc_top`, `pic_ring`, `pic_flush`, `sb_marker`, `ibc_here` | D (gate at restoration, `Out`), E (no shift) | nobody now |
| `coef_rd`, `sym_path`, `msac`, `sym_seq`, `tile_syntax` | none | K60-286; we meet only in `tools/nightly.sh` |

### Not known

- What strips cost on the shared LPDDR4X (C), what the hold costs on real one-sided frames (F1), what the DRAM hold costs the desktop frame (E).
- The replayed frames are older than K60-274's faster reconstruction. The faster it gets, the more often the filter chain sets the pace; the 5.4 M scaling covers the limit, not every mix.
- No area of a real memory compiler for small macros with write masks.

## 9. Step F1: the hold by superblock and the small `mi_store` (K60-266)

_Cases written before the RTL. "Fault" = a plusarg `+f1_fault=n` in simulation; it must end the run at the check named._

**What changes.** `mi_store` keeps N superblocks of 128 (4 N of 64) instead of 128 rows; a superblock's place is its raster number modulo N. Reconstruction starts superblock i, or takes a block of it early, only when every plane's
`lf_feed` has read superblock i - N. `SB_HOLD` = N, 16; the store has the next power of two of places, so 10 and 12 can be measured in it. The hold by rows (`hold_rs`) stayed for the row store until F2 (section 12).

**N places, not N + 1.** Section 4 wanted one more because an early block could write before the hold sees it. The early take is held by the same condition, so nothing of superblock i is written before it may start.

**The skip flags and `cdef_idx`: neither CDEF's own position nor more slots, but a third way.** `lf_feed` already reads every block's skip flag, with the mode info. The luma plane keeps it for its own CDEF:

| | bits | what it needs |
|---|---:|---|
| CDEF's position frees the slot | 16 k + 0.3 k flip-flops | a second counter in the hold; and a line of 4 rows of flags for the band below, in two copies, 8 k more: that superblock left long ago |
| more slots (N + 2 at 128, N + 8 at 64) | 18 to 24 k | the same line, places that are no power of two, two sizes of store |
| **kept in the chain as `lf_feed` passes** (`cdef_info`) | **2.8 k** (the line, a flag per 8x8 block), about 190 flip-flops (a ring of 16 columns) | nothing in the hold: `mi_store` has one reader and one rule. `sk` leaves `mi_store` |

The line needs two copies, by the band's parity: `lf_feed` passes a column before CDEF has read the old line there. Section 8 had missed that. `cdef_idx` goes the same way, a unit at a time.

| # | case | held by | shown by |
|---|---|---|---|
| 1 | a superblock's place is written before a plane has read the one there | `full`: starts less the slowest plane's reads = N | owner table in `dec_top` (simulation): every start, block, transform and `cdef_idx` write. Faults 1 (one place too many), 2 (only luma's reads counted) |
| 2 | **CDEF reads skip or `cdef_idx` after the place is given away** | `cdef_info` has its own copy | a tag a place in `cdef_info`: column and band. Faults 3 (ring of 8 columns), 4 (one copy of the line) |
| 3 | a block of superblock i taken early while i is held | `nb_valid` is withheld when it lies behind an uncounted start | fault 5 (early take not held): owner table |
| 4 | a start already counted by the early take is held at the head | the hold looks at `ev_sb_early` | would stand still: fault 6 (held all the same) ends in the standstill check |
| 5 | the chain reads a superblock that is not the one in the place | the read's own number against the owner | owner table, chain side. Fault 7 (the reader's row base is one band late) |
| 6 | standstill: chain waits for a superblock that is complete only when the next has started | N of 2 is enough: i - 1 started, i - 2 complete | `SB_HOLD=2` as a suite; 200,000 clocks without a start, a read or a flush end the run |
| 7 | monochrome: chroma planes never read | only planes in use are counted | `dec_host_ring_mono` and one mono stream at `SB_HOLD=2` |
| 8 | pictures 1 to 5 superblocks wide; the last superblock of a row cut by the picture's edge | reads counted at a superblock's last column **or the picture's last** | tall and narrow streams (`mf_tall`, `mf_tall128`), both sizes |
| 9 | superblocks of 64 with an odd number in a row: a chroma row of transform sizes | the memory's column phase comes from the place, not from the picture's column | same streams, owner table; unit bench of the deblock stage |
| 10 | several engines, two columns each | the stream is in raster order | `dec_host_tilecols`, `dec_host_te4_holds`, `dec_host_gen_holds` at `SB_HOLD` 2 and 16 |
| 11 | tile columns sent one after another | never in raster order: the hold would not end | `win_unsup` when the lanes given are not all columns of the frame; a test that sees `ERR` |
| 12 | a tile row's end: the last superblock has no successor yet | `sb_marker`'s `rows_end`; the count is of starts, not of rows | streams with several tile rows (`tile_rows` in `dec_host_inter_argon`) |
| 13 | damaged stream, abort, soft reset, next frame | counters cleared by `rst` and the frame's start | `dec_host_bad_*`, `dec_host_quit`; frames back to back without a reset (`TS_NO_RST=1`) |
| 14 | another stream's frame between two frames | nothing in these stores outlives a frame | the suites that switch streams |
| 15 | block copy: a copy waits for an old row while its superblock is held | the hold is at the start, the chain needs nothing from the copy | `dec_host_ibc` at `SB_HOLD` 2 and 16 |
| 16 | the benches with a whole picture (`FRAME_WIN` = 0), columns one after another | a place for every superblock; no hold | all `dec_top` suites unchanged |
| 17 | registers and memory outputs that hold | not used without their valid | `HELD_JUNK=1` on 2, 5, 9, 10 |

### F1 as measured (2026-12-29)

**The hold costs nothing on the five frames** (at most 42 clocks). `dec_host` at the chip's options, card-like memory, pictures identical; clocks a frame:

| frame | rows (717674e) | 16 superblocks | 12 | 10 | most waiting in the 16-superblock run |
|---|---:|---:|---:|---:|---:|
| split q35 frame 1, 43 self-guided units in the left half | 2,486,616 | 2,486,640 | 2,486,658 | 2,486,616 | 16 of 16 |
| split q50 frame 0 | 5,268,667 | 5,268,667 | = | 5,268,667 | 6 of 16 |
| waterfall q36 frame 1 | 3,626,004 | 3,626,004 | = | 3,626,004 | 9 of 16 |
| UEQSkaqrMZA frame 27 (superblocks of 64) | 1,556,485 | 1,556,485 | - | 1,556,485 | 64 of 64 |
| 4thTTlsnjFo frame 41 (superblocks of 64) | 1,706,404 | 1,706,404 | = | = | 28 of 64 |

On batch 36 (f325a4e) the split q35 frame takes 2,486,616 clocks, with F1 merged and the read enables 2,486,639.

- "=": not run. No more superblocks were waiting than that hold allows, so nothing would be held and the run would be the same clock for clock.
- Section 8's model gave up to +0.7 % at 16 and +1.4 % at 10 without restoration, and up to +5.4 % for split q35 with its map laid over another frame's times. On its own times the chain is what that frame waits for: the start waited for the
  row store for 1.12 M clocks before, and waits for a superblock's place for 1.17 M now. The wait has moved, not grown.
- **Not covered:** a one-sided map on a frame that has no time to spare. Section 8's replays put it at +4 % (16) to +10 % (10). That is why `SB_HOLD` stays 16: the store has 16 places for 10 and 12 as well, so a smaller number saves nothing here.
- CDEF is at most 10 columns of 4x4 blocks behind the deblock stage; the ring of `cdef_info` allows 14.

**Memory** (synthesis at the decoder's parameters, `mems.tsv`): the three stores go from 6,750,208 to 1,515,520 bits, `cdef_info` adds 2,816: **5.23 Mbit less**. 0.79 of what is left are the restoration records, which need the whole height.
By the shapes about 6.1 mm2 less (modelled, Nangate45). 48 of the 55 macros are 5 bits wide; one masked macro a store would take about 0.12 mm2 less (estimated).

**Clock and logic** (Nangate45, clock gates, `chip_check.py`, b3aee4b against batch 36, f325a4e; one circuit each):

| block | ns before / after | kNAND2 before / after |
|---|---|---|
| `mi_store`, luma | 1.149 / 1.049 | 24 / 4 (the `cdef_idx` array has shrunk with the rows) |
| `mi_store`, chroma, U and V | 1.102, 1.105 / 1.012, 1.029 | 2 / 2 |
| `cdef_info` | - / 0.544 | 2, in `fc_top` |
| `lf_feed`, `cdef_stream` (against 717674e) | 1.845, 2.182 / 1.844, 2.182 | 11, 333 / 11, 332 |
| `lr_stream`, luma and chroma | 1.943, 1.940 / 1.915, 1.987 | 246, 172 / 245, 170 |
| `fc_top` | 2.241 / **2.284** | 1,786 / 1,788 |

`fc_top` is 0.03 over the 2.25 asked for. The path lies inside `lf_stream`'s filter (`u_lf`, a register to `u_f`), which F1 does not touch and which is the longest on both sides; against 717674e the same comparison gave 2.353 before and 2.212 after.
It is what the mapping of one circuit scatters by, and the block that sets the chain's clock.

The glue in `dec_top` is not in these. Its longest ways, from separate parts: the hold's compare (three of 7 bits, from flip-flops, about 0.4 ns estimated) in front of `ev_valid` (0.82 ns inside `recon_top`) and `nb_valid` (0.54, both measured with
OpenSTA on an earlier netlist); the place's 6-bit add behind `lf_feed`'s read address (0.37 ns). CDEF's late address to `mi_store` (`rd2_row`, 1.41 ns out of `fc_top`), the floorplan's long wire, is gone.

**Reads only when asked** (since the merge with batch 36, as K60-273 does it). `mi_store` answers in a clock with `rd_re`, which is `lf_feed`'s `bk_re`: a block and its mode info are read together. Of the 16 phases of the transform sizes only the
one asked for is read. The restoration records are read in the two states of `lr_stream` that look at them (`lrr_re`). `cdef_info`'s line had an enable from the start. In simulation an answer nobody asked for is wrong in every bit.

**What the suites showed.** `bin/sb_hold.sh`: seven cases identical, all seven faults caught by the check they were planted for. Three things it took:

- With `SB_HOLD=2` alone nothing was held: on small pictures the chain keeps up. `+bk_slow=n` (simulation) pauses the chain's reads; without a held superblock the cases now fail.
- Fault 6 (a start counted early is held all the same) is harmless with superblocks of 64: eight places let the chain go on. With 128 and two places it stands still, as it should.
- Case 11 gave wrong pictures silently on the tree before: tile columns one after another. It is refused now (`ERR` bit 2, `dec_host_bad_columns`).

Suites for the nightly: `dec_host_hold2` (it asks for held clocks, counter 55 `H_superblocks`), `dec_host_bad_held` (soft resets while a superblock is held), `dec_host_bad_columns`.

## 10. Step C + D: strips, then `fb2` of 11 slots (K60-266)

_Cases written before the RTL. Faults: `+cd_fault=n`. Two commits: **C** changes only the flush's walk and reads today's ring; **D** changes the ring. Every case of C runs again on D._

**The unit.** The chain's output of band r is the picture's lines from 19 above the band to 19 above its end (chroma 15). A strip is that band's lines over 512 luma columns, or fewer at the right edge, all planes. In D a slot holds 128
output columns of a band, whatever the superblock size, addressed by the band's own line, so the shift costs no address arithmetic. A last band of more than 96 lines of its superblock row has more lines than a slot (up to 19 more): each 128 columns
have two slots there, and a strip is half as wide.

| # | case | held by | shown by |
|---|---|---|---|
| 1 | a strip is read before every plane has left it: chroma is up to a superblock behind luma, restoration behind both | a strip goes when the slowest plane's output column is past its right edge | a tag a segment (band, column) in the ring, written by the chain, read by the flush. Fault 1 (luma alone counted), fault 2 (one segment early) |
| 2 | a slot is written before its strip is read | the chain's hold: slots begun less slots read < 11 | the same tag from the writer's side. Fault 3 (one slot too many) |
| 3 | **a strip's edge inside a beat.** Packed 10-bit beats hold 51 samples, and 512 is no multiple of 51 (chroma's 256 neither): a strip ends at the last whole beat, up to 50 samples stay for the next one | the walker counts beats, not samples | the bench's memory notes every byte written: once a frame, no more. All three formats (8 bit, 16, packed). Fault 4 (the edge at 512 samples) |
| 4 | the samples that stay lie in a slot counted as read | the slot is free only when the next strip has read them | fault 5 (freed with its own strip): the writer's tag |
| 5 | the last band: 1 to 19 lines over a slot, or a last band of 8 lines that brings 27 | two slots each, from the band's height, not from its number | heights 128 k + 8, + 16, + 24, + 120 and 128 k; both superblock sizes. Fault 6 (one slot each) |
| 6 | first and last band in one: pictures of one superblock row | both rules at once | 64, 72 and 128 lines high |
| 7 | pictures 1 to 5 superblocks wide, odd widths, a strip of less than a beat | the right edge ends a strip, whatever it holds | widths 8, 66, 130, 226, 514, 520, 1026; `mf_tall`, `mf_tall128` |
| 8 | super-resolution: a coded superblock gives up to two slots | output columns are counted, not coded ones | `sr2048x240_b128_10bit`, `dec_host_superres_ref*`; 8 slots must go, 7 must stand still, as in the shadow |
| 9 | standstill: luma waits for a slot, the flush for chroma, chroma for luma's directions | the proof in section 4 | 200,000 clocks without a segment or a beat end the run; the fewest slots of section 4 as a suite |
| 10 | monochrome: no chroma output to wait for | planes in use only | `dec_host_ring_mono` |
| 11 | one port: a slot read and written in one clock | (1) and (2) | `pic_ring`'s own check; `tb/formal/strip_slots.py` (the rules), `tb/formal/pic_slots.py` (the RTL's books) |
| 12 | `DMA_STATUS`, `rows_out` for block copy, the end of the frame | a row counts when the last strip of the band below is **answered**, so its meaning stays | a copy reads DRAM only behind the count (`[nofb0]` compares every sample); fault 7 (counted when sent), with slow answers |
| 13 | the reference cache keeps a line of the picture being written | case 3: no line is written twice | `ref_cache_shadow`, `dec_host_rcache_ibc` |
| 14 | soft reset at any clock of a strip | as today: a burst on the channel gets its beats | `dec_host_quit` steps through a strip instead of a row, in D also between two strips of a band |
| 15 | write error, slow writes, refused reads | as today | `dec_host_picberr`, `dec_host_flushslow*` |
| 16 | short bursts: 8 beats a luma line of a strip, 11 packed, 6 a chroma line | up to 16 unanswered | **clocks**, on the card-like and the shared memory; limit 0.5 % for C |
| 17 | frame after frame without a reset, another stream between them | cursors go to zero at the frame's start | `TS_NO_RST=1`, the stream-switching suites |
| 18 | the builds that keep whole pictures (`FRAME_WIN2` = 0, `FRAME_URAM` = 0) | row walk for them, as today | the `dec_top` suites unchanged |
| 19 | registers and memory outputs that hold | not used without their valid | `HELD_JUNK=1` on 3, 5, 8 |

**Open before D's RTL:** whether a strip of 512 or of 256 columns is better on the shared LPDDR4X (C measures both; the 11 slots allow either), and whether F1's hold of 16 changes how far the planes are apart (F1's runs print it).

### What counts as a clock lost (the rule, 2026-12-30)

**Judged is START to the last flush answered, not the filters' end.** The next picture cannot start earlier: `dec_host` refuses START.frame while `prev_open` is up, and `prev_open = frame_busy || dma_pend || fs_busy` (`rtl/dec_host.sv`, K60-280).
`frame_busy` falls when the filters are done, `dma_pend` when the picture's last write is answered, `fs_busy` with the frame state's sideband. For 4K60 the time from start to start counts.
The first form of the rule for D was "no frame above 4.5 M clocks more than 0.5 % slower, the sum within 0.5 %, one light frame up to 2 %", on the clocks up to the filters' end. **On those clocks D fails it**: the light frame loses 2.4 to 2.7 %, the sums 0.6 and 0.9 %. On the whole picture every frame measured gets shorter.
Tile clocks (`T_tile_busy`) serve for frames that the tile part sets the pace of. Where the filters do, a hold moves the wait from behind the tiles into them, and tile clocks rise without the picture taking longer. **Not always:** see F1 below. Only the whole picture tells the two apart.

### D as measured (2026-12-30)

`dec_host` at the chip's options, 11 slots, strips of 512, pictures identical in every run (simulated). "Before" is today's ring of rows; its flush sends whole rows. Clocks from START:

| memory | frame | filters' end before / D | | last flush before / D | |
|---|---|---:|---:|---:|---:|
| card-like | **split q50 frame 0** (heavy) | 4,881,110 / 4,890,905 | +0.20 % | 5,053,979 / 4,901,018 | **-3.0 %** |
| | natural q36 frame 1 | 3,588,021 / 3,588,018 | 0.00 % | 3,760,890 / 3,597,384 | **-4.3 %** |
| | split q35 frame 1 | 2,486,640 / 2,513,075 | +1.06 % | 2,659,509 / 2,523,188 | **-5.1 %** |
| | UEQSkaqrMZA frame 27 (light, 64) | 1,556,486 / 1,593,526 | +2.38 % | 1,643,518 / 1,605,621 | **-2.3 %** |
| shared LPDDR4X | **split q50 frame 0** (heavy) | 4,881,110 / 4,890,905 | +0.20 % | 5,053,953 / 4,900,992 | **-3.0 %** |
| | **natural q36 frame 1** (heavy here) | 4,394,960 / 4,450,697 | +1.27 % | 4,567,803 / 4,459,118 | **-2.4 %** |
| | 4thTTlsnjFo frame 41 (64) | 3,284,303 / 3,300,635 | +0.50 % | 3,364,986 / 3,309,531 | **-1.6 %** |
| | split q35 frame 1 | 2,488,212 / 2,514,791 | +1.07 % | 2,661,055 / 2,524,878 | **-5.1 %** |
| | UEQSkaqrMZA frame 27 (light, 64) | 1,563,630 / 1,606,438 | +2.74 % | 1,650,662 / 1,618,507 | **-1.9 %** |
| | **FlowerKids-aom-hi-sb64 frame 1** (heavy, two tile rows) | 4,962,487 / 4,960,713 | -0.04 % | 5,043,170 / 4,964,363 | **-1.6 %** |
| | YachtRide8-svt-p3-1x2 frame 5 | 3,314,981 / 3,334,031 | +0.57 % | 3,395,664 / 3,337,469 | **-1.7 %** |

"Before" is F1 without C and D (df569ef in the last two rows). **No frame above 4 M clocks gets longer: met on the three there are here (split q50, natural q36, FlowerKids), not proven for others.** The whole step against the decoder before F1 is in the next section.

- **The gain is D's.** C alone (strips of 512 out of the ring of rows) moves the last flush by 0.00 to +0.13 % on the three split and natural frames. There the flush still begins when a whole band is final, so the last band's lines (about 170,000 clocks with superblocks of 128,
  81,000 to 87,000 with 64) come behind the filters. With slots a strip goes out while its band is still filtered; 3,000 to 12,000 clocks are left behind the filters.
- **What it costs** is luma's CDEF waiting for a slot, 3,000 to 194,000 clocks a frame, most of it in frames whose reconstruction runs ahead of the filters. On the shared memory the picture's writes also meet the reference reads of the same time.
- The memory: `fb2` 23.59 -> 2.70 Mbit (computed). A slot is 0.246.

### F1 on the card, by the same measure

Batch 37's image (F1) against batch 36's: every picture bit-exact, 21,419 frames of 355 clips. Tile clocks by the frame's size, and the list of what loses, are in [4k60-budget.md](4k60-budget.md): +4.9 % under 1.6 M clocks, +1.0 % to 2 M,
+0.4 % to 3 M, nothing from 4 M on (281 frames, the largest +2,335 clocks). Whole pictures, simulated, f325a4e (batch 36) and df569ef (F1), START to last flush, all bit-exact:

| frame, memory | tiles done before / F1 | last flush before / F1 | |
|---|---:|---:|---:|
| NocturneDance-svt-ld 5, card-like | 1,394,018 / 1,502,379 (+7.8 %) | 1,636,186 / 1,636,186 | 0 |
| the same, shared LPDDR4X (nothing held) | 1,615,956 / 1,616,297 | 1,714,447 / 1,713,596 | -0.05 % |
| YachtRide8-svt-p3-1x2 5, shared LPDDR4X | 3,114,625 / 3,283,715 (+5.4 %) | 3,226,969 / 3,395,664 | **+5.2 %** |
| the same, card-like | 2,339,878 / 2,686,609 (+14.8 %) | 2,922,396 / 2,922,411 | 0 |

**F1, C and D together** on YachtRide8 frame 5, shared memory: 3,337,469 clocks against 3,226,969, **+3.4 %**; D wins back a third of F1's loss. On card-like memory F1 loses nothing; D was not run there.

**A hold of 32** (`SB_HOLD=32`, F1 alone) takes 3,312,882 clocks, +2.7 %: half of the loss back. It costs 729,088 bits in `mi_store`, with or without C and D, and 3.93 Mbit more in F2's row store if that is built with the same hold (both computed). It stays at 16: this frame needs
3.34 M of the 5.5 M clocks, and no heavy frame on the card lost anything.

**Why one loses and the other does not.** In the first the filters (and the flush: 8 samples a clock, 1.57 M for a 4K picture) set the pace from top to bottom. In YachtRide8 they do in the upper half, and reconstruction does in the lower half. Before F1 reconstruction built up a lead in the upper
half (the filters finish row 16 252,000 clocks behind its last superblock start) and spent it by row 22. F1 caps it at 64 superblocks of 64, about one row, 121,000 clocks at most; it is gone at row 17, and from there the filters end each row 2,000 to 17,000 clocks behind reconstruction. The second tile row has nothing to do with it: the step between the tile rows
takes 3,400 clocks in both. **So the small stores cost a frame at most the lead it could have had, and only a frame with a fast part before a slow one.** Such a frame above 4 M is possible; the card's 281 have none.
The counter of clocks waiting for a decoded row does not show it: the wait is inside a band.

## 11. Step E: block copies find their source by superblocks (K60-266)

_A frame with block copy only; every other frame runs as after step D. Nothing is saved by it: it is what F2 needs, because F2's row store has no whole rows any more._

**Why.** Up to step D the store holds whole superblock rows and a copy's source is on the chip or not by its row. A store of 16 superblocks ends in the middle of a row. And a frame with block copy has no loop filter, no CDEF and no restoration (the AV1 rule), so the shift of 19 lines between a band and its superblock row is not needed there:
with it, a copy from the row above would wait for lines that only the next band brings.

**The rule**

- **On the chip** is a source whose left column lies in a superblock at most `SB_HOLD` - 1 (15) superblocks of 128 back in raster order, or 63 of 64. Of the rows above only one (128) or three (64) are looked at (`rtl/ibc_here.sv`). Everything else is read from DRAM.
- **In DRAM** is a source when the strips that hold it are answered: whole superblock rows by `rows_out`, and in the row being sent the 64-sample columns by `cols_out`. Two columns are taken off, because a strip of packed samples leaves up to 50 samples to the next one (100 luma columns, seen from chroma).
- **The bands are the superblock rows** in such a frame (`fc_flat` in `dec_top`, `flat` in `pic_flush`): no 19 lines held back, every band answers one row, and every strip answers by itself (`strip_done`).
- A copy still waits only for its own lines and columns, not for its superblock row.
- **The answer comes in two steps** (`ibc_here`): from registers, a clock behind the block's position, the five lines the source can begin with on the chip and, for each superblock row, the leftmost column still there; in the strip's clock only its column is compared with those.
  The first version did it all in one clock, from the strip's column to the last line in DRAM: recon_top needed 3.57 ns instead of 2.15 (nangate45, typical corner, `tools/chip_check.py`, mean of eight). Now 2.15 again, and `ibc_here` alone 0.86. It costs a copy no clock.

**Why it cannot stand still: counted, not proven.** Superblock i holds a copy from superblock i - N, N = `SB_HOLD`. The source is at most 128 wide, with the loader's margin it touches three superblocks, up to i - N + 2. Its strip, or the next one for the samples left over, ends at most 5 superblocks further on, and the filters
read one superblock ahead of what they give out: up to i - N + 8. That has to be complete, and complete is everything up to i - 1, because a copy waits for every block before it. So N must be 9 or more with strips of 512 (4 superblocks). 12 is the smallest value allowed (whole strips), the product has 16. `bin/ibc_where.sh` decodes the
wide copy streams at 12 with a slow write channel (case `hold12`). In the other frames 2 is enough.

**Planted faults** (`bin/ibc_where.sh`, suites `ibc_where` and `ibc_where_strips`)

| fault | found by |
|---|---|
| `+ib_fault=1`: the wait looks at the row alone, not at the columns | the picture or the comparison with fb0 |
| `+ib_fault=2`: the samples a strip leaves to the next counted as written | the same |
| `+ib_fault=3`: the columns of a finished row counted for the next one | the same |
| `+sh_fault=4`: the store taken for one superblock deeper than it is | `recon_top`: a copy reads from the row store, 16 superblocks back |

**The write channel has to be slow, or the first three faults change nothing.** In the first version of the suite a write beat waited 50 clocks on average, and none of the three was caught: every source was in DRAM long before a copy asked for it, on the 4K desktop frame too. Now a beat waits 150 clocks on average
(`TS_AXI_HOLD=m_rf_axi_:w=0.5/300`), the copies wait for 400,000 clocks and more in the faulted runs, and each fault spoils 12,000 to 79,000 samples. The suite counts the waiting (the clocks beyond the one that every request to DRAM takes) and fails a slow case with fewer than 1,000.

`test_fc_top` runs every one of its frames also as a block-copy frame (`flat_frames`), `test_pic_flush` has flat pictures, `test_pic_ring` flat bands, `test_ibc_here` compares the module with a count of its own.

**The streams** `tb/vectors/ibcw_*.ivf`, 1900 x 436, one frame: wide enough for strips and for sources in and behind the 16 superblocks. They are cut from the desktop clip drawn from this repository's own text (`~/ctc/desk-make.sh` on atium): `ffmpeg -vf crop=1900:436:560:100`, then
`aomenc --ivf --passes=1 --end-usage=q --cq-level=30 --tune-content=screen --allintra --cpu-used=3 --limit=1 --enable-intrabc=1 --sb-size=128` (or 64), and `--bit-depth=10 --input-bit-depth=10` for the two of 10 bits.

### E as measured

Clocks of a frame in simulation (`dec_host`, latency 32, 1.16 beats a clock), before = 8639daa5:

| frame | before | E | |
|---|---:|---:|---:|
| **4K desktop, all intra with block copy, frame 0** (`try-allintra4-ibc1`; 23,331 copies; `TS_AXI_OUT=32`) | 5,468,492 | 5,470,151 | **+0.03 %** |
| the same, to the last write answered | 5,481,381 | 5,484,174 | +0.05 % |
| `ibc_b64`, 512 x 512 | 159,570 | 158,875 | -0.4 % |
| `ibc_b128`, 512 x 512 | 222,007 | 174,516 | -21.4 % |
| Argon test8010, three frames | 99,104 / 155,276 / 207,469 | 98,786 / 155,130 / 207,320 | -0.3 / -0.1 / -0.1 % |
| drawn 144 x 840 | 255,949 | 255,820 | -0.1 % |

**Where the desktop frame's clocks went.** More sources are in DRAM, and no copy waits for one to get there any more (the counter in the log, `not in DRAM yet`, also counts one clock for every request to DRAM: 39,606 before, 56,904 now; they are taken off here):

| | before | E |
|---|---:|---:|
| plane fetches from the chip / from DRAM / from both | 30,483 / 38,946 / 660 | 13,185 / 56,322 / 582 |
| clocks in which a copy waits for a source that is not in DRAM yet | 142,005 | **0** |
| waits for `ref_fetch` | 136,644 | 222,588 |
| all clocks of copies | 2,997,717 | 2,970,166 |

Within the frame it is not even. Row 2 ends 46,000 clocks later than before (3.8 % of the time until there), and the second half of the frame wins nearly all of it back. The same picture with a wider store is not to be had: the 16 superblocks are F2's.

## What could make it wrong

- The small stores (steps C to F) exist only as a model. B's own forecast was wrong once: -12 % for the split frame, because waits for the tile engine were counted as work that can overlap.
- None of the 39 frames has restoration, super-resolution or block copy. Section 5 has three frames with restoration on their own times; the rest there is on borrowed ones, far too low.
- Read costs of the strips are charged as an upper bound, with the card's controller. A chip's controller must group writes (docs/column-flush.md).
- The figures for self-guided units "today" are those of the first engine (about 30 clocks a line). K60-32 has replaced it: 4.6 to 4.8 clocks a line in luma, 6.4 to 6.8 in chroma (docs/sgr-rate.md, section 10).
- With the small stores chain and reconstruction are closer together; the bank conflicts counted in section 7 are those of whole rows.

## 12. Step F2: a row store of 16 superblocks (K60-266)

**What it is.** The store in front of the filters kept the last 256 lines of the widest picture. It now keeps the last 16 superblocks of 128, or 64 of 64, in raster order: 3.93 Mbit instead of 15.73 (computed from the memories: 64 of 1024 x 40 bits for luma, 128 of 256 x 40 for chroma; before 256 of 4096 x 10 and 512 of 1024 x 10).

- **The slot** of a superblock is its raster number modulo 16 (64), the number the mode-info stores have had since F1. One hold serves both (section 9): superblock i starts when all three planes of the chain have read superblock i - 16. The hold by rows (`hold_rs`) is gone. So a slot is never written while the chain still reads it, whatever the value: every write is checked against the superblock its slot belongs to, not against the old samples.
- **The bank** is the slot's low two bits, so neighbours in a row lie in different banks. Reconstruction and the chain meet in one bank when they are a multiple of four superblocks apart; there the chain waits, as before (`bk_hold`).
- **A word is four samples with a write enable for each** (`sram_1r1w`, `LANES`). Before it was four memories. The masked macro is proven through the chip flow: equal to the netlist, and 400,000 random clocks beside the RTL without a difference.
- **No word is read in the clock in which it is written**, checked in every simulation on the whole word, because a compiled memory promises nothing for the lanes left alone either. Groups of a run that the reader does not use are not read at all (`fb_ph`).
- `edge_line` stays: the last line of a row is needed until the whole row below is reconstructed, longer than 16 superblocks.

**The memories as macros** (counted in `mems.tsv` of a synthesis of the block; each has one write port and one read port with a register):

| | macros | words x bits | write mask | bits |
|---|---:|---|---|---:|
| before, luma | 256 | 4096 x 10 | none | 10,485,760 |
| before, chroma | 512 | 1024 x 10 | none | 5,242,880 |
| now, luma | 64 | 1024 x 40 | 4 bits, one per 10 | 2,621,440 |
| now, chroma | 128 | 256 x 40 | 4 bits, one per 10 | 1,310,720 |

Together 15,728,640 bits in 768 macros before, 3,932,160 in 192 now. The mask adds four input pins to a macro and no stored bits. Without a masked two-port memory it is four narrow ones each, 1024 x 10 and 256 x 10: 768 macros, the same bits, and 4.7 mm2 instead of 3.1 by the shape model (section 8).

### Counters by superblock row, with reconstruction further ahead than before

Until F1 and with `hold_rs`, reconstruction was less than two rows of 128 (four of 64) ahead of the chain. Now it may be 16 superblocks ahead, which is 16 rows in a picture one superblock of 128 wide and 64 rows with 64. Every counter or buffer that goes by superblock row, read from the RTL:

| where | keeps | why it is enough |
|---|---|---|
| `dec_top` `wbase` | first slot of a row, row modulo 4 (until F2 modulo 2) | four rows: the one being reconstructed and the three of 64 (one of 128) above it, which a copy may read on the chip. A row starts only when nothing of the rows above is open, below |
| `dec_top` `rbase`, `band_q` | the chain's row | moves with the chain, one row at a time |
| `fc_next`, `sbm_row`, `rel_*`, `flushed_cnt` | rows, full width | no modulo |
| `sb_marker` block tag | column modulo 4 | one superblock wide: all tags equal, so the marker waits for more blocks than it must, never for fewer |
| `edge_line` | two rows, by parity | written and read by reconstruction only |
| `recon_top` mode map | 32 rows of 4x4 (64 with 128), a ring | reconstruction only |
| `frame_state_w` | two rows, by parity | a third row waits in its queue until DRAM has the first; the chain has no part in it |
| restoration units (`mi_store`) | every row of units of the picture | no modulo |
| `cdef_info`, line stores, `pic_slots` | rows and columns of the chain | move with the chain |

### Why four rows are enough

`wbase` keeps the first slot of four rows. The start of row r overwrites the entry of row r - 4. That is safe if nothing of row r - 1 or above is still open then: no block that waits for its prediction (its samples would go to a wrong slot) and no copy (row r - 1 may read down to
row r - 4). Two things ensure it, each on its own:

1. **The arbiter between the engines** (`tile_engines`, `advance`; the chip has four engines with two tiles each). The queue at the front is only ever one tile column's. At a superblock start of a later row, or past the tile's last column, that start is withheld (`new_row`, `new_col`), and
   the next tile column, or the next row, comes only when reconstruction is idle: `rc_busy` is up while any of the four block slots waits for its prediction, while the block or the transform state machine works, or a write to the mode map is under way. So all tile columns of a
   row are finished, in order from left to right, before the first superblock of the next row.
2. **The order inside one queue** (`rec_fifo`). A superblock start may be passed early only if it belongs to the same row and tile as the one before; a row's first one starts at the head of its queue. Every block in front of it has had at least one transform event there, a skipped
   block too (number of coefficients 0), and that event waits for the block's prediction. This is what holds in a build with one engine.

| case | why it holds too |
|---|---|
| several tile columns | reason 1: a tile column's turn ends only with reconstruction idle, so what the other columns had in the row before is in |
| several tile rows | a tile row is reported done only with reconstruction idle and no event at the front (`dec_top`, `tile_done`); the host starts the next one after that |
| monochrome, blocks without chroma of their own | the block slot is ready when **all** its predictions are in, whichever planes it has, and every block has a luma transform event |
| soft reset or an aborted picture | `rst` empties the queues and sets all block slots to ready; a prediction on its way is dropped with them, and the next picture writes its `wbase` entries before it reads them |

`dec_top` checks it at the first superblock of every row, in every simulation: each block slot's prediction must be in. The line `[mi_store]` says how many row starts were checked, and `bin/sb_hold.sh` demands that the number is not 0 in the narrow pictures (`narrow_*.ivf`: one superblock wide
in colour with copies and two tile rows, and in monochrome; four tile columns of one superblock; copies from three rows up). The plant `+f1_fault=8` takes both reasons away, and the check stops the run.

(The first version of F2 held a row until the row two above was complete, and sent copies from three rows up to DRAM. Both were written from the list above, before a stream had shown the need. No stream could be made that needs them, for the reasons here, so they are out again.)

### Times of the long paths

The chain's request and `bk_hold` cross the chip (2.2 to 2.9 mm in the floorplan of batch 41) without a register of their own. So no addition of slots lies in them:

- `lf_feed` keeps the slot of its next block in a register and counts it on where the superblock column changes. The chain's address needs no addition any more, not the one for the row either: a band begins with a superblock row.
- `bk_hold` compares reconstruction's superblock column with a registered number: the column that would lie in the chain's bank in that row (`need`). It is a clock behind the slot, so in the first clock of a new slot the chain gives way to any read of its plane.
- The slots of writes and of reconstruction's reads are added up behind their registers, inside the store.

OpenSTA on `lf_feed` of three planes with the store (`rs_path`, nangate45, typical corner, no wires, mapped for 1 ns; ns):

| path | before (8639daa5) | now |
|---|---:|---:|
| the chain's request to a memory's address | 0.42 / 0.39 / 0.38 | 0.28 / 0.28 / 0.28 |
| the chain's request to a memory's enable | 0.50 / 0.47 / 0.47 | 0.46 / 0.47 / 0.46 |
| reconstruction's request register to `bk_hold` at the store's edge (slowest) | 0.29 | 0.41 |
| the same, on into the chain's registers | 0.82 / 0.84 / 0.84 | 0.97 / 0.99 / 1.00 |
| memory to the chain's registers | 0.55 / 0.50 / 0.66 | 0.63 / 0.65 / 0.63 |
| inside the store: reconstruction's request register to a memory (slowest) | 0.50 | 0.86 |
| inside the store: write register to a memory (slowest) | 0.63 | 0.91 |

The values are ns, luma / first / second chroma plane. The first version, with the slot added in the chain's request and in `bk_hold`, had 1.24 ns into the chain's registers. The two paths inside the store have grown by the addition; in front of their registers there
was no room, because reconstruction's read requests arrive there at 1.27 to 1.36 ns (55fb240b, the whole decoder; its slowest path is 1.33). A repeated synthesis moves these figures by 0.03 ns.

**Area** of the same synthesis: `fc_rstore` 52,551 -> 54,988 um2 and 1,422 -> 1,475 flip-flops, a `lf_feed` 6,148 -> 6,265 um2.

**The changed modules alone** (`tools/chip_check.py`, nangate45, mean of eight cell orders, against batch 41 at f7efa1e8):

| module | before, ns | now, ns | area before / now, kNAND2 |
|---|---:|---:|---:|
| `recon_top` | 2.154 | 2.154 | 1899.2 / 1899.5 |
| `fc_top` | 2.400 | 2.400 | 1666.2 / 1666.8 |
| `fc_plane`, luma | 2.400 | 2.400 | 787.6 / 787.8 |
| `fc_plane`, chroma | 2.120 | 2.130 | 438.5 / 438.5 |
| `fc_rstore` | 0.797 | 0.929 | 67.1 / 68.2 |
| `lf_feed` | 1.849 | 1.849 | 11.8 / 11.9 |
| `ibc_fetch` | 0.685 | 0.687 | 8.0 / 8.0 |
| `ibc_here` | 0.862 | 0.862 | 1.0 / 1.0 |

Only `fc_rstore` is slower (+17 %, by the addition of the slots). Its paths stay far from the decoder's slowest. The areas are without the memories.

### F2 as measured

Clocks of a frame in simulation (`dec_host`, latency 32, 1.16 beats a clock); before = 8639daa5, without steps E and F2. All pictures identical to the model's.

| frame | before | E and F2 | |
|---|---:|---:|---:|
| wide desktop with block copies, `try-allintra4-ibc1` 0 | 5,468,492 | 5,470,151 | +0.03 % |
| `split_q50` 0 | 4,890,904 | 4,890,904 | 0 |
| waterfall q36 1 | 3,588,026 | 3,588,026 | 0 |
| `split_q35` 1 | 2,513,083 | 2,513,067 | 0 |
| YouTube UEQS 27 | 1,593,534 | 1,593,534 | 0 |

The 1,659 clocks of the desktop frame are step E's (section 11): with E alone it takes the same 5,470,151.

**Suites that reached the old hold by rows** (`dec_host_gen_holds`, `dec_host_te4_holds`) are built with `SB_HOLD=2`. With 16 places nothing was held in them, and they ask for a hold: now 60,511 and 143,550 clocks (the frame that is held longest).
