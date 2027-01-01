# Slow key frames: what reconstruction spends on them, and what would save it (K60-274)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

Status 2026-12-26: priced, nothing built. Base fba5ca2. Goal: every 4K frame within 5.5 M clocks (1/60 s at 330 MHz).

## Result

- On the card (image of 537943f, 165 clips) 100 of 9,980 frames take more than 5.5 M clocks. In 47 of them reconstruction's own work
  alone is over.
- **Six changes bring that work under the limit in all but one of them** (PierSeaSide-aom-hi-sb64 frame 0, 5.55 M). Together about
  44 kNAND2-eq and 5.6 kbit, 1.6 % of recon_top's gates.
- **39 of the 100 frames stay over** (36 at best). Reconstruction is not what holds those: in 19 the busiest tile engine alone needs
  more, 17 are PierSeaSide-aom-grain frames in which reconstruction is almost idle, 3 wait.
- **The largest single change is loading the next block's edges while the current one is predicted**: -39 % on the real-time clips.
- **8 lanes in the predictor are the worst buy**: -3.6 %, for about 110 kNAND2-eq.
- Once edges and add are out of the way, the **inverse transform's path** is the next limit on the high-rate clips.

Recommended order: **e, c, s + k, r, edge filter, b** (letters below).

## What was measured, modelled, assumed

- **Measured:** the card's counters. The areas marked "synthesised" (yosys 0.52, Nangate45, small pieces on their own, 1 ns target).
- **Modelled:** every clock saved. `tools/key_frames.py` runs the block FSM's timeline over a census of all transform blocks of a frame
  (`tools/tx_census.py blocks`, which now also gives position, block starts, the availability flags and the coefficient count).
- **Assumed:** the areas without the mark, and that events are always there in time.

**The model against the card**, frame 0 of 65 clips: R_SETUP, R_EDGE, R_IP_W, the CfL states and R_ADD are equal, to the clock, in all 65.
Only R_RESID differs, because the card also waits for coefficients from the tile engines there. The whole work is within 1 % in 46
clips and within 3 % in 51; the rest (to -8.9 %) are mostly frames the engines hold up.

| frame 0 | work, model | work, card | idle, card | busiest engine, card |
|---|---:|---:|---:|---:|
| FoodMarket2-aom-rt-ld | 11,590,703 | 11,591,020 | 180,384 | 2,298,780 |
| TimeLapse-aom-rt-ld | 9,520,553 | 9,521,118 | 160,101 | 2,086,858 |
| NocturneDance-aom-rt-ld | 9,306,265 | 9,306,545 | 155,718 | 1,923,256 |
| PierSeaSide-aom-hi-sb64 | 9,104,124 | 9,523,918 | 4,939,758 | 7,177,181 |

The timeline with loading ahead has no card to compare with. A second program that steps the same machine clock by clock agrees within
1.5 % on 6,000 blocks each of three frames (candidate c alone; the timeline is the slower of the two).

On inter frames only the savings of intra blocks are counted: when an inter block may start depends on motion compensation, which
the model does not have.

## Where the clocks go

The real-time clips are almost only 8x8 blocks: one 8x8 luma and two 4x4 chroma transform blocks. A 4x4 takes 22 clocks for 16 samples, of
which 4 write samples.

### FoodMarket2-aom-rt-ld frame 0: 355,235 transform blocks, 355,235 predicted, 135,668 coded, blocks 118,411

| mode | blocks % | samples % | edge: above / left / rest | predictor: fixed 5 / edge filter / pixels | CfL | add | all, clocks | % |
|---|---:|---:|---|---|---:|---:|---:|---:|
| dc | 63.6 | 36.5 | 241,002 / 963,976 / 903,760 | 1,129,700 / 225,919 / 965,864 | 0 | 327,994 | 4,758,215 | 43.2 |
| v | 0.3 | 0.8 | 2,348 / 9,392 / 3,936 | 4,920 / 0 / 12,720 | 0 | 9,351 | 42,667 | 0.4 |
| h | 4.8 | 9.7 | 35,116 / 140,464 / 67,684 | 84,605 / 0 / 140,944 | 0 | 161,121 | 629,934 | 5.7 |
| dir <90 | 1.2 | 2.2 | 16,828 / 33,656 / 16,828 | 21,035 / 125,399 / 67,312 | 0 | 34,001 | 315,059 | 2.9 |
| dir 90-180 | 4.6 | 8.3 | 32,358 / 129,432 / 64,716 | 80,895 / 365,712 / 258,864 | 0 | 132,660 | 1,064,637 | 9.7 |
| dir >180 | 3.3 | 6.1 | 23,758 / 190,064 / 47,516 | 59,395 / 366,407 / 190,064 | 0 | 112,541 | 989,745 | 9.0 |
| smooth | 0.3 | 2.2 | 3,888 / 15,552 / 3,676 | 4,595 / 0 / 68,992 | 0 | 17,363 | 114,066 | 1.0 |
| paeth | 4.1 | 7.5 | 29,240 / 116,960 / 58,480 | 73,100 / 0 / 233,920 | 0 | 132,275 | 643,975 | 5.8 |
| filter | 13.5 | 24.6 | 95,588 / 382,352 / 191,176 | 238,970 / 0 / 573,528 | 0 | 374,616 | 1,856,230 | 16.9 |
| cfl | 4.4 | 2.0 | 15,792 / 63,168 / 63,168 | 78,960 / 15,792 / 0 | 315,840 | 48,650 | 601,370 | 5.5 |
| all | 100.0 | 100.0 | 495,918 / 2,045,016 / 1,420,940 | 1,776,175 / 1,099,229 / 2,512,208 | 315,840 | 1,350,572 | 11,015,898 | 100.0 |

| size | Y blocks % | C blocks % | clocks % | clocks a block |
|---|---:|---:|---:|---:|
| 4x4 | 0.0 | 64.9 | 45.4 | 22.4 |
| 8x8 | 32.4 | 1.7 | 52.1 | 48.8 |
| 16x16 | 0.9 | 0.1 | 2.2 | 76.0 |

| newest writer of the samples read, % of predicted blocks | none | the transform block just before | this block, earlier | the block before | older |
|---|---:|---:|---:|---:|---:|
| left | 0.8 | 0.0 | 0.0 | 51.3 | 47.9 |
| above | 0.8 | 0.0 | 0.0 | 0.4 | 98.9 |

Blocks that read a sample of the transform block just before: 0.0 %; of the last two: 0.0 %.
Tagged store, reads of 4: 79.6 % of the left reads hit.

### PierSeaSide-aom-hi-sb64 frame 0: 187,167 transform blocks, 187,167 predicted, 181,742 coded, blocks 45,214

| mode | blocks % | samples % | edge: above / left / rest | predictor: fixed 5 / edge filter / pixels | CfL | add | all, clocks | % |
|---|---:|---:|---|---|---:|---:|---:|---:|
| dc | 12.6 | 44.6 | 66,852 / 264,880 / 94,164 | 117,705 / 23,528 / 407,288 | 0 | 463,425 | 1,437,842 | 16.8 |
| v | 4.9 | 2.1 | 11,024 / 46,376 / 36,444 | 45,555 / 0 / 47,504 | 0 | 73,561 | 260,464 | 3.0 |
| h | 4.8 | 3.5 | 13,100 / 50,792 / 35,568 | 44,460 / 0 / 53,464 | 0 | 78,761 | 276,145 | 3.2 |
| dir <90 | 4.6 | 2.1 | 21,994 / 44,728 / 34,292 | 42,865 / 179,418 / 66,856 | 0 | 70,166 | 460,319 | 5.4 |
| dir 90-180 | 14.6 | 9.1 | 37,938 / 151,800 / 109,240 | 136,550 / 468,231 / 283,744 | 0 | 232,823 | 1,420,326 | 16.6 |
| dir >180 | 4.5 | 3.9 | 13,696 / 108,560 / 33,972 | 42,465 / 215,156 / 120,568 | 0 | 79,133 | 613,550 | 7.2 |
| smooth | 15.1 | 6.5 | 36,264 / 144,040 / 112,920 | 141,150 / 0 / 203,032 | 0 | 214,310 | 851,716 | 10.0 |
| paeth | 3.6 | 1.6 | 8,232 / 33,192 / 27,324 | 34,155 / 0 / 48,712 | 0 | 52,970 | 204,585 | 2.4 |
| filter | 21.4 | 16.6 | 62,814 / 250,104 / 160,096 | 200,120 / 0 / 393,681 | 0 | 368,244 | 1,435,059 | 16.8 |
| cfl | 14.0 | 10.0 | 42,160 / 167,800 / 104,648 | 130,810 / 26,158 / 0 | 883,920 | 232,337 | 1,587,833 | 18.6 |
| all | 100.0 | 100.0 | 314,074 / 1,262,272 / 748,668 | 935,835 / 912,491 / 1,624,849 | 883,920 | 1,865,730 | 8,547,839 | 100.0 |

