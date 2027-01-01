# Filter chain: where the gates are, and what is left to take out (K60-29, 2026-12-22)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

The frame-wide filter chain (`fc_top`) was 3,705 k NAND2-equivalents, 34.6 % of the decoder, at 8ec4b67 (Nangate45,
before layout; its RTL did not change up to 73e6a54). Every gate figure here is `tools/chip_figures.py` on a
`bin/chip_synth.sh` run. Gate counts are the synthesis tool's, good for before / after.

## Census at 73e6a54 (before the changes below), summed over the three planes

| what | k NAND2-eq | how often it works |
|---|---:|---|
| `sr_stream`, six upscalers of 64 multipliers | 622 | only in super-resolution frames; three of the six only on boundary lines |
| `cdef_dir`, three direction searches | 522 | luma's once an 8x8 block; the two in the chroma planes (348 k) never: nothing read their result |
| `cdef_stream` without its line filter and search | about 400 | windows, look-ahead rows, carried rows: mostly registers (10,441 flip-flops outside the two blocks in luma) |
| `lf_filt`, 8 a plane | 343 | luma 24.2 k each, chroma 9.3 k each; a 4x4 block a clock |
| `lr_sgr_f`, three | 336 | one clock in about 26, and only in self-guided units |
| `lr_wiener_v`, `lr_wiener_h` | 433 | a line a clock in Wiener units |
| `cdef_row`, 8 + 4 + 4 lanes | 265 | a line a clock |
| `lf_cbuf`, strength buffers of flip-flops | 181 | 6 x 32 rows x 30 bits a plane |

## Done on branch k60-29-gates

| change | block, before -> after (k) | instances | saved (k) | clocks |
|---|---|---:|---:|---|
| the 4-lane CDEF stage has no direction search | `cdef_stream` NL = 4: 381.0 -> 202.9 | 2 | 356 | the same |
| boundary lines upscaled 2 samples a clock, not 8 | `sr_stream`: 104.2 -> 48.4 | 3 | 167 | the same |
| self-guided line filter 2 samples a clock, not 8 | `lr_stream`: 366.7 -> 292.4 (`lr_sgr_f` in it: 111.7 -> 38.8) | 3 | 223 | the same |

The products are block figures times instances. A whole chroma plane, synthesised alone (`fc_plane`, LUMA = 0), goes
from 1,180.4 to 866.9 k and from 42,479 to 36,524 flip-flops; the luma plane
goes from 1,368 to 1,239 k (`tools/chip_check.py`). That is 129 + 2 x 313.5 = 756 k over the three planes. The whole decoder has not been synthesised.

Clocks of one 384x256 frame through `fc_top` (`natural_lf_cdef_8bit.ivf` frame 0, 64-line bands), equal band by band
between 73e6a54 and e103f3d:

| frame | 73e6a54 | e103f3d |
|---|---:|---:|
| as coded | 17,894 | 17,894 |
| every restoration unit self-guided | 352,626 | 352,626 |
| super-resolution 384 -> 624, units of mixed types | 333,174 | 333,174 |
| super-resolution, every unit self-guided | 572,702 | 572,702 |
| super-resolution, every unit Wiener | 27,214 | 27,214 |


## Done on branch k60-216-wiener (K60-216, 2026-12-23, from main 33712dc)

| change | block, before -> after (k) | instances | saved (k) | clocks |
|---|---|---:|---:|---|
| Wiener filters, three products a sample | `lr_stream`: 292 -> 237 (`lr_wiener_v` 96 -> 49, `lr_wiener_h` 49 -> 37) | 3 | 165 | the same |
| an edge's strength kept as a level | `lf_stream`: luma 306 -> 252, chroma 172 -> 114; `lf_feed`: 31 -> 14 | 1 + 2; 3 | 221 | `lf_feed` the same; `lf_stream` measured with the next row |
| one set of four deblocking filters for both passes | `lf_stream`: luma 252 -> 142, chroma 114 -> 71 | 1 + 2 | 196 | below |

Whole planes (`fc_plane`): luma 1,239 -> 1,007 k and 41,994 -> 33,185 flip-flops, 429 -> 438 MHz; chroma 867 -> 696 k and
36,524 -> 28,016 flip-flops, 433 -> 439 MHz. That is 232 + 2 x 171 = 574 k over the three planes. The whole decoder has not
been synthesised. `lr_stream` alone needs 2.239 ns instead of 2.217 (447 MHz, 1 % slower); the other changed
blocks are faster than at 33712dc (`lf_edge` has no registers, so no figure of its own). Between the second and the third
change the chroma `lf_stream` goes from 500 to 463 MHz; it was 455.

