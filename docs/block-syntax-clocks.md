# The block FSM's clocks (K60-211)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

> The clock needs in this note (MHz at k pictures of head start) predate the corrected rule of 2026-12-28 (K60-286) and are too low; clocks a frame are not affected.

Why: on the 4K60 need table of 33712dc the highest rows are MINECRAFT screen content (360 MHz without intra block
copy, `~/ctc/ctc-need2.py`), and there syntax is 36 % of the time. On frame 27 of `MINECRAFT-aom-screen-noibc`
reconstruction never holds the tile engine, so what the engine spends by itself is what the frame costs it.

**Own clocks** are a tile engine's clocks without those in which it waits for reconstruction (docs/entropy-floor.md).
Measured with `tile_syntax` alone (`TS_PROF=... TS_IVF=... TS_FRAMES=n FBX=12 FBY=12 python tb/runner.py tile_syntax`),
every record and coefficient compared with the model:

| | base 33712dc | 1: warp scan | 2: neighbours | 3: next request | together |
|---|---:|---:|---:|---:|---:|
| MINECRAFT-aom-screen-noibc, frame 27 (1,557,592 symbols) | 8,028,905 | 7,759,524 | 7,277,107 | 6,377,627 | -20.6 % |
| NocturneDance-aom-ra-1t, frame 5 (506,766 symbols) | 3,620,559 | not run | not run | 2,908,112 | -19.7 % |