| size | Y blocks % | C blocks % | clocks % | clocks a block |
|---|---:|---:|---:|---:|
| 4x4 | 30.0 | 29.9 | 41.8 | 32.6 |
| 8x8 | 14.0 | 12.9 | 31.0 | 53.8 |
| 16x16 | 5.6 | 0.6 | 13.6 | 102.4 |
| 32x32 | 0.4 | 0.6 | 4.1 | 190.2 |
| 64x64 | 0.2 | 0.0 | 3.1 | 615.0 |
| 4x8 | 0.0 | 2.1 | 2.2 | 48.8 |
| 8x4 | 0.0 | 2.2 | 1.8 | 37.9 |
| 8x16 | 0.6 | 0.0 | 1.1 | 79.9 |
| 16x8 | 0.7 | 0.1 | 1.0 | 63.9 |

| newest writer of the samples read, % of predicted blocks | none | the transform block just before | this block, earlier | the block before | older |
|---|---:|---:|---:|---:|---:|
| left | 0.9 | 18.2 | 0.0 | 42.7 | 38.3 |
| above | 0.9 | 0.9 | 17.3 | 2.6 | 78.2 |

Blocks that read a sample of the transform block just before: 19.1 %; of the last two: 27.5 %.
Tagged store, reads of 4: 79.9 % of the left reads hit.

"Edge filter" is the predictor's setup: the filter and upsampling passes, and one clock for a DC block's division.

**Who wrote the neighbours.** In the real-time clips no block reads a sample of the transform block just before it: the planes alternate.
So the next block's edges can be read while this one is worked on. In the high-rate clips 17 to 19 % do depend on it and wait.

## The candidates

| | what | gates, kNAND2-eq | memory |
|---|---|---:|---|
| a | the last written right column of every row, tagged; reads of 4, 8 or 16; the picture memory when the tag does not fit | 6 with a macro, 26 in flip-flops (assumed) | 3.2 kbit |
| b | a column of 4 from the row store: its four line memories already answer together, only the selection is new. Needs K60-256 | 10 for the selection (synthesised), 1 for the write | 0 |
| c | the next block's edges are loaded during prediction, CfL and add of this one. A read of a sample not written yet waits | 7 for a second set for blocks up to 16x16 and 9 for the wider read ports (synthesised), 3 for control | (flip-flops: 864 bits) |
| d, filter | edge filter and upsampler 4 samples a clock | 6 for three more units (synthesised), 2 for routing | 0 |
| d, Paeth 8 | | 4 (synthesised), 1 for routing | 0 |
| d, smooth 8 | | 19 (synthesised) | 0 |
| d, directional 8 | two more edge reads a lane | about 85 (assumed) | 0 |
| e | the residual is added to the prediction as it leaves the predictor (and CfL); the block is written once and not read back | 2 (0.4 for the selection synthesised) | 0 |
| s | the prediction starts 2 clocks sooner: the edge writes still in flight land before the first pixel reads them | 0 | 0 |
| k | the V block takes the subsampled luma its U block has just loaded | 0.1 | 0 |
| r | a block up to 16x16 is dequantised while the one before is transformed | 4 (assumed) | 5.6 kbit |

For scale: the predictor is 421 kNAND2-eq, recon_top 2,775.

"Add beside the next block's prediction" as first asked is not built today; only a block's take overlaps the end of the add (K60-212). e
goes further, since the add takes no clocks of its own.

### Alone

Work of the frame in millions of clocks. "Over" = frames of the 100 still over if the card's idle clocks stay as they are, never
less than the busiest engine; "at best" = the larger of work and the busiest engine.

| | FoodMarket2 rt | TimeLapse rt | NocturneDance rt | PierSeaSide hi | TimeLapse hi | BoxingPractice 8x4, frames 1-8 | Sniper, frames 1-8 | work > 5.5 M | over | at best |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| today | 11.59 | 9.52 | 9.31 | 9.52 | 9.19 |  |  | 47 | 100 | 75 |
| a: left store, reads of 4 | 10.15 (-12.4 %) | 8.27 (-13.1 %) | 8.05 (-13.5 %) | 8.95 (-6.1 %) | 8.54 (-7.1 %) | -4.6 % | -7.4 % | 28 | 78 | 58 |
| a: reads of 8 | 10.03 (-13.5 %) | 8.16 (-14.3 %) | 7.92 (-14.9 %) | 8.88 (-6.8 %) | 8.48 (-7.7 %) | -5.4 % | -8.4 % | 27 | 73 | 57 |
| a: reads of 16 | 10.02 (-13.6 %) | 8.15 (-14.4 %) | 7.91 (-15.0 %) | 8.86 (-6.9 %) | 8.47 (-7.9 %) | -5.6 % | -8.7 % | 27 | 73 | 57 |
| a: reads of 4 beside the above row | 9.68 (-16.5 %) | 7.87 (-17.3 %) | 7.63 (-18.0 %) | 8.78 (-7.8 %) | 8.36 (-9.0 %) | -6.2 % | -9.7 % | 21 | 72 | 52 |
| b: column of 4 from the row store | 10.06 (-13.2 %) | 8.23 (-13.6 %) | 8.03 (-13.7 %) | 8.90 (-6.6 %) | 8.46 (-7.9 %) | -6.6 % | -8.5 % | 27 | 74 | 57 |
| s: start 2 clocks sooner | 10.88 (-6.1 %) | 8.94 (-6.1 %) | 8.73 (-6.2 %) | 9.30 (-2.4 %) | 8.89 (-3.2 %) | -1.4 % | -2.4 % | 42 | 94 | 70 |
| d: edge filter 4 a clock | 11.06 (-4.6 %) | 9.20 (-3.4 %) | 9.18 (-1.4 %) | 9.13 (-4.1 %) | 8.69 (-5.4 %) | -4.0 % | -3.7 % | 39 | 88 | 67 |
| d: Paeth 8 | 11.47 (-1.0 %) | 9.41 (-1.2 %) | 9.16 (-1.6 %) | 9.52 (-0.1 %) | 9.16 (-0.3 %) | -1.1 % | -0.5 % | 45 | 99 | 73 |
| d: smooth 8 | 11.56 (-0.3 %) | 9.45 (-0.7 %) | 9.25 (-0.7 %) | 9.48 (-0.5 %) | 9.14 (-0.6 %) | -0.5 % | -0.3 % | 37 | 94 | 67 |
| d: directional 8 | 11.33 (-2.2 %) | 9.37 (-1.6 %) | 9.25 (-0.6 %) | 9.39 (-1.4 %) | 8.96 (-2.5 %) | -3.3 % | -2.8 % | 39 | 87 | 67 |
| d: 8 lanes for all | 11.18 (-3.6 %) | 9.18 (-3.6 %) | 9.02 (-3.0 %) | 9.34 (-2.0 %) | 8.88 (-3.4 %) | -5.0 % | -3.7 % | 28 | 81 | 59 |
| e: residual added on the way out | 10.24 (-11.6 %) | 8.35 (-12.3 %) | 8.06 (-13.4 %) | 8.47 (-11.1 %) | 8.24 (-10.3 %) | -8.1 % | -9.6 % | 21 | 68 | 52 |
| c: load ahead, any size | 7.05 (-39.1 %) | 5.74 (-39.7 %) | 5.53 (-40.5 %) | 8.14 (-14.6 %) | 7.39 (-19.6 %) | -14.2 % | -20.0 % | 12 | 52 | 45 |
| c: load ahead, up to 16x16 | 7.06 (-39.1 %) | 5.77 (-39.4 %) | 5.54 (-40.4 %) | 8.23 (-13.6 %) | 7.46 (-18.8 %) | -13.0 % | -19.4 % | 12 | 53 | 45 |
| k: V takes U's luma | 11.51 (-0.7 %) | 9.50 (-0.2 %) | 9.20 (-1.1 %) | 9.35 (-1.8 %) | 9.09 (-1.1 %) | -1.2 % | -1.2 % | 39 | 95 | 68 |
| k: CfL 8 a clock | 11.59 (+0.0 %) | 9.52 (+0.0 %) | 9.31 (+0.0 %) | 9.40 (-1.3 %) | 9.11 (-0.8 %) | -1.1 % | -1.1 % | 40 | 95 | 68 |

### Together, in order

