# The tile engine's idle clocks (K60-41)

Why: MINECRAFT screen content sets the chip's required clock (4.64 M clocks a frame on the card), and there the frame
takes as long as its tile engine. On frame 5 the whole decoder counted 4,048,789 clocks and the engine alone needs
3.94 M (17b163d; K60-198). This is what the engine spends without a symbol to decode, and what was taken out.

Base: 336c6c0 (e33f6ac with k60-179-int). **Own clocks** as in docs/entropy-floor.md: without waiting for
reconstruction, the tile's start and its end. `tile_syntax` alone, FBX 12, FBY 12, every record compared with the model:

| frame | own clocks before | after | |
|---|---:|---:|---:|
| MINECRAFT-aom-screen-noibc 0 (intra) | 4,533,777 | 4,418,549 | -2.5 % |
| 3 | 4,515,928 | 3,867,927 | -14.3 % |
| 26 (30 % palette indices) | 6,152,914 | 5,684,533 | -7.6 % |
| 27 | 6,375,993 | 5,419,315 | -15.0 % |
| 36 | 6,249,572 | 5,235,880 | -16.2 % |
| 52 | 5,955,031 | 5,088,466 | -14.6 % |
| NocturneDance-aom-ra-1t 5 | 2,906,417 | 2,515,168 | -13.5 % |
| EuroTruckSimulator2-aom-screen-noibc 3 | 4,242,270 | 3,657,946 | -13.8 % |
| GlassHalf-aom-screen-noibc 4 | 401,863 | 362,505 | -9.8 % |
| Life-aom-ra-1t 2 | 1,582,156 | 1,406,995 | -11.1 % |

The whole decoder in the card's configuration (`bin/whatif_frame.sh --card k198_mine 5 ... --image u200-b2690-17b163d`,
base 5b45ff1 against 2e7fcef, which has the clock changes; the path cuts after it leave the table above unchanged but
for frames with a global warp): **MINECRAFT frame 5, 4,083,234 -> 3,260,866 frame clocks, -20.1 %**,
and **frame 36, 6,442,510 -> 5,277,241, -18.1 %**. Two frames, not the clip.

## Where the clocks were

Thousands of clocks by state of the block FSM, share of the engine's clocks before, and after:

| | 3 | 26 | 27 | 36 | 52 |
|---|---|---|---|---|---|
| coefficients (S_TX_B_W) | 778 15.7 % -> 778 | 1424 19.5 % -> 1424 | 1278 18.1 % -> 1278 | 1497 22.1 % -> 1497 | 1381 20.9 % -> 1381 |
| all_zero, its context, tx type | 256 5.2 % -> 180 | 387 5.3 % -> 272 | 372 5.3 % -> 262 | 432 6.4 % -> 305 | 387 5.9 % -> 273 |
| residual loop | 442 8.9 % -> 146 | 475 6.5 % -> 159 | 630 8.9 % -> 214 | 646 9.5 % -> 216 | 586 8.9 % -> 200 |
| palette indices | 655 13.2 % -> 655 | 2190 30.0 % -> 2190 | 1056 14.9 % -> 1056 | 648 9.6 % -> 648 | 958 14.5 % -> 958 |
| palette colours | 75 1.5 % -> 75 | 285 3.9 % -> 285 | 128 1.8 % -> 128 | 86 1.3 % -> 86 | 110 1.7 % -> 110 |
| MV stack | 711 14.3 % -> 389 | 354 4.9 % -> 186 | 1003 14.2 % -> 520 | 1067 15.8 % -> 562 | 900 13.6 % -> 475 |
| mode symbols and MVs | 1196 24.1 % -> 1177 | 816 11.2 % -> 820 | 1385 19.6 % -> 1342 | 1326 19.6 % -> 1275 | 1175 17.8 % -> 1136 |
| block start and end | 263 5.3 % -> 181 | 204 2.8 % -> 148 | 360 5.1 % -> 248 | 372 5.5 % -> 258 | 323 4.9 % -> 225 |
| partition | 300 6.0 % -> 303 | 244 3.3 % -> 247 | 405 5.7 % -> 407 | 416 6.2 % -> 420 | 364 5.5 % -> 367 |
| palette block held (the bench) | 285 5.7 % | 927 12.7 % | 453 6.4 % | 277 4.1 % | 412 6.3 % |

Bounds taken from the states before anything was built, over 63 tile rows of the clip: residual loop 5.7 % with 1.6 %
for the handshakes to `coef_rd` and `blk_ctx`; the MV stack wait 17.8 % as a whole, of which only part can go; the
block's one-clock states 3.3 %; the palette's diagonal ends 2.2 % (6.2 % on frame 26), not built.

