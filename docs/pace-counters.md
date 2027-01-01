# The pace counters: which side sets a frame's clocks, and what late bytes cost (K60-230, K60-232; 2026-12-25)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

`rtl/pace_cnt.sv`, thirteen counters with four tile engines, read through `PERF_SEL` 96 + index. They exist because the
counters before them misled: on MINECRAFT-aom-screen-noibc `W_tx_waits_prediction` read 104 M clocks (37.5 % of 59
frames) and removing every one of them could have saved at most 0.26 % (K60-198). A wait counter says what a stage did, not what
the frame waited for.

## What is counted

The decoder is two stages with a deep store between them: the tile engines, and reconstruction with everything behind it.

| PERF_SEL | csv column | meaning, since the decoder's reset |
|---|---|---|
| 96 | (none) | `{16'hACE5, TE}`: this image has the counters. An older image shows the count of 64 there |
| 97 | `P_late` | clocks the tile rows end later than they would had every tile byte been there in time |
| 104 + e | `P_own<e>` | clocks engine e worked for itself: busy, not waiting for room behind it, not out of bytes |
| 112 + e | `P_late<e>` | how late engine e is for want of bytes; no later than reconstruction once it had to wait for it |
| 120 + e | `P_ext<e>` | clocks engine e waited for room in the extension memory of its deep store and for nothing else (K60-291, docs/block-record.md): with a store for as many records but whole ones it would have gone on. It says that the memory was too small there, not that the frame lost these clocks. An image before it reads 0 |

`decode.py` adds `P_engines`: over a frame's tile rows, the sum of the busiest engine's own clocks. `tools/host/pace.py
recon.csv [--frames]` turns a file into the answer:

- `clean` = `T_tile_busy` - `P_late`: the tile clocks with a host that is never late.
- `behind` = `clean` - `P_engines`: **the most** that anything behind the engines (prediction, transforms, filters, flush,
  reference memory) can save, all of it together. Near 0: the engines set the pace.
- `pace` is `engines` when they are 95 % of `clean` or more, else `shared`: what is behind them holds the frame up, and faster
  engines may help too.
- **What faster engines would save has no counter.** `W_nothing_offered` looks like one and is not (table below): records
  that come late also cost the look-ahead between blocks.

**Why not only the ticket's idea** (clocks from the last engine's end to the end of the tile row). It is right as long as no
engine ever waits for room. When the stores fill, the engines end shortly before the tile row however slow
reconstruction is, and the tail is short on just the frames reconstruction paces. Counting each engine's own clocks takes
those waits out; without such waits the two are the same number.

