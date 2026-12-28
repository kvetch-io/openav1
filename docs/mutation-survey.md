# Mutation survey: does a wrong decoder fail a test?

2026-12-22, K60-191 / K60-192, on main 73e6a54. Fifty-two deliberately wrong one-line variants of the RTL, each a mistake
someone could make (a rounding, a clip bound, a picture edge, 10-bit taken for 8-bit, 4:2:0 taken for 4:4:4, a rare
block size, a hold ignored), run one at a time in a scratch copy of the tree against the nightly suites that should
catch it, shortest first. No variant was ever committed.

How to read the tables: *before* is the nightly as it was on 73e6a54; *now* is with the benches and suites added on
this branch. "caught" means the suite's FAIL line was read and is quoted; a build failure would not have counted (none
happened). A suite not named was not run on that variant: in particular `corpus_full_rtl`, `argon_features` and the
band suites were run on none, so "passed" means passed by the suites named, not by the whole nightly.

## What it found

Of 52 wrong variants (G18 is a probe, not a mistake):

- 31 were caught by the suites named, as they stood;
- 14 passed every suite they were run on, and were real gaps: F01, F06, F07, F16, T05, T06, T08, C04, R03, R05, R07, R12, G19, G20;
- 3 passed and cannot change a picture (F04, T07, R10);
- 4 (R16, M21, M22, M23) were run only on the new suite or stream, so whether the old nightly caught them is not known.

With the additions on this branch the 14 and the 4 each fail a suite, and the unmodified design passes those suites. No fault
was found in the RTL itself.