The whole decoder in the card's configuration (`bin/whatif_frame.sh --card ... --image u200-b2490-33712dc
TS_PERF_SYN=1`, logs `~/logs/s211/whatif/whatif-s211-{mc27,mc30,noct5}-{base,new}.log`), frame clocks:

| | base 33712dc | with all three | |
|---|---:|---:|---:|
| MINECRAFT-aom-screen-noibc, frame 27 | 8,206,948 (the card: 8,252,713) | 6,539,860 | -20.3 % |
| MINECRAFT-aom-screen-noibc, frame 30 | 6,638,680 (the card: 6,683,482) | 4,951,840 | -25.4 % |
| NocturneDance-aom-ra-1t, frame 5 | 4,929,863 (the card: 4,703,730) | 4,273,907 | -13.3 % |

Frame clocks are the block FSM's counters summed (`B_*`), every clock since reset; `T_tile_busy` counts from tile start
to tile done only and reads about 7,100 less in the same run (frame 27: 8,199,861). Three frames, not a clip: what it does to the need table is not measured.

## 1. The warp-sample scan only where it can be read

`S_WS*` collects the samples a warped block is fitted to. They are read only by a block that may choose local warp,
so with `force_integer_mv`, without `allow_warped_motion`, or with a scaled reference (`warp_ok` low) the FSM goes on
to OBMC directly. It gains nothing on a frame that allows warped motion: 14 of the 63 inter frames of the MINECRAFT
stream do, 11 of 129 of NocturneDance-aom-ra-1t, all 63 of the EuroTruck screen stream.

## 2. A block starts without waiting for the block before it

The next block needs the motion entry of its left and above neighbours. `mv_mem` is still being filled with the
last block's then, and the FSM waited for that (`S_NBW`), then read the neighbours one after the other. Now:

- the entry of the last written block is kept in a register beside its rectangle (`last_ent`, `last_hit`); a lookup
  inside it takes the register, everything else is older and is in the memory. `mv_mem` itself is unchanged: its unit
  bench defines a lookup during a fill as the old word;
- the neighbour entries are read while `blk_ctx` answers (`nb_k`), not after;
- `blk_ctx` answers four clocks after the query. The second above word and the segment ids behind it land one and two
  clocks later, before their first readers (`S_SEG_A0` is there for that). A query during the last one's reads is a
  `$fatal` in simulation;
- `blk_ctx` writes a block's strip, above records, left records and palettes side by side instead of in turn.

## 3. The next request is prepared

Most mode symbols are followed by another whose CDF row depends on the symbol just read by one bit at most. In the
wait state the two rows that can follow are registered (`nx_a0`, `nx_a1`, valid bits `nx_v`); the clock the symbol
arrives one bit of it picks (`nx_sel`) and the request goes out. Chains such as reference frames, DRL and MV bits go
from wait state to wait state, two clocks a symbol (`sym_seq`'s pace) instead of three to five.

- The registers are right from a wait state's second clock; a symbol never arrives in its first (`$fatal` if one does).
- `is_inter` follows `skip` directly only where nothing is read between them (`isi_plain`).
- Clock: `sq_done` is msac's answer, and through `sq_go` and tile_syntax's `sel_k` it reaches msac's request
  multiplexer in the same clock. In the first form the go was one more case of the request process and `tile_syntax`
  went from 2.332 to 2.449 ns. `sq_done` now comes in at the last gate, for the palette's requests as well
  (`pal_syntax.sq_nx`): 2.332 ns.

## Gates and clock

Nangate45, block level, `tools/chip_check.py` against 33712dc (`~/logs/s211/chip-c3.log` for blk_ctx, `chip-c4.log`):

| module | ns | MHz | NAND2-eq k |
|---|---|---|---|
| tile_syntax | 2.332 -> 2.332 | 429 -> 429 | 475 -> 487 |
| blk_syntax | 1.975 -> 1.949 | 506 -> 513 | 165 -> 167 |
| blk_ctx | 1.387 -> 1.408 | 721 -> 710 | 98 -> 109 |
| pal_syntax | 1.887 -> 1.958 | 530 -> 511 | 21 -> 21 |

`tile_syntax`'s worst path is in `lr_syntax` there, before and after, and hides this change's. With `lr_syntax` fixed
(K60-219) it shows. On d4ed796, the same check with and without the three commits (`~/logs/s211/chip-rebased.log`):
**2.259 -> 2.291 ns, 443 -> 436 MHz, slower**, and the worst path of both ends in msac. Without: from a register of
`blk_syntax`, through its go. With: from `u_sq_k`'s state, `k_busy` -> `sq_done` -> `blk_syntax` -> `k_go` -> `sel_k`
-> msac's request multiplexer. The synthesis does not keep `sq_done` at the last gate: there are six gates of
`blk_syntax` behind it. The whole decoder of d4ed796, without these commits, is limited by the same path through
`pal_syntax` (2.662 ns, 376 MHz); with them it has not been synthesised. The last item below takes the path away.

## Wrong on purpose

Eleven wrong variants of the new logic, one at a time, `tile_syntax` on four Argon streams and inter_wedge_8bit
(`~/logs/s211/mutants.txt`, the control passes): nine fail. The two that passed:

- the query not waiting for a write in flight (`blk_ctx`): fails in the suite `tile_syntax_screen` ("seed 22 444 bd8
  frame 0 tile 0 (0,0) tx block 39: coefficient store"). It is that suite that guards the wait, not the inter one;
- the kept entry's rectangle one row too tall: no stream can show it as far as I can see, since the cells under the
  last block are not decoded yet and the scan does not read those. Argued, not proven.

## Not built

Estimates, from the states' clocks on the two frames; none was simulated. The first two were built later, and more than
that: docs/tile-engine-loop.md (K60-41).

- `mv_stack`'s tail: a parallel sort and `done` with `M_CLAMP`, 9 to 10 clocks a call, about 280 k of frame 27.
- The residual loop's `RES_NEXT` / `RES_PLANE_END` merged and the transform record posted: about 300 k.
- The warp scan pipelined for the frames that do need it: about 210 k of NocturneDance frame 5's 3.77 M.
- Palette indices at 2.0 clocks instead of 2.34: at most 150 k of frame 27.
- `tile_syntax`: `sel_k = k_busy || k_go` selects msac's request too, but a request is only made from `S_REQ`, where
  `k_busy` is high. Selecting the msac side with `k_busy` alone would take the go out of every path into msac. This is
  the path of the section above; K60-221.