**Wiener filters, three products a sample.** The taps are symmetric and tap 3 is 128 - 2 (c0 + c1 + c2) (7.17.5), so a
sample is 128 x3 + sum over j = 0 .. 2 of c_j (x_j + x_(6-j) - 2 x3). `read_lr_unit` (5.11.58) can only give c0 in
-5 .. 10, c1 in -23 .. 8, c2 in -17 .. 46: every (reference, code) pair of `decode_signed_subexp_with_ref_bool` was
enumerated and gives exactly those 16, 32 and 64 values. Tap 3 is therefore 0 .. 218 (the prototype's doubt, a tap 3
above 511, cannot arise) and the magnitudes of the seven taps add up to 308 at most, which sizes the sums. Both modules
stop a simulation that brings a coefficient outside the ranges.

**Strengths kept as a level.** Limit, blimit and thresh are functions of the level and the frame's sharpness (7.14.4).
An edge is now {size class, level}, 8 bits instead of 30, level 0 = not filtered; `lf_stream` forms the limits in front
of the register the filters read (all 1536 inputs compared with the specification's formula). The top edge's strength
sits beside its block in the column buffers (memories, 200 bits a word instead of 192), the left edge's in a 32 x 8
buffer. The same fact serves `lf_feed`: of a neighbour it keeps the size class and the level in that pass (8 bits), not
the 46 bits of mode info; its memory of the band above goes from 1024 x 46 to 1024 x 8. `lf_feed` ran in lock step with
its form at 33712dc for 6 M clocks of random bands: every output equal in every clock.

**One set of four deblocking filters for both passes.** A filtered edge takes two clocks in its pass and uses the
filters in one of them; the two passes take turns. An edge without a filter still takes one clock. The slowest band is
two clocks a block, and CDEF behind needs about three.

Clocks through `fc_top`, band by band, 33712dc -> this branch (64-line superblock rows unless noted; no restoration):

| picture | as coded | every 4x4 edge filtered (made up: the most deblocking can have to do) |
|---|---|---|
| 384x256 4:2:0, `natural_lf_cdef_8bit` frame 0 | 3654 4470 4470 5300 -> 3653 4470 4470 5299 | the same -> 3707 4525 4525 5359 |
| the same, 128-line rows | 7036 9046 -> 7036 9047 | the same -> 7225 9159 |
| 1000x200 4:2:0, generated | 9044 11092 11092 5428 -> 9044 11103 11092 5411 | the same -> 9097 11147 11147 5415 |
| the same, 128-line rows | 17354 14190 -> 17366 14191 | the same -> 17697 14255 |
| 1000x200 4:4:4, generated | 14743 18807 18807 8086 -> 14743 18808 18818 8069 | the same -> 14796 18862 18862 8073 |
| the same, 128-line rows | 31117 24433 -> 31119 24446 | the same -> 31220 24498 |

So a picture as coded keeps its clocks to within 17 a band, either way. With every edge filtered a 64-line band takes up to
59 clocks more, at 384 samples of width as at 1000 (the first columns reach CDEF later). At 55 a band, the 34 bands of a 4K
picture would add 1.9 k clocks to the chain's 1.50 M, 0.12 %. That 4K figure is arithmetic; the widest picture simulated is
1000 samples. With 128-line rows the added clocks do grow with the width in 4:2:0: 189 in the first band at 384 samples, 343 at 1000.

With restoration, `natural_lf_cdef_lr_10bit` frame 0 takes the same clocks as the first row, 3654 4470 4470 5300 -> 3653 4470
4470 5299, both as coded and with every unit of every plane made a Wiener unit.

If luma's CDEF ever goes to two lines a clock (K60-31), deblocking with every edge filtered becomes the slower of the
two, and luma needs its second set of filters back.

## Done on branch k60-216-chroma (K60-216, 2026-12-24, from e33f6ac)

**The chroma planes' Wiener filters, two products a sample.** `read_lr_unit` codes no c0 for a chroma unit, so the outermost
tap is always 0 there and its product and pre-adder did nothing in two of the three planes. `LUMA` = 0 now reaches `lr_stream`
and both passes. One chroma plane, Nangate45, 1 ns target:

| block | k NAND2, before -> after | needed ns |
|---|---|---|
| `lr_stream` | 239.0 -> 210.5 | 2.070 -> 2.056 |
| `lr_wiener_v` in it, alone | 49.2 -> 34.4 | 1.662 -> 1.616 |
| `lr_wiener_h` in it, alone | 36.7 -> 24.6 | 1.581 -> 1.544 |

That is 28.4 k a plane, 57 k for the two; the whole decoder has not been synthesised with it. The clocks are the same.
Of what is left in a luma pass the three products are 57 % (`lr_wiener_h`) and 60 % (`lr_wiener_v`), measured by putting
sums in their place.

## What is left, largest first

### 1. One datapath for both chroma planes (for review, not built)

A chroma plane is 867 k after the three changes; sharing would take out up to one of the two.
It does not fit the chain's pace as the stages are today. Measured with `test_fc_plane` on frame 0 of
`natural_lf_cdef_8bit.ivf` (384x256, 4:2:0, 64-line bands, no restoration, each plane alone, the output never held):

| plane | clocks for the picture | clocks a segment column and band (48 x 4) |
|---|---:|---:|
| Y | 17,890 | 93.2 |
| U, V | 10,291 each | 53.6 |

U and V one after the other are 20,582 clocks, 15 % more than luma, so chroma would become the slowest path. A chroma
column of a middle band brings 32 lines, a line a clock; the other 21.6 clocks are around them (carried rows, the first
block in sequence, a band's start and end). Two planes fit under luma only if that falls below about 14 a column, with
no margin even then. This is one small picture, and a whole chain with a shared plane has not been simulated.

What has to be decided first:

- **The column overhead** above, before anything else.
- **Order.** Chroma waits for luma's directions, so U then V inside luma's own band time does not fit: V could only
  start when U is done, near the band's end. Either the planes alternate block column by block column, which doubles the
  window registers, or chroma works one band behind luma. One band behind needs the row store to hold chroma one band
  longer and luma's direction memory to keep two bands, and adds a band's time after the last luma band of a frame
  (1 of 34 bands in 4K, unless the next frame's luma overlaps it).
- **State.** Every memory kept from band to band (`ctx_mem` of both stages, `cy_mem`, `lr_bstore`, the mode info row)
  is needed for both planes: the same bits in half as many macros of twice the depth.
- **Self-guided units.** A self-guided line takes about 26 clocks. A picture with self-guided chroma and other luma
  would become slower, up to twice in chroma. K60-32 (self-guided at rate) comes first.
- **4:4:4.** Chroma CDEF takes two clocks a line there and is already the slowest path. Sharing makes such a picture's
  chain take about twice as long. The samples stay right; the rate halves.
- **K60-31.** If luma's CDEF goes to two lines a clock, chroma's budget halves and a shared datapath is out of reach.
  The two decisions belong together.

Worth: up to 867 k, less the multiplexers and the second plane's control, which are not measured.
Recommendation: not now.

### 2. Picture-line upscaler of the chroma planes at 4 samples a clock (overtaken by K60-292)

Today it is 4 samples a clock in luma, 2 in chroma and 1 for the boundary lines ([gate-census.md](gate-census.md)). What was measured here on 2026-12-23:

`sr_stream` with NL = 4 is 67.5 k against 102.9 k: 71 k over two planes, one parameter in `fc_plane`. A 4:2:0 or 4:2:2
segment is 4 samples wide, so nothing changes there. 4:4:4 super-resolution frames get slower: six generated frames of
128x96 took 863,660 clocks instead of 860,250 (+0.4 %). All six have restoration units, whose self-guided lines are slow enough to hide most of it; a frame without
restoration could lose far more, since the upscaler alone would take twice as long a line.

### 3. The deblocking filter's own arithmetic (built with K60-292: 25 k against today's `lf_filt`, [gate-census.md](gate-census.md))

The wide filters written with shared partial sums, the narrow filter without its offset (it cancels), comparisons at the
width of a sample, and a luma-only build without the 6-tap filter: `lf_filt` 25 -> 18 k in luma; `lf_stream` 142 -> 113 k
in luma and 71 -> 66 k in chroma, 39 k over three planes. The luma stage falls from 498 to 426 MHz (chroma rises from
463 to 541), still above the decoder's 370. The patch passes the `lf_filt`, `lf_stream`, `lf_stage`, `fc_plane_unit`
and `fc_top` suites (2026-12-23); it has not run in the decoder.