The pattern: the unit benches are strong where they fuzz the arithmetic, and weak at the values fuzz does not draw (a
sample at the range's end, a tie in a rounding, a sharpness of exactly 4). The generated decoder frames were weak in
the frame header's rare corners and at the picture's right and bottom edges. `dec_top_small` and `dec_top_large` also stop at
the reconstruction, so nothing they do can show a mistake in how the filters are switched.

G20 matters most for 4K: 128 superblocks are common there, and four 128-superblock frames in `dec_top_small` missed it.
R02 was caught before by a single pixel, and `dec_top_edge` shows R05 in a single pixel (seed 4311): a change of seeds
would need these two run again.

## Filter chain

| | variant (what is wrong) | file:line on 73e6a54 | before | now | the line read |
|---|---|---|---|---|---|
| F01 | CDEF counts the first sample column right of the picture as available | `cdef_stream.sv:248` | passed `cdef_stream_fmt`, `_unit`, `_444` | caught, `cdef_stream_fmt` | seed 3 444 bd8 128x96 dark plane 1 sb64: sample (0, 127) = 6, model 7 |
| F02 | chroma damping not one less than luma's | `cdef_str.sv:49` | caught, `cdef_str_unit` | | iter 4 plane 1 bd10 ss 10 idx 1 ydir 6: rtl (6, 36, 4, 2, 5, 1), model (6, 3.. |
| F03 | CDEF sum of a negative total rounded like a positive one | `cdef_row.sv:178` | caught, `cdef_row_unit` | | block 2 bd12 8x16 line 2: rtl [.., 1461, ..], model [.., 1460, ..] |
| F04 | chroma's hold behind luma's directions one 4x4 column short | `fc_top.sv:82` | passed `fc_top_unit`, `_odd`, `_real` | equivalent, see below | |
| F05 | odd picture height: chroma plane height not rounded up | `fc_plane.sv:104` | caught, `fc_plane_odd` | | seed 41 420 bd10 133x99 plane 1 sb64: sample (46, 3) = 511, model 512 |
| F06 | sharpness 4 takes the shift of 5 .. 7 | `lf_edge.sv:55` | passed `lf_edge_unit`, `lf_edge_inter`, `lf_stage_unit` | caught, `lf_edge_unit` | seed 3 444 bd8 params 1 (levels [40, 0, 29, 10] sharpness 4) plane 2 pass 0 (25,.. |
| F07 | deltas scaled by the level before the segment feature | `lf_edge.sv:52` | passed the same three | caught, `lf_edge_unit` | seed 2 420 bd8 params 6 (levels [0, 33, 32, 36] sharpness 6) plane 0 pass 1 (35,.. |
| F08 | the deblocking filter's upper clamp one too high | `lf_filt.sv:103` | caught, `lf_filt_unit` | | iter 454: bd 8 chroma False size 8 limit 61 blimit 187 thresh 3 |
| F09 | bands of 2 or 3 block rows run at full rate | `lf_stream.sv:94` | caught, `lf_stream_short` | | sram_1r1w lf_stream.g_cb[3].u_c: read and write of address 0 in one clock |
| F10 | bottom boundary line repeated one line late near the picture's end | `lr_stream.sv:254` | caught, `lr_stream_unit` | | picture 0 mono bd8 73x249 plane 0 sb64: sample (247, 16) = 121, model 120 |
| F11 | the last restoration unit row not clamped | `lr_stream.sv:222` | caught, `lr_stream_unit` | | picture 0 mono bd8 73x249 plane 0 sb64: sample (248, 10) = 154, model 153 |
| F12 | restoration goes on pushing lines while the taker holds | `lr_stream.sv:258` | passed `lr_stream_unit`, caught, `fc_plane_unit` | | seed 3 444 bd8 128x96 plane 1 sb64: sample (8, 4) = 128, model 129 |
| F13 | self-guided, odd line of pass 0: rounding of the even line | `lr_sgr_f.sv:63` | caught, `lr_stream_unit` | | picture 0 mono bd8 73x249 plane 0 sb64: sample (1, 14) = 119, model 120 |
| F14 | 10-bit box sum not rounded | `lr_sgr_ab.sv:38` | caught, `lr_sgr_ab_unit` | | position 504 bd10 set 12 pass 1: rtl (128, 33414), model (1, 66567) |
| F15 | super-resolution start error halved towards minus infinity | `sr_stream.sv:232` | caught, `sr_stream_unit` | | band 79 (sr ssx 0 bd8 denom 16 132 -> 263, 33 lines): column 8 line 1 sample 69 = 169, model 166 |
| F16 | V's deblocking switched by U's level | `dec_top.sv:646` | passed `dec_top_small`, `dec_host_bd10`, `dec_top_large` | caught, `dec_top_edge` | seed 46 420 bd10 plane 2: 150 / 1936 pixel mismatches |
| G17 | no hold of chroma behind luma's directions for the current block | `fc_top.sv:82` | caught, `fc_top_unit` | | seed 7 420 bd10 128x96 plane 1 sb64: sample (0, 2) = 1015, model 1013 |
| G18 | `$fatal` in the branch for a band too short for an 8x8 row | `cdef_stream.sv:347` | not a mistake but a probe: `cdef_stream_fmt`, `_444`, `fc_plane_odd`, `fc_top_odd` all PASS, none reaches the branch | | see "Not covered" |

## Transform and chroma from luma

| | variant | file:line | before | now | the line read |
|---|---|---|---|---|---|
| T01 | 16x64 row shift 1 for 2 | `itx2d.sv:136` | caught, `itx2d_unit` | | tx_sz 17 (16x64) type 2 bd 8: 687 mismatches |
| T02 | rectangular pre-scale without rounding | `itx2d.sv:429` | caught, `itx2d_unit` | | tx_sz 5 (4x8) type 9 bd 10: 1 mismatches |
| T03 | row output not clamped above | `itx2d.sv:526` | caught, `itx2d_unit` | | tx_sz 0 (4x4) type 15 bd 10: 5 mismatches |
| T04 | row pass clamped to one bit too many | `itx2d.sv:266` | caught, `itx2d_unit` | | tx_sz 9 (16x32) type 11 bd 10: 1 mismatches |
| T05 | the "only row 0" shortcut taken for 64-wide blocks | `itx2d.sv:550` | passed `itx2d_unit` | caught, `itx2d_unit` | tx_sz 4 (64x64) type 0 bd 8: 1920 mismatches |
| T06 | one-coefficient path: no clamp above to the column range | `itx2d.sv:509` | passed `itx2d_unit`, `_tw22`, `_unroll` | caught, `itx2d_unit` | tx_sz 0 (4x4) type 0 bd 10: 16 mismatches, first (0, 0, 2048, 1448) |
| T07 | one-coefficient path: no clamp above to the row range | `itx2d.sv:507` | passed the same three | equivalent, see below | |
| T08 | identity-16 rounding 1023 for 1024 | `itx_row.sv:28` | passed the same three | caught, `itx2d_unit` | tx_sz 2 (16x16) type 10 bd 10: 2 mismatches |
| T09 | lossless shift towards zero for a negative input | `itx_row.sv:66` | caught, `itx2d_unit` | | tx_sz 0 (4x4) type 0 bd 10 lossless True: 8 mismatches |
| T10 | rotation rounding 2047 for 2048 | `itx_pair.sv:27` | caught, `itx2d_unit` | | tx_sz 4 (64x64) type 0 bd 10: 2 mismatches |
| C01 | last available luma column in the first column of a run | `cfl.sv:89` | caught, `cfl_unit` | | case 1 32x8 ss(1,1) bd10 alpha 1 avail(18,16): 256 bad |
| C02 | negative product rounded like a positive one | `cfl.sv:190` | caught, `cfl_unit` | | case 1 32x8 ss(1,1) bd10 alpha 1: 24 bad |
| C03 | average not rounded | `cfl.sv:219` | caught, `cfl_unit` | | case 1 32x8 ss(1,1) bd10 alpha 1: 24 bad |
| C04 | last luma row for a 4:2:0 block past the picture's bottom off by one | `recon_top.sv:1964` | passed `dec_top_small`, `dec_host_bd10`, `dec_top_large` | caught, `dec_top_edge` | seed 142 420 bd10 plane 2: 347 / 1936 pixel mismatches |

## Reconstruction and intra prediction

| | variant | file:line | before | now | the line read |
|---|---|---|---|---|---|
| R01 | dequant shift 0 for 16x64 and 64x16 | `recon_top.sv:1628` | passed `dec_top_small`, `dec_host_bd10`; caught, `dec_top_large` (seed 101) | also `dec_top_edge` | seed 46 420 bd10 plane 0: 7657 / 7744 pixel mismatches |
| R02 | quantiser matrix applied to identity types | `recon_top.sv:1626` | passed the same two; caught, `dec_top_large`, by one pixel | also `dec_top_edge` | seed 46 420 bd10 plane 0: 291 / 7744 pixel mismatches |
| R03 | matrix level 15 taken as a matrix | `recon_top.sv:1626` | passed `dec_top_small`, `dec_host_bd10`, `dec_top_large` | caught, `dec_top_edge` | seed 46 420 bd10 plane 2: 1932 / 1936 pixel mismatches |
| R04 | coefficient range one bit too wide | `recon_top.sv:1886` | caught, `dec_top_small`, in its 12-bit frame | | seed 6 420 bd12 plane 0: 3931 / 12288 pixel mismatches |
| R05 | below-left edge not stopped at the picture's bottom | `recon_top.sv:1565` | passed all three | caught, `dec_top_edge` | seed 4311 420 bd10 plane 1: 1 / 1936 pixel mismatches |
| R06 | no above-right samples fetched for V with delta -1 | `recon_top.sv:1592` | caught, `dec_top_small` | | seed 5 mono bd12 plane 0: 4490 / 12288 pixel mismatches |
| R07 | intra edge filter's length above not cut at the right picture edge | `recon_top.sv:1597` | passed all three | caught, `dec_top_edge` | seed 4311 420 bd10 plane 1: 10 / 1936 pixel mismatches |
| R08 | chroma's edge-filter type from luma's neighbours | `recon_top.sv:1650` | caught, `dec_top_small` | also `dec_top_edge` | seed 7 420 bd10 plane 1: 15 / 3072 pixel mismatches |
| R09 | upsampling not used at w + h = 16 | `ipred.sv:311` | caught, `ipred_unit` | | case 36 m6/+0 8x8 bd10: 18 bad |
| R10 | filter-intra: negative sum rounded like a positive one | `ipred.sv:676` | passed `ipred_unit` | equivalent, see below | |
| R11 | OBMC rounding 31 for 32 | `recon_top.sv:1346` | caught, `dec_host_inter` (inter_obmc frame 3) | also `dec_inter`'s new stream | inter_masks_10bit.ivf frame 1 plane 0: 585 / 49152 pixel mismatches |
| R12 | chroma's have_above from luma's flag | `recon_top.sv:1596` | passed `dec_top_small`, `dec_host_bd10`, five of the six `dec_top_large` frames (stopped there) | caught, `dec_top_edge` | seed 142 420 bd10 plane 1: 146 / 1936 pixel mismatches |
| R13 | DIFFWTD mask: difference / 16 rounded | `recon_top.sv:657` | caught by inter_mask_8bit frame 3 (2 pixels) | also the new stream | inter_masks_10bit.ivf frame 2 plane 0: 70 / 49152 pixel mismatches |
| R14 | quantiser-matrix product not rounded | `recon_top.sv:1881` | passed `dec_top_small`, `dec_host_bd10`; caught, `dec_top_large` (seed 102) | also `dec_top_edge` | seed 46 420 bd10 plane 0: 33 / 7744 pixel mismatches |
| R15 | last line of a superblock row taken one line size too small | `edge_line.sv:68` | caught, `edge_line_unit` | | edge 86 (sb128 0 ssy 0): group 513d3b360077, expected 3aed3b2ef077 |
| R16 | as R07, the left edge at the bottom | `recon_top.sv:1598` | not run | caught, `dec_top_edge` | seed 5547 420 bd10 plane 2: 7 / 1936 pixel mismatches |
| G19 | V's DC quantiser delta taken from U | `recon_top.sv:1618` | passed `dec_top_small`, `dec_host_bd10`, `dec_top_large` | caught, `dec_top_edge` | seed 5547 420 bd10 plane 2: 444 / 1936 pixel mismatches |
| G20 | block row inside a 128 superblock masked to 64 | `recon_top.sv:1578` | passed `dec_top_small`, `dec_host_bd10`, `dec_top_large` | caught, `dec_top_edge` | seed 70 420 bd10 plane 0: 43 / 7744 pixel mismatches |
| M21 | 4:2:0 mask average not rounded | `recon_top.sv:1412` | not run | caught, the new stream | inter_masks_10bit.ivf frame 1 plane 1: 34 / 12288 pixel mismatches |
| M22 | DIFFWTD mask ignores the bit depth | `recon_top.sv:656` | not run; inter_10bit has no DIFFWTD block | caught, the new stream | inter_masks_10bit.ivf frame 2 plane 0: 143 / 49152 pixel mismatches |
| M23 | masked blend not rounded | `recon_top.sv:1444` | not run | caught, the new stream | inter_masks_10bit.ivf frame 2 plane 0: 2664 / 49152 pixel mismatches |

## Survivors that are not wrong

- **T07** (one-coefficient path, clamp to the row range `BitDepth + 8`). The coefficient is clamped to
  `BitDepth + 8` bits by the dequantiser (`recon_top.sv:1886` ff.), and the value that reaches this clamp has been
  multiplied by 2896 / 4096 at least once, so it is inside the range already. The clamp cannot act; it is gone since K60-279, an assertion stands in its place.
- **R10** (filter-intra rounding of a negative sum). `-((-pr + 8) >> 4)` and `(pr + 8) >>> 4` differ only for
  negative sums, both are then at most 0, and the next line clips them to 0.
- **F04** (chroma's hold behind luma, `+1` for `+2`). Luma's column counter moves by two 4x4 columns, so it is even;
  chroma's column times its subsampling is even too. For even numbers `y < c + 1` and `y < c + 2` are the same test.
  G17, which drops the margin altogether, is the variant that means something.

## What was added

- `tb/test_itx2d.py`: directed blocks after each size's fuzz (T05, T06, T08).
- `tb/test_lf_edge.py`: 16 more sets of deblocking parameters for every generated frame (F06, F07).
- `tb/test_cdef_stream.py`: two frames a run filtered again made dark, samples 0 .. 15 (F01).
- `dec_top_edge` in the nightly: five 88x88 4:2:0 10-bit frames compared at the final picture, with
  `TS_FORCE="field=value;..."` and `TS_BD` (new in `tb/test_tile_syntax.py`, `tools/gen_stream.py`) setting header fields
  the generator does not draw (F16, C04, R01, R02, R03, R05, R07, R08, R12, R14, R16, G19, G20). The seeds were chosen by putting the same
  mistake into the Python model and keeping the frames whose visible picture changes. That costs a tenth of a second a
  frame instead of minutes of simulation, and it also tells a rare fault from an equivalent one: R07 changed 2 of 6,400
  frames, R16 4 of them.
- `streams/inter/inter_masks_10bit.ivf` in `dec_inter`, frames 0-2 and 2- (R11, R13, M21, M22, M23), and a floor on its
  blocks in `mask_census`.

Seconds of one process, before and after:

| suite | before | after |
|---|---:|---:|
| `itx2d_unit` / `_tw22` / `_unroll` / `_unroll_tw22` | 20 / 21 / 16 / 16 | 29 / 26 / 24 / 24 |
| `lf_edge_unit` | 6 | 16 |
| `cdef_stream_fmt` / `_nl4` / `_444` | 22 / 20 / 21 | 27 / 24 / 26 |
| `mask_census` | 17 | 18 |
| `dec_top_edge` | | 326 |
| `dec_inter`, the two ranges of inter_masks_10bit | | 817 + 851 |

The whole nightly was 141,419 process seconds (`nightly-main-73e6a54-times.txt`); the additions are about 2,050 of
them, 1.4 %.

## Not covered

- **CDEF's branch for a short band** (`cdef_stream.sv:347`, and the matching term of `ld_r_n` at :297) is reached by
  no legal picture. It needs `p_first > p_last`. A band that is not the picture's last is 16 or 32 luma block rows (8 or 16
  in 4:2:0 chroma), and it needs fewer than 6 (4). In the last band `p_last = n_blk - bh4`, never below `p_first`. With `$fatal`
  put into it, the four CDEF and filter-chain suites named at G18 PASS.
  So no stream was made for it; the branch could go.
- **Argon test10075 and test10051** stay out of the nightly. Their frames are 682x3456 and 848x863 to 7922x620; at
  the speed of the decoder bench (a 256x192 frame in about 250 s) one 682x3456 frame is about three hours (computed, not
  run). inter_masks_10bit stands in for the masks at block sizes 16 to 32; difference-weighted blocks up to 128x128 are in
  mf_tall128. OBMC and inter-intra blocks the size test10075 has them (OBMC up to 128x128) are in no nightly stream.
- **test10062** needs FBX = 13 (`lr_stream: 152 segment columns, the carried lines hold 128` at FBX = 10). The branch it
  was wanted for (`ls_z`) is covered by `tile_syntax_inter` with test8854.
- **`lr_stream_unit`** never raises `out_hold` (F12; the port is gone since K60-284); `fc_plane_unit` does, and catches it. **`fc_top`**'s bench never does.
- R04 was caught by a 12-bit frame. Which 8- or 10-bit frame of the nightly would show it was not looked for.