| | FoodMarket2 rt | TimeLapse rt | NocturneDance rt | PierSeaSide hi | TimeLapse hi | BoxingPractice 8x4, frames 1-8 | Sniper, frames 1-8 | work > 5.5 M | over | at best |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| today | 11.59 | 9.52 | 9.31 | 9.52 | 9.19 |  |  | 47 | 100 | 75 |
| 1. c16 | 7.06 (-39.1 %) | 5.77 (-39.4 %) | 5.54 (-40.4 %) | 8.23 (-13.6 %) | 7.46 (-18.8 %) | -13.0 % | -19.4 % | 12 | 53 | 45 |
| 2. + e | 6.38 (-45.0 %) | 5.34 (-44.0 %) | 4.99 (-46.4 %) | 7.78 (-18.3 %) | 7.18 (-21.9 %) | -19.0 % | -24.8 % | 7 | 48 | 40 |
| 3. + s + k (V takes U's luma) | 5.99 (-48.3 %) | 5.12 (-46.2 %) | 4.68 (-49.7 %) | 7.68 (-19.4 %) | 7.06 (-23.1 %) | -20.9 % | -26.8 % | 6 | 47 | 39 |
| 4. + r (next block dequantised, up to 16x16) | 5.97 (-48.5 %) | 5.10 (-46.4 %) | 4.59 (-50.6 %) | 5.90 (-38.0 %) | 5.90 (-35.8 %) | -21.4 % | -31.0 % | 3 | 44 | 37 |
| 5. + edge filter 4 | 5.45 (-53.0 %) | 4.80 (-49.5 %) | 4.47 (-52.0 %) | 5.62 (-41.0 %) | 5.58 (-39.3 %) | -25.2 % | -34.3 % | 2 | 40 | 36 |
| 6. + b | 5.08 (-56.1 %) | 4.57 (-52.0 %) | 4.23 (-54.5 %) | 5.55 (-41.8 %) | 5.49 (-40.2 %) | -26.4 % | -35.5 % | 1 | 39 | 36 |
| 7. + Paeth 8 | 4.97 (-57.2 %) | 4.46 (-53.1 %) | 4.09 (-56.0 %) | 5.54 (-41.8 %) | 5.48 (-40.4 %) | -27.3 % | -35.9 % | 1 | 39 | 36 |
| 8. + smooth 8 | 4.93 (-57.5 %) | 4.39 (-53.9 %) | 4.03 (-56.7 %) | 5.54 (-41.8 %) | 5.47 (-40.4 %) | -27.4 % | -36.0 % | 1 | 39 | 36 |
| 9. + directional 8, V 16 | 4.67 (-59.7 %) | 4.23 (-55.6 %) | 3.96 (-57.5 %) | 5.41 (-43.1 %) | 5.27 (-42.7 %) | -30.6 % | -38.7 % | 0 | 38 | 36 |

### Step 6 with one thing changed

| | FoodMarket2 rt | TimeLapse rt | NocturneDance rt | PierSeaSide hi | TimeLapse hi | BoxingPractice 8x4, frames 1-8 | Sniper, frames 1-8 | work > 5.5 M | over | at best |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| today | 11.59 | 9.52 | 9.31 | 9.52 | 9.19 |  |  | 47 | 100 | 75 |
| 6 without c | 7.71 (-33.5 %) | 6.62 (-30.5 %) | 6.35 (-31.8 %) | 7.86 (-17.5 %) | 7.40 (-19.4 %) | -19.4 % | -21.7 % | 12 | 53 | 45 |
| 6 without e | 5.48 (-52.7 %) | 4.61 (-51.6 %) | 4.57 (-50.9 %) | 6.05 (-36.5 %) | 5.66 (-38.4 %) | -21.3 % | -31.3 % | 2 | 42 | 36 |
| 6 without r | 5.11 (-55.9 %) | 4.60 (-51.7 %) | 4.33 (-53.5 %) | 7.59 (-20.4 %) | 6.87 (-25.2 %) | -25.7 % | -30.9 % | 4 | 44 | 37 |
| 6 without the filter | 5.55 (-52.1 %) | 4.80 (-49.6 %) | 4.35 (-53.3 %) | 5.82 (-38.9 %) | 5.79 (-36.9 %) | -22.8 % | -32.4 % | 3 | 42 | 37 |
| 6 with c for any size | 5.08 (-56.2 %) | 4.56 (-52.2 %) | 4.23 (-54.5 %) | 5.52 (-42.0 %) | 5.47 (-40.5 %) | -26.8 % | -35.7 % | 1 | 39 | 36 |
| 6 with r for any size | 5.08 (-56.1 %) | 4.57 (-52.0 %) | 4.23 (-54.5 %) | 5.53 (-41.9 %) | 5.49 (-40.3 %) | -26.5 % | -35.6 % | 1 | 39 | 36 |
| 6 with the left store instead of b | 5.14 (-55.6 %) | 4.59 (-51.8 %) | 4.24 (-54.5 %) | 5.55 (-41.7 %) | 5.50 (-40.1 %) | -26.2 % | -35.4 % | 2 | 39 | 36 |
| 6 with forwarding | 5.08 (-56.1 %) | 4.57 (-52.0 %) | 4.23 (-54.5 %) | 5.54 (-41.9 %) | 5.48 (-40.4 %) | -26.5 % | -35.7 % | 1 | 39 | 36 |
| 6, edge filter beside the pixels | 4.78 (-58.7 %) | 4.42 (-53.6 %) | 3.97 (-57.4 %) | 5.49 (-42.4 %) | 5.43 (-40.9 %) | -27.7 % | -36.9 % | 0 | 39 | 36 |
| 6, residuals free (a bound) | 4.40 (-62.0 %) | 3.62 (-61.9 %) | 3.55 (-61.8 %) | 3.95 (-58.5 %) | 3.64 (-60.4 %) | -29.0 % | -45.0 % | 0 | 37 | 36 |

What the last table says:

- **c cannot be left out**: without it the frames take 1.5 to 2.6 M clocks more.
- **r is worth nothing on the real-time clips and 1.4 to 2 M on the high-rate ones.** Without it they stop at the residual path (PierSeaSide 0:
  6.9 M clocks one block after the other). K60-218 looked at it and did not need it: prediction was slower then.
- **Reads of 8 or 16, loading ahead beyond 16x16, and catching samples from the write bus are not worth building.**
- **a and b are equal in clocks.** b forgets nothing (a's tag fits in 74 to 95 % of the reads) and needs no fallback.

## Order

1. **e**, first because it is small, self-contained and takes the add off the picture memory's read port, which makes c simpler.
2. **c**, the largest step. The block registers split in two: the block being loaded, the block being predicted.
3. **s and k**, a few lines each.
4. **r**.
5. **Edge filter, 4 a clock.**
6. **b**, once the row store is the source (K60-256).

Stop and measure after 2: the card's counters then decide whether 4 or 5 comes next. Not recommended: a, smooth 8, directional 8. Paeth 8 is
cheap and worth 1 % on the real-time clips; keep it in reserve.

## Risks

- **The clock.** b adds a selection behind the row store's outputs, which are close to the limit there (docs/no-fb0.md). c puts more words
  behind the predictor's edge reads.
- **c and state that follows the block:** the CfL limits (`max_luma_w/h`), the flags of decoded blocks, inter-intra, palette. Each must
  move with the right one of the two blocks.
- **e when the residual is late:** the prediction then waits for it, as R_RESID does today.
- **Overlap with K60-256:** so far that branch changes dec_top only. e and c change recon_top's frame memory port.

## Frames that stay over after step 6

| frame | work | + today's idle | busiest engine |
|---|---:|---:|---:|
| PierSeaSide-aom-hi-sb64 0 | 5.55 M | 10.49 M | 7.18 M |
| TimeLapse-aom-hi-sb64 0 | 5.49 M | 7.03 M | 5.99 M |
| Crosswalk-aom-hi-sb64 0 | 4.89 M | 6.76 M | 5.44 M |
| PierSeaSide-aom-hi-sb64 1 | 4.80 M | 7.30 M | 5.56 M |
| TimeLapse-svt-p8-crf35 0 | 4.04 M | 8.05 M | 9.79 M |

The idle clocks will change when reconstruction is faster; by how much the model cannot say.

## Repeat it

    python3 tools/tx_census.py blocks <clip.ivf> <prefix> --last 0
    python3 tools/key_frames.py check  <prefix> 0 --card <recon csv>
    python3 tools/key_frames.py census <prefix> 0
    python3 tools/key_frames.py price  <prefix>:0 ... --card-dir <dir> --out all.json
    python3 tools/key_frames.py table  all.json ; python3 tools/key_frames.py over all.json --card-dir <dir>

## Step t: moved

The case list of batch 34 for t is part of the one under batch 35, "t: a second residual ahead".

### The look past the queue's head: one interface for t and l

Order of batch 34 (changed 2026-12-27, see the case list of l below): l, then t. l builds the look-ahead, t uses it as it stands. Modelled on e + c (FoodMarket2 / NocturneDance):
t 0.21 / 0.18 M clocks; l without the look-ahead 0.26 / 0.17 M; t, then l with it 0.91 / 0.68 M.

`rec_fifo` offers the two oldest transform events that reconstruction has not taken, in decode order:

| signal | meaning |
|---|---|
| `n1_valid, n1_tx, n1_slot` | the oldest one; it may lie behind a block record that is taken already |
| `n1_at_head` | it is the head: `tx_take` is possible (as `ev_kind == 0` today) |
| `n2_valid, n2_tx, n2_slot` | the one after it, behind at most one more taken block record |
| in: `tx_take` | n1 leaves: in the next clock n1 is the former n2 |

Rules both users rely on:

1. A record offered stays the same, clock for clock, until `tx_take`; valid does not fall before that except on reset and tile start.
   A no-op pop of a taken block record changes `n1_at_head` only.
2. Valid means that the block's record is taken, so `bq[slot]` holds it. Whether an earlier prediction has landed
   (`blk_ready_q`) is not part of it: the user that needs it asks.
3. Neither lies behind a superblock start or in another tile. After the start is popped they are searched again.
4. What a user has begun for a block is kept as a flag of n1 or n2 (`x_ahead`, `ld_ahead` for n1, the same for n2) and moves from n2 to n1
   with `tx_take`, from n1 to t. No user keeps a queue index.
5. The search is registered, as `nb_*` is: `n2_valid` may come a clock late after a take, never wrongly. The outputs to recon_top
   come from registers; n2's record is a second read port of the event window (cost and timing to be measured with t).

| | t: residual path | l: edge loader |
|---|---|---|
| takes n1 | as today, when the path is free | in the clock after t is taken (today: 2 clocks after t's prediction starts) |
| takes n2 | n1 is in the loader, its own residual is finished or it has none | n1's edges are loaded, and the predictor is done with the edge set of the block before n1 |
| needs of n2 | coefficients, no palette, n1 no palette | intra without palette, up to 16x16, `blk_ready_q`, nothing of motion compensation on its way |
| does not need | picture samples, `blk_ready_q` | the residual |

What l adds, so that t does not build against it: with n2 in the loader two blocks can lie between the picture and the edges, t and n1.
`ld_dep` then has to hold a read back for either: rows of t not written yet, and any sample of n1. The predictor's parameters are
taken from lt today and stand until its start; with n1 loaded and waiting while n2 is loaded they need a copy for each edge set.
l's own case list (above-right, below-left, superblock and tile edges, a block that is read back, a reset with both sets half
filled) comes before its RTL.

| case of the interface | rule | check |
|---|---|---|
| `tx_take` in the clock n2 is found | n2 becomes n1 with its valid | assertion: n1 after a take is the event pushed next |
| the event window holds only one transform event | n2 not valid; found when it is pushed | random gaps in the unit bench |
| block record between, not taken yet | n2 not valid until it is taken | assertion against `taken_q`; fault: flag ignored |
| two block records between (a block without transform events) | n2 not valid until the first has left the head | unit bench; costs clocks only |
| superblock start between | n2 not valid | fault: start passed over |
| tile start, soft reset | both invalid in the next clock, all flags cleared | reset at random clocks |

### l: the edges of the block after next, case list (before its RTL)

t is the block being predicted, A the event at the head (its edges are loaded or being loaded, not taken), B the transform event after
it (`n2`). Today the loader takes the event at the head from 2 clocks after t's prediction starts. With l it takes B as soon as A's edges
are in, and t's edge set is free. Order now: l, then t, then the predictor's set-up beside the pixels before (K60-278); g, r and k are off
the list. Modelled: l -5.6 / -4.5 %, l and t -11.8 / -11.3 % of e + c (FoodMarket2 / NocturneDance).

**What both sides touch**

| store | written by | read by | today | with l |
|---|---|---|---|---|
| the predictor's two edge sets | loader | predictor (t) | t in one, A in the other | B goes into t's: only after the predictor's last read of it |
| the predictor's parameters (mode, size, angle, availability, filter type, limits) | the loader's block lt | predictor, at its start | lt stands until the start | one copy a set: A waits while lt is B |
| decoded flags (above-right, below-left) | a block's take (`fin_on`) | loader, in L_SETUP | t's are in before A is loaded | A is not taken when B is loaded: the flags move to the loader's order, set after a block's own L_SETUP |
| samples of the picture | writes of t, later of A | loader | `ld_dep` holds reads of t's unwritten rows | also every read inside A |
| read port and row store bank | CfL's luma, the add's read back, blends, the filter chain | loader | the loader waits | the same, more reads |
| block record `bq[slot]` | block take | loader, predictor | the head's slot | B's slot: its record must be taken and not yet reused |

**Rules, each with its fault and what catches it.** Suites are what is expected to catch it; each fault is planted before the step merges.

| # | rule | planted fault | caught by |
|---|---|---|---|
| 1 | A's decoded flags are set before B's are looked at | B looks without A's | dec_top_small_ip8, dec_top_large (picture) |
| 2 | flags are set in decode order, by the loader for a block it loads, at the take for any other (palette, inter), never twice | a palette block's flags left out | dec_top_small_ip8 (40 palette blocks) |
| 3 | B is not searched beyond a superblock start (the flags are cleared there) | the start is passed over | dec_top_large; assertion: B's superblock is l_sb_r, l_sb_c |
| 4 | B is not searched beyond a tile's end; tile start and frame end find the loader idle | flush leaves n2 valid | dec_host_gatecfg (several tile columns); assertion at tile_done: nothing loaded, nothing waiting |
| 5 | B's reads wait for t's rows not written yet | wait left out for t | the bench's check "read before it was written", dec_top_small_ip8 |
| 6 | B's reads wait for every sample of A until A is written | wait left out for A | the same check |
| 7 | when A starts, the wait for "A not begun" turns into A's row count in the same clock | one clock without either | the same check; assertion: a loaded block is t, A or B |
| 8 | B is loaded into t's set only after the predictor's last read of it | one clock early | ipred's check "an edge written into the set of the block being predicted" |
| 9 | the predictor starts with A's parameters although lt is B | parameters of lt | dec_top_small_ip8 (picture); assertion: the block started is t |
| 10 | A and B at most 16x16 (set 1); t of any size | B larger, into set 1 | ipred's check on set 1 |
| 11 | no look past an A that is a palette block, a block copy or motion compensated; B none of them either | A inter, waiting for its residual | dec_host_inter_wait (counts the case; its line must then count it for B too) |
| 12 | same for palette and block copy | rule left out | dec_top_small_ip8; dec_host_ibc |
| 13 | every block before B has landed: B's slot ready, nothing of motion compensation under way | slot ready left out | assertion (31fc4c4, with B's slot); no suite brings it |
| 14 | an inter-intra block's edges are asked for with nothing loaded and nothing waiting | request beside a waiting A | existing check "a block taken while the loader holds another"; dec_host_inter |
| 15 | A or B is CfL: its DC comes from the edges, the luma load has the port first | the port rule left out | existing check "read port claimed twice"; dec_top_large (dec_host_cfl_late8 / 10 load no block ahead) |
| 16 | whether a block is written on its way or read back is decided for A at A's start, with A's threshold | B's threshold | performance only: assertion that the threshold's size is t's |
| 17 | `bq[B's slot]` stands from B's load to its prediction's start | none by hand | assertion: no block take into a slot that is loaded or waiting |
| 18 | soft reset with A waiting and B half loaded | waiting flag not reset | new directed case: reset at 20 clocks spread over that state, then a clean frame; assertion: first load after a reset finds nothing waiting |

B's own CfL or palette state, lossless blocks and segments need no rule: the loader reads none of it.

To measure, not argue: how often the loader and the filter chain meet in one bank of the row store (78,411 reads on FoodMarket2 before l), and
how often each of rules 5, 6, 8 and 11 holds the loader back (a counter each, printed; a suite that is named above fails if its count is 0).

**Rule 13: two protections, and which of them holds with l.** Motion compensation of an earlier block cannot be under way when a load starts, for two
reasons, each enough by itself today:

1. the loader's own rule: `tx_drained` and the slot's `blk_ready_q` in `ld_can`;
2. the queue's order: every inter block has transform events, they wait at the head until its prediction has landed, and an intra block
   behind it becomes the head only after them.

So the loader's rule is redundant today. Measured on 31fc4c4: without `tx_drained` in the loader and at the take, and with an intra block ready
at once, dec_inter_lr and dec_host_inter pass with the same counts and the assertion is silent; with the wait of the transform events for
`blk_ready_q` gone as well it fires in dec_inter_lr (block (8,128), plane 0).

With l, B is not the head, so reason 2 does not speak of B itself. It still holds by way of A: A is loaded only as an intra block whose events before
it have left the queue, so every block before A's has landed; A's block has no motion compensation, and between A and B lies at
most B's own block record. That is an argument which leans on rules 3 and 11 (no search past a superblock start, none past an A that is
not a plain intra block); break one of them and it falls. Reason 1 does not lean on them, therefore it stays, asked for B's slot. The assertion checks
B's slot too.

