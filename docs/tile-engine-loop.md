# The tile engine's idle clocks (K60-41, K60-231)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

> The clock needs in this note (MHz at k pictures of head start) predate the corrected rule of 2026-12-28 (K60-286) and are too low; clocks a frame are not affected.

Two rounds. K60-41 is the first part; the second round, on the same clip, is under "Round two" at the end.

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

- Palette diagonal ends (`pal_syntax` T_DIAG, T_PIX): 2.2 % over the clip, 6.2 % on frame 26. (Built in K60-231.)
- The wait for the MV stack that is left, 18 clocks a call: the scans themselves, one entry a clock.
- The warp scan pipelined, for frames that need it (docs/block-syntax-clocks.md).

# Round two (K60-231)

The clip still needed 231 MHz at a four-frame buffer (6009c0a; frame 57 is where the need is largest). Base: 6009c0a.
Own clocks, `tile_syntax` alone, FBX 12, FBY 12, one tile, every record compared with the model:

| MINECRAFT-aom-screen-noibc frame | blocks | symbols | before | after | | clocks a symbol |
|---|---:|---:|---:|---:|---:|---:|
| 5 | 24,336 | 719,851 | 3,224,369 | 2,308,436 | -28.4 % | 4.48 -> 3.21 |
| 26 | 18,361 | 1,874,390 | 5,684,533 | 4,615,434 | -18.8 % | 3.03 -> 2.46 |
| 34 | 21,553 | 1,843,135 | 5,913,515 | 4,704,392 | -20.4 % | 3.21 -> 2.55 |
| 36 | 33,604 | 1,450,821 | 5,235,880 | 3,949,670 | -24.6 % | 3.61 -> 2.72 |
| 57 | 30,678 | 1,125,268 | 4,309,250 | 3,223,938 | -25.2 % | 3.83 -> 2.87 |

The whole decoder (`bin/whatif_frame.sh --card MINECRAFT-aom-screen-noibc <frame> ... --image u200-b2690-17b163d`, pictures
compared): **frame 5, 3,239,091 -> 2,322,893 frame clocks, -28.3 %; frame 36, 5,255,414 -> 3,970,494, -24.4 %**. Two frames, not
the clip. The engine still sets the pace: its own clocks are 99.4 and 99.5 % of the frame's.

## Where the clocks were, and are

Thousands of clocks by state of the block FSM, 6009c0a -> now. The bench holds palette blocks (S_HOLD); that is no own clock.

| | 5 | 36 | 26 |
|---|---|---|---|
| coefficients (S_TX_B_W) | 586 -> 538 | 1497 -> 1382 | 1424 -> 1303 |
| palette indices (S_PTOK_W) | 238 -> 211 | 648 -> 567 | 2190 -> 1897 |
| palette colours | 26 -> 21 | 86 -> 70 | 285 -> 237 |
| all_zero, its context, tx type | 121 -> 95 | 288 -> 224 | 258 -> 198 |
| residual loop | 140 -> 57 | 216 -> 93 | 159 -> 91 |
| waiting for the MV stack | 492 -> 323 | 628 -> 395 | 227 -> 157 |
| reference symbols (S_RFS) | 163 -> 163 | 208 -> 208 | 61 -> 61 |
| overlap and warp samples | 305 -> 137 | 89 -> 6 | 139 -> 63 |
| motion of sub-8x8 chroma | 46 -> 27 | 63 -> 37 | 25 -> 17 |
| the neighbours' query (S_NB) | 99 -> 0 | 137 -> 0 | 75 -> 0 |
| block start and end | 87 -> 61 | 120 -> 71 | 72 -> 45 |
| partition (S_IDLE) | 312 -> 133 | 420 -> 161 | 247 -> 85 |
| other mode symbols and MVs | 621 -> 553 | 867 -> 768 | 568 -> 515 |

## What was built

Frame 36, own clocks after each step: 5,235,880, then

1. **Palette indices** (`pal_syntax`) and **the partition walk** (`tile_syntax`): 4,810,048. The colour-index wavefront
   keeps three positions, so an index takes two clocks across a diagonal's end too (three more until then). The tree is
   walked beside the block being decoded, and the first block of a node uses the answer `blk_ctx` gave for the node.
   A block's contexts are written at `S_RBC`, beside its residual.
