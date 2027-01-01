# Self-guided restoration at rate (K60-32)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

_Design note, 2026-12-26, branch `k60-32-sgr`, on RTL 96b04b5. No product RTL. "S unit" = a self-guided restoration unit. A segment line is 8 samples in luma,
4 in 4:2:0 chroma._

**Measured** = simulation or synthesis run for this note. **Read** = from the RTL. **Computed**, **scheduled** (`tools/sgr_sched.py`, a clock-by-clock schedule on
paper), **modelled** (`tools/lr_uneven.py`), **assumed** as they say.

**Built 2026-12-27** (branch `k60-32-rtl`): section 10 has what was measured. Sections 1 to 9 are the design as it was written, with today's engine as "today".

**No real clip we have at 4K uses this filter. It is not a speedup of real video;** it is for the legal frame that does. Section 11 says which clips were read.

## Result

**Build engine B (4 clocks a row) in luma and engine A (5 clocks a row) in both chroma planes, each plane with its own.** By the model every frame we have a unit
map for then fits 1/60 s (5.5 M clocks at 330 MHz), and so does a made-up 4K frame with every unit of every plane self-guided: 5.21 M at most by rows, 5.05 M by columns.

**It costs about the gates of today's slow engine:** 643 k NAND2 equivalents for the three restoration stages against 638 k as built (computed from synthesised blocks; 16 k of it, multiplexers
and control, are assumed). Dropping 12 bits pays for it: that alone takes today's stages to 587 k (synthesised).

## 1. What today's stage costs

Measured with `tb/test_lr_rate.py`: `lr_stream` alone, 480x256 4:2:0, 10 bits, all units of one kind, no gaps at the input, every sample checked. The bench
builds `lr_stream` at its defaults; the chroma build (`LUMA` = 0, `SUB` = 1) has the same sequencer (read).

| clocks a segment line, all lines counted | luma, superblocks of 64 | 128 | chroma, 64 | 128 |
|---|---:|---:|---:|---:|
| self-guided, both radii | 28.62 | 27.47 | 33.20 | 30.90 |
| radius 1 only, or radius 2 only | the same | the same | the same | the same |
| Wiener, or no filter | 1.23 | 1.21 | 1.44 | 1.39 |

- **Every line takes 24 clocks in the engine, in luma and in chroma, with one radius or two.** It walks 14 columns whatever the segment's width, runs both passes always, and
  takes the next line only when the last a2 / b2 is written.
- **The rest is extra lines.** A stripe pushes three lines above and three below: 6 on 64 in luma, 6 on 32 in chroma. A band pushes six lines again.
- The older 30.8 was very likely one figure for the three planes of a picture, not one for 8-sample segments: averaged that way these measurements give 30.9 (superblocks of 64).

With the measured figures (superblocks of 128, as the borrowed frames have) today's row of docs/column-chain.md becomes:

| frame | S units Y / U / V | rows, M | columns, M | change |
|---|---:|---:|---:|---:|
| split picture, q50, frame 0 | 10 / 0 / 0 | 4.27 to 4.51 | 4.28 to 4.61 | +0.2 to +4.9 % |
| mixed picture, q50, frame 0 | 17 / 5 / 0 | 5.69 to 5.87 | 5.73 to 5.94 | -0.9 to +3.0 % |
| natural clip, q36, frame 1 | 4 / 0 / 0 | 3.15 to 3.55 | 3.23 to 3.57 | -1.9 to +2.3 % |
| the same clip, frame 0 | 0 / 0 / 10 | 6.40 to 6.85 | 6.36 to 6.78 | -1.0 to +0.4 % |
| mixed picture, q20, frame 0 | 0 / 29 / 26 | 15.04 to 15.11 | 14.90 to 14.92 | -1.4 to -0.8 % |
| mixed picture, q35, frame 1 | 83 / 0 / 0 | 20.40 to 20.47 | 20.28 to 20.29 | -1.0 to -0.5 % |

Luma falls by about a tenth, chroma stays. The conclusion there stands.

## 2. What the filter has to compute

From `tb/lr_model.py` (7.17.3) and the RTL. For a line of N samples the filter needs a2 and b2 at N + 2 positions of three rows.