**When t's edge set is free (measured on the first version of l).** The model hands the set on one clock after the predictor's last read. The
first RTL waited for `done` (two clocks after it), a register, and the take of A, which fell into the same clocks: four to five clocks a block, and
the first tile row of NocturneDance came down by 1.3 % instead of 4.5 %. Now ipred says `rd_end` ahead of time: 7 reads or fewer are left, the first
write of the next load comes 6 clocks after it at the earliest. A DC block says it after its set-up, it reads no edges in its pixels. Then: 4.6 %.
The unit bench overwrites the set at random from the first possible clock.

**Measured** (key frame of NocturneDance, 3840x2160, card's configuration, simulated): e + c 6,114,463 clocks, with l 5,821,848, -4.8 % (modelled
-4.5 %); 268,654 of 286,533 blocks loaded two ahead. Of 97 tiles of the synthetic suites none is longer than with e + c, 40 are shorter.
FoodMarket2, the same way: e + c 7,892,622 clocks, with l 7,460,676, -5.5 % (modelled -5.6 %), the picture identical, 329,834 blocks two ahead.

**Rules whose fault cannot happen, found by planting it** (the check stays, it costs nothing in the chip):

| rule | why the planted fault changes nothing |
|---|---|
| 1, B looks while flags are written | the loader's own marking (a clock a row of 4 samples) takes fewer clocks than the edges of the same block (a clock a left sample and more), so it is over before the next look; the assertion watches it |
| 3, search passes a superblock start | a start is followed by a block record, never by a transform event, so the place behind a start holds none |
| 4, the search is not cleared at a tile start | an engine starts a tile with its queue empty (events left there would be lost), so nothing is offered in that clock; asserted in rec_fifo |
| 12, block copy | a block copy starts only with reconstruction idle and no other block's transform event pending; until it has landed its slot is not ready, and then no loaded block is at the head or in work |
| 13, slot not ready | every block has a transform event, a skipped one too (nnz 0), and each take sets t_ld anew. So between a block in work that went through the loader and the block looked at lies no inter block: nothing is still to land, and what the loader reads of the record is written at its take |
| 14, head loaded beside an inter-intra prediction | the head is then an event of the inter block itself (it has one even when skipped), which the loader does not take |