## What was built

1. **The residual loop** (`blk_syntax`, `blk_ctx`, `coef_rd`). A transform record is posted: it is loaded when the block
   before it has been taken and the loop goes on in that clock. `S_END` waits for the last record, so the order of events
   is unchanged. Contexts are asked for in `S_RES_TX`; `all_zero` is used in the clock of its symbol. A skipped block
   takes a clock a transform block. `S_TX_UPD`, `S_RES_NEXT` and `S_RES_PLANE_END` are gone.
2. **find_mv_stack** (`mv_stack`). The mode contexts depend on the scans only, so `ctx_ok` comes two clocks after the last
   scanned entry and the first mode symbols decode while the stack is sorted, extended and clamped. What reads the stack
   waits for `done` (`S_DRL_IT`, `S_AMV`). The sort exchanges every other pair of both parts in a clock. The first read
   goes out with `start`, the global motion vectors are formed beside the scans; only a `GmType` above TRANSLATION waits.
   Unit bench (60 seeds, 1,686 calls): 37.6 -> 28.0 clocks a call.
3. **Between blocks**: `S_END_W`, `S_DONE`, `S_RBC0`, `S_VTX_INIT` are gone, `S_ISEG` without segmentation, and a leaf of
   the transform-size walk is listed in the clock that finds it.
4. **Paths**, so that no module is slower: global motion in four stages; a neighbour's vectors through `lower_prec` on the
   way into their register; `blk_ctx` places an aligned block by a mask and replaces the trees of maxima by ORs;
   the CDF row from the memory goes into msac through one multiplexer (`req_raw`).

No register here outlives a block, so nothing is doubled for a second tile (TPE = 2; `tile_pair`, `tile_pair_scrub`).

## Gates and clock

Nangate45, block level, `bin/chip_synth.sh` / `tools/chip_check.py` against 336c6c0:

| module | ns | MHz | NAND2-eq k |
|---|---|---|---|
| tile_syntax | 2.081 -> 1.973 | 481 -> 507 | 489 -> 459 |
| blk_syntax | 2.001 -> 1.915 | 500 -> 522 | 168 -> 165 |
| blk_ctx | 1.408 -> 1.108 | 710 -> 903 | 109 -> 81 |
| mv_stack | 2.085 -> 1.575 | 480 -> 635 | 57 -> 55 |
| coef_rd | 1.783 -> 1.631 | 561 -> 613 | 111 -> 111 |
| sym_path | 2.024 -> 1.940 | 494 -> 515 | 37 -> 37 |
| sym_seq | 0.570 -> 0.399 | 1754 -> 2506 | 3 -> 3 |
| cdf_store | 0.492 -> 0.502 | 2033 -> 1992 | 4 -> 4 |

`cdf_store` alone is 10 ps slower: it has the two parts of its answer as outputs now, which is what shortens `sym_path`.

The base's longest path ran from the CDF memory through msac's compare to `c_sym`. Four commits that did not touch it read
2.031, 2.074, 2.098 and 2.141 ns: differences of that size are the mapper's. With it cut, the path from the block's position
through the availability and a context into the CDF address came up (2.173), and `blk_ctx` now registers the availability.

## Wrong on purpose

Thirteen wrong variants (`~/logs/k41/mut.py`, results `~/logs/k41/mut/done.txt`). Eleven fail: the stack read before it is
done (four ways), the block's end without
waiting for its record, a record overwritten, a context request lost beside a level write, a global vector read too
early, an unstable sort, segmentation skipped, the walk ending after its first max-tx unit. The last passed every suite
at first: no stream there had an inter block over 64 samples with a residual. `inter_mask2_8bit` has 11 and is now in
`tile_syntax_inter`. The two that pass change nothing: the sort across the nearest entries' end (they are 640 heavier)
and `leaf_mode` not cleared (S_RES_PLANE sets it).

The suites hold the clocks too: `TS_CLK_MAX` in tools/nightly.sh, 29 clocks a call in tb/test_mv_stack.py. The base's
figures are over both.

## Not built

- Palette diagonal ends (`pal_syntax` T_DIAG, T_PIX): 2.2 % over the clip, 6.2 % on frame 26.
- The wait for the MV stack that is left, 18 clocks a call: the scans themselves, one entry a clock.
- The warp scan pipelined, for frames that need it (docs/block-syntax-clocks.md).