- **Radius 2 is needed on odd rows only.** Even rows have weight 0. Today's engine computes them all the same.
- So two lines of luma need 2 x 10 positions of radius 1 and 10 of radius 2: **15 a line**, not 20. In chroma 9, not 20: today it computes ten positions there and uses six.
- Radius 1 reads N + 4 columns of three lines, radius 2 N + 6 columns of five.
- **The six extra lines of a stripe need no six rows.** The first four only fill the window. A stripe of 64 lines needs 66 rows, one of 32 needs 34.

## 3. The engine, and three speeds of it

One structure, with the number of columns a clock as a parameter:

1. The window holds the last six lines. A line that only fills it takes **one clock**.
2. **Radius 1:** C1 columns a clock, three squares each; a box is the sum of three columns; C1 `lr_sgr_ab`.
3. **Radius 2:** C0 columns a clock, five squares each, odd rows only, so it has two rows' time; C0 `lr_sgr_ab`.
4. **`lr_sgr_f`** as it is, 2 samples a clock (4 in C). A line may start in the last beat of the one before: today's assertion forbids it, the logic does not.
5. The next row starts while the last one is still in the pipeline. This is most of the gain.

There are no dividers. The one-over-x table (`sgr_a2`, 254 entries, logic) sits once in each `lr_sgr_ab`; `sgr_one_over_n` is a constant once a lane belongs to one radius.

| scheduled | A, luma | A, chroma | B, luma | B, chroma | C, luma | C, chroma |
|---|---:|---:|---:|---:|---:|---:|
| columns a clock, radius 1 / 2 | 2 / 1 | 2 / 1 | 3 / 2 | 3 / 2 | 6 / 4 | 6 / 4 |
| squares, 10 bits (today 5 of 12) | 11 | 11 | 19 | 19 | 38 | 38 |
| `lr_sgr_ab` (today 2), each with a table | 3 | 3 | 5 | 5 | 10 | 10 |
| samples a clock in `lr_sgr_f` | 2 | 2 | 2 | 2 | 4 | 4 |
| **clocks a row** (today 24) | **7** | **5** | **4** | **3** | **2** | **2** |
| rows of a2 / b2 kept, radius 1 / 2 (today 3 / 3) | 4 / 2 | 4 / 2 | 4 / 2 | 4 / 2 | 4 / 2 | 4 / 2 |
| clocks a line, all counted, superblocks of 64 | 8.19 | 7.00 | 4.88 | 4.56 | 2.72 | 3.38 |
| the same, 128 | **7.89** | **6.50** | **4.66** | **4.17** | **2.54** | **3.03** |

The last two rows count everything: the extra lines, the lines pushed again at a band's start, two clocks for the unit's record, and the engine running empty at every
stripe's end, because the next unit may be a Wiener one.

**What the extra lines cost in each design** (computed; clocks a stripe)

| | A, luma | A, chroma | B, luma | B, chroma | C, luma | C, chroma |
|---|---:|---:|---:|---:|---:|---:|
| four lines that fill the window | 4 | 4 | 4 | 4 | 4 | 4 |
| two rows more than lines | 14 | 10 | 8 | 6 | 4 | 4 |
| engine runs empty, unit read | 20 | 18 | 16 | 15 | 15 | 14 |
| **share of the stripe's clocks** | 8 % | 17 % | 10 % | 21 % | 15 % | 26 % |

All three designs treat them alike: one clock for the first four, a full row's time for two. Today each of the six takes 24: 144 clocks, 16 % of a chroma stripe. In chroma the emptying, not the
lines, is then the larger part. It could go where the next unit is self-guided too; that is not needed for the goal and left out.

**A step before A:** today's two lanes, with rows in flight and nothing computed twice or for nothing, already give 14 clocks a row in luma and 10 in chroma (15.05 and 11.73 a line, scheduled).

**What is stored**, bits:

| | today | luma, 10 bits | chroma, 10 bits |
|---|---:|---:|---:|
| window, 6 lines of N + 6 samples, flip-flops | 1,008 | 840 | 600 |
| a2 / b2 rows, flip-flops (27 bits a position, today 31) | 1,860 | 1,620 | 972 |
| carried between bands, a segment column, memory | 1,296 (chroma 864) | 1,080 | 720 |