These reasons were read again on the final RTL: neither the early release of an edge set (rd_end) nor a look in the clock of a take (which needs a loaded
head, ld_u != 0) touches them.

**Limits** for l and t together: +50 kNAND2 (recon_top stands at 2,209), the whole block SAME in tools/chip_check.py, and by part (worse of two
numberings, before wires): recon_top's own logic and ipred each at most 2.25 ns, a path between two parts counted for both; a part more than 0.10 ns
slower than on 34139cd is looked at even below that. On 34139cd: inside recon_top's own logic 2.023, from it into the warp set-up 2.165, ipred 2.139.
The whole block's worst path (2.300) lies in the motion compensation filter.

## Batch 35: w, n + b, f, t, T, filter-intra

Order decided on 2026-12-28 from the clocks by cause of three real key frames (ticket K60-274; the trace is on branch k60-274-trace). The two
real-time clips came first; BoxingPractice, coded for quality with small blocks and many coefficients, was added as a frame that is not like them,
and moved f before t. Modelled (the replay meets the measured clocks of the three within 0.5 %), clocks of the frame against 7ef2451:

| steps | BoxingPractice | FoodMarket2 | NocturneDance |
|---|---:|---:|---:|
| measured before, T_tile_busy | 5,765,183 | 7,460,676 | 5,821,848 |
| w | -0.2 % | -1.1 % | -1.0 % |
| w + n | -1.6 % | -7.1 % | -7.3 % |
| w + n + b | -3.3 % | -12.7 % | -12.1 % |
| w + n + b + f | -9.0 % | -19.7 % | -14.1 % |
| w + n + b + f + t | -10.0 % | -24.6 % | -19.5 % |
| and filter-intra at twice the rate (without T) | -10.8 % | -27.6 % | -21.6 % |
| bound: w + n + b + f, residuals free | -30.6 % | -35.0 % | -30.7 % |

Step T (K60-285) was put between t and filter-intra on the same day: the next block's coefficients are read as soon as the running column pass has read
its last column, through a coefficient write register of their own. Modelled there: BoxingPractice -7.0 %, NocturneDance -1.4 %, FoodMarket2 -0.2 %, about
2 kNAND2. t and T both change the residual state machine (`xs`) and `x_left`, so t is to be designed with room for T: the block whose
coefficients are read and the block that is transformed get records of their own, and the time left is counted for each of the two.

### w: the wait rule knows the time left

A block whose residual is late waits for it if it comes sooner than the add would take, and is read back otherwise. Until now "sooner" was judged by a
bound that assumed every row of the block filled: 35 clocks for an 8x8, of which the blocks read back needed 30 (median). The transform knows the rest when it starts:

| known at its start | shortens the bound by |
|---|---|
| rows without a coefficient below the last one that has any | one clock a row (of the first 32) |
| only row 0 has coefficients, DCT columns, not 64 wide | one clock a column: the column pass is the 4-clock shortcut |
| only (0, 0), DCT both ways, not lossless | everything: done within 5 clocks, so the block always waits |

`x_left` takes the correction in the clock after the transform's start. Before that the old bound stands.

| case | rule | fault, and what catches it |
|---|---|---|
| correction too large: a block waits for a residual that takes longer | `x_left` + the size's bound never below 0 when the transform ends | rows subtracted twice: "took more than its bound" |
| correction missing or too small: read back for nothing | clocks only | not subtracted: the mean excess printed by recon_top, and its limit in the assertion |
| (0, 0) alone | ended within 5 clocks | flag set for any block of one row: the same check |
| a block 64 wide that waits before its start for the store | the correction comes with the start, the time stands until then | `x_stall` as before |
| the next block's residual starts in the correction's clock | impossible: a transform takes 3 clocks or more | assertion |
| soft reset between start and correction | the flag follows `itx_start`, which reset clears; `x_left` is loaded before it is used | dec_host_bad_load |
| palette, block copy, motion compensation | they do not use the rule (`t_dir` is off) | none |

### n: the next prediction starts beside the end of this one, case list (before its RTL)

L is the clock of a block's last S_PIX. Today: L+1 drain, L+2 done and the last samples out, L+3 the next block is taken, L+4 R_SETUP, L+8 its first
pixel. With n it is taken in L-1 and its first pixel comes in L+4: nothing in the predictor changes but one early signal, its start arrives in
S_IDLE as today. From L to L+2 the old block (A) still delivers samples while `t` is already the new one (B).

**Allowed only if** A is an intra block whose residual is added on the way (or that has none), not CfL, not inter-intra, not read back; and B is an
intra block that the loader has loaded or is loading (`ld_u` not 0). Everything else is taken as today.

| register | who still needs A's value until L+2 | rule |
|---|---|---|
| `t` (position, plane, size, flips, skip), `t_dir` | the adder's input: address, residual row, enables, end of row and of block | a copy `o`, which follows `t` a clock behind and stands still while A is ending; it is B's from L+4 on, B's first samples leave in L+6 |
| `t.plane`, as the chroma lane's hold (`tx_ch`) | the chroma lane of motion compensation may not write beside A's chroma samples, the last of them in L+4 | the hold stands for `o.plane` too, to L+3 (`o_tail`). Found while writing the RTL, it was not in the first list |
| `rs` | `ip_done` and `ip_ov` count only in R_IP_W; B is in R_SETUP, R_EDGE or R_IP_W | a flag "A is ending" from the early take to A's done; that done is A's, whatever `rs` says |
| `x_done_n`, `a_buf` | A's residual is read until L+2 and counted until then | B's "my residual is there" is one more than A's; `a_buf` turns at A's end as today |
| `p_run` | the predictor's `rd_end` of a block 32 or 64 wide comes in L+2 | the set to free is the predictor's own (`pset`), not `p_run` |
| `ps[]`, the block record | nothing: the predictor has latched them at its start | B uses the other set; A's record may be reused from its last take on |
| `max_luma_w/h` | A is never CfL | written in B's R_SETUP as today |
| `x_left` | nothing | describes B's residual or is not asked |

