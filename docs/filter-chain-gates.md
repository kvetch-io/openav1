# Filter chain: where the gates are, and what is left to take out (K60-29, 2026-12-22)

The frame-wide filter chain (`fc_top`) was 3,705 k NAND2-equivalents, 34.6 % of the decoder, at 8ec4b67 (Nangate45,
before layout; its RTL did not change up to 73e6a54). Every gate figure here is `tools/chip_figures.py` on a
`bin/chip_synth.sh` run. Gate counts are the synthesis tool's, good for before / after.

## Census at 73e6a54, summed over the three planes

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

### 2. Wiener filters with three products a sample (measured, not committed)

The seven taps are symmetric and tap 3 is 128 - 2 (c0 + c1 + c2), so a sample is
128 x3 + sum over j = 0 .. 2 of c_j (x_j + x_(6-j) - 2 x3). The vertical inputs also hold 16-bit values in 21 bits.

| block | before (k) | after (k) | worst path before -> after |
|---|---:|---:|---|
| `lr_wiener_v` | 96.4 | 52.1 | 522 -> 575 MHz |
| `lr_wiener_h` | 48.6 | 38.6 | 574 -> 627 MHz |

163 k over three planes, the same latency. A prototype passes `lr_wiener_unit` and `lr_wiener_4`; it has not run in
the stage or the chain. It differs from today's RTL only for coefficients no stream can code (tap 3 above 511).

### 3. Picture-line upscaler of the chroma planes at 4 samples a clock (measured, not taken: it costs clocks in 4:4:4)

`sr_stream` with NL = 4 is 67.5 k against 102.9 k: 71 k over two planes, one parameter in `fc_plane`. A 4:2:0 or 4:2:2
segment is 4 samples wide, so nothing changes there. 4:4:4 super-resolution frames get slower: six generated frames of
128x96 took 863,660 clocks instead of 860,250 (+0.4 %). All six have restoration units, whose self-guided lines are slow enough to hide most of it; a frame without
restoration could lose far more, since the upscaler alone would take twice as long a line.

### 4. Deblocking at the rate the chain needs (not measured)

The luma stage takes a 4x4 block a clock. A 4K luma plane is 518,400 blocks, and the chain needs about 1.50 M clocks for
a frame. Half as many `lf_filt` in luma and a quarter in chroma would take out about 97 + 112 = 209 k by the instance
figures, less the multiplexers. It changes both passes' sequencing, and the shorter lead of deblocking over CDEF has to
be shown not to lengthen a band.

### 5. Strength buffers (not measured)

A row's 30 bits are an enable, a size and limit, blimit and thresh, which all follow from the level: blimit =
2 (level + 2) + limit and thresh = level >> 4. Kept as enable, size, level and limit it is 15 bits, about half of
181 k.