2. **Decisions between symbols** (`blk_syntax`): 4,522,957. What reads nothing takes no clock: motion mode, overlappable
   search, filter, transform type, an all-zero block's record.
3. **The end-of-block level** (`coef_rd`): 4,407,691. Its symbol is asked for beside its position's look-up.
4. **The MV stack** (`mv_stack`): 4,174,681. The scans begin with the block, not with its references; the mode contexts
   are there two clocks after `start`. 28.0 -> 23.3 clocks a call in the unit bench.
5. **Neighbours at hand and the block's end**: 4,116,024. Warp samples and sub-8x8 chroma take the two corner entries the
   block already has; a block without a palette ends with its last transform record.
6. **Two look-aheads**: 3,949,670. The next block's neighbours are asked for beside the residual (`S_NB` is gone), and the
   all_zero contexts of a block's and a plane's first transform block are asked for early (`tx_la`, `tx_first`).

Registers that outlive a block are listed in tb/tile_state.py (`mv_stack`'s store, `tx_rdy`, `tx_la_v`): zero at a tile
switch, which `tile_pair_scrub` checks.

## Gates and clock

`tools/chip_check.py` (Nangate45, before the repair, the worse of two numberings), 6009c0a -> now, 0 slower:

| module | needed ns | kNAND2 | flip-flops |
|---|---|---|---|
| blk_ctx | 1.292 -> 1.295 | 81 -> 82 | 6,693 -> 6,720 |
| blk_syntax | 2.207 -> 2.253 | 166 -> 177 | 7,979 -> 8,947 |
| coef_rd | 1.834 -> 1.776 | 111 -> 110 | 5,421 -> 5,418 |
| mv_stack | 1.924 -> 1.894 | 55 -> 64 | 1,950 -> 2,672 |
| pal_syntax | 2.223 -> 2.186 | 21 -> 21 | 1,311 -> 1,354 |
| tile_syntax (all of them and the rest of the engine) | 2.221 -> 2.233 | 459 -> 470 | 24,414 -> 25,374 |

## Wrong on purpose

Twenty wrong variants, all caught: three of the palette wavefront, one of the coefficient contexts, three of the MV
stack, the overlap test without the width, a warp sample from the wrong neighbour, six of the query ahead and the block's
end (a stale query, the wrong size, a start before the answer, a query before the contexts are written, a superblock's
end or a next block without waiting for the last record), and five of the transform context look-ahead. Two showed gaps:
`zero_ok` set at `start` passed the MV stack's unit bench, which read `zero_mv_ctx` only when the stack was done; it now
compares each context in the first clock it is announced. The look-ahead in a block's later 64x64 chunks is seen by
`inter_mask2_8bit` only (tile_syntax_inter), the one stream there with residual blocks over 64 samples.

## Not built, with their bounds (own clocks of frames 5 / 36 / 26)

- **The arithmetic decoder's two clocks a symbol** are what is left of coefficients, palette indices and most mode
  symbols; `S_RFS_W` is at that floor. Only a second symbol a clock pair (docs/entropy-floor.md) goes below it.
  Since K60-286 `coef_rd`'s literal bits do, at one clock each; palette and block syntax still take two (docs/worst-frames.md).
- The wait for the MV stack that is left (S_MVS, S_MVS_W, S_DRL_IT, S_AMV): 13 / 9 / 3 %, of which part
  is the scans and the sort.
- `S_SKM` and `S_VTX_NODE`, a clock a block (`S_VTX_NODE`: a maximal transform unit): 1 / 0.8 / 0.3 % each.
- `S_MVMAG` and `S_MVEND`, a clock a vector component each: 1.1 / 0.8 / 0.4 % together.
- The other transform blocks' context (`S_RES_TX`, `S_TX_CTX_W`): 3.6 / 3.6 / 2.3 %. The next block's context depends on the
  levels of the one being decoded, so it needs a bypass in `blk_ctx`.
- Reads of the warp scan beyond the first samples (four clocks each), frames 5 and 26 only: 5.8 / 0 / 1.2 % with the
  scan's own clocks.