| case | answer |
|---|---|
| third residual while A's is still read | the block after B may start dequantising at L, its transform stores 6 clocks later at the earliest: A's half is free since L+2. Assertion: exists (a transform writes the residual the prediction meets) |
| soft reset between L-1 and L+2 | the flag is cleared; `o_*` need none. dec_host_bad_load, with a reset aimed at these clocks |
| B is CfL, A its luma | A's last sample is written in L+4, B's first luma read is in L+6 or later. Assertion: read before it was written |
| A is CfL | no overlap: `cfl` still uses `t`, the luma limits and the memory port |
| palette | not B (it would write beside A's adder), and not A (it does not come through the predictor) |
| filter-intra as A | its end is known later: 3 clocks at most instead of 4 |
| inter-intra | neither: requested and ended with reconstruction idle only |
| intra block copy, motion compensation | neither: it starts with reconstruction idle, and its residual goes through R_ADD |
| B behind a superblock start | the start is the head then, so there is no transform event to take; the start waits for R_IDLE |
| last block of a tile | nothing to take; it ends as today |
| B's edges late | B waits in R_EDGE, A ends beside it by the flag |
| A read back | no overlap: R_ADD needs `t` and the port |
| two overlaps in a row | the shortest block (4x4) has 7 clocks between two takes, A's end is over 3 after the take. Assertion: never taken while the flag is set |
| B in the bookkeeping of A | the take waits for `bk_ok` as today |

### b: four left samples a read, case list (before its RTL)

The above row is loaded 4 samples a clock, the left column one. The row store keeps the four lines of a 4x4 block in four memories under one
address, and the column x - 1 is always lane 3 of its group: a column read enables all four lines and selects lane 3 of each. The predictor keeps the
left edge in four banks by index, so it takes four entries a clock as it does above.

| case | rule |
|---|---|
| the group | a transform block starts at a multiple of 4, so entries 4 i .. 4 i + 3 are the four lines of one 4x4 row |
| last line of a superblock row | the left column, to below left, lies in the superblock row being reconstructed, which the row store holds whole: the read is not marked for edge_line. (The plan of 2026-12-28 took that one sample from edge_line; the copy exists for the row above.) The samples from the row above, corner and `have_l` = 0, are read as today |
| past the last available sample (`left_lim`) | it is the last line of a 4x4 row, so whole groups lie past it: the read goes to `left_lim`'s row, its one sample goes to all four |
| nothing to the left, a row above | one sample of the row above goes to all four |
| nothing on either side | the constant goes to all four |
| samples not written yet (`ld_dep`) | the group's last line decides (`land` counts whole rows) |
| the sums for DC | the left sum takes four samples a clock, as the above one |
| the port | one read a clock as today: `ld_port` is unchanged, and so is `res_re` (K60-283) |
| the chain in the same bank | as for any read of reconstruction: it asks again (`bk_hold`) |

To be checked with the RTL: that no left read falls into another superblock row than its block (assertion), that all four samples were written in this
frame (the row store's tags, today for one line), and one fault a row of this table.

### f: four filtered samples a clock, two upsampled, case list (before its RTL)

A side of the edge lies in four banks by index, one write port each. The filter writes one sample for each it reads, so four a clock; the
upsampler writes two for each, so it takes two a clock. The clocks of today's passes follow exactly from a block's mode, size and smooth neighbours for
99 % of the blocks of the three traces that have them; the same count with four and two gives, against the frames of 7ef2451: BoxingPractice -8.6 %,
FoodMarket2 -5.7 %, NocturneDance -1.8 % (four upsampled a clock would have been -9.5, -6.9 and -2.1 %).

| case | rule |
|---|---|
| the group | the filter's step k (1, 5, 9 ..) writes side[k-1 .. k+2]: a side filtered has a multiple of 4 samples (`ef_sz` - 1; assertion), so every group is whole and a lane always writes the same bank |
| the filter reads what it has overwritten | the two samples before the group are kept (`o0`, `o1`) as they were read; the six from k on are not written yet |
| the first group | the two before it are the corner, twice. It is taken from its register (`TL_in`), which the smoothed corner overwrites; the banks are not read for it |
| past the last sample | positions are limited to the last one, as today |
| strength 0 | nothing is written, one clock, as today |
| the end of a pass | seen with its last group. The other side reads nothing this one wrote but the corner, which no filter pass writes. The upsampler reads the side the filter wrote only if both apply to it, and they never do: the filter needs 40 degrees or more where the upsampler needs less (assertion) |
| the prediction after the last group | two clocks later at the earliest (`S_UP_A`, `S_UP_L`), as the write needs |
| the upsampler's group | steps i, i+1 with i even, from the end of the side down: writes buf[2i-1 .. 2i+2], one a bank. numPx is a multiple of 4 |
| the upsampler reads what it has written | it reads buf[i-2 .. i+2] and has written from buf[2i+3] on: never. buf[1] needs no copy any more |
| buf[-2] | would meet buf[2] in its bank in the last step: written in the step before the first, in which the corner is read. Nobody reads it during the pass (positions are limited to -1) |
| the corner of the directional modes | goes to both sides through the lane that belongs to its bank |
| the next block's edges come in through the port | they go to the other set, whose banks have write ports of their own |

One planted fault a row.

**Agreed for n (2026-12-28).** Every row of the register table gets an assertion and one planted fault: the adder's copy equals `t` of the block the samples
belong to; no `done` and no sample is taken for the wrong block while the flag is set; the set freed is the predictor's own; the residual counted
is the block's own. A switch (off = today's clocks) lays a wrong picture at n's door at once. Pairs to bring about, since the real-time clips hardly
have them: a block 64 wide before a 4x4, chroma after the luma of another block, a tile start and a reset in L to L+2, 10 bits and 8 bits.
recon_top counts them ("taken beside the end of the block before"). The switch is the simulation's `+n_off`; synthesis has n always on.
Block synthesis of recon_top right after the first correct picture: it stands at 2.215 ns of 2.25.

**Two rules of n that nothing but a suite of their own reaches (`dec_host_mc_ahead`).**

- *The chroma lane waits for the ending block too* (`tx_ch` looks at `o` while it ends; fault `nch`). Its words are held while a chroma block is added.
  With a chroma block ending beside a luma block, only `o` tells. An inter block's chroma can wait there: two intra blocks stand in front of it, and
  it may be predicted while the first of them runs. In the test clips the parser is too late for that. `+mc_ahead` stops reconstruction in 512 of 1024 clocks,
  so the parser gets ahead, and holds the lane's words up to 3000 clocks for such an end.
- *The next block waits for the bookkeeping* (`bk_ok` in `tx_open`; fault `nbk`). The mode-info writer is through long before a block nears its end.
  `+mi_slow` keeps it busy 24 clocks longer.

Both switches change clocks only, and are constant 0 in synthesis. The suite fails if either rule never held anything back alone.

A third fault, `nearlyfi`, survives because it changes nothing: it drops `fe_v && fe_b` from filter-intra's `near_end`. A filter-intra block's clocks
depend on its size alone, and a replay of its counters for the 12 sizes up to 16 wide (`tb/formal/fi_near_end.py`) gives the same `near_end` with and without the term. Should
that timing change, the assertion "near_end comes more than 3 clocks before done" watches it.

**A 4x4 beside the end of a block 64 wide** needs a picture without chroma, which would stand between the two (or a 128 wide block, whose chroma is 64
wide). `dec_host_big_small` has monochrome key frames of 64x64 squares, a ramp and 4x4 cells by turns, and fails if the pair never came.

**No tile starts beside the end of a block.** A tile's first event is a superblock's, and `sb_start` waits for `R_IDLE`, which reconstruction never
is while a block ends beside the next. The engine and the tile columns (`tile_engines`, TPE = 2 too) change only when it is not busy. Two assertions
in recon_top hold both, with a planted fault each: `nsb` (a superblock may start there; dec_top_small_unroll) and `nlane` (the lane changes while
reconstruction is busy; caught by dec_top_pairs_screen, not by dec_top_pairs_tall).

**Planted faults, 2026-12-29.** n: 15 of 16 caught, the 16th (`nearlyfi`) changes nothing. b: 10 of 10 and f: 10 of 10, on 1ee7d95. The rule for a
block ending beside a superblock's start: 2 of 2. `res_re` with today's condition: caught (HELD_JUNK=1, dec_top_small_unroll).

**The residual store's read enable (K60-283, `res_re`), for the integration.** That branch reads the store only when
`p2_valid || (dir_ov && t_dir && !tx_none)`. What this batch changes about it:

| step | when `res_row` is read | condition for `res_re` |
|---|---|---|
| w | as today | unchanged |
| n | the ending block's last reads fall into L to L+2, when `t`, `t_dir` and `tx_none` are the next block's already. The next block reads nothing before L+6, so no reader is added | the adder's copy: `p2_valid || (dir_ov && o.dir && !o.none)`, with `dir_ov` true for the ending block's samples whatever `rs` says |
| b | as today: it reads the picture, not the residual | unchanged |

With `t_dir` and `tx_none` left in, n would lose the last rows of a block that has a residual before one that has none. HELD_JUNK=1 shows that.
Merged so into batch 35 (k60-274-b35m).

## Batch 36: ipred's filter-intra address, the wait rule, t, T, filter-intra

### ipred: the neighbours' address comes from a register (2026-12-29)

ipred's slowest path is filter-intra's: the patch's row and column, less one, select the samples above and to the left in the store,
then come the seven taps and the first product register. It is older than batch 35. The two subtractions are now done one clock earlier, beside
`fi_r` and `fi_c`, and kept in `fi_ru` and `fi_cl`; no clock is added. An assertion compares both with `fi_r - 1` and `fi_c - 1` at every
patch; a fault in the row and one in the column (the register one patch late) are both caught by it.

Measured, Nangate45 before wires, both numberings: ipred alone 2.055 / 2.094 ns (2.205 / 2.189 before) and 8 kNAND2 larger;
recon_top, which holds it, 2.203 / 2.229 ns (2.203 / 2.244) and the same 2116.0 kNAND2, 17 flip-flops more.

### dec_host_rb_any: a residual one clock behind the decision (2026-12-29)

With the wait rule (w) a residual ends in the clock after its block was sent to be read back only if the bound on its time was too long by the
read-back's cost (the add's clocks + 3) or more. The excess is largest for identity transforms: 8 clocks at 16x4 (cost 7) and 11 at 16x8 (cost 11);
at 4x4, 8x4 and 8x8 it is 3, 6 and 9 against 7, 7 and 11, and every other size has more room. So a luma 16x4 or 16x8 block with an identity
transform can still do it, in one clock's alignment, and no suite did: batch 35's nightly has the "+1" count at 0 everywhere. It is legal, so it is not asserted away.

