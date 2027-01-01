# Where the decoder's 6 M gates go, and which are not needed (K60-292)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

_Study of 2026-12-29 on batch-37 (605d263), the list, and what has been built from it. 1 to 7 are built. 8, 9 and 10 are not and will
not be for this chip: they cost clocks in the frames that have none to give, and size work ends with batch 38. Their figures stay in the table below._

**The figures of the census and of the list are provisional.** They were synthesised with the adder trees that K60-288 found faulty (`arith_tree`). Their differences hold,
absolute sizes and clocks do not. The tables under "Built" are newer and free of it.

**About 740 k of the 5,980 kNAND2 can go without costing a clock, and about 1.4 M in all without a frame limit getting clearly worse.**
The largest single piece is the level map of the coefficient reader: 1,024 entries are built where 128 are enough, 300 k over the four engines.

## How the figures were obtained

- **Census**: the netlist of `~/chip/decoder-nangate45-f325a4e-rc16`, with `tools/gate_census.py` (cells by source module and kind) and
  `tools/chip_figures.py` (by instance). 1 kNAND2 = 798 um2 in Nangate45.
- **Measured** cuts: the module synthesised alone, as it is and changed (`bin/chip_synth.sh <module> --no-repair-timing`, no wires). The block figure times its instances.
- **Tested** cuts: the changed module also passed its unit test. None has run in the decoder.
- **Estimated** cuts are marked. Memory that replaces registers is charged with `shape_model` of `synth/chip/sram_lib.py` (two ports, x 1.3).
- **Clocks**: card counters of batch 35, 341 streams and 20,543 frames, through `tools/gate_whatif.py`. They are bounds per frame, not a simulation.

The trial patches are in `~/runs/k292/patches` on atium.

## The census

| kind of cell | kNAND2 | share |
|---|---:|---:|
| flip-flops (296,864) | 1,725 | 29 % |
| XOR, XNOR (adders, multipliers) | 996 | 17 % |
| multiplexer cells | 704 | 12 % |
| buffers, inverters | 250 | 4 % |
| the rest (AND, OR, AOI ...; belongs to all functions) | 2,306 | 39 % |

| source module | instances | kNAND2 | flip-flops |
|---|---:|---:|---:|
| `mc_filt` | 2 | 919 | 36,534 |
| `coef_rd` | 4 | 366 | 18,020 |
| `ipred` | 1 | 346 | 18,552 |
| `blk_syntax` | 4 | 343 | 19,836 |
| `sr_stream` | 6 | 336 | 13,464 |
| `itx_unr` | 1 | 329 | 12,575 |
| `blk_ctx` | 4 | 317 | 29,816 |
| `mv_stack` | 4 | 229 | 10,572 |
| `recon_top`, its own | 1 | 221 | 14,449 |
| `cdef_stream` / `cdef_dir` / `cdef_row` | 3 / 1 / 3 | 218 / 176 / 171 | 14,378 / 3,337 / 5,156 |
| `lf_filt` | 12 | 127 | 1,696 |

By plane the filter chain is 822 k (luma) and 478 k (each chroma plane: restoration 172, CDEF 117, super-resolution 112, deblocking 52).

**Registers that are arrays**, the candidates for memory or for less depth:

| array | bits | what it needs to be |
|---|---:|---|
| `coef_rd` `lev`, 4 engines | 4 x 4,096 | 4 x 512 bits (cut 1) |
| `ipred` `fi_b0..3` | 10,240 | memory, with the neighbours in registers (cut 4) |
| `blk_ctx` `seg_prev`, 4 engines | 4 x 3,072 | memory (cut 3) |
| `recon_top` `bdf_m`, `bq` | 6,904 | not examined |

**Multipliers**: `mc_filt` 2 x (128 of 10 x 9, 128 of 16 x 9, 32 of 5 x 17 bits); `sr_stream` 240 of 10 x 9; `cdef_dir` 90 of 12 x 12; Wiener filters 112;
`ipred` 104 small ones; `msac` 60 of 8 x 10; `blk_syntax` 28 of 16 x 16 (12 x 12 is enough); `mv_stack` 16 of 24 x 17 (15 x 17 is enough).

**ROMs in logic**: one quantiser-matrix ROM (802 kbit), four copies of the scan ROM (33 kbit each), 32 warp-tap ROMs of 9 kbit in the two `mc_filt`, eleven
self-guided tables. They count as macros, not gates. The four scan ROMs could be shared only if the engines wait for each other.