**Cut points for 3.03 ns.** The stages stay today's: squares and column sum / box sum / a·n - b² / · s / table and · b / · one-over-n / row / weighted sums / filtered value / blend.
Synthesised alone, before layout, no timing repair, worse of two numberings (Nangate45, typical corner):

| block | needed ns, 12 bits as built | 8 and 10 bits |
|---|---:|---:|
| `lr_sgr_ab` | 1.989 | 1.740 |
| a lane for radius 2 only | | 1.638 |
| box sums, by columns a clock | 1.626 (today's) | 1.39 to 1.67 |
| `lr_sgr_f`, 2 samples / 4 samples | 2.081 / not run | 1.985 / 1.897 |
| `lr_stream`, luma, with today's engine | 2.229 | 2.268 |

No block needs a new cut. New in front of the squares is the multiplexer that picks columns and lines from the window; it gets a register of its own if it does not fit beside them.
`lr_stream`'s slowest path moved by 1.7 % for no reason I looked into; that is inside the check's 4 % tolerance.

## 4. What 8 and 10 bits alone save

| value | declared today | needed at 8 and 10 bits |
|---|---:|---:|
| square of a sample | 24 | 20 |
| box sum of squares / of samples | 30 / 18 | 25 / 15 |
| the same, rounded to 8-bit scale | 30 / 18 | 21 / 13 |
| p = a·n - b² | 37 | 24 |
| z | 29 | 13 |
| b2 | 22 | 18 |
| weighted sums of a2 / b2 | 16 / 29 | 14 / 23 |
| filtered value | 24 | 15 |
| blend | 36 | 27 |

- The number of multipliers stays the same; they get narrower. Squares go from 12 x 12 to 10 x 10, b² from 18 x 18 to 13 x 13, p·s from 37 x 12 to 24 x 12.
- **Part of it is not due to 12 bits at all.** a, b and p are rounded to the 8-bit scale first, so 21, 13 and 24 bits hold at every bit depth.
- The narrow versions of `lr_sgr_ab` and `lr_sgr_f` were written as a throw-away and checked: 20,000 boxes and 40 pictures (144 S units) at 8 and 10 bits, all equal to the model.

- **Synthesised:** `lr_sgr_ab` 12.5 -> 8.0 k, `lr_sgr_f` 40.0 -> 30.3 k. The whole stage goes from 236.7 to 220.2 k in luma and from 200.8 to 183.2 k in chroma: **52 k over the three planes**, with
  the box sums and the window still at 12 bits.
- The carried lines shrink from 1.55 to 1.29 Mbit over the three planes (counted in docs/column-chain.md already).

## 5. Gates

k NAND2 equivalents. Blocks synthesised one by one with `bin/chip_synth.sh`, the flow and flags of `tools/chip_check.py`, because the new ones are not in the decoder and have no parameters there. "Today" is the ledger's
run at the decoder's parameters.

| synthesised block | today, 12 bits | 10 bits |
|---|---:|---:|
| `lr_sgr_ab`, both radii | 12.5 | 8.0 |
| a lane for radius 1 / radius 2 only | | 7.6 / 7.1 |
| box sums, today's (5 squares, both radii) | 11.8 | |
| box sums, radius 1, 2 / 3 / 6 columns | | 8.5 / 12.8 / 23.6 |
| box sums, radius 2, 1 / 2 / 4 columns | | 7.4 / 14.0 / 26.2 |
| `lr_sgr_f`, 2 / 4 samples | 40.0 | 30.3 / 50.7 |

| a plane's engine | today | A | B | C |
|---|---:|---:|---:|---:|
| lanes | 26.1 | 22.4 | 37.1 | 74.2 |
| box sums | 11.8 | 15.9 | 26.8 | 49.8 |
| `lr_sgr_f` | 40.0 | 30.3 | 30.3 | 50.7 |
| **arithmetic, from synthesis** | **77.9** | **68.6** | **94.2** | **174.6** |
| window, rows, source lines (flip-flops, computed), luma / chroma | 16.3 | 15.3 / 9.6 | 15.3 / 9.6 | 15.3 / 9.6 |
| multiplexers and control beyond today's (**assumed**) | | 4 | 8 | 16 |
| **`lr_stream` whole, luma** | **237** | 233 | **262** | 351 |
| **`lr_stream` whole, chroma** | **201** | **190** | 220 | 308 |

| three planes | k NAND2 | against today | against today at 10 bits |
|---|---:|---:|---:|
| today, 12 bits | 638 | | |
| today's engine, narrow arithmetic | 587 | -52 | |
| A everywhere | 613 | -25 | +26 |
| **B luma, A chroma** | **643** | **+4** | **+56** |
| B everywhere | 702 | +64 | +115 |
| C everywhere | 967 | +329 | +380 |

**One engine for three planes, or for two?** (capacity computed from the clocks above, a 4K frame with every unit self-guided)

| | luma, M clocks | U and V, M clocks | the busiest engine |
|---|---:|---:|---:|
| B in luma, A in each chroma plane | 4.83 | 3.37 each | 4.83 |
| B in luma, one B for both chroma planes | 4.83 | 2.16 each | 4.83; chroma 4.32 |
| one C for all three | 2.63 | 1.57 each | **5.77, too slow** |

- One engine for all three planes does not fit even at 2 clocks a row. Its arithmetic would be 175 k against 231 k for B, A and A, so at most 57 k less, before the multiplexers.
- One B for both chroma planes would fit, but the window, the rows of a2 / b2 and the source lines are needed for each plane, or the engine must run empty at every change of plane. U and V would also have to
  take turns, segment column by segment column. At most 43 k less arithmetic (94 against 137), before those multiplexers. Not proposed; it can be looked at again if U and V ever share a whole datapath (docs/filter-chain-gates.md).

**Sharing with the Wiener filter.** A column is in one kind of unit at a time, so the hardware is never busy twice. What fits is shared already: column buffers, side borders, line sequencer, carried lines, output.
- The six intermediate lines of the Wiener filter (768 bits) could share flip-flops with the window (840 bits). Worth 768 flip-flops, about 4 k, less a multiplexer on each; not in the first version.
- Multipliers do not fit. Wiener's take 5 to 7 bit coefficients and 14 to 18 bit samples, 48 of them a clock in luma. The engine's large ones are 13 x 13, 24 x 12 and 23 x 9. A multiplexer in front of
  Wiener's vertical pass would also slow the path that every Wiener line uses.

## 6. Frames

**Modelled**, millions of clocks a frame, the spread over the three frames whose times are borrowed. "one column" is today's arithmetic with rows in flight (section 7, step 2).

| frame, S units Y / U / V | today | one column | A everywhere | **B luma, A chroma** | B everywhere | C everywhere |
|---|---:|---:|---:|---:|---:|---:|
| **by rows** | | | | | | |
| mixed q50:0, 17 / 5 / 0 | 5.69 to 5.87 | 3.80 to 4.18 | 2.95 to 3.42 | **2.77 to 3.27** | 2.77 to 3.27 | 2.70 to 3.21 |
| split q35:1, 43 / 0 / 0 | 11.42 to 11.50 | 6.78 to 6.86 | 4.13 to 4.43 | **3.07 to 3.55** | 3.07 to 3.55 | 2.74 to 3.23 |
| mixed q35:1, 83 / 0 / 0 | 20.40 to 20.47 | 11.46 to 11.54 | 6.31 to 6.39 | **3.99 to 4.33** | 3.99 to 4.33 | 2.85 to 3.36 |
| mixed q20:0, 0 / 29 / 26 | 15.04 to 15.11 | 5.89 to 5.96 | 3.41 to 3.86 | **3.41 to 3.86** | 2.78 to 3.25 | 2.68 to 3.20 |
| natural q36:0, 0 / 0 / 10 | 6.40 to 6.85 | 3.22 to 3.92 | 2.72 to 3.21 | **2.72 to 3.21** | 2.68 to 3.20 | 2.68 to 3.20 |
| made up, 120 / 32 / 32 | 28.65 to 28.72 | 15.77 to 15.84 | 8.34 to 8.42 | **5.00 to 5.21** | 5.00 to 5.21 | 2.95 to 3.45 |
| **by columns** | | | | | | |
| mixed q50:0 | 5.73 to 5.94 | 3.85 to 4.27 | 2.94 to 3.38 | **2.72 to 3.19** | 2.72 to 3.19 | 2.63 to 3.14 |
| split q35:1 | 11.36 to 11.49 | 6.72 to 6.86 | 4.07 to 4.32 | **2.96 to 3.43** | 2.96 to 3.43 | 2.66 to 3.15 |
| mixed q35:1 | 20.28 to 20.29 | 11.34 to 11.36 | 6.19 to 6.21 | **3.88 to 4.21** | 3.88 to 4.21 | 2.76 to 3.25 |
| mixed q20:0 | 14.90 to 14.92 | 5.75 to 5.77 | 3.27 to 3.72 | **3.27 to 3.72** | 2.69 to 3.17 | 2.62 to 3.13 |
| natural q36:0 | 6.36 to 6.78 | 3.21 to 3.81 | 2.66 to 3.14 | **2.66 to 3.14** | 2.62 to 3.13 | 2.62 to 3.13 |
| made up, all | 28.51 to 28.53 | 15.64 to 15.65 | 8.21 to 8.23 | **4.86 to 5.05** | 4.86 to 5.05 | 2.82 to 3.34 |

The other maps of the census lie between these. With B in luma and A in chroma, columns beat rows in all of them (-5.2 to -1.3 %).

- **A in luma is too slow:** the frame with 83 S units needs 6.3 M.
- **C buys nothing the goal asks for.** B in chroma neither: where all units are self-guided, luma sets the pace.
- **The margin of the made-up frame is 5 %** at superblocks of 128. At 64 its luma takes 5.06 M in the filter alone (computed), 0.23 M more: 5.4 M, close to the limit.
- The three borrowed frames need 2.7 to 3.2 M without restoration. A frame whose reconstruction is near the limit itself has not been modelled.
- 4:4:4 chroma has 8-sample segments: 7.89 clocks a line in engine A. Right, but not at 4K60.

## 7. Rows today, columns later (K60-257)

**The same engine serves both orders.** `lr_stream` already works segment column by segment column inside a band, and the column chain keeps that order; it only starts a superblock's columns earlier.

| | today, by rows | by superblock columns |
|---|---|---|
| kept from one segment column to the next | nothing: the two positions at each edge are computed twice | the same |
| kept from band to band | six lines of N + 6 samples and three source lines a column, `cy_mem`, as wide as the picture | the same |
| stripe boundaries | `lr_bstore`, four lines of four boundaries | the same |
| waiting for the next superblock | at a band's end only | after any segment column: the engine is empty there anyway |
| `out_hold` | stops new lines, those inside come out | the same; now up to four lines are inside, and `OUT_SLACK` is 16 (port and parameter gone since K60-284) |
| block-copy frames | filters off | the last-band input that step E needs does not touch the engine |

Keeping the two edge positions instead would save a fifth of the lanes' work in luma and a third in chroma. It needs about 12 kbit in luma (computed), and a special case at every unit's edge. Not proposed.

## 8. Tests

**Existing:** `lr_sgr_ab_unit`, `lr_stream_unit`, `lr_stage_unit`, `fc_plane_unit` / `_odd` / `_real`, `fc_top_unit` / `_odd` / `_real`, `dec_inter_lr`, the Argon streams, the decoder suites.

**To add**
- `tb/test_lr_rate.py` as a suite, with limits on the clocks a line. It is on this branch.
- `out_hold` at random in `lr_stream_unit`: it never raises it (docs/mutation-survey.md, F12), and more lines are now inside.
- Pictures where a column changes S to Wiener to none to S at every stripe, and neighbouring columns differ: the engine must be empty in time.
- Chroma as the decoder builds it (`LUMA` = 0, `SUB` = 1): the unit bench uses the defaults.
- Extreme samples (all 0, all 1023, checkerboards) with every parameter set, for the narrow widths. Assertions on every narrowed value.
- Assertions: no position read before it is written, none overwritten before its last read.
- One 4K frame with S units in all planes through the decoder: the model's figures need one real measurement.

**Planted faults, each must fail:** radius 2 taken on even rows; the ring of rows one short; the line filter started a clock early; a fill line taken for a row; only one row rebuilt at a band's start; the next stripe
started before the engine is empty; the new unit's weights used on the old unit's last line; lane results swapped; one bit less in p, b2 and the filtered value; the chroma engine's last position left out.

## 9. Order of building

Each step passes all restoration suites bit for bit, and `chip_check.py` runs on every changed module.

1. **Narrow arithmetic** in `lr_sgr_ab` and `lr_sgr_f`, with K60-247. No change in clocks.
2. **Rows in flight**, still one column a clock and two `lr_sgr_ab`: fill lines in one clock, chroma six positions, radius 2 on odd rows, ring of rows, `lr_sgr_f` back to back. Scheduled 15.05 clocks a line in luma, 11.73 in chroma, with
   today's multipliers. This is the hard step: all of the control is in it.
3. **Lanes as parameters** (C1, C0): A in chroma, B in luma.
4. The rate suite's limits, the new tests and faults; the whole filter chain; a 4K frame.

If step 2 has to stand alone for a while: the natural clips fit, the frames with 43 and 83 units in luma or 29 and 26 in chroma do not.

## What could make it wrong

- The clocks of A, B and C are a schedule on paper. It covers the engine, not its control logic.
- Of the 643 k, 16 k of multiplexers and control are assumed. Were they three times as much, the choice would stand: B everywhere and C grow by as much or more.
- Block figures are before layout, and added up.
- The frames' times are borrowed from three frames without restoration.
- The unit maps come from one encoder (aomenc). Bilibili's 480p clips use restoration of both kinds (docs/4k60-budget.md); no 4K clip of theirs has been looked at.

## 10. As built

`rtl/lr_sgr_eng.sv` holds the window, the lanes, the rings of a2 / b2 rows and the queue of lines in flight; `lr_stream` feeds it and `lr_sgr_f` filters. `SG1` and `SG0` of `lr_stream` are the columns a clock
of radius 1 and 2: 3 and 2 in luma (4 clocks a row), 2 and 1 in chroma (5 clocks a row).

**Measured** on `lr_stream` alone with `tb/test_lr_rate.py`, 480x256, 10 bits, every sample checked. The suites `lr_rate_luma` and `lr_rate_chroma` fail at 1 % more.

| clocks a segment line, all lines counted | before, superblocks of 64 / 128 | scheduled (section 3) | built |
|---|---:|---:|---:|
| luma, self-guided | 28.62 / 27.47 | 4.88 / 4.66 | **4.76 / 4.58** |
| 4:2:0 chroma, self-guided | 33.20 / 30.90 | 7.00 / 6.50 | **6.80 / 6.36** |
| Wiener or no filter, luma | 1.23 / 1.21 | | the same |
| Wiener or no filter, chroma | 1.44 / 1.39 | | the same |

**Gates and clock** of `lr_stream` alone, synthesised at 8 or 4 samples a segment with `bin/chip_synth.sh` (Nangate45, before layout, no timing repair):

| | luma | chroma, each plane | three planes |
|---|---:|---:|---:|
| before (bf4390b), one numbering | 237 k, 2.229 ns | 201 k, 2.146 ns | 639 k |
| narrow arithmetic only, one numbering | 213 k, 2.115 ns | 175 k, 2.087 ns | 563 k |
| **as built** | **265 k, 2.153 ns** | **186 k, 2.150 ns** | **637 k** |

- **The numberings of yosys's cells say nothing about the margin:** seven starts in luma and six in chroma gave three slightly different netlists each, all with equal figures.
- **The slowest path** of that version went from the counter of radius 2's columns (`i0`, in chroma `late`) through the choice of the column, five squares and their sum to `k0a`, all in one clock. Since the merge into batch 34 the
  chosen columns come out of registers (100 flip-flops in luma, 50 in chroma). They are filled a clock ahead, from the window's next state, so the schedule and the clocks a line are the same. A plain register behind the choice
  made every line start a clock later and missed a rate limit (4.48 against 4.47 clocks a line).
- **What the early choice relies on:** once `late` is up (the next line has come in and the window has moved on under radius 2's walk), no further line comes in before that walk ends. So the choice does not look at `in_v` there; a term
  that did was removed, since no bench could show a fault in it. If a line did come in, the simulation stops with "lr_sgr_eng: the window moves under a row of radius 2", a check in `rtl/lr_sgr_eng.sv` on `in_v && run0 && !end0 && late`.
  A second check compares the registers with the window in every clock of the walk ("the register does not hold the window's sample").

**In the whole filter chain of a plane** (`fc_plane` at the decoder's parameters, `tools/chip_check.py`, two numberings with equal figures; before layout):

| | before (9e1b5a3, the same `fc_plane` as bf4390b) | with this filter (c7f2138) | with the register, on batch 33 (7b8379f) |
|---|---:|---:|---:|
| luma | 969 k, 2.228 ns | 994 k, 2.294 ns | 866 k, **2.200 ns** |
| chroma, each plane | 624 k, 2.241 ns | 606 k, 2.293 ns | 523 k, **2.132 ns** |

Three planes: 2,217 k, 2,206 k and 1,912 k. The last step holds K60-247's stores of 10 bits a sample as well, not measured apart. The filter was the slowest path of the chain in both builds, 6 ps under the limit of 2.30 ns; with the
register that is the upscaler in luma and the deblock filter in chroma.

**8 and 10 bits only,** as the whole decoder since K60-247: a frame of another depth is refused before it starts.

**Whole 4K frames**, 8 bits, the decoder with its tile engine in simulation, picture compared with the model, prediction written before each run:

| drawn frame | before (bf4390b) | predicted for the new filter | built | self-guided luma lines, clocks a line |
|---|---:|---:|---:|---|
| `split` q50 frame 0, limited by reconstruction | 5,310,193 | 5.29 M | 5,299,741 | 85,760 at 4.51 |
| `split` q35 frame 1, limited by the filter | 11,241,865 | 2.7 M | **2,699,154** | 374,016 at 4.51 |

On batch 33 with the column register (3836d4b) the same frames take 5,282,659 and 2,699,175 clocks, the pictures identical, and the filter's own clocks are the same to the clock (386,688 and 1,686,144). The differences, 17,082 fewer and
21 more, come with batch 33's other changes: at q50 reconstruction waits at most 128 clocks for the row store's bank, not 256; at q35 the 21 clocks arise in the second superblock row, where the chain now gives the bank up for chroma as
well. No run separates those changes one by one.

The second frame takes 4.2 times fewer clocks and now fits 1/60 s (5.5 M clocks at 330 MHz). Its old time had been predicted at 10.8 M, 4 % too low.

**Planted faults:** 38, one or more for every new counter, buffer and hazard (four of them for the register's columns), all caught by the quick benches. Two of them only cost clocks (a fill line paced as a row, the count of fill lines not cleared at a
column's start): no picture shows them, `lr_rate_luma` does.

**Faults planted by a tool** (`tools/fault_run.py`, single wrong bits in the synthesised netlist), with every suite's catches put together:

| block | faults | caught | proven harmless | left | what is left |
|---|---:|---:|---:|---:|---|
| `lr_sgr_ab` | 299 | 278 | 20 | 1 | the reset of `v_out`; the bench did not look at the clock right after a reset's edge and does now |
| `lr_sgr_f` | 300 | 280 | 13 | 7 | five at the line's output register, no difference in 12 clocks; two (228, 245) without an answer from the solver, harmless by reading: they need a filtered value or a weight no stream gives |
| `lr_sgr_eng`, with the two inside (7b8379f) | 399 | 362 | 21 | 16 | below |

The first two were run on 1310008; both blocks synthesise to the same netlist since. The engine was run again with the column register: 353 caught by the bench of `tb/faults/blocks.txt`, the others by its edge, reset and rate
runs, one on wide planes and `lr_sgr_ab_unit`. Two of those had no suite that catches them for certain:

- Bit 6 of the column number stuck at 0 needs a self-guided plane more than 512 samples wide; the block's benches had 480 at most. `lr_stream_wide` (4,096 samples, 8 rows, 71 s) reaches bits 6 to 8. Each of the three, stuck at 0 in
  the RTL, fails there. A minimum counts the self-guided lines from sample 2,048 on (12,288 of 36,864).
- Bit 1 of p at radius 1, flipped when bit 15 is set, moves z by one in under 1 % of the positions (computed) and rarely a sample; no `lr_stream` bench shows it. `lr_sgr_ab_unit` does, planted in the RTL: its boxes close to a step
  of z give a2 256 where the model has 255.

Of the 16 left, by reading:

- Six need a value that never occurs: a clock count of 4 or more in radius 1's walk of four clocks (two), the top bit of a sum of two columns, bit 22 of p at radius 1, a bit depth with bit 2 set, a column past 4,096 samples.
- Six break something in a clock in which nobody reads it: the late choice of the walk's first columns, which are never late (three); a column behind the walk's end; a column of the oldest line before it can be the line above a late
  walk; bits of the waiting line that go another way.
- Three concern a walk's counter that is back at 0, or the walk's valid bit, whenever they could matter.
- One makes two selects of the parameter table's multiplexer active at once, which the simulation settles in favour of the right one. So the bench cannot see it.

**Resets.** `lr_stream_reset` puts every plane behind one that a reset of 1 to 5 clocks cut off. That catches eight of the ten resets of the self-guided path when one is left out. The other two, the count of clocks to the next line
(`sg_w`) and the valid bits of the four push stages (`p1` to `p4`), are **not distinguishable after a soft reset, and needed at power-on**: flip-flops come up with unknown values on a chip, and the simulation starts them at 0.

**Power-on** has a suite of its own, `lr_stream_poweron`: 40 starts with random values in every register, a reset of one clock, a small plane. Nothing may come out before the plane, its samples must be the model's, and it must take
the clocks that the same plane takes when it comes again. Starts that fail when one reset is left out, without the RTL's own checks:

| reset left out | starts wrong, of 40 | what shows |
|---|---:|---|
| none | 0 | |
| the engine's run flags | 20 | samples |
| its row pointers | 24 | samples |
| its line queue | 40 | lines of no picture |
| the line filter's first valid bit | 24 | lines of no picture |
| the four push stages | 7 | a line of no picture |
| the count of clocks to the next line | 7 | the plane takes 2 to 7 clocks more |

A count left over can only hold lines back, for 15 clocks at most, so no sample shows it. (The valid bits inside `lr_sgr_ab` are not used by the engine; `lr_sgr_ab_unit` tests their resets.)

## 11. Who uses it

**Read from the frame headers** (2026-12-27): does the frame allow self-guided units in any plane?

| clips | files | coded frames | frames that allow them |
|---|---:|---:|---:|
| our CTC encodes, 4K: libaom `--good` at cpu-used 5 and 6, `--rt` at 8; SVT presets 5, 8, 9 | 88 | 5,288 | **0** |
| our CTC encodes, smaller: the same, and SVT preset 6 for screen content | 77 | 4,692 | **0** |
| 4K and 8K files named by a YouTube id (28 videos) | 37 | 12,562 | **0** |
| 1080p libaom encodes of `in_to_tree` and `crowd_run` | 11 | 713 | 243 |
| 4K clips made for K60-257, libaom at cpu-used 2: two natural, two drawn pictures | 10 | 20 | 14 |

- **The SVT encodes use Wiener units** in up to half of their frames. The CTC libaom encodes and the YouTube files use no restoration at all.
- In the 1080p clips a frame that allows self-guided units has few of them: in 275 frames of five of these clips, decoded with the syntax model, 24 frames have any, 35 units in all, at most 3 of a frame's 48.
- **Not covered:** files over 60 MB, anything that is not `.ivf` or `.obu`, clips under 720p. Bilibili's 480p clips do use the filter (docs/4k60-budget.md). Slow encodes from elsewhere may.
- Of the frames that have such units, only the drawn ones are known to be limited by the filter. `waterfall` q36: frame 0 is limited by reconstruction (8.9 M clocks measured), frame 1 took 4.34 M with the old filter against
  4.31 M modelled at full speed. `forest_lake` q24 and q36 and `waterfall` q24, frame 0 each, have no times of their own.

**Why it was built all the same:** it takes no more gates than the slow engine did at 12 bits; the smaller stores of the column chain (docs/column-chain.md, steps C to F) would pay for a slow filter; and a legal frame with
the filter everywhere missed 1/60 s several times over.

_Tools: `tb/test_lr_rate.py`, `tools/sgr_sched.py`, `tools/lr_uneven.py --sg LUMA/CHROMA,..` (that file and `tools/chain_model.py` come from branch `k60-257-a`; only the pairs are new)._
