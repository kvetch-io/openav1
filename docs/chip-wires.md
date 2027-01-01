# Fewer wires between the tile engines, their merge and `dec_host` (K60-264)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

The top of the chip routes only with fewer wires into `teg` (the merge of the four tile engines, `rtl/tile_engines.sv`): docs/chip-floorplan.md, 97,073 wires over the
tracks without this change, 7,481 with it, 2,047 with one more arrangement. Two kinds of data made up four fifths of an engine's wires, and both can take their time:

- **A. CDF rows** (246 bits) cross in groups of 64 bits, a clock each.
- **B. The block record** (637 bits) goes from an engine to its event store in two halves, a clock each.

> **No chip netlist made before 0fa8791 (2026-12-29) decodes.** Two things were wrong in the flow. The memory macros were left without the new word when a word is read in the clock it is written, and
> without resets of read registers (59 macros in batch 35, 10 and 38 read ports in f325a4e); and the pinned Yosys' `arith_tree` made 8 sums wrong, the CfL alpha rows of `blk_syntax`. Shown on
> f325a4e's netlist; the earlier ones have the same faults and were not each run. Their sizes and clocks are of a decoder with the first kind of logic missing. **The RTL, the simulations and every
> result on the cards are not touched**: none of them uses this flow. Since then `tools/chip_lockstep.py` runs a decoder netlist beside the RTL, and `tools/chip_scoreboard.py` takes no figures
> from one that has not passed ([chip-memories.md](chip-memories.md), K60-288).

## Wires

Before: counted in the netlist of 75362db (four engines, two tiles each). After: the same count with the widths in the RTL now, no new netlist yet.

| from, to | signal | before | after |
|---|---|---:|---:|
| engine, `teg` | block record: `blk_rec`, then `blk_half`, since K60-291 `rec_w` | 637 | 319, now 190 |
| | CDF row read back, `rb_data` | 246 | 64 |
| | everything else: restoration unit 84, transform record 54, coefficients 31, superblock 26, 14 more | 209 | 209 |
| | **one engine** | **1,092** | **592** |
| | **all four** | **4,368** | **2,368** |
| `dec_host`, `teg` | default CDF row for the load, `def_*` | 258 | 78 |
| `teg`, `dec_host` | CDF row read back, `rb_data` | 246 | 64 |
| `dec_host`, all engines | number of the group read back, `rb_grp` | 0 | 2 |
| `teg`, all engines | default rows at a tile's start, `def_q`, `def_row` | 257 | 257 |

The last line stays: every tile copies all rows before its first symbol, and at 64 bits a clock its start would wait up to four times as long.

Since batch 36 the 64 wires of the read-back out of an engine are the block record's own, and a restoration unit takes 9 wires instead of 85 (docs/chip-engine-wires.md, section 5).

## Clocks

| | before | after |
|---|---:|---:|
| CDF load, to the start of the frame | 6,172 or 6,409 | the same |
| CDF save, 6,004 beats of DRAM | 9,012 | 6,762 |
| a tile's copy of the defaults: one tile, two tiles of an engine | 1,501, 3,002 and a few | the same |

Measured with `CUT_PROBE=1` (`tb/cut_probe.sv`) on `mf_small_8bit`, DRAM with 32 clocks of latency and no stalls.

**Why the save got faster.** Since K60-267 a row of up to four symbols has 54 bits; it needs one group, not four. A save reads 2,311 groups and writes 6,004 beats, so the
reading can run ahead of the writing, and the two overlap. Before, four rows were read, then written.

**Where a frame waits.** Neither load nor save depends on the picture's size. The load ends before the first tile starts, so it is always waited for. The save runs after the last tile row, beside the
filter chain's last rows: a small frame ends first and waits for it, a 4K frame does not.

| | clocks, start of the load to frame done | before | after |
|---|---|---:|---:|
| 64x64, key frame | the load is 6,172 of them; no save in this stream | 20,612 | 20,613 |
| 1024x128, eight tile columns, four engines of two tiles | the same | 163,106 | 163,107 |
| `mf_small_8bit` and `inter2a_8bit`, 10 frames | each | 23,891 to 46,721 | 0 or 1 more |
| the same, whole run with ten saves | load to load, host and saves included | 385,388 | 367,386 (-4.7 %) |
| `te4_tall_8bit` (256x768), four tile columns, four engines of two tiles, 3 frames | pictures identical; frame 1's end taken from the simulation's time stamps | 574,014 / 722,395 / 274,920 | 0 / 1 / 1 more |
| 4K, 10 bits (UEQSkaqrMZA frame 0, the shortest 4K frame we have), four engines | 11,602 clocks from the save's request to its end, 13,852 before | 1,583,562 | 1,583,562 |

The clock that a frame loses is part B's: a record that finds its store empty is offered a clock later.

## How it works

**A row's groups** (`rtl/cdf_pick.sv`, `rtl/cdf_gather.sv`): entries 0 to 3, 4 to 7, 8 to 11, then entries 12 to 14 with the counter. A row of up to four symbols is one group, sent
as the last: entries 0 to 2 and the counter. The last group looks like the last beat of a row in DRAM.

- **Load.** `fs_load` passes DRAM's beats on as they come. `cdf_gather` in `tile_engines` holds the first three (192 flip-flops, one set for all engines: the defaults are kept once
  since K60-244) and writes the row with the last. A row given up in the middle is never written.
- **Read-back.** Each request carries row and group; `cdf_pick` at the engine's store selects 64 of 246 bits into a register, so the group is there two clocks after its request. Nothing is
  kept from one request to the next, so a save given up leaves nothing behind.