**How lateness is counted.** A stage that waited s clocks for the other goes on at max(its own time, the other's), so its
lateness becomes min(its own + s, the other's). An engine without bytes gets a clock later every clock; reconstruction standing still for want of an event moves
towards the lateness of the engine it waits for; an engine waiting for room moves towards reconstruction's. A gap that the
store covers is therefore not counted, and one that it covers in part is counted in part.

## Checked

Simulation in the card's form (`bin/whatif_frame.sh --card`, decoder line of u200-b2690-17b163d, RTL dc81a54 + the counters), one
whole frame a run. Every base and gap run is bit-exact. Clocks of the frame's tile rows.

**Is `P_engines` the time with everything behind the engines free?** "Free" is a throwaway build in which reconstruction takes
every event at once and does nothing. The filter chain still holds superblock rows back in it, so the engine's own end is
given beside the tile's.

| frame | base | `P_engines` in the base run | free: engines end after | free: tile rows |
|---|---:|---:|---:|---:|
| MINECRAFT-aom-screen-noibc 5 (one engine) | 3,231,966 | 3,230,820 | 3,230,827 | 3,230,829 |
| NocturneDance-aom-ra-1t 5 (one engine) | 3,769,681 | 2,534,859 | 2,534,848 | 2,772,262 |
| NocturneDance-aom-ra-4x2 5 (four engines, two tile rows) | 2,930,874 | 785,564 | 869,396 | 1,481,540 |

- MINECRAFT 5: everything behind the engine can save 1,140 clocks (0.04 %), while `W_tx_waits_prediction` reads 1,861,008.
- NocturneDance-4x2 5: `P_engines` reads 785,697 in the free run, so the counter does not depend on what is behind the engines. The
  engines end 83,699 later than that: they wait for bands of the frame-state tables, which the counter leaves out. `behind` says at most
  2,145,297 (73.2 %); 2,061,478 is what everything free would save. Counting band waits as an engine's own work, as the first
  version did, gave 1,106,820 and an "at most" that was too low: the bands move with the slowest engine, and
  that one stood before a full store.
- NocturneDance 5: at most 1,234,816 (32.8 %). Free reconstruction gives 997,419 of it; the last 237,397 are the filter chain's
  (`H_row_store`).

**Engines ideal** (reconstruction held until every engine is done, stores without limit; its time alone):

| frame | base | reconstruction alone | ideal engines save | `W_nothing_offered` |
|---|---:|---:|---:|---:|
| MINECRAFT 5 (timing only: colour maps are overwritten) | 3,231,966 | 1,730,132 | 1,501,834 (46.5 %) | 899,212 |
| NocturneDance 5 (bit-exact) | 3,769,681 | 2,999,825 | 769,856 (20.4 %) | 470,408 |
| NocturneDance-4x2 5 (bit-exact) | 2,930,874 | 2,900,586 | 30,288 (1.0 %) | 121,684 |

**Is `P_late` the clocks lost?** Measured when the host still pushed the bytes: the bench stopped feeding for a while each time so many were in. (Since K60-121 the decoder
reads them from DRAM; `dec_host_byteslow` makes that memory slow, `TS_TILE_LAT`, and asks for a least count, `TS_LATE_MIN`.)

| frame | gaps | clocks lost | `P_late` counted | apart |
|---|---|---:|---:|---:|
| MINECRAFT 5 | 60,000 clocks every 9,000 bytes (the FIFO covers them) | 0 | 0 | 0 |
| MINECRAFT 5 | 400,000 every 14,000 | 468,511 | 468,679 | 0.04 % |
| NocturneDance 5 | the same | 948,940 | 949,036 | 0.01 % |
| NocturneDance-4x2 5 (four engines) | 300,000 every 8,000 | 512,726 | 504,296 | 1.6 % |
| inter_obmc 0 (small, engine-paced) | 20,000 every 300 | 532,928 | 534,052 | 0.2 % |
| inter2a 0 (small) | the same | 32,020 | 31,488 | 1.7 % |
| inter_obmc 7 (small) | the same | 4,440 | 4,322 | 2.7 % |
| the other 7 frames of the two clips | the same | 0 | 0 to 3 | |

In five of those seven the engine itself was 7,900 to 13,400 clocks late and the store covered it.

In the unit test (`tb/test_pace_cnt.py`: two stages with a store between them, random speeds and gaps, 1, 2 and 4 engines)
`late_r` was at most 68 clocks off. Three wrong variants of the module were each caught by it.

The runs of MINECRAFT 5 and NocturneDance 5 and of the small clips were made before band waits were taken out of an engine's own
clocks (one line of `tile_engines.sv`); on this RTL their `P_engines` may read a little lower.

`tools/perf_compare.py` calls the MINECRAFT base "OFF" against the card's file (0.79 of its clocks): the file is of 17b163d, and the
engine has become faster since (`docs/tile-engine-loop.md`).

## What they cannot tell

- `behind` is one number for prediction, transforms, filter chain, flush and reference memory. Which of them it is, the `R_`, `W_`,
  `H_` and `M_` counters suggest and only a what-if run shows. On a light 4K frame it is mostly the filter chain's floor of about
  1.5 M clocks (`docs/4k60-budget.md`): NocturneDance-4x2 5 above.
- With several engines and full stores an engine can wait for another engine's turn, not for reconstruction. That wait is
  taken for one behind the engines, so `behind` stays an upper bound, and is no longer exact.
- What faster engines would save (above).
- `P_late` does not say why the bytes were late (another process, Python, PCIe). It leaves out what the host costs outside
  the tile rows (register writes before a row's start; C - `T_tile_busy` in `tools/host/perf_budget.py`).
- msac asks for bytes from 24 bits in its window down and stops at 14: each gap is counted a symbol or two too long.
- Where the filter chain sets the pace, a gap that reconstruction feels but the chain's backlog covers is counted
  although the frame does not end later.
- An engine waiting for a band of the motion field or segment map counts as waiting for what is behind it, also when the band is
  late only because the memory is slow: `behind` stays an upper bound.

## Cost

336 flip-flops, 6.0 k NAND2-equivalents (0.08 % of 7.858 M), 0.864 ns alone (Nangate45, `tools/chip_check.py`, four engines). Every
condition goes into a register first; nothing in the design reads a counter. Not measured: the load of those taps on the decoder's own paths, which
only a whole-decoder synthesis shows.

## The scatter of 2026-12-25 (K60-232)

**By elimination, it is the host's byte feed.** Two runs of one image, FoodMarket2-aom-hi-sb64 frame 0 (39 Mbit/s, four columns, two tile rows):

| image | tile clocks, run 1 / run 2 | difference | of `W_nothing_offered` | bytes of the slower row pushed in |
|---|---|---:|---:|---|
| k8b2890-6009c0a | 8,176,511 / 9,064,087 | 887,576 | 1,002,223 | 45.9 / 56.0 ms |
| k8b2790-6f72da8 | 9,419,750 / 8,606,895 | 812,855 | 937,289 | 57.8 / 48.8 ms |
| k4b2690-17b163d | 9,716,326 / 9,301,215 | 415,111 | 458,591 | 60.6 / 56.5 ms |

The clocks in work states move by 20,317 at most, the holds by 0, and a key frame reads no reference: the byte feed is the one input left that
differs between runs. Not seen directly yet; `P_late` on the card will show it. Frame 0 alone carries 87 % of
that clip's scatter on 6009c0a (later frames move by 0.1 to 0.3 %); NocturneDance and TimeLapse frame 0 scatter by 12 k to 246 k.

**Why it could happen**, until batch 33. A lane's FIFO held 4 KB. For several columns the host fed them from a Python loop
(`HostDecoder.run_tile_row`): at most 1 KB a lane and round, each with one register read and one write. The FIFO was all the lead
the host could have, so any pause longer than 4 KB of tile lasts (MINECRAFT 5: about 240,000 clocks, 2.7 ms at 90 MHz; a heavy key frame
far less) starved an engine.

**Since K60-121** the decoder reads the bytes itself, 256 of them ahead a lane ([tile-bytes.md](tile-bytes.md)). The host's loop is gone.

On images of batch 33 and older compare runs and images by `clean`, not by `T_tile_busy`.

## The pause between two tile rows (K60-294, 2026-12-29)

`T_tile_busy` runs from a tile row's start to its end, not between rows. The filter chain does work between them, and what
it catches up there reconstruction does not wait for in the next row (`H_row_store`). So in a frame of several tile rows
that the filters hold, **a longer pause by the host gives fewer tile clocks**. Until this date the host read all counters
(some 370 register accesses) and packed the next row's headers in that pause.

Measured on the U250, five clips of two tile rows, the same image twice (batch 36): where the time outside the tile rows
differs by more than 30,000 clocks (71 frames), the tile clocks differ by 26,300 the other way, all of it in the second
row; where it is within 8,000 (98 frames), by 600. It changes with the speed of the host's register accesses, for
many frames in a row, and looked like a slower image: 309 of 728 such frames read more than 0.5 % slower on batch 36 than on
batch 35, none of the 849 filter-held frames of one tile row. In simulation, with next to no pause, Crosswalk-svt-p5-4x2 frame 10
takes 1,403,944 tile clocks on batch 35's RTL and 1,403,964 on batch 36's; the card had read 1,302,379 and 1,337,020.

- Tile clocks of filter-held frames of several tile rows read before this change are **too low** (that frame: by 5 to 7 %), and differ
  between runs by up to 40,000. Frames of one tile row are not touched.
- Now `HostDecoder` has every row's registers ready before the frame starts, and reads the engines' own clocks, `PERF_SYN` and `PERF_REC`
  between rows (18 accesses with four engines, 22 the first time); the other counters after the frame's last row.
- `gap_ms` in the `--perf-tiles` file is the pause before a row as the host saw it (empty for a frame's first row), and decode.py
  prints the median and the longest. Look there before comparing two runs.

## Whole pictures (K60-302, 2026-12-30)

`T_tile_busy` stops at the last tile. The next frame can start only when the filters are done, the last write is answered and the frame state is written, and before its
START its CDF rows are loaded. `decode.py --perf-recon` counts all of it, with the counters there are: the block FSM is in one state in every clock, so the `B_` counters
together are the clocks since the soft reset, and outside the tile rows only `B_IDLE` moves. The host reads it where something begins or ends (`PictureClocks` in `tb/host_regs.py`).

| csv column | clocks |
|---|---|
| `C_load` | START of the loads until the CDF rows are in. A segment map and a motion projection go on beside the tiles, band by band: what they cost is in the tile clocks |
| `C_start_to_end` | START of the frame until frame, flush and frame state are through |
| `C_host_gaps` | in it, but the host's: START to the first tile row, and the pauses between rows without the CDF save |
| `C_picture` | `C_start_to_end` - `C_host_gaps`: tile rows, the save between them, the tail |
| `C_sum` | `C_load` + `C_picture`. **This, less `P_late`, is held against 5.5 M clocks**: nothing of it can overlap with another frame |
| `C_tail` | the last tile row's end until the end |
| `C_slack` | at most so many of the clocks above are the host's asking: it sees an end only by a register read. The columns are never too low |
| `C_frozen` | 1 where the decoder's clock stops when idle (the chip, simulation), 0 on the card |

- `tools/head_start.py` (and with it `ctc_card.sh`'s need.txt, `chip_scoreboard.py`, `decoder_model.py`) takes `C_sum` - `P_late` where a file has it and says "counted: n of m clips by
  whole pictures". A file without it is read by its tile clocks, too low by the loads and the tail. `tools/host/pace.py` prints loads, picture, tail and their sum.
- An image from before this has the counters but not the host software: `bin/ctc_card.sh --host <this checkout>`.
- **Only with `--perf-recon`.** A run for the frame rate makes none of these accesses. With it the counters are now read behind the flush, not beside it, so its frame rate is lower than before (some
  60,000 clocks a frame are no longer hidden in the tail), and `W_nothing_offered`, `H_fb2_ring` and the idle counters of the `M_` group hold the tail too. Six more accesses fall between two tile rows (28 at most).
- `tools/gate_whatif.py` still bounds the tile clocks alone.

**Checked in simulation** (`TS_CLOCKS=1`, suites `dec_host_clocks`, `_open`, `_bad`): every frame's signals give the truth, from the clock START is taken to the clock the last reason to run falls.
With the gate on the decoder's clock the count stands still behind the end, and its reading less the gate's hold is the truth plus one constant (-1), in every frame: 8 frames of four streams with slow picture writes and a hold of 64 (tails up to 911,623), 15 more with a hold of 4, and
three 4K frames in the image's configuration (tile clocks of two of them equal to the card's on batch 37, 5,711,644 and 2,922,698; the third 1.6 % more).
With a clock that never stops, as on the card, the truth lies within `C_slack` below the figure. A host that forgets to wait for the flush is found.

**The loads do not grow with the picture.** What the host waits for is the 1,501 CDF rows, 6,004 beats of 8 bytes: 6,045 clocks at 3840x2160 with the card's memory model (32 clocks a read, 16
bursts ahead), 6,044 in a frame that also reads its segment map from a reference (RaceNight-aom-aq2-3x1 frame 3); about 8,750 on the bench's stalling memory, 10,690 at 200 clocks a read. A map of 128x704 was still being
read 69,000 clocks after the CDF rows were in (bench memory, slow writes beside it): that is beside the tiles, and shows in the tile clocks if they have to wait.
