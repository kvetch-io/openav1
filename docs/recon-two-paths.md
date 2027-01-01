# Reconstruction: prediction and residual side by side (K60-206)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

> The clock needs in this note (MHz at k pictures of head start) predate the corrected rule of 2026-12-28 (K60-286) and are too low; clocks a frame are not affected.

Status 2026-12-18: built and on main as a9ccca1 (the same-block part: sections "The change" items 2 to 4, with the
residual FSM started at R_SETUP; an inter block's residual under its prediction wait is not built, K60-94). Measured:
FoodMarket2-aom-hi-sb64 frame 0 in simulation 14,381,375 -> 9,897,445 block-FSM clocks (0.688), pictures identical;
on the card (image u200-bfa90-a9ccca1) the six 4K clips and 197 of 197 accepted AV1-17 streams identical to dav1d,
the test set's worst need at k = 4 331 -> 294 MHz, the two YouTube clips 184 -> 175 and 197 -> 181. On the chip
recon_top needs 2.585 ns before and after, 20 more flip-flops. The sections below are the note as written before
the build.

## Why

The AOM test set (AV1-17) encoded with libaom at about 40 Mbit/s needs 331 MHz with four pictures of head start
(FoodMarket2, 130 frames, image `u200-bec90-baeee60`); the whole decoder reaches 370 MHz before layout. On the
measured counters of 48 streams, removing the prediction wait entirely leaves the worst need at 309 MHz; halving the
reconstruction stage's work leaves 265; both halved 181 (atium `~/ctc/grid-130.txt`).

The heaviest frame, FoodMarket2-aom-hi-sb64 frame 0 (a key frame, 14,680,440 clocks on the card, 105,336 transform
blocks, 12,441,600 samples), simulated with the card's configuration, has every work state of the block FSM equal
to the card's counter (`logs/whatif-ctc-key0.log`). The tile engines are done at 6,432,278 clocks; the rest is the
reconstruction stage working through the stores.

| path | states | clocks | share of the frame |
|---|---|---:|---:|
| prediction | R_EDGE, R_IP_W, R_CFL_L, R_CFL_W | 7,114,096 | 48.5 % |
| residual | R_RESID, R_DQ.., R_ITX_START, R_ITX_W | 5,166,125 | 35.2 % |
| add | R_ADD.. | 1,376,248 | 9.4 % |

## What is serial today

`rtl/recon_top.sv`, one FSM `rs` per transform block: R_SETUP, then R_EDGE -> R_IP_W (-> R_CFL_L -> R_CFL_W) for an
intra block or R_PAL for a palette block, then R_RESID -> R_DQ -> R_DQ_LAST -> R_DQ_LAST2 -> R_ITX_START -> R_ITX_W,
then R_ADD.., R_FIN, R_MIW. An inter or block-copy block goes from R_SETUP to R_RESID, and is only taken
(`tx_take`) once its prediction is in the picture (`!mc_v_active && out_drained && !lb_v_active`), so its
dequantisation and transform start after the prediction wait, not during it.

Nothing in the residual path reads the picture or the prediction: the dequantiser pops the block's non-zero
coefficients from the store (`cq_pop`, in block order), writes them into the transform's own array
(`itx_we / itx_addr / itx_data`), and `itx2d` runs on that array. The two paths meet in R_ADD, which reads the
prediction from the frame memory a run of 16 at a time and writes the sum back.

## The change

A second, small FSM for the residual path of the transform block at the head of the event queue:

1. It starts when the block's event is known (R_SETUP for an intra block; for an inter block as soon as the event
   is at the head, before `tx_take`), clears the array, pops and dequantises, starts `itx2d`, and holds "residual
   ready" until the add has read it.
2. The block FSM keeps R_SETUP, the prediction states, R_ADD, R_FIN, R_MIW. After the prediction it waits for
   "residual ready" in place of R_RESID .. R_ITX_W.
3. What the two FSMs share today and must stop sharing: the position registers `ci / cj`, `p_valid / pci / pcj / pq`
   (the dequantiser's write position and the add's read position), `dq_n`, `sd_valid`. The residual FSM gets its
   own. The frame memory ports, the edge store, the predictor and CfL are not touched by the residual path.
4. The counters keep their indices; the residual FSM's states are counted apart so that a frame's clocks still
   partition (`tools/host/perf_budget.py`).

A later step, not this one: let the residual path run ahead by more than one block (a second transform array, or a
small store of finished residuals). The bound for that is the smaller of the two paths' sums.
(Built since: K60-212 starts it on the next event, K60-218 keeps two residuals; last section.)

## What it is worth, measured

Per block, the saving is the smaller of the block's two paths (atium `~/ctc/overlap.py`: the block census of
`tools/tx_census.py blocks` with the cost rules of `tools/recon_whatif.py`, base `ip/built_edge.json` +
`itx/f1_rtl_itx2d_unroll.json`, which equal the card on every state but R_DQ and R_ITX_W; R_DQ scaled to the card):