- **Save.** `cdf_save` in `dec_host` asks ahead of the write bursts, at most eight groups on their way or waiting. A write burst whose beat is not there yet waits (`wvalid` low). After a
  soft reset the burst in hand ends with whatever stands there, as before.
- **Registers.** `DEF_ADDR` and `DEF_DATA` look the same to the host. The next access waits until the row has left or arrived: up to four clocks, six for a read-back.

**The block record.** The upper 319 bits go with `blk_info`, the lower 318 in the clock after. `ev_store` writes them into two memories at one address. The event goes with the first half, as before, and
`tx_ack` counts the record from there; the reader counts it from its second half. That costs one clock when the store was empty and nothing otherwise. `pal_y` and `pal_uv`, which `tile_engines` needs
at once, are in the first half.

**Can two records come too close?** They need two clocks. By the states of `blk_syntax` they are at least four apart: a record leaves in S_RBC, the block still has a transform record to post
(S_RES_TX), then S_IDLE, then at least one state of the next block before its S_RBC. This is read, not proven. The least seen is 20 clocks. `ev_store` ends the simulation at a pair in neighbouring clocks,
`tile_syntax` if the record changes between its halves, and `tile_engines` if the stored record is not the engine's.

## Checks

- **Bit-exact against the model and today's store contents:** the suites compare every picture, the CDF area that a save writes, and the rows read back through `DEF_DATA` or the read-back port (`dec_host_gen`,
  `dec_host_inter`, `dec_top_pairs_*`, `tile_syntax_*`).
- **`tb/test_cdf_wires.py`** (suite `cdf_wires_unit`): `cdf_gather`, `cdf_def`, `cdf_store`, `cdf_pick`, `cdf_save` end to end against a table. All 1,501 rows, gaps, rows given up in the middle, write-backs in either tile's copy,
  a taker that is fast, slow or comes in spells, saves given up at any clock with a whole save behind.
- **`tb/test_ev_store.py`**: tile starts and resets between the halves of a record, noise on the wires in every other clock.
- **`tb/test_dec_host_quit.py`** (suite `dec_host_quit`): a soft reset at every state of a save, and now also what an undisturbed save wrote against the store.
  A hang it reported on the way was the bench's own: it sets the reset 2 ns into a clock in which its memory model has already looked at `wvalid`, and `wvalid` depended on the reset bit directly.
  CTRL is a register, so hardware has no such clock. `wvalid` takes the reset from a register now (51eaa51), which the bench and the hardware see alike.
- **Planted faults, 12 of 12 noticed:** halves swapped (by the check in `tile_engines`, and by `dec_top`'s own check of the edge samples with that one off), second half written to the next record's place (by the bench, and by
  the picture), record read before its second half, half a record left by an abort, a row's last group lost, a save's group overwritten, a save not started afresh, data landing after a stop, a write burst that does not wait, and one that
  waits for ever after a reset.
- **`tools/fault_run.py`**, 200 or 300 random faults a block (docs/fault-runs.md). The misses that need a word:
  - `cdf_gather`, 19 "unseen", each read in the netlist. **All harmless**, because a row's groups come in the order 0, 1, 2, 3 (checked in simulation in `cdf_gather`) and the row is used in the clock of group 3:

    | faults | where | why it changes nothing |
    |---|---|---|
    | 21, 86, 93, 103, 183 | group 0's word, the path that keeps it while another group is written; a bit turned over by another bit of that word | used twice, for groups 1 and 2: the second turn undoes the first |
    | 3, 85, 157 | group 1's word, its input, a bit inverted | used twice, for groups 1 and 2: undone |
    | 108, 185 | the same input, a bit turned over by another bit of that word | the other bit is the same both times: undone |
    | 89 | a bit of group 1's word turned over by a bit of group 0's, with every group | the same: turned at group 1, back at group 2 |
    | 52, 81, 110, 152, 162, 187, 188, 192 | group 2's word, the path that keeps it | first used in the clock of group 3, whose row has already read the word |

  - `cdf_pick`, two "visible": in the compare of the group number with 0, one bit reads 0 always, so group 1 (or 2) selects its own word and group 0's at once. **In the RTL that cannot be**: four constants are compared
    with one 2-bit number, exactly one fits. An assertion in `cdf_pick` says so in simulation; it restates the `case` and is not evidence of its own. The bench misses the two because the netlist it runs takes one of the two branches, the right one.
  - `cdf_pick`, 30 "unseen": the output outside the one clock in which it is read.

**Gates and clock**, Nangate45, before layout and before timing repair: each block by itself, ebcdbdf against 233ce04 (the decoder's worst path was 2.368 ns).

| block | needed ns before | after | kNAND2 before | after |
|---|---:|---:|---:|---:|
| `tile_syntax`, with `cdf_pick` | 2.155 | 2.190 | 446 | 448, four times |
| `ev_store` | 0.851 | 0.846 | 1.0 | 1.0, four times |
| `fs_load` | 1.223 | 1.210 | 11.0 | 8.0 |
| `dec_host` without the decoder in it, with `cdf_save` | 1.482 | 1.451 | 171 | 168 |
| `cdf_save` alone | | 0.98 | | 7.0 |
| `cdf_gather` | | 0.25 | | 2.0 |

Together about **4 kNAND2 more** (added up from the lines above). `dec_host`'s worst path is in the row flush both times. Not synthesised: `tile_engines` as a whole and the whole decoder; the router has not seen the new netlist.