`+rb_any` (simulation) sends a block that should wait to be read back all the same, in one clock of eight at random. The rule is about clocks only,
so the picture must be the same. The suite runs four streams with it and fails if the "+1" count is 0. Clean: 13 frames identical, 16 blocks at "+1".
Fault: a residual that ends in the first clock of a block that is read back is not counted; reconstruction stands still in the first frame.
The two lines about the residual's way and clock spoke of a run's last stream only (cleared by the reset); they count over resets now.

### The wait rule decides on the corrected bound (2026-12-29)

A block waits for its residual if the bound on the time left is at most the read-back's cost, the add's clocks + 3. That cost is right for every
size (measured 7, 11 and 19 clocks at 4x4, 8x8 and 16x16), so it stays. The bound was wrong twice:
* The transform reports at its start how much shorter it will be, and `x_left` is corrected a clock later. A block that chose in that clock (`x_corr`)
  saw the old bound. Nobody chooses in it now (`x_soon`, `dir_go_l`); the choice comes a clock later.
* A block with only row 0 and DCT columns takes 4 clocks for its column pass. The report left out the pass's columns, but not its levels: 2 clocks too
  long at 4x4, 5 at 8x8, 7, 8 and 10 above (`t_lv` in itx2d).

Measured: FoodMarket2 6,170,551 clocks (6,288,110 without; replay 6.16 M). recon_top 2.227 / 2.203 ns (2.203 / 2.229) at the same 2116.0 kNAND2, itx2d
2.089 ns and 453.0 kNAND2 as before. Faults, all caught in dec_host_gen_unroll: `t_lv` 4 too large and the shortening given to other column
transforms (a residual took more than its bound), the choice in the clock of the correction (its own assertion, off under `+rb_any`).
With step t the fix is worth less than 0.1 % (replay).

### t: a second residual ahead, case list

**What it does.** The residual path (`xs`) works on one block at a time and may be one block ahead of the prediction: it starts on the event at the
head and then idles until that event is taken. With t it goes on with the event after the head (`n2`, the one the edge loader uses). A head without
coefficients no longer stops it either. Nothing is transformed faster: the same work starts earlier, and fewer blocks wait or are read back.
Modelled with the replay as checked on 2026-12-29 (tools/recon_trace/rp6.py on k60-274-trace), against the frames before batch 35, from w + n + b + f
to that with t: FoodMarket2 -18.1 to -24.6 %, NocturneDance -12.9 to -19.5 %, BoxingPractice -9.0 to -10.0 %. After t the wait rule's correction
clock is worth less than 0.1 %.