| frame | card clocks | per-block min, summed | share | min of the sums (run-ahead bound) |
|---|---:|---:|---:|---:|
| FoodMarket2-aom-hi-sb64 0 (key) | 14,680,440 | 4,685,383 | 31.9 % | 35.6 % |
| FoodMarket2-aom-hi-sb64 1 (inter type, mostly intra blocks) | 13,297,787 | 3,841,738 | 28.9 % | 30.7 % |

Not measured: the inter blocks' residual hidden under the prediction wait (item 1, second half). The counters say
the wait is there (39 to 64 % of the clocks of the heaviest streams over 130 frames) but not block by block.

## Not known

- The gates: a second set of position registers and a small FSM; `itx2d` and the dequantiser are not duplicated.
  To be read from a chip synthesis of `recon_top` before the merge, as for every changed module.
- Whether the transform's output can be held while the prediction finishes without a change to `itx2d` (it answers
  the add's row reads a cycle later today; it keeps its array until `coef_clr`).
- The order of pops when a block has no coefficients, and inter-intra blocks (`ii_run`), which use the prediction
  states without a transform event.
- The effect on the YouTube clips (reconstruction work is 48 % / 63 % of their clocks on this image).

## Proof plan

Unit: `tb/runner.py dec_top` generated frames and the 4K window frames, pictures bit-exact, the state counters
against the model with a new rule. Whole frame: `bin/whatif_frame.sh --card FoodMarket2-aom-hi-sb64 0` before and
after. Then nightly, gate rung, an image, and the 48 + 149 test-set streams on the card again.

## The second residual (K60-218)

Status 2026-12-24: built on branch `k60-218-buf` (ffe7191, 89cb807) from 17b163d; not merged, not on a card.

### What R_RESID is

R_RESID is the block FSM waiting for its block's residual, and it counts one clock for every transform block even when
nothing is waited for. Card counters, whole clips, image `u200-b2690-17b163d` (atium `~/ctc/perf-b2690-60`, `-130`):

| set | R_RESID | one clock a block | the wait beyond it |
|---|---:|---:|---:|
| 60 frames, 149 streams | 7.50 % | 1.21 % | 6.29 % |
| 130 frames, 48 streams | 7.24 % | 1.48 % | 5.75 % |
| frames over 4 M clocks that are at least 70 % work, 60-frame set (201) | | | 5.51 % |
| the same, 130-frame set (275) | | | 7.92 % |

Per stream the wait beyond one clock is 0 to 29 %. The largest are light real-time streams (CosmosTreeTrunk-aom-rt-ld
29.4, Life-aom-rt-ld 26.1); of the heavy ones PierSeaSide-aom-hi has 15.4 (130 frames), NocturneDance-aom-hi 10.4,
TimeLapse-aom-hi 10.0, FoodMarket2-aom-hi 6.5. Heaviest single frames: PierSeaSide-aom-hi 0 (17.6 M clocks) 11.0 %,
TimeLapse-aom-hi 0 (12.3 M) 12.3 %, FoodMarket2-aom-hi 0 (9.3 M) 5.8 %.

What the wait is made of, from a trace of every block's events on whole simulated frames of the unchanged design, played
again with rules changed. This is a model: every clock saved is taken as saved for the frame, and it reproduces the
traced wait of the unchanged design to 0.3 % or better.

| simulated frame, unchanged | wait | shorter path alone (7 clocks) | second residual alone | both | both, and starting on the event behind the head |
|---|---:|---:|---:|---:|---:|
| FoodMarket2-aom-hi-sb64 0 (key) | 629,743 | -158,690 | -418,242 | -472,042 | -519,805 |
| TimeLapse-aom-hi-sb64 1 | 1,068,956 | -206,541 | -297,090 | -455,809 | -549,458 |
| MINECRAFT-aom-screen-noibc 1 | 331,830 | -61,659 | -5,216 | -64,451 | -141,379 |
| Sniper-aom-ra-1t 1 | 160,510 | -29,920 | -14,496 | -43,200 | -122,988 |

- **Intra blocks at a high rate** wait because the transform's array is held until the add has read it: a second
  residual removes most of it. The transform is then as fast as prediction plus add.
- **Inter blocks** have their prediction already, so prediction and add leave nothing to work under: 16x16 takes 76 clocks
  from event to residual and 16 to add. A second residual hides at most the add; the rest is the path's own length.
- **Screen content and light frames** wait on blocks that come one at a time. A second residual gives nothing there; the
  length of the path is what counts, and in these frames a clock saved mostly turns into waiting for the parser.

### What was built

1. **A shorter path** (ffe7191), no storage: a transform is 6 clocks shorter from start to done (3 for a block of one
   coefficient; `ITX_UNROLL = 1` only), 2 clocks less between the event and the start, and a block whose residual is there
   goes from its prediction to R_ADD without a clock in R_RESID. Cost rule `itx/f2_rtl_itx2d_short.json`.
