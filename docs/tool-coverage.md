# Which AV1 tools have been decoded, and where (K60-299)

State of 2026-12-29, image `u250-b36-f325a4e`, nightly `b36-f325a4e`. The table keeps three kinds of card evidence apart: the clips (camera,
film, desktop and web, 4K and 1080p), the Argon conformance streams (nearly all small pictures), and 19 clips made for the gaps.
All were decoded bit-exact. A tool that only Argon has shown is right on the card; what it does to the clocks of a 4K frame is not known from it.

A count says that a tool was used, not that a fault in it would be seen, and not that its corners were met.

## The answer

**Every tool in the table occurs in streams that the card decoded bit-exact**, since the run of 638 Argon streams on 2026-12-30 (UTC): 638 of 638
bit-exact, 7,394 pictures.

Before it the evidence was 452 clips (57,034 coded frames, nearly all 3840x2160 or 1920x1080), and they leave many tools out. The 19 made
clips, 17 of them 3840x2160, close most of these gaps:

- **In no clip before, now at 4K:** segmentation by quantiser; scaled references and a change of picture size; spatial layers; 2 or 3 tile columns, and tile
  rows without columns; key frames shown later, intra-only and switch frames; deblocking sharpness, delta deblocking level, quantiser offsets.
- **Almost never before, now in number at 4K:** overlapped blocks (289,497, before 3,417 in two desktop clips), wedge compound, inter-intra,
  self-guided restoration, Wiener restoration of chroma.
- **In a made clip, but a smaller one:** monochrome, no CDF update, reduced transform set, several tile groups, lossless.