**Not examined**: pipeline registers with constant or unread bits (beyond the multiplier inputs above), `recon_top`'s own registers, `ref_fetch`.

## Built: cuts 1, 2, 5 and 6

Same clocks, same outputs. Measured with `tools/chip_check.py` against a090107, so with the right adders: each block alone in Nangate45, without wires. The needed
clock is the worst of two to four numberings, the size that of the first.

| block | cut | instances | kNAND2 | saved in the decoder | needed clock, ns |
|---|---|---:|---|---:|---|
| `coef_rd` | 1 | 4 | 90.6 -> 15.8 | 299 | 1.85 -> 1.72 |
| `mc_filt` | 2 | 2 | 459.0 -> 375.8 | 166 | 1.96 -> 2.06 |
| `blk_syntax` | 5 | 4 | 160.3 -> 147.8 | 50 | 2.11 -> 2.02 |
| `mv_stack` | 5 | 4 | 57.1 -> 51.2 | 24 | 1.77 -> 1.80 |
| `lf_filt`, luma | 6 | 4 | 17.0 -> 13.9 | 12 | 1.67 -> 1.66 |
| `lf_filt`, chroma | 6 | 8 | 6.5 -> 4.9 | 13 | 1.67 -> 1.30 |

**Together 564 k in the decoder.** `mc_filt` is 4.9 % slower, over the 4 % at which `chip_check.py` says so, and below 2.30 ns. Cut 6 gives 25 k, not the 39 of the list.
Proofs in [fault-runs.md](fault-runs.md); the frames below ran on the whole decoder:

| frame of `4thTTlsnjFo` | clocks in the tile engines, old = new | all counters |
|---|---:|---|
| 0, key frame | 3,731,024 | equal |
| 1, inter frame | 3,132,998 | equal |

- **1, level map.** 128 places in 16 words. The coefficient in flight is masked. `tools/level_window.py` goes through all scan tables; every simulation compares with the whole map. The fault run of the block found a hole in its bench (`cq_room`), closed since ([fault-runs.md](fault-runs.md)).
- **2, motion filters.** Taps as wide as their place in the filter needs. A copied sample (tap 128) goes round the multiplier. One product in the distance blend.
- **5, warp.** Sample positions differ by 12 bits at most, and a global-motion parameter has 14 free bits. The bench of `mv_stack` drew parameters no stream can hold (odd ones); it now draws legal ones with the extremes.
- **6, deblocking.** The wide filters are put together from shared sums, and the narrow filter works without the offset the specification adds and takes away again.

## Built: cuts 3, 4 and 7

Measured as above, each block alone with two numberings.

| block | cut | instances | kNAND2 | memory added, kNAND2 | saved in the decoder | needed clock, ns |
|---|---|---:|---|---:|---:|---|
| `blk_ctx` | 3 | 4 | 79 -> 47 | 4 each | 112 | 1.36 -> 1.34 |
| `ipred` | 4 | 1 | 345 -> 249 | 19 | 77 | 2.09 -> 2.09 |
| `sr_stream`, luma | 7 | 1 | 77 -> 50 | none | 27 | 1.44 -> 1.44 |
| `sr_stream`, chroma | 7 | 2 | 77 -> 35 | none | 84 | 1.44 -> 1.44 |
| `sr_stream`, boundary lines | 7 | 3 | 35 -> 28 | none | 21 | 1.44 -> 1.60 |

**Together 321 k, with the first four 885 k.** The memories' sizes are the estimate of `synth/chip/sram_lib.py`.

- **3, segment ids of the row above.** A memory of 48 x 64 with a registered read. The address is there a clock early, so no clock is lost.
- **4, filter-intra store.** A memory with a registered read. The neighbours of a patch come from registers. No clock is lost: the row that leaves is read a clock ahead, with a bypass for a word written in that clock.
- **7, super-resolution.** 4 samples a clock for luma's picture lines, 2 for each chroma plane, 1 for the boundary lines. This is for 4:2:0.

**The filter pass of a 4K frame with super-resolution**, from bands of 192 lines, 3840 wide after upscaling, three planes at once, scaled to 2,160 lines:

| restoration | before, M clocks | now, M clocks |
|---|---:|---:|
| Wiener everywhere | 1.29 | 2.29 |
| self-guided everywhere | 4.85 | 4.85 |

The denominator (9, 12, 16) does not matter: the pass goes by the samples that leave. The limit is 5.5 M clocks a frame.

**Whole 4K frames with super-resolution** (3840 wide after upscaling, one tile, restoration on; made with aomenc, because none of the 484 test clips uses the tool), in the whole decoder, bit-exact:

These are encodes of three pictures made for the simulation (atium `~/runs/k292/srclip/sr_TimeLapse_16.ivf` and `sr_NocturneDance_9.ivf`). The 60-picture clips for the card in `~/ctc/superres` are other
encodes: their frames have other blocks and other clocks.

| clip, denominator | frame | clocks in the tile engines, before = after cut 7 |
|---|---|---:|
| TimeLapse, 16 | 0, key | 5,639,846 |
| | 1, inter | 9,006,739 |
| NocturneDance, 9 | 0, key | 4,600,285 |
| | 1, inter | 14,865,701 |

Cut 7 costs these frames nothing. **The two inter frames are far over 5.5 M all the same**, with and without these cuts. The counters show the vertical motion filter busy in 8.2 of 9.0 M and 13.2 of 14.9 M clocks. The
cause: the reference is stored upscaled, so every block of such a frame reads a scaled reference, and there the vertical pass reads eight rows again for each one: a 32x32 strip takes 2,054 clocks, not 84
(K60-299, `docs/scaled-prediction.md`). Since K60-300 it reads each row once: the same two frames take 3.68 M and 4.76 M clocks, loads and tail included.

**The filter-intra store, cut 4, on a whole 4K frame.** `FoodMarket2-aom-rt-ld`, frames 0 and 1 in the whole decoder, bit-exact, before and after cuts 3, 4 and 7. Its filter-intra blocks (47,794, `docs/key-frames.md`)
are all 8x8, the case where a clock a block would show most. Frame 0: 5,719,644 clocks in the tile engines, frame 1: 2,584,290; both the same before and after, in every counter of reconstruction as well.
Frame 0 is above 5.5 M with and without the cuts.

## The cuts, ranked

Gain against risk. "Clock" is the longest path inside the block before -> after, without wires; up to 2.30 ns is fine. Lines are the trial's changed lines, or a guess (~).
The figures are the trial's; for 1, 2, 5 and 6 those of the finished design are above.

| # | cut | kNAND2 saved | basis | clocks lost | clock, ns | lines | risk |
|---:|---|---:|---|---|---|---:|---|
| 1 | `coef_rd`: level map of 128 entries, not 1,024 | **300** (91 -> 16 an engine) | measured, tested | none | 1.81 -> 1.79 | 26 | low |
| 2 | `mc_filt`: each tap only as wide as its values; one blend multiplier, not two | **164** (459 -> 377 each) | measured, tested | none | 1.90 -> 2.10 | 30 | low |
| 3 | `blk_ctx`: `seg_prev` in memory | **112** (79 -> 47 an engine, less 4 for the memory) | measured, not tested | probably none | 1.29 -> 1.28 | ~20 | low to medium |
| 4 | `ipred`: filter-intra store in memory | **78** (344 -> 247, less 19) | measured; the new neighbour registers tested, the late output not | about one a filter-intra block | 2.05 -> 2.23 | ~40 | low |
| 5 | narrow multiplier inputs in `blk_syntax` and `mv_stack` | **48** (162 -> 155, 57 -> 52) | measured, tested on three streams with warp and global motion | none | no worse | 14 | low |
| 6 | `lf_filt`: shared sums | **39** | measured 2026-12-23 ([filter-chain-gates.md](filter-chain-gates.md)), tested in the chain | none | luma stage 426 MHz | ~60 | low |
| 7 | super-resolution at the rate a picture needs: 4 / 2 / 2 samples a clock, boundary lines 1 | **132** (336 -> 204) | measured | only frames with super-resolution | no change | ~5 | low |
| 8 | chroma `mc_filt` two groups of four a clock, not four | **147** more (377 -> 230) | size measured with half of it tied off; not a working design | see below | 2.05 | ~60 | medium |
| 9 | `cdef_dir`: 24 squarers in four clocks, not 90 in one | **75** (174 -> 99) | measured, tested | none in reconstruction; luma's filter pass 1.50 -> 1.89 M a frame (the answer comes 3 clocks later, once a block) | 2.15 -> 1.93 | 63 | low to medium |
| 10 | one filter chain for both chroma planes | **about 350** after 6 and 7 | estimated | filter pass 1.77 M, end of the frame +26 to 52 k | not known | ~500 | high |

1 to 6 save 741 k. With 7 to 9 it is 1,095 k, with 10 about 1,445 k: **5,980 -> about 4,535 k**.