2. **A residual store of its own** (89cb807): 16 banks of 64 words of 68 bits, two halves used by turns. The column pass
   writes it; the transpose memory keeps coefficients and row results only and loses the bits it no longer needs (32 x 32
   words, 68 -> 38 bits). The next block's residual starts as soon as the transform is done with the one before. A block 64
   wide with more than its first coefficient needs both halves: it, and the block after it, are dequantised but not
   transformed until the residuals ahead have been read. In the model, that exception costs under 0.04 % of a frame.

Duplicating the transpose memory (two halves of the old array) was written first and dropped: its halves are under
1,024 bits a bank, flip-flops rather than macros in our flow, and it is twice the bits of the store above. A second
dequantised block (coefficients rather than residuals) models slightly better, -452,736 / -455,752 on the first two frames,
but needs the coefficient array twice with its valid map; it was not built.

### Clocks, before and after

Whole simulated frames, one each, the image's configuration (`bin/whatif_frame.sh --card`), pictures identical in every
run. "Frame clocks" is the sum of the block FSM's states:

| frame | card, unchanged | simulated, unchanged | step 1 | steps 1 + 2 | change | R_RESID before / after |
|---|---:|---:|---:|---:|---:|---:|
| FoodMarket2-aom-hi-sb64 0 (key, 4K) | 9,310,574 | 8,545,666 | 8,309,162 | 7,982,687 | -6.59 % | 640,129 / 74,014 |
| TimeLapse-aom-hi-sb64 1 (inter, 4K) | 5,859,417 | 5,696,441 | not run | 5,209,167 | -8.55 % | 1,075,940 / 548,451 |
| MINECRAFT-aom-screen-noibc 1 (1080p) | 5,318,888 | 5,268,476 | not run | 5,268,154 | -0.01 % | 349,657 / 269,844 |
| Sniper-aom-ra-1t 1 (light inter) | 1,483,608 | 1,438,125 | not run | 1,424,125 | -0.97 % | 170,248 / 120,744 |

The unchanged design against the card: every working state of the block FSM equal, R_RESID 0.956 to 0.995 of the card's.
The frames differ in total (0.918, 0.972, 0.991, 0.969) because the card spends more in R_IDLE, most on FoodMarket2 0
(865,707 against 116,661), which this change does not touch; against the card's clocks its saving is 6.0 %, not 6.6 %.
MINECRAFT 1 loses a quarter of its R_RESID and gains nothing: the reconstruction waits for the parser there.

### Price

Nangate45, block synthesis, 1 ns target:

| block | needed ns | kNAND2-eq | flip-flops | SRAM bits |
|---|---|---|---|---|
| itx2d as the decoder builds it (TW 22, unrolled), 17b163d | 1.984 | 514 | 16,766 | 70,656 |
| the same, step 1 | 1.991 | 505 | 16,772 | 70,656 |
| the same, steps 1 + 2 | 1.994 | 509 | 16,756 | 109,568 |
| itx2d, default parameters (level engine), before / after | 2.579 / 2.574 | 618.0 / 615.0 | 7,830 / 7,814 | |
| recon_top, default parameters, before / after | 2.552 / 2.540 | 2,778.0 / 2,775.0 | 91,858 / 91,849 | 2,161,152 / 2,200,064 |

So the price is 38,912 bits of SRAM, in macros (16 of 64 x 68, 32 of 32 x 38), and no gates. The default parameters'
2.54 ns is the level engine, which the product does not build; outside it recon_top's worst path is warp_setup's, 2.470 ns
before and after, and the worst of its own registers 2.465 -> 2.435.

### Proof

On 89cb807: itx2d benches (level and unrolled engine, 20 and 22 bits), with each residual read while the next block is loaded
and transformed; `dec_top_small`, `_small_unroll`, `_large`, `_edge`, `dec_host_palslots`, `_gen_unroll`, `_inter_unroll`,
`_bd10`, `_bd10_unroll`, `_inter_bd10_pk10_rch2_unroll`, `_inter_argon_unroll`, `_cardload`, `_gatecfg`, `dec_inter_argon`,
`argon_features`: all PASS. Beside the suites, with the unrolled engine: `natural_lossless_8bit.ivf`, the `dec_top_large`
seeds and the `dec_top_edge` seeds: PASS. New assertions in `recon_top` hold the add to its own block's finished residual.
Logs: atium `~/k218/b/logs/nightly-k218-b-s1*`, `nightly-k218-c1*`, `x-*.log`.

### Not known, not done

- `recon_top` was not synthesised with `ITX_UNROLL = 1`; the parts were read apart (table above).
- No whole clip has run: the four frames are single frames, and no gate-level replay or image was made. The model gives no
  whole-clip figure; the ceiling is the first table.
- Not built: starting the residual of the event behind the head of the queue while the head waits for its prediction. The model's last
  column: another 0.6 % of FoodMarket2 0, 1.6 % of TimeLapse 1, up to 5.6 % of light frames. It needs a second read
  position in the event queue (`rec_fifo`).
- What is left on inter frames is the path itself: about 76 clocks for a 16x16.