**On the card only in Argon streams, so without a figure at 4K:** distance-weighted compound; another interpolation filter across than down;
restoration units of 64 and 128; the segment features other than the quantiser; still pictures; short reference signalling; the bilinear filter;
block copy of blocks below 8x8; affine global motion; local warp without a usable matrix. A twentieth clip,
`HoneyBee1080-aom33-c0` (1080p), has the first two: 31,730 blocks with distance weights and 7,325 blocks with two filters. It is bit-exact on the card too (2026-12-29, batch 36's image), at 1080p only; the table of the tools counts the other 19 and leaves it out. Its restoration units
are all of 256, so units of 64 and 128 stay without a clip.
Super-resolution is in no clip either; three are planned (K60-292).

The likely reason for the gaps: the camera clips were encoded at libaom's speeds 5 to 8 and SVT-AV1's presets 5 to 9, which switch these searches off.
The two desktop clips are libaom at speed 2.

## How it was counted

- `tools/tool_coverage.py build <dir>` makes a private dav1d (single thread, no film grain) with counters at the end of each block,
  coefficient block, restoration unit and frame header (`tools/toolcov/`); `count` writes a json file a stream. A 60-frame 4K clip takes
  seconds. A stream of which not every frame was decoded fails: a part of a census is not one.
- It was held against the syntax model (`tb/features.py`) on the streams of `streams/inter`, `key`, `synth` and `synth2`: every row that
  both have is equal (`tool_coverage.py selftest`). This found one error in `tb/features.py`: "intra UV DC" also counted blocks that
  carry no chroma. It is corrected, and the suite `features_unit` keeps it so. No suite asks for that row.
- Card, clips: only streams with a bit-exact log. Left out for want of one: 16 streams (trial encodes, crops, one web clip).
- Card, Argon: the pictures shown were compared; a hidden frame that is never shown is tested only through the frames that refer to it.
- Simulation: the suites that name the tool in their own `[features]` line, which counts frames the RTL ran. Where that line has no
  such name the figure is marked `~`: suites with a stream that has the tool somewhere, perhaps in a frame the suite does not run.
- Not counted: vectors at the limits of their range, clipping in the filters, which neighbours an overlapped block had, the
  order of tools across tile edges, and film grain (left to software by design).

## The standing check: Argon on the card, for each batch

    source env.sh
    python tools/argon_fit.py --jobs 4 --dav1d prefix-trace/bin/dav1d --list ~/ctc/argon/fit-4k.txt streams/argon/profile0_core/streams
    bin/ctc_card.sh --card u250 --out ~/ctc/argon/<image> $(cat ~/ctc/argon/fit-4k.txt)

The first command reads headers only and needs no card. It lists the streams whose every frame is within the image's limits, and leaves out any
for which dav1d's output is not as long as the pictures our parser calls shown. For pictures to 4096x4096 and 8 tile columns that is
638 of 764 streams, 7,295 coded frames; of the others 63 have more tile columns, 40 are wider and 23 taller. The list changes only
with the image's limits (`--fbx`, `--fby`, `--cols`). The second takes 18 minutes; the last line of `table.txt` must be
`CTC8_DONE 638 of 638 bit-exact`. Its summary of clocks skips these streams (it reads IVF only), and says so.

## The clips made for the gaps

60 pictures each, those that change size once and those with layers 120. They stay on the build machine, in `~/ctc/coverage`, with `encode.sh`, `encode2.sh` and `cover_enc.c`, which make them, and a log each that
begins with the command. dav1d and aomdec give the same pictures for every clip listed. Clocks are the card's, on `u250-b36-f325a4e`; the last column is the clock
at which no picture is late with a head start of 4 (`tools/head_start.py`), at the clip's own frame rate.

| clip | made for | size | fps | Mbit/s | overlapped | wedge | card | M clocks a frame, mean / worst | MHz |
|---|---|---|---|---|---|---|---|---|---|
| FoodMarket2-aom-c2-2x1 | libaom, speed 2 | 3840x2160 | 59.94 | 21.4 | 57494 | 2296 | bit-exact | 2.50 / 5.53 | 238 |
| ReadySetGo-aom-c1-4x2 | libaom, speed 1, 4x2 tiles | 3840x2160 | 60 | 23.3 | 91172 | 15273 | bit-exact | 3.09 / 5.71 | 260 |
| Crosswalk8-aom-c2-1x2 | libaom, speed 2, 8 bit, tile rows only | 3840x2160 | 59.94 | 14.8 | 16706 | 263 | bit-exact | 2.26 / 4.93 | 146 |
| Boxing-svt-p2-2x1 | SVT-AV1, preset 2 | 3840x2160 | 59.94 | 26.5 | 61461 | 243 | bit-exact | 1.89 / 4.91 | 146 |
| YachtRide8-svt-p3-1x2 | SVT-AV1, preset 3, 8 bit, tile rows only | 3840x2160 | 60 | 25.3 | 62664 | 0 | bit-exact | 2.52 / 3.62 | 152 |
| HoneyBee1080-aom33-c0 | libaom 3.3.0, speed 0: dual filter, distance weights | 1920x1080 | 60 | 4.8 | 5729 | 1260 | bit-exact | 0.54 / 3.73 | 60 |
| Neon-svt-aq1 | segmentation by variance, deblocking sharpness | 3840x2160 | 29.97 | 14.9 | 0 | 0 | bit-exact | 1.92 / 3.31 | 75 |
| RaceNight-aom-aq2-3x1 | segmentation by complexity, 3 tile columns | 3840x2160 | 50 | 8.7 | 0 | 0 | bit-exact | 1.60 / 2.92 | 85 |
| Nocturne8-aom-call-aq3 | low delay at constant rate, cyclic refresh, 8 bit | 3840x2160 | 60 | 8.5 | 0 | 0 | bit-exact | 1.40 / 3.37 | 78 |
| Nocturne8-aom-resize | picture size changes in mid-stream, 8 bit | 3840x2160 and 8 smaller | 60 | 5.0 | 0 | 0 | bit-exact | 7.63 / 17.07 | 434 |
| PierSea-aom-resize | picture size changes in mid-stream | 3840x2160 and 8 smaller | 29.97 | 10.4 | 0 | 0 | bit-exact | 7.65 / 18.08 | 217 |
| Boxing-aom-fwdkf | key frame shown later | 3840x2160 | 59.94 | 16.2 | 0 | 0 | bit-exact | 1.96 / 3.66 | 129 |
| FlowerKids-svt-opengop | intra-only and switch frames | 3840x2160 | 50 | 12.4 | 0 | 0 | bit-exact | 1.74 / 9.73 | 130 |
| TimeLapse8-mono-odd | monochrome, odd size, no CDF update, reduced transform set, error resilient, 4 tile groups | 3839x1607 | 59.94 | 12.0 | 0 | 0 | bit-exact | 1.08 / 5.16 | 117 |
| Lips-aom-offsets | delta deblocking level, chroma quantiser offsets, matrices | 3840x2160 | 60 | 6.3 | 0 | 0 | bit-exact | 1.54 / 5.99 | 95 |
| Crosswalk8-lossless-360p | lossless | 640x360 | 59.94 | 45.4 | 0 | 0 | bit-exact | 1.36 / 1.71 | 87 |
| Boxing8-once-3of4 | one change to 3/4 size and one back, 8 bit | 3840x2160 and 1 smaller | 60 | 15.3 | 0 | 0 | bit-exact | 1.63 / 17.12 | 96 |
| Nocturne8-once-1of2 | one change to half size and one back, 8 bit | 3840x2160 and 1 smaller | 60 | 13.2 | 0 | 0 | bit-exact | 1.35 / 15.92 | 90 |
| Boxing8-L2T1 | two spatial layers, 8 bit | 3840x2160 and 1 smaller | 60 | 17.8 | 0 | 0 | bit-exact | 1.42 / 17.23 | 218 |
| Nocturne8-L2T2 | two spatial and two temporal layers, 8 bit | 3840x2160 and 1 smaller | 60 | 15.2 | 0 | 0 | bit-exact | 2.26 / 15.34 | 287 |

Frames over 5.5 M clocks, the share of one at 60 pictures a second and 330 MHz:

- The clips with scaled references: a picture predicted from another size takes up to 18.1 M. Changed since (K60-300): @@MAX_WORST@@ M at worst on the card in five clips with two references a block, [scaled-prediction.md](scaled-prediction.md).
- `FlowerKids-svt-opengop`: the intra-only frame 31 takes 9.73 M (319 kB) and the key frame 6.93 M (263 kB). `Lips-aom-offsets`: a key frame of 5.99 M (296 kB). `ReadySetGo`: the key
  frame, 5.71 M (644 kB, 4x2 tiles). `FoodMarket2`: frame 31, 5.53 M (314 kB).

A layer clip counts one picture for the layers of one display time; the card compared the pictures of both layers.

## The table

"clips / uses" and "streams / uses": how many have the tool, and blocks, units or frames in all of them. RTL: where the tool mainly is.

| tool | RTL | in simulation (suites; examples) | on the card, clips: clips / uses | on the card, Argon streams: streams / uses | on the card, clips made for the gaps: clips / uses |
|---|---|---|---|---|---|
| **Pictures** | | | | | |
| 8 bit | recon_top | 75: dec_inter, dec_host_gatecfg | 72 / 5315 | 317 / 2919 | 10 / 1116 |
| 10 bit | recon_top | 63: argon_features, dec_host_ibc | 380 / 52 k | 460 / 4376 | 9 / 540 |
| monochrome | dec_top, fc_top | ~24: argon_features, dec_host_inter_argon | **0** | 379 / 3550 | 1 / 88 |
| superblocks of 64 | tile_syntax | ~74: corpus_full_rtl, dec_inter | 277 / 37 k | 380 / 3580 | 9 / 904 |
| superblocks of 128 | tile_syntax | 27: dec_inter, dec_host_ibc | 175 / 20 k | 396 / 3715 | 10 / 752 |
| a side no multiple of 8 | dec_top, fc_plane | ~34: dec_host_ibc, dec_host_rcache_ibc | 7 / 431 | 618 / 6854 | 4 / 182 |
| an odd side | dec_top, fc_plane | ~33: dec_host_census15, dec_host_ibc | **0** | 577 / 5280 | 3 / 124 |
| one tile | tile_syntax | ~67: corpus_full_rtl, dec_inter | 123 / 8520 | 552 / 2810 | 5 / 304 |
| 2 or 3 tile columns | tile_engines | ~23: dec_host_tilecols, dec_host_ibc | **0** | 391 / 1627 | 11 / 1168 |
| 4 tile columns | tile_engines | 20: dec_host_te4, dec_host_lanes | 281 / 46 k | 258 / 825 | 1 / 60 |
| 8 tile columns | tile_engines | ~3: tile_pair, tile_pair_bp | 48 / 2881 | 33 / 102 | - |
| several tile rows | tile_syntax | 32: dec_host_inter_argon, dec_host_inter_argon_unroll | 294 / 44 k | 424 / 2686 | 5 / 332 |
| tile rows without tile columns | tile_syntax | ~25: dec_host_inter_argon, dec_host_inter_argon_unroll | **0** | 375 / 1887 | 2 / 124 |
| **Frame headers** | | | | | |
| key frame | tile_syntax | ~77: corpus_full_rtl, dec_inter | 452 / 533 | 638 / 1495 | 19 / 21 |
| intra-only frame | tile_syntax | ~20: dec_host_census15, dec_host_gatecfg | **0** | 498 / 1567 | 1 / 1 |
| switch frame | tile_syntax | ~14: dec_host_gatecfg, dec_host_cardload | **0** | 155 / 193 | 1 / 2 |
| hidden frame shown later | host | ~28: dec_host_census15, dec_host_gatecfg | 356 / 19 k | 496 / 1601 | 11 / 285 |
| key frame shown later (forward key frame) | host, cdf_store | ~21: dec_host_census15, tile_syntax_bp | **0** | 377 / 385 | 1 / 1 |
| key frame that keeps references | host | ~21: dec_host_census15, argon_features | **0** | 445 / 585 | 1 / 1 |
| error resilient, key frames included | tile_syntax | ~75: corpus_full_rtl, dec_inter | 452 / 533 | 612 / 3740 | 19 / 109 |
| CDF update off | msac, tile_syntax | ~31: dec_host_census15, dec_host_inter_argon | **0** | 620 / 3644 | 1 / 88 |
| frame-end CDF update off | cdf_save | ~35: dec_host_ibc, dec_host_rcache_ibc | **0** | 632 / 5484 | 1 / 88 |
| frame size override | host | ~32: dec_host_census15, dec_host_inter_argon | **0** | 618 / 5996 | 7 / 488 |
| short reference signalling | host | ~16: dec_host_census15, dec_host_gatecfg | **0** | 314 / 653 | - |
| reduced transform set | blk_syntax | ~31: dec_host_census15, dec_host_ibc | **0** | 625 / 3601 | 1 / 88 |
| several tile groups or higher layers (OBUs) | host | ~31: dec_host_ibc, dec_host_rcache_ibc | **0** | 621 / 16 k | 1 / 352 |
| still picture | host | ~8: dec_host_ibc, dec_host_rcache_ibc | **0** | 53 / 78 | - |
| **Partitions** | | | | | |
| none, halves, quarters | tile_syntax | ~77: corpus_full_rtl, dec_inter | 452 / 861.6 M | 638 / 3.1 M | 19 / 16.7 M |
| three-way (HORZ_A .. VERT_B) | tile_syntax | ~59: corpus_full_rtl, dec_inter | 184 / 960 k | 636 / 231 k | 9 / 63 k |
| four-way (HORZ_4, VERT_4) | tile_syntax | ~65: corpus_full_rtl, dec_inter | 221 / 120 k | 629 / 111 k | 11 / 84 k |
| blocks 128x64 and 64x128 | blk_syntax | ~8: dec_host_ibc, dec_host_rcache_ibc | 18 / 230 | 180 / 17 k | 4 / 47 |
| **Intra** | | | | | |
| directional, smooth, Paeth, DC | ipred | ~77: corpus_full_rtl, dec_inter | 452 / 58.7 M | 638 / 3.8 M | 19 / 1.7 M |
| angle deltas | ipred | ~74: corpus_full_rtl, dec_inter | 326 / 10.6 M | 601 / 300 k | 19 / 245 k |
| filter intra | ipred | 73: dec_inter, dec_host_te4 | 315 / 22.2 M | 312 / 41 k | 17 / 287 k |
| chroma from luma | cfl | 62: dec_host_te4, dec_host_band | 452 / 16.5 M | 331 / 45 k | 18 / 198 k |
| palette, luma | pal_syntax, pal_ctx | 41: dec_host_ibc, dec_host_rcache_ibc | 58 / 514 k | 485 / 146 k | 1 / 14 |
| palette, chroma | pal_syntax, pal_ctx | ~16: dec_host_ibc, dec_host_rcache_ibc | 40 / 8174 | 267 / 53 k | - |
| intra block copy | ibc_fetch, ibc_here | 3: argon_features, dec_host_ibc | 15 / 707 k | 65 / 3.2 M | - |
| intra block copy, blocks below 8x8 | ibc_fetch, ibc_here | ~3: dec_host_ibc, dec_host_rcache_ibc | **0** | 43 / 2.6 M | - |
| **Inter** | | | | | |
| single reference | mc_filt, ref_fetch | 64: dec_host_te4, dec_host_segband | 450 / 447.1 M | 580 / 971 k | 19 / 10.4 M |
| compound, average | mc_filt | 37: dec_host_band, dec_host_band_tpe2 | 450 / 139.7 M | 441 / 54 k | 16 / 1.6 M |
| compound, distance weights | mc_filt | 12: dec_inter, tile_syntax_bp | **0** | 205 / 16 k | - |
| compound, difference mask | recon_top | 17: dec_host_band, dec_host_band_tpe2 | 171 / 10.2 M | 233 / 15 k | 9 / 195 k |
| compound, wedge | recon_top | 16: dec_inter, tile_syntax_bp | 2 / 999 | 219 / 10 k | 4 / 18 k |
| skip mode | blk_syntax | 10: dec_host_band_te1, dec_host_band | 390 / 40.1 M | 149 / 5129 | 11 / 481 k |
| compound NEAR_NEW, NEW_NEAR | mv_stack | ~20: dec_inter, tile_syntax_bp | 2 / 41 | 400 / 27 k | 3 / 31 k |
| inter-intra, smooth | recon_top | 22: dec_inter, tile_syntax_bp | 4 / 85 | 337 / 28 k | 3 / 46 k |
| inter-intra, wedge | recon_top | 22: dec_inter, tile_syntax_bp | 2 / 326 | 335 / 28 k | 3 / 17 k |
| overlapped blocks | recon_top, mc_filt | 41: dec_inter, dec_host_inter_unroll | 2 / 3417 | 524 / 74 k | 5 / 289 k |
| local warp | warp_setup, warp_strip | 36: dec_host_te4, dec_host_segband | 345 / 2.4 M | 175 / 22 k | 11 / 81 k |
| local warp without a usable matrix | warp_setup | ~13: dec_host_inter_argon, dec_host_inter_argon_unroll | **0** | 154 / 13 k | - |
| global motion block, rotation and zoom or affine | warp_setup, warp_strip | 9: tile_syntax_bp, tile_syntax_inter | 140 / 5.6 M | 330 / 11 k | 6 / 58 k |
| affine global motion (reference parameters) | warp_setup | ~25: dec_host_census15, tile_syntax_bp | **0** | 551 / 5197 | - |
| translation global motion (reference parameters) | mv_stack | ~24: dec_host_census15, dec_host_gatecfg | **0** | 456 / 2851 | 1 / 52 |
| scaled reference | ref_fetch, mc_filt | 23: dec_host_tilecols, dec_host_ring_cols | **0** | 422 / 396 k | 6 / 1.1 M |
| motion field | mf_band, mf_project | 56: dec_inter, dec_host_band | 313 / 40 k | 307 / 1346 | 11 / 655 |
| filters: regular, smooth, sharp | mc_filt | ~65: dec_inter, dec_host_gatecfg | 450 / 597.1 M | 580 / 810 k | 19 / 12.1 M |
| filters: another one across than down | mc_filt | ~24: dec_inter, dec_host_inter_argon | **0** | 310 / 212 k | - |
| filters: bilinear | mc_filt | ~16: dec_host_cardload, dec_host_inter_argon | **0** | 172 / 44 k | - |
| whole-sample vectors only | mv_stack | ~18: dec_host_census15, dec_host_gatecfg | 2 / 20 | 321 / 1061 | - |
| eighth-sample vectors | mc_filt | ~54: dec_inter, tile_syntax_bp | 233 / 175.4 M | 468 / 223 k | 9 / 1.6 M |
| **Transform and quantiser** | | | | | |
| 64-sample transforms | itx_unr | 69: corpus_full_rtl, dec_host_rcache_warp | 391 / 10.0 M | 383 / 28 k | 12 / 250 k |
| all 16 transform types | itx_unr | ~76: corpus_full_rtl, dec_inter | 452 / 491.4 M | 610 / 5.8 M | 19 / 13.6 M |
| transform size by tree | blk_syntax | ~61: dec_inter, dec_host_gatecfg | 415 / 44.0 M | 423 / 46 k | 18 / 2.0 M |
| lossless | itx2d | 26: dec_host_gatecfg, dec_host_inter_argon | **0** | 369 / 1121 | 1 / 64 |
| quantiser matrices | qm_rom, recon_top | ~33: dec_host_census15, dec_host_ibc | 11 / 2849 | 620 / 3695 | 1 / 60 |
| delta q | blk_syntax | 66: dec_host_inter_argon, dec_host_inter_argon_unroll | 370 / 4.3 M | 578 / 79 k | 9 / 98 k |
| delta deblocking level | lf_edge, mi_store | 32: dec_host_inter_argon, dec_host_inter_argon_unroll | **0** | 482 / 28 k | 1 / 2707 |
| quantiser offsets, DC or chroma | recon_top | ~32: argon_features, dec_host_census15 | **0** | 591 / 4312 | 1 / 60 |
| **Segmentation** | | | | | |
| segmentation | seg_band, blk_syntax | 40: argon_features, dec_host_ibc | **0** | 604 / 3627 | 8 / 362 |
| temporal map update | seg_band | 7: dec_host_segband, dec_host_te4 | **0** | 157 / 182 | 5 / 6 |
| feature: quantiser | recon_top | ~36: argon_features, dec_host_census15 | **0** | 592 / 9142 | 8 / 921 |
| feature: deblocking level | lf_edge | ~29: argon_features, dec_host_census15 | **0** | 598 / 31 k | - |
| feature: reference, skip, global motion | blk_syntax | ~29: dec_host_census15, dec_host_inter_argon | **0** | 591 / 19 k | - |
| feature: lossless in some segments | itx2d | ~17: dec_host_census15, dec_host_gatecfg | **0** | 243 / 357 | - |
| **In-loop filters** | | | | | |
| deblocking | lf_stream, lf_edge | 79: corpus_full_rtl, dec_host_gatecfg | 451 / 143 k | 485 / 13 k | 18 / 5847 |
| deblocking sharpness above 0 | lf_edge | ~32: dec_host_census15, dec_host_inter_argon | **0** | 483 / 3959 | 1 / 38 |
| CDEF | cdef_stream | 70: dec_host_te4, dec_host_band | 447 / 43.5 M | 268 / 48 k | 18 / 1.2 M |
| super-resolution | sr_stream | 8: dec_host_tilecols, dec_host_rcache_superres | **0** | 255 / 1058 | - |
| restoration, luma, Wiener | lr_stream | 67: tile_pair, tile_pair_bp | 151 / 519 k | 269 / 11 k | 10 / 23 k |
| restoration, luma, self-guided | lr_sgr_eng | 57: tile_pair, tile_pair_bp | 1 / 46 | 274 / 7441 | 8 / 5003 |
| restoration, chroma, Wiener | lr_stream | ~55: corpus_full_rtl, dec_inter | 3 / 447 | 168 / 4059 | 7 / 2456 |
| restoration, chroma, self-guided | lr_sgr_eng | ~43: dec_inter, tile_pair | 3 / 45 | 168 / 3521 | 6 / 313 |
| restoration, both kinds in a plane | lr_syntax | ~33: dec_inter, dec_host_gatecfg | 1 / 37 | 270 / 1284 | 8 / 372 |
| restoration units of 64 or 128 | lr_syntax | ~50: dec_inter, dec_host_tilecols | **0** | 290 / 2517 | - |