t is the block being predicted, A the event at the head, B the event behind it. A block record that has been taken may lie between A and B; without that most of
the gain is lost (batch 34's model: 0.01 against 0.2 M clocks), because more than half of the coded blocks are the first of their coding block. Names: `x_u` (0 to 2) counts the untaken events the path is through
with or has begun, so the path's next candidate is A at 0 and B at 1. It takes the place of `x_ahead`.

| signal | today | with t |
|---|---|---|
| candidate | the head, if `x_ahead` is 0 | `x_u` = 0: the head; 1: `n2`, if `n2_valid`; 2: none |
| candidate without coefficients | nothing happens until it is taken | passed: `x_u` + 1, no start |
| `tx_take` | clears `x_ahead` | `x_u` - 1 if it was not 0; with a start in the same clock both count |
| `xt`, `x_qidx`, `x_seg` | from `ev_tx` and its block record | from the candidate and the candidate's block record |
| start of the transform | held only for blocks that need the whole store (`x_both`, `x_both_q`), until no finished residual is unread | the same, and every other block is held while two finished residuals are unread (`x_done_nx` = 2) |
| `x_rdy`, `x_done_n`, `a_buf` | the oldest unread residual is t's | unchanged: residuals finish in the order in which they are added |
| `x_left` | the time left of the block in `xt` | unchanged. It is asked only by a block whose residual is not finished. All before it in the path are, so the block in `xt` is that one |

**What must not happen**

| case | rule | check, and the fault that must be caught |
|---|---|---|
| B's transform writes the half t's residual is still read from | start held while `x_done_nx` = 2, and for a block that is read back until `R_ADD_LAST3`: its count drops in `R_ADD_LAST`, two clocks before `a_buf` turns | the existing assertions "a transform writes the residual the add reads / the prediction meets". They look only at R_ADD and `dir_ov`: extended to the last run's clock. Faults: hold left out; hold on the count alone, with dec_host_cfl_late |
| `vflat` (every row is row 0) of a half is cleared at a start while the half is read | the same hold. The flag goes a clock after the start | the assertion of the row above: it holds from the clock of the start to the last read. Fault: the same |
| B needs the whole store, or stands behind a block that does | held until `x_done_nx` = 0, as today | existing assertion. Fault: the new hold used for these too |
| A is a palette block with coefficients | its residual waits for the colour map after its take (`x_owed`). The path may not pass it: coefficients leave the store in the order of the events | B is no candidate. Assertion: coefficients are popped for events in order (the tag of the start against a list of the events). Fault: palette not looked at |
| B is a palette block | no candidate: its residual stays owed until its colour map is read, as today | the same assertion and stream |
| t is a palette block and owes its residual | nobody starts (`!x_owed`), as today | the same assertion |
| A is taken in the clock B starts | B is the head from the next clock on; `x_u` stays 1 | assertion: what the path holds is the event `x_u` says. Fault: take ignored in that clock |
| a second start for one event, or an event passed over | `x_u` is the only record of it | assertion: every coded block has exactly one start before its residual is read. Fault: uncoded head not counted |
| a block is taken whose residual has not started | A is begun or passed before B, so only a palette block can be | the existing assertion, unchanged |
| `n2` is not valid for a clock after a pop | the path waits a clock | clocks only |
| B's block record | `n2` is offered behind a block record only when that has been taken, so `bq` holds it | assertion: the record used at the start equals the one at the block's take. Fault: the head's slot used for B; needs a stream with a quantiser that changes from block to block |
| B is an inter block or a block copy | allowed: the path reads nothing of the picture | suites with inter blocks behind intra blocks (dec_host_inter_wait, dec_host_mc_ahead) |
| A is an inter block or a block copy | allowed too: batch 34's list asked for A in the edge loader, but nothing in the path needs that | the same suites, and a key frame with block copies |
| lossless | the 4x4 Walsh-Hadamard goes the same way, the flag is in the record | lossless stream |
| 64 wide blocks: B wants the whole store while A's residual is finished and unread | A is read without B, so there is no circle | a stream with 64x64 beside coded 4x4 blocks |
| a superblock, a tile or another engine between A and B | `n2` is not valid across a superblock's start; the engine changes only when reconstruction is not busy, and `busy` holds while a residual is unread | existing assertions of tile_engines. Fault `nlane` again |
| soft reset with two residuals ahead | `x_u`, `x_done_n` and `xs` are cleared | dec_host_bad_load, with resets aimed at `x_u` = 2 and counted |
| nobody can go on | B held needs t's or A's residual read. Those are finished and wait for no one behind them | the host's time limit in all suites; `+te_slow` and `+mc_ahead` runs |

**Seen in the suites or it does not count.** recon_top counts: starts on B, uncoded heads passed, starts held for the store, takes in a start's clock,
resets with two ahead. A nightly line fails if one of them is 0. `+t_off` (simulation) gives today's clocks and tells whose a wrong picture is.

**Room for T (K60-285).** T reads B's coefficients while A is still in its column pass. It needs a record for the block whose coefficients are read (`xr`)
and one for the block that is transformed (`xt`), and the time left for each. In t `xr` and `xt` are two names of one register. The signals are divided now:

| belongs to the block that is read, `xr` | belongs to the block that is transformed, `xt` |
|---|---|
| `x_qidx`, `x_seg`, `dq_n`, `x_first`, `x_pos0`, the dequantiser's stages, `x_u` | the start's size, type and lossless flag, `x_buf`, `x_both_q`, `x_corr`, `x_less`, `x_dc`, `x_done_n` |

`x_left` counts for the block a prediction may ask about; T gives B a count of its own. The rule "a residual never starts in the clock of a
correction" holds in t (a transform takes 3 clocks or more) and does not in T.

**Limits.** Every part at most 2.25 ns in both numberings. Expected cost is small: a second read of a block record's quantiser fields and a second
input on `xt`. No memory.

**Built (2026-12-29).** Forecast with the corrected replay (step f halves the edge filter's phase, it was modelled as a third): FoodMarket2 -22.2 %,
NocturneDance -18.2 %, BoxingPractice -8.9 %, against -15.6, -11.5 and -7.7 % without t; these replace the figures above.
recon_top 2.203 / 2.217 ns (2.203 / 2.239 without) and 2110.0 kNAND2 (2115.0), Nangate45 before wires.

| fault | caught by | in |
|---|---|---|
| no hold | a prediction meets another block's residual | dec_host_gen_unroll |
| hold on the count alone | a transform writes the residual the add reads | dec_host_rb_any |
| the new hold for 64 wide blocks too | a transform writes the residual the prediction meets | dec_host_gen_unroll |
| palette block passed | the residual path passed a palette block with coefficients | dec_host_gen_unroll (dec_host_palslots does not see it) |
| take ignored in a start's clock | the path's list against `x_u` | dec_host_gen_unroll |
| uncoded block not counted | the same | dec_host_gen_unroll |
| the head's quantiser for the block behind it | a residual was started with another block's quantiser | dec_top_small_unroll (the only one so far) |
| residual owed though it was started | a residual owed by a block that is not a palette block | dec_host_palslots |

dec_host_rb_any fails if no start beside a take or no hold after an add was seen, dec_host_bad_load if no reset fell with two residuals ahead.

**A start behind an add (2026-12-29, batch 36's nightly).** Five suites stopped on "a transform writes the residual the add reads" (dec_top_pairs_inter,
dec_host_rcache_ibc, dec_host_rcache_bad, dec_host_ibc, argon_features), each time a transform of the whole store. The check was too strict, the residual was not overwritten. R_ADD_LAST2 is the clock the add reads its last run
in (`p2_valid`). The count of unread residuals drops in R_ADD_LAST, so a transform of the whole store that waited for it starts in R_ADD_LAST2. In that
clock it changes nothing in the store: itx2d clears the half's `vflat` at its end, and the first column is written many clocks later. It was so before
t; t's check had been widened to R_ADD_LAST2 for the two halves' rule, which holds a clock longer. Now it looks at the read itself (`p2_valid`)
and lets a transform of the whole store, or one behind such a block, start in the clock of the last one; for the halves it is as strict as before
(fault tcount). New in the check: `x_wh`, the residual being read has the whole store, so that a small transform started too early behind it is seen
(fault xafter; `x_both_q` is the new transform's by then).

Who reads a residual, and what holds the next writer:

| reader | when it reads | next writer in the same half | next writer of the whole store |
|---|---|---|---|
| add behind motion compensation, block copy or a palette block (from R_SETUP) | R_ADD to R_ADD_LAST2 | held until R_ADD_LAST3 (`x_done_n` = 2, `x_h2`) | held until the count is 0: starts in R_ADD_LAST2 at the earliest |
| add of an intra block that is read back, CfL too | the same | the same | the same |
| inter-intra | its intra part has no residual (`ii_run`, never `t_dir`); the block's residual is added by the first row's add | the same | the same |
| intra block added on the way | `dir_ov`, the last one in `ip_done` or `cl_done` (`dir_last`) | starts in the clock after | starts in the clock after, if nothing else is unread |
| intra block that ends beside the next one's start (`o_end`) | `dir_ov` with `rs` already the next block's | the same (`dir_last` follows `o_res`) | the count is 0 only when both are read |
| palette block that owes its residual | after its own transform | none can start: the path does not pass it | the same |
| behind a block with the whole store (`x_both_q`) | either of the above | the next start waits for count 0, whatever its size | the same |

Suite: `dec_top_pair_wide64`, one pairing of dec_top_pairs_inter; it fails if no transform of the whole store started as an add read its last run.
None of the suites run for t before had such a start: the check would have stopped them.
Planted faults, all stopped by the check: a start while the add reads (xwide), one clock early (xwide1), no rule for the whole store (tboth) in
dec_top_pair_wide64; a small transform behind the whole store does not wait (xafter) in dec_host_big_small; the halves' rule (tcount, xhalf, xhalf1) in
dec_host_rb_any.

### fi: filter-intra faster, case list (2026-12-29, no RTL)

**Twice the rate is not possible, and what is possible is under 1 %.** The replay had assumed that filter-intra's clocks halve (-1.8 / -1.6 / -0.9 %). They cannot: the predictor hands
over, and reconstruction writes, one row of at most 16 samples a clock, so a block up to 16 wide takes at least a clock a row whatever the filter does.

Clocks in `S_FI` for one block, computed from the order of the patches. The column "today" is the measured count for the common sizes of three traced frames (`fi1.py`; often one less, where the next
block is taken beside the end):

| block | today | 2 patches a clock | rows leave a clock earlier | both, and a patch used in the next clock | bound: a row a clock |
|---|---:|---:|---:|---:|---:|
| 4x4 | 6 | 6 | 5 | 5 | 5 |
| 8x8 | 13 | 12 | 12 | 10 | 9 |
| 16x8 | 21 | 18 | 20 | 14 | 9 |
| 16x16 | 37 | 26 | 36 | 22 | 17 |
| 32x32 | 140 | 87 | 139 | 84 | 65 |

Every filter-intra block of the two rt frames is 8x8 (47,794 and 29,226). The whole frame, replay with the engines, against step t:

| | FoodMarket2-rt | NocturneDance-rt | FoodMarket2-hi-sb64 |
|---|---:|---:|---:|
| 2 patches a clock | -0.40 % | -0.33 % | -0.60 % |
| rows leave a clock earlier | -0.40 % | -0.33 % | -0.07 % |
| a patch used in the next clock, 2 a clock, rows earlier | -1.05 % | -0.93 % | -0.77 % |
| bound | -1.33 % | -1.18 % | -0.94 % |
| one more clock between a patch and its user | +1.95 % | +1.48 % | +0.35 % |

- **2 patches a clock** is a second set of 56 products and 8 sums, and a second set of reads of the store. Estimated above 20 kNAND2 (not synthesised), over the limit of 10.
- **A patch used in the next clock** puts products, sum, clip and the way back into one clock. Not with 2.25 ns.
- **A plain register in the slow path** (patch row, store, tap multiplexer, products: 2.086 to 2.275 ns) is the last line of the table: not for free.

**What is left, if the path has to be cut:** registers at the operands, not behind them. The next patch is known a clock ahead (`fi_nr`, `fi_nc`), so its seven samples are read a clock early into 70 flip-flops,
and a sample the sum stage is just making is taken from `fi_next`. The order and the clocks stay. The sum stage gets one more multiplexer behind it; whether it has room is to be synthesised first.
With it, rows could leave a clock earlier by the same way round (a multiplexer on 40 to 80 bits of the output register). Cases:

| case | what must hold | fault to plant |
|---|---|---|
| neighbour stored earlier | from the store | read a clock too early without the way round |
| neighbour in the sum stage (left, above or above-left; a diagonal's start) | from `fi_next`, the right one of three | way round off; left and above swapped |
| `fi_hold` | the operands wait with the patch | operands move on in the hold |
| first row or column | from the edges; their read select moves a clock earlier too (`rsel`) | edge read with the old patch's index |
| the first patch after `S_SETUP` | operands loaded in `S_SETUP`; the edge set and `l_roff` are the new block's | the set of the block before |
| 32 wide | two words a bank | column bit 2 left out |
| `rd_end` | the edges are read a clock earlier, so today's time stays safe | none |
| rows earlier: last pair, `en_near`, `done` | step n's end and the residual's meeting a clock earlier, `be_fi` with it | `done` late; `near_end` from the old count |