**A setting, not a design change: the adders.** `chip_synth.sh` builds every carry chain as Kogge-Stone. Tried on this branch (75c4559) without that option, each block alone, no wires,
one numbering only, so a clock can be some 0.1 ns off. A trial: nothing is changed.

| block | instances | kNAND2 | needed clock, ns | saved in the decoder |
|---|---:|---|---|---:|
| `lr_stream`, chroma | 2 | 171.0 -> 158.4 | 1.89 -> 1.96 | 25 |
| `mc_filt` | 2 | 375.8 -> 364.1 | 2.06 -> 2.14 | 23 |
| `blk_syntax` | 4 | 147.8 -> 142.5 | 2.02 -> 2.05 | 21 |
| `itx_unr` | 1 | 320.5 -> 299.4 | 1.63 -> 1.84 | 21 |
| `lr_stream`, luma | 1 | 243.6 -> 226.1 | 1.93 -> 2.00 | 18 |
| `cdef_stream`, chroma | 2 | 117.5 -> 114.4 | 1.63 -> 1.55 | 6 |
| `coef_rd` | 4 | 15.8 -> 15.6 | 1.72 -> 1.81 | 1 |
| `cdef_stream`, luma | 1 | 336.3 -> 319.6 | 2.11 -> **2.18** | (17) |
| `ipred` | 1 | 248.7 -> 251.0 | 2.08 -> 1.93 | (none) |

By the rule "fast adders only where a block is above 2.15 ns without them", luma's `cdef_stream` keeps them, and `ipred` has nothing to gain. The other seven save **about 115 k**.
`mc_filt` is 0.01 ns below the line, less than the numbering moves it; without it 92 k are left. The remaining blocks were not tried, nor the whole decoder.

## What the cuts do to the frames

Frames over 5.5 M clocks, and streams (up to 40 Mbit/s, 248 of them) with a late picture at 330 MHz when the decoder may run k pictures ahead:

| case | frames over (new) | mean, M | late at k = 0 | k = 1 | k = 2 | k = 4 |
|---|---:|---:|---:|---:|---:|---:|
| today | 58 | 1.56 | 129 | 26 | 3 | 0 |
| filter pass 1.80 M, end +26 k (cut 10) | 59 (1) | 1.99 | 174 | 34 | 3 | 0 |
| filter pass 1.95 M, end +52 k (cuts 9 and 10) | 59 (1) | 2.13 | 185 | 42 | 4 | 0 |
| chroma lane at half width, +10 % of luma's time (cut 8) | 59 (1) | 1.64 | 137 | 32 | 3 | 0 |
| the same, +18 % | 59 (1) | 1.71 | 145 | 39 | 5 | 0 |
| cuts 8 (+18 %), 9 and 10 | 62 (4) | 2.18 | 185 | 49 | 7 | 0 |
| luma CDEF at half rate, 2.65 M | 59 (1) | 2.76 | 191 | 128 | 13 | 0 |
| all planes in one chain, 3.30 M | 59 (1) | 3.38 | 194 | 184 | 57 | 0 |
| one motion filter for both lanes | 58 to 76 | 1.87 to 2.27 | 157 to 180 | 41 to 79 | 7 to 22 | 0 |
| two tile engines | 93 to 146 | 1.57 to 1.78 | 135 to 175 | 30 to 68 | 6 to 14 | 0 |

- **Cuts 8, 9 and 10 are not free.** The one new frame over the limit is the first of `EuroTruckSimulator2-svt-scm`: 5.475 M today, 25 k below the limit. Every longer end of a frame puts it over.
- The k = 0 column rises because hidden frames share a picture's time with a shown one, and a filter pass of 1.8 M is then paid twice.
- The rows for cut 8 are pessimistic. They charge the extra time in full, as if luma's lane were never waited for. A 64x64 block takes luma 4 x 71 = 284 clocks and half-width chroma
  2 x 4 x 39 = 312 (+10 %), a 32x32 block 78 and 92 (+18 %). A 32x8 block is worse, 30 and 44. Blocks up to 16 wide do not change.

## Judged and not recommended

| idea | saves | why not |
|---|---:|---|
| luma CDEF at 4 samples a clock, with cut 9 | 45 more | 13 late streams at k = 2 |
| one chain for all three planes | ~880 | 57 late streams at k = 2; a frame that is self-guided everywhere takes ~12 M clocks |
| only one `mc_filt` | ~460 | up to 18 more frames over the limit |
| two tile engines | ~790 | 35 or more frames over the limit |
| `itx_unr` at half rate | ~100 | the slowest key frames wait for it. Folding only the odd half of the 64-point transform: ~60, not tried |
| one super-resolution unit for three planes | little over cut 7 | the three planes need about 2.3 samples a clock together, cut 7 gives 8 |
| the double negation in `mf_rnd14` | ~4 | too small |
| limiting `sr_stream`'s taps to their ranges | 0 | synthesis finds it by itself (measured) |

## The first three, sketched

### A. The level map as a window (cut 1)

A coefficient's context reads five levels to its right and below. Coefficients come in scan order, so a level is read for the last time soon after it is written. The place of position (r, c):

| transform class | scan | place, 7 bits |
|---|---|---|
| 2D | default | (r + c) mod 4, r |
| vertical | rows | r mod 8, c |
| horizontal | columns | c mod 8, r |

**Checked by enumeration**: all 32 scan tables with the class they are used with, for every number of coefficients. A read never finds a level of another position, so nothing has to be cleared
inside a block. The trial passes `coef_top_unit` (coefficients against the model).

Case risks:
1. **The coefficient being decoded.** Its place holds an old level until the new one is stored, where today's map reads zero. The trial's first version failed on this. The read has to be masked while
   the position is the current one.
2. **A class with another scan** would break the proof. The identity transform is 2D with the default scan. An assertion in simulation should hold the pairing.
3. **64-point transforms** code 32x32 levels and use that scan; the enumeration covers it.
4. The assertion that compares the sums with the map now checks the window against itself. It needs the full map as a shadow, in simulation only.

### B. The motion filters (cuts 2 and 8)

**Taps (2).** The subpel taps by position lie in -4..0, -2..12, -24..30, 8..128, 0..126 and mirrored, all even. Warp taps are wider and occur only in lane sets 0 and 1. Today every multiplier takes 9 bits.
A bypass uses tap 128 at position 0 (horizontal) or 7 (vertical); it moves to position 3, with a multiplexer for the sample. The blend is `16 p1 + w0 (p0 - p1)`, since the weights sum to 16.

**Chroma at half width (8).** Lane B takes two groups of four a clock instead of four. A build parameter gives the lane sets, and the group counters step by it.

Case risks:
1. **Bypass**: copy blocks, whole-sample motion in one direction, scaled references with phase 0. `mc_filt_hw8` runs all four trim forms and passes.
2. **Warp needs lane sets 0 and 1**, which the half lane keeps. Its clocks for warp should not change; not checked.
3. **Half lane, overlapped runs**: a run may start while the last one is in the vertical pass. The hand-over counts four groups a clock today.
4. **The writer behind lane B** sends 16-sample runs for wide chroma. It has to accept two halves.
5. **Clocks**: the table above is a bound. The worst inter frames have to be simulated whole before this is merged.

### C. One filter chain for both chroma planes (cut 10)

Chroma works one superblock row behind luma, U first, then V, on one `fc_plane` with LUMA = 0. That chain takes 53.6 clocks a segment column and row of superblocks (measured in
[filter-chain-gates.md](filter-chain-gates.md)), so the two planes take 1.77 M clocks a 4K frame. Luma takes 1.50 M, or 1.89 M with cut 9.

- Luma's CDEF directions are kept for two superblock rows.
- The row store keeps chroma one row longer. Its ring and reconstruction's hold (`hold_rs`) count chroma apart from luma.
- Context memories of the stage hold both planes: the same bits, half the macros, twice the depth.
- The final rows of U and V go to the flush one after the other.

Case risks:
1. **A frame that is self-guided everywhere** takes 5.21 M clocks today. With U and V in turn it breaks the limit, unless the shared plane gets the second self-guided engine and chroma may
   overlap luma's next row: about 5.35 M (estimated). That is most of the design risk.
2. **State across the plane change**: windows, `ctx_mem`, `cy_mem`, restoration units, super-resolution phases. Every register that lives longer than a row needs a copy a plane, or a proof that it does not.
3. **Restoration or CDEF on in one plane only**, monochrome, one-row frames, the last short row, the offset of 8 lines between stages.
4. **The end of a frame** gets 26 to 52 k clocks longer, unless the next frame's luma may overlap it.
5. Only 4:2:0, as today's window builds.

## Suggested order

1, 2, 5 and 6 together: 551 k, all four tested on their blocks. Then 3 and 4 (190 k), and 7 (132 k). After that 8 and 9 each with whole-frame simulations of the slowest frames.
10 last: it is the largest left, but its size is an estimate, and a trial synthesis of the shared plane with doubled state should come before any RTL.
