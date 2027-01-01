# Chip power: what is idle, and what a gate at the root of a block would save (K60-289, step 1)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

Batch 35 and 36 gave single registers clock gates and memories read enables ([chip-power.md](chip-power.md)). An idle block still burns its small registers,
its clock tree, and the memories that are read in every clock. This page measures when each part of the decoder has nothing to do, what it burns then, and what
a gate on its whole clock would save. Sections 1 to 4 are that study. "Gate 1" below is what was built from it.

**The answer: build one gate for all of `dec_top`, open from the host's first register write to the last row.** It takes 99 mW of a key frame's 744 mW and 241 mW
of an inter frame's 759. Gates inside the frame come second: the tile engines (33 / 24 mW), the three planes of the filter chain (35 / 3) and the self-guided
filter (8 / 7). All four together: **744 -> about 570 mW for the key frame, 759 -> about 485 for the inter frame.** After that a waiting decoder takes 280 mW,
and 93 % of it is leakage, which no clock gate touches.

2026-12-29. RTL 97021eb, 330 MHz, Nangate45, 4K. Frames 0 (key) and 3 (inter) of the clip that chip-power.md uses. mW are always over 1/60 s = 5.5 M clocks, unless they say otherwise.

## How it was measured

- **Tool**: `tools/chip_power_idle.py`. It is chip-power.md's model (the decoder's netlist before technology mapping, in Verilator, fed with a recording of the ports), but every register word and
  every memory port reports in every clock. `report` makes tables 1 and 2, `gates` table 3.
- **Quiet** means: in this clock no flip-flop of the block takes a new value, none of its memories is written, and no memory output changes. The block's clock could have been left out and
  nothing would be different. No gate can find more than this. A real gate has a signal of its own, and finds less.
- **Recordings**: whole frames this time, from the host's register writes to the end. The key frame takes 3,987,251 clocks (72 % of 1/60 s), the inter frame 1,714,796 (31 %).
  The model's outputs equal the recordings in **all 3,993,598 and 1,721,424 clocks compared**. After the end the inputs were held for 20,000 clocks: that is "after the frame" below.
- **Left out of "quiet"**: counters that run on and that nothing uses: the performance counters, the self-guided filter's column counters (`i0`, `j0`, `b0` ...), `lr_syntax`'s walk over the
  planes (`n_p`). With them no block would ever be quiet. The performance counters must go on counting, so they stay on the free clock. The other two may stop.

What each figure rests on:

| figure | basis |
|---|---|
| when a block is quiet, how long, what changes while a gate is shut | **measured**, every clock of the two frames |
| registers' clock pins and the gates in front of them | **measured** activity x library energy |
| clock tree | **assumed**: 0.46 x the row above. Right within a factor of two |
| memory accesses | **measured** accesses x a **modelled** energy (CACTI) |
| memory clock pins | **assumed**, in none of the tables. The model has 1,320 macros. 25 fF each (the pin of ORFS's `fakeram45`) at 1.1 V is 0.01 mW each, 13 mW in all; the row store has 768 of the macros |
| logic in an idle block | **measured** to be next to nothing: 66 register bits toggle a clock after the frame, all of them the counters above: about 5 mW, **scaled** as in chip-power.md |
| leakage | library and CACTI, from chip-power.md. Not changed by anything here |

The sum agrees with chip-power.md: registers, tree and memories are 403 mW (key) and 418 mW (inter) here, 402 and 419 there. One difference: that page takes the key frame to work for 82 % of the 1/60 s.
It had 2.0 M clocks of it and assumed the rest. The whole frame works for 72 %.
`sr_stream`'s buffers are counted as not read, as 7ff7c0d (after this netlist) made them.

## 1. What is idle, and for how long

Share of the frame's own clocks in which the block is quiet, and the share of these in long stretches. "Median": half of the quiet clocks lie in stretches at least this long.
"Of 1/60 s" adds the time after the frame.

| block | key: quiet | in stretches >= 32 | median | of 1/60 s | inter: quiet | in stretches >= 32 | median | of 1/60 s |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `dec_top`, all of it | 0 % | 0 % | - | 28 % | 0 % | 0 % | - | 69 % |
| tile engine 0 | 55 % | 46 % | 86 | 67 % | 71 % | 69 % | 34,165 | 91 % |
| tile engine 1 | 61 % | 51 % | 79 | 72 % | 71 % | 68 % | 30,602 | 91 % |
| tile engine 2 | 50 % | 47 % | 417 | 64 % | 74 % | 71 % | 35,382 | 92 % |
| tile engine 3 | 40 % | 34 % | 137 | 57 % | 70 % | 67 % | 32,757 | 91 % |
| the four at the same time | 6 % | 5 % | 77 | 32 % | 45 % | 43 % | 519 | 83 % |
| reconstruction, all | 3 % | 3 % | 81,653 | 30 % | 7 % | 7 % | 107,985 | 71 % |
| transform (`itx2d`) | 23 % | 5 % | 6 | 44 % | 76 % | 69 % | 261 | 93 % |
| intra prediction (`ipred`) | 21 % | 11 % | 36 | 43 % | 82 % | 73 % | 201 | 95 % |
| both inter lanes | 100 % | 100 % | all | 100 % | 15 % | 13 % | 568 | 74 % |
| - `mc_filt`, luma / chroma | 100 / 100 % | 100 / 100 % | all | 100 % | 25 / 29 % | 23 / 28 % | 204 / 283 | 77 / 78 % |
| - `ref_fetch` with its cache, luma / chroma | 100 / 100 % | 100 / 100 % | all | 100 % | 45 / 41 % | 39 / 33 % | 339 / 311 | 83 / 82 % |
| row store | 24 % | 7 % | 12 | 45 % | 26 % | 12 % | 30 | 77 % |
| picture ring | 40 % | 37 % | 1,565 | 56 % | 3 % | 2 % | 728 | 70 % |
| filter chain, all | 56 % | 56 % | 1,580 | 68 % | 15 % | 15 % | 4,322 | 73 % |
| - deblocking, luma / chroma | 70 / 91 % | 67 / 90 % | 1,632 / 1,797 | 78 / 93 % | 36 / 78 % | 21 / 76 % | 232 / 62 | 80 / 93 % |
| - CDEF, luma / chroma | 63 / 78 % | 62 / 73 % | 1,626 / 1,525 | 73 / 84 % | 18 / 46 % | 18 / 22 % | 3,767 / 26 | 74 / 83 % |
| - restoration, luma / chroma | 61 / 66 % | 58 / 65 % | 1,541 / 1,652 | 72 / 76 % | 17 / 19 % | 16 / 18 % | 3,666 / 2,286 | 74 / 75 % |
| - self-guided filter (not used in these two frames) | 100 % | 100 % | all | 100 % | 100 % | 100 % | all | 100 % |
| super-resolution (not used in this clip) | 100 % | 100 % | all | 100 % | 100 % | 100 % | all | 100 % |
| `mi_store` | 77 % | 41 % | 35 | 83 % | 59 % | 24 % | 23 | 87 % |
| `edge_line` | 74 % | 38 % | 33 | 81 % | 87 % | 69 % | 70 | 96 % |
| MV projection (`mf_project`) | 100 % | 100 % | all | 100 % | 77 % | 77 % | 118,795 | 93 % |
| frame-state writer | 87 % | 61 % | 60 | 91 % | 80 % | 65 % | 160 | 94 % |
| picture flush | 61 % | 61 % | 81,124 | 72 % | 9 % | 9 % | 89,601 | 72 % |
| tile fetch | 86 % | 15 % | 11 | 90 % | 98 % | 85 % | 423 | 99 % |
| `dec_host`'s own logic | 90 % | 87 % | 128 | 93 % | 40 % | 19 % | 20 | 81 % |

("Whole `dec_top`" is 0 % because in the frame something always moves. The third plane is like the second.)

Three things to see:

1. **The long idle time is after the frame.** On the inter frame it is 69 % of the 1/60 s, in one piece.
2. **The filter chain and the engines wait in long stretches.** The chain waits for the next superblock (about 1,900 stretches of about 1,600 clocks in the key frame). An engine waits because its queue of 32 blocks is full.
3. **Transform, intra prediction, row store, `mi_store`** pause for 6 to 260 clocks at a time. A gate at their root would open and shut all the time. Enables are the right tool there.

## 2. What each block burns while it is quiet, and what a gate would take away

mW over 1/60 s, in the block's quiet clocks, the time after the frame included. "Register pins" are the registers without an enable, the gates of the others, and the registers whose enable is on for nothing.

| block | key: register pins | clock tree | memory reads | sum | inter: register pins | clock tree | memory reads | sum | leakage, stays |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| tile engines (4), each when it is quiet | 39.1 | 18.1 | 22.5 | **79.6** | 55.0 | 25.4 | 31.6 | **111.9** | 55 with their queues |
| filter chain, all | 35.1 | 16.2 | 8.2 | **59.4** | 37.7 | 17.4 | 8.8 | **63.9** | 47 |
| - of it the self-guided filters (3) | 17.0 | 7.9 | 1.0 | 25.8 | 17.0 | 7.9 | 1.0 | 25.8 | |
| `mi_store` | 5.0 | 2.3 | 29.5 | 36.8 | 5.3 | 2.4 | 31.0 | 38.7 | |
| inter lanes, both | 8.9 | 4.1 | 0 | 13.1 | 6.6 | 3.0 | 0 | 9.6 | 22 (`mc_filt`) |
| `dec_host`'s own logic | 7.9 | 3.7 | 0 | 11.6 | 6.9 | 3.2 | 0 | 10.1 | |
| `edge_line` | 0.1 | 0.1 | 7.3 | 7.4 | 0.1 | 0.1 | 8.6 | 8.8 | |
| `recon_top` | 2.0 | 0.9 | 4.4 | 7.3 | 5.6 | 2.6 | 12.2 | 20.3 | 11 |
| intra prediction | 3.3 | 1.5 | 0 | 4.8 | 7.3 | 3.4 | 0 | 10.6 | 7 |
| frame-state writer | 0.4 | 0.2 | 4.1 | 4.7 | 0.4 | 0.2 | 4.3 | 4.9 | |
| super-resolution (6) | 2.1 | 1.0 | 0 | 3.1 | 2.1 | 1.0 | 0 | 3.1 | 6 |
| row store | 1.8 | 0.8 | 0.1 | 2.7 | 3.1 | 1.4 | 0 | 4.5 | 53 |
| MV projection | 1.4 | 0.7 | 0.5 | 2.5 | 1.3 | 0.6 | 0.4 | 2.4 | |
| picture flush | 0.4 | 0.2 | 1.9 | 2.5 | 0.4 | 0.2 | 1.9 | 2.5 | |
| transform | 0.8 | 0.4 | 0.2 | 1.4 | 1.7 | 0.8 | 0.2 | 2.7 | 10 |
| picture ring | 0.1 | 0.1 | 0 | 0.2 | 0.2 | 0.1 | 0 | 0.3 | 33 |
| **the whole decoder, all quiet** (after the frame) | 46.1 | 21.3 | 31.9 | **99.3** | 115.4 | 53.3 | 79.9 | **248.5** | 262 |

(Leakage by block from chip-power.md's figures for the netlist of batch 35, where it lists the block. Memory clock pins are not in the table: up to 13 mW x the share of the time, more than half of it in the row store.)

The last row is the smallest of the sums because the whole decoder is quiet only after the frame. A block's own figure is what a perfect gate on it alone would save.
**The figures of the blocks and of the whole overlap and cannot be added.** Table 3 does the adding.

## 3. Real gates

Each signal was checked against the recording in every clock: does anything in the block change while the gate is shut? "Adds" is what the gate saves beyond those above it in the table.
Each stays open after the last sign of work for as many clocks as the check asked for, at most 64; the savings are counted with that.

| gate | signal | shut, of the frame, key / inter | stretches, key / inter | adds, key | adds, inter | changes while shut |
|---|---|---:|---:|---:|---:|---|
| **1. `dec_top`** (ring left out) | open from a register write (`aw_v`, `w_v`, `start`) until `frame_busy`, `tile_row`, `seq_active`, `fc_pend`, `fs_owed`, the loaders' states and `sv_busy` are all off | 1.7 / 5.1 % | 2 / 2 | **98.5** | **241.3** | 4 / 6 clocks: `flushed_cnt` and `fb2_free` count the flushed rows. They stay outside |
| **2. each tile engine** | shut when the tile is over, or when the block queue is full (`count` = 32) and no state machine of the engine is at work | 57, 46, 38, 16 / 71, 64, 55, 75 % | 135, 120, 86, 20 / 305, 274, 143, 400 | **33.2** | **23.6** | only in parts that others read: coefficient queue, colour-index map, CDF read-back. They stay outside. Else 2 clocks in three of the engines, before the first tile: registers that follow the host's writes. So a write must open this gate too |
| **3. each plane of the chain** | shut when no stage holds a line and the next column may not come (`i_ok` = 0) | 53, 62, 62 / 14, 16, 16 % | 1,877, 1,963, 1,963 / 184, 245, 245 | **35.2** | **2.7** | one clock a stretch: `i_ok` itself rises. It stays outside, and is the wake signal |
| **4. self-guided filters** | `run0`, `run1`, `rv0`, `rv1` and the line that comes | 100 / 100 % | 1 / 1 | **7.8** | **6.8** | none |
| 5. both inter lanes | `bst`, the starts, the states of `mc_filt` | 90 / 11 % | 25,280 / 1,129 | 8.3 | 0.2 | none |
| **1 to 5 together** | | | | **183** | **275** | |

Not worth a gate once gate 1 is there (what it would add, key / inter):
`mf_project` 1.8 / 0.2, `warp_setup` 0.8 / 0.3, `fs_load` 0.5 / 0.1, `cfl` under 0.5, frame-state writer 0.0 / 0.0 (its signal is on through the whole frame), reconstruction as a whole 0.3 / 0.3,
transform and `ipred` with hold: their simple busy signals miss up to 240,000 clocks of real work, because edges and coefficients are loaded before `start` and results are read after `busy`.
`pic_flush` is outside gate 1 and could save 2.5 / 2.5 on `rows_out`, `quit_q` and its queue. The ring could save 0.1 / 0.3.

Notes:

- **Gate 1 is a formula.** `dec_top` without the ring burns **343 mW** while it waits. The gate saves 343 mW x the share of the time without a frame. A frame that needs all of its 1/60 s gets nothing from it.
- Gate 2 counts the colour-index map and the coefficient queue as if they stopped too, so it is a little too high (by how much was not separated). It could reach 28.5 on the inter frame instead of 23.6 if it also
  shut while the engine waits for `sb_hold`; that needs `sb_hold` as a second wake signal, and without it the check found missed clocks.
- Gates 3 and 4 depend on the content. Without gate 3, gate 4 adds 18.4 / 7.7. These frames use no self-guided units; a frame that does gets less from it.
- `mi_store`, `edge_line`, `recon_top`, the frame-state writer and `lr_stream` still read 74 mW of memories in every clock (35.7, 9.0, 14.9, 4.6, 3 x 3.4). **Read enables are the tool for these**, as in batch 36, not a gate.
  With gate 1 in place there is at most 74 x 72 % = 54 mW (key) and 74 x 31 % = 23 mW (inter) left in them, less the reads that are needed (upper limit, computed).

## 4. The decoder between frames

| after the frame, all the time | mW now | with gate 1 |
|---|---:|---:|
| registers and gates | 167.7 | 10.8 |
| clock tree | 77.1 | 5.0 |
| memory reads | 116.1 | 2.6 |
| logic (the free counters) | about 5 | under 1 |
| leakage, logic | 123 | 123 |
| leakage, memories | 139 | 139 |
| **sum** | **628** | **about 280** |

What must keep its clock (15.4 mW of registers and tree, 2.6 of memory reads):

| part | why |
|---|---|
| `dec_host`: AXI-Lite slave, registers, `reg_bus_src`, start and error bits | the host may write or read at any time. It is what opens the gate |
| the header copies on the register bus (REG_COPIES = 1, the chip) | they listen to the bus. Either they stay on the free clock, or the bus's write opens the gate: it does, `aw_v` is a register and comes at least a clock before the bus |
| AXI read guards and the multiplexer in front of them | bursts in flight must be taken, also after an abort |
| `pic_flush` and the picture ring | they write the last rows out after the decoder has finished the frame; until the last B answer has come |
| the frame-state writer's DMA (`fss`, `fs_active`) | the same |
| pace, bandwidth and performance counters | they measure time (the watchdog, `rtl/host_ctl.sv`, is outside `dec_top` for the same reason). Those that live in `dec_top` need the free clock beside the gated one; `perf_val`, the read register, too |
| `flushed_cnt`, `fb2_free` in `dec_top` | they count what the flush reports |

`dec_host` with its fetchers is then 18 mW. A gate of its own could take perhaps half. It is not a first step.

**Leakage** is 42 % of the power of a waiting decoder now and **93 % after gate 1**. In the whole 1/60 s it would be 47 % (key) and 54 % (inter) of what is left after gates 1 to 5. To touch it:

- *Memories, 139 mW* (row store 52, picture ring 31, `dec_host` 19): macros with a sleep pin (the array at a lower voltage, content kept) or a power-off pin (content lost). It needs from the RTL: a signal like gate 1's, some clocks
  between the wake and the first access, and a list of which memories must keep their content between frames and which need not (the row store and the engines' contexts, probably, once the frame is out: to be checked).
  The compiler's data sheet decides how many clocks. Neither CACTI's figures nor Nangate45 has such a mode, so there is no mW figure for it here.
- *Logic, 123 mW*: high-threshold cells and power switches. Not a matter of RTL.

## 5. Waking up

The rule for all of them: **the gate's enable comes straight from registers on the free clock, and opens the gate in the clock in which the block has to take the value.** The gate cell's latch passes an enable that is stable before the
clock edge, so no clock is lost and no earlier signal is needed. Shutting has all the time in the world: "nothing at work" goes into a register and a counter of 64 clocks, and the counter's end shuts the gate.

    enable = rst | wake | not (counter at its end)          wake: 1 to 5 gates behind registers

Reset must open every gate: the flip-flops have synchronous resets.

| gate | first input the block must see | wake signal | is it there a clock before? |
|---|---|---|---|
| 1 `dec_top` | the host's register writes, then `start` | `aw_v`, `w_v` in `dec_host` | yes. Both are registers, the write reaches `dec_top` later. `hq` in `fc_top` and the planes' copies follow the header two and three clocks after the write: covered by the 64 clocks |
| 2 engine | `tile_start`; a place in the queue | `start` / the sequencer's register; `count` in `rec_fifo` (not 32) | `count` is a register outside the engine and is seen in the same clock: just in time. The motion-field and segment-map writes, the CDF read-back, the coefficient and colour-map reads do not go through the gate |
| 3 plane | `band_start`; the next column | `fc_go`; `i_ok` in `lf_feed` | yes for both: `i_ok` is a register, the column is asked for in the next clock. **The plane has its own copies of the header (about 800 bits): outside a frame it must be open whenever gate 1 is**, so it may shut only while `seq_active` is on. The chroma planes' CDEF moved 39 times (key) and 5 times (inter) in that same clock without `i_ok`: its own wake (the luma directions, or the band's start) must be found and added in step 2 |
| 4 self-guided | a line for it | `p1.v && p1.sgr` in `lr_stream` | yes, one clock before `p2`, which feeds the engine. `sg_busy` already joins these; the lines behind it need the hold |
| 5 inter lanes | `mc_start`, a fetch request | `bst`, `rf_req_valid` | `bst` leaves idle before the start |

**Timing.** A gate near the root sees the clock earlier than the registers that drive it, by the depth of the tree under it. **Assumed**: 0.3 to 0.6 ns of tree. Of the 3.03 ns, 2.4 to 2.7 stay for a path of
at most five gates (about 0.3 ns). None of these paths comes near the blocks' 2.25 ns, *provided no enable is made from an input or from logic of the gated block*. To be measured with `bin/chip_synth.sh` before the merge.
All of the decoder is on one clock.

Order by saving against risk:

| gate | adds, key / inter | lines of RTL (estimate) | risk |
|---|---:|---:|---|
| 1 `dec_top` | 98.5 / 241.3 | 80 to 120: a cell, the enable in `dec_host`, a second clock port in `dec_top` for the ring and the counters | low. Opens once a frame, long before anything is needed. A mistake shows as a hang or a stale header |
| 4 self-guided | 7.8 / 6.8 | about 20 | low, one block, no missed clock. Needs a stream with self-guided units in the test |
| 3 planes | 35.2 / 2.7 | about 60 | middle: 2,000 wakes a frame, seven stages to ask, the chroma CDEF's wake is open |
| 2 engines | 33.2 / 23.6 | 100 to 150: three read ports of the engine move to the free clock | middle: the engine must be cut in two parts |
| 5 inter lanes | 8.3 / 0.2 | about 30 | low, but it helps key frames only |

## 6. How to prove it

**A cell, `clk_gate`**: chip: the library's gate with a test enable. Simulation: a latch and an AND. FPGA: a wire.

1. **The suites with real gates.** The whole test list with the gated clock, all outputs and all cycle counts the same as without. This finds a gate that opens too late for something visible.
2. **`GATED_CHECK=1`, the counterpart of `HELD_JUNK=1`.** The rule to check: *while the gate is shut, nothing in the block would have changed*.
   On the RTL this needs a twin: the same block on the free clock beside the gated one, same inputs, all outputs compared in every clock, and the state compared when the gate opens. For recordings the check exists already: `chip_power_idle.py gates` counts the changes
   while shut, and names the module. **It must say 0.** It is how the parts that have to stay outside gates 2 and 3 were found.
3. **Junk on the inputs.** With `HELD_JUNK=1` the inputs of a shut block (all but the wake signals) get random bits. If a block needs an input while it is shut, or has not taken it before, the output differs.
4. **Planted faults**, each of which must fail: a wake signal left out (`i_ok`; `aw_v`; `count`); the enable one clock late; the hold 4 clocks instead of 64; the reset not in the enable; a header copy behind gate 3 while it may shut outside the frame;
   the coefficient queue left behind gate 2.
5. **Streams**: some frames back to back (the host writes the next header while the last one is still at work), an abort in the middle of a frame, a frame with a single tile, a key frame with IntraBC, self-guided units, palettes.

**FPGA: the gate is absent**, `gclk = clk`. A clock buffer for each block would make 11 more clock roots with their own skew, and every path between a gated and an ungated register a new hold and setup problem. A clock enable instead would
hang on every flip-flop and memory of a block, up to all of `dec_top`: one net with some 300,000 loads, and in series with the enables that are there. The card saves nothing that matters. The price: **the card does not test the gates**. The enable logic
itself should still be built there, with a counter of the shut clocks and check 2's cheapest form: an error bit when a block's output valid rises while its gate would be shut.

**Gate-level replay.** The Vivado netlists have no gates, so `vgate` stays as it is. The chip netlist replay (`chip_power.py function`) knows `CLKGATE_X1` as latch and AND, and is the place where the gates in series (root, then register) are proven. It must be run
with a recording that has at least one shut and one wake of each gate: gate 1 needs two frames, or a recording that begins before the host's writes, as these do.

## Gate 1: the case list, and the proof

Read at 197ee32 (batch 37). "Read" means read in the RTL, not run. The suites have to confirm it.

**Nothing in `dec_top` has to be split off.** Section 4 left the picture ring, `flushed_cnt` / `fb2_free` and the counters on the free clock.
That is not needed if the gate stays open until the picture has left, not only until the frame is done. Checked on the recordings of the same two frames,
`dec_top` whole, ring included:

| gate 1 | saves, key | saves, inter | changes while shut |
|---|---:|---:|---|
| shut after the frame, ring and row counts outside (section 3) | 98.5 mW | 241.3 mW | 4 / 6 clocks, in the row counts |
| **shut when the last row is in DRAM, nothing outside** | **94.4 mW** | **236.1 mW** | 1 / 1: `fb2_free`, two clocks after the last row's answer |

The simpler form costs 4.2 and 5.2 mW, and all of `dec_top` has one clock. This is the one to build.

    awake  = write | frame | flush | state | tile | load         each an OR of registers on the free clock (rtl/dec_host.sv)
    count  = 0 with reset or awake, else one more, up to the hold       shut: the count is at its end, a register
    enable = reset | not shut                                           (rtl/idle_gate.sv; the gate itself: rtl/clk_gate.sv)

| reason to stay awake | signal in `dec_host` | from, to |
|---|---|---|
| reset | `rst` = `!aresetn` or CTRL bit 0. The only one that goes straight into the enable. `dec_top` has it from registers, `aresetn` one clock later (`rst_e`, K60-304): the clock in which only they are still up is covered, since the gate shuts at the earliest one clock after `rst` fell (checked in `dec_host`) | every flip-flop has a synchronous reset. A soft reset comes by a register write, so `write` has opened the gate already; `aresetn` has no such herald |
| write | `aw_v`, or `reg_bus_src` not idle | from the address at the door until four clocks after the write was taken. A start's pulse and the first clock of what it starts lie inside. `w_v` is not needed: nothing is taken without `aw_v`. A CDF row between DEF_DATA and the engines, either way (`hs_busy`), is over in time: a reason of its own was built, nothing failed without it even with a hold of 1, so it was taken out. A check stops the simulation if a row is on its way while the gate is shut |
| frame | `frame_busy` | from the frame start to the last row's release |
| flush | `dma_pend` | from a row's release to its last B answer: the picture ring's reads |
| state | `fs_busy` | motion vectors and segment ids that are still in the writer (`fs_owed`) or on the bus, and the CDF save, from its START on |
| tile | `tile_row` | a tile row. Never alone since K60-298: a tile starts only while a frame runs |
| load | `ld_busy`, and the projection at work (`pj_busy`, a new output) | a state load runs before the frame start; the projection goes on after `ld_done`, while the host may pause |

**What the hold is for.** The reasons follow each other without a gap: a write's four clocks reach to the clock in which `frame_busy`, `tile_row`, the loader's state or `fs_busy` is up. What still moves after the last reason fell is known by name:

| register | clocks after the reason |
|---|---|
| `flushed_cnt`, then `fb2_free` (this is the clock the recordings showed) | 1 and 2 after `flush`. Nothing reads them until the next frame start clears them |
| the header's followers: `hq` in `fc_top`, then the planes' copies; `n_wide` of the mode-info stores (K60-266) | 0 and 1 after `write` |
| the same after a reset of a single clock, which no host gives | up to 4 after the reset |

So 2 clocks are enough after a register write (tested), and 4 after a one-clock reset (3 fail). **Every simulation of `dec_host` runs with a hold of 4** (`tb/runner.py`), the chip has 64. The other 60 are for what nobody has seen, and cost nothing (64 clocks of 5.5 million).
With 64 the suites proved little: most benches never leave a gap of 64 clocks, and in 19 of 28 suites the gate did not shut once. With 4 it shuts in every gap.

**A write at a shut gate loses no clock.** The AXI-Lite slave is on the free clock: `awready` and `wready` do not know of the gate, and the response comes 2 clocks after the offer, shut or open.

    clock        t              t + 1                   t + 2
    aw_v         1 (taken)      0
    shut         1              0
    bus          -              the write               -
    dec_top      stands still   takes the bus at its end (the gate is open)

If the address arrives in the very clock in which the count ends, `shut` rises together with `aw_v`: this is the row above, with the gate shut for one clock. One clock earlier, the count goes back to 0 and the gate stays open.
The path from `shut` to the gate has the whole clock; there is no spare clock for a second register in it (the chip's register copies take the bus at the end of t + 1).

The cases:

| case | what happens | kept awake by |
|---|---|---|
| first register write while shut | see above | write |
| a register that follows another (`hq` in `fc_top`, the planes' copies, `perf_val` after PERF_SEL) | 2 to 3 clocks after the bus | write, the hold (1 clock) |
| CDF default row written, or read back (DEF_ADDR) | at most four groups and two clocks. No register write is taken meanwhile, one that waits holds `aw_v` up | write |
| a start beside the shut-off | START is a write like the others: `aw_v` in the clock in which the count ends, one before or one after, gives `shut` = 0 before the pulse, which comes 3 clocks after `take` | write, then frame / tile / load / state |
| frames back to back, with and without a soft reset between them | the headers of the next frame come while the last one is at work: open anyway. The gate shuts only if 64 clocks pass with no write | frame, flush, state, write |
| the host pauses between the headers and START, or between load and START | shuts and opens again. All it wrote is held. The projection must go on | write, load |
| soft reset or abort, in any state | `rst` opens the gate in its first clock. A row or a save in hand is finished outside `dec_top`, and keeps the gate open longer than needed: harmless | reset, then flush / state |
| `aresetn` while shut | open in the same clock | reset |
| CTRL bit 0 held for long | stays open. Power, no error | reset |
| a refused stream (bit depth), a frame started too early | no start is sent (`reg_bus_src`). The status comes from `refused` and `err`, outside. The frame before goes on | write; the frame before by its own reasons |
| a tile outside a frame | it does not start (K60-298): `reg_bus_src` holds the start back, `dec_host` sets ERR bit 2 | write |
| a damaged stream | the tile ends, zeros are decoded; or, with a tile missing, the frame never ends: open until the soft reset, as now | frame |
| the interrupt (since 2026-12-31) | `rtl/host_ctl.sv` and its causes are outside `dec_top` and run on; the pin rises with the gate shut ([datasheet.md](datasheet.md), "Interrupt, idle, lock"). The causes in `dec_top` are levels that stand still when it stops, or pulses that can only come while it works; `dec_host` collects them on the free clock | - |
| CDF save, frame-state and motion-vector writes that end after the last row | `fs_busy` has no gap (AV1-22): it falls one clock after the last `fs_done` | state |
| the last picture rows | `dma_pend` falls with the last B answer; `flushed_cnt` and `fb2_free` follow | flush, the hold (2 clocks) |
| the flush is off (DMA_CFG bit 8 = 0) | released rows stay queued, `dma_pend` stays up: never shut. No such host exists, and the next frame would be refused as well | flush |
| the host reads a register while shut | the AXI-Lite slave is outside. Values from `dec_top` (PERF_SYN, PERF_REC, PERF_VAL, `mem_err`, the levels in STATUS) stand still at what they had | - |
| the counters inside `dec_top` | they keep their value. **But the counters of idle clocks stop with the decoder**: `R_IDLE`, `B_IDLE`, `W_nothing_offered` and the idle ones of motion compensation. Until now they went on between the frame's end and the read, so they depended on when the host looked. No counter of work changes. To be said in the register map | - |
| late AXI read beats, after a frame | none should exist: reconstruction is not done before its last beat, the loaders' states wait for theirs. Not a reason in the list but a check that stops the simulation: no beat goes to `dec_top` while it is shut | - |
| late AXI read beats, after an abort | `axi_rd_guard` throws them away, outside | - |
| tile bytes left over behind a tile's end | `tile_fetch` is outside and throws them away at `row_done` or the next start. `in_ready` stands still at the value it has when an engine is idle | - |
| the reference caches' invalidation at the frame start | the caches and `clear` (`go_frame`) are in `dec_host`, outside | - |
| the last bands of the projection | if the engines never let it go on (`band_go`), its state never rests and the gate stays open: power, no error. In whole frames it ends, since no engine can finish without its bands. The suites must count shut clocks, so that this would be seen | load |

**What batch 37's later parts add** (read at a090107, then in the suites). The mode-info stores' place counters (`occ`, `n_start`, `rbase`) move with a superblock's start and with the chain's bands: under `tile` and `frame`.
`cdef_info` moves only while the chain reads. The new refusal (tile columns one after another, ERR bit 2) is raised in `dec_top` while the tile runs; a decoder that then waits for ever stays awake until the soft reset, as before. The block records' extension is part of the engines.

**The reset reaches a sleeping decoder.** All resets are synchronous, so the clock must run while `rst` is up, whatever the gate's two registers hold at power-up. `rst` goes into the enable past them. `tools/gate_powerup.py` starts every register at random, puts the gate to "asleep" at time 0, holds the reset, lets the decoder fall asleep, and resets it again. It compares 24,728 traced signals of `dec_top` (memories are not traced):

| question | read |
|---|---|
| asleep at time 0, against a gate that is open, same random start | every signal equal before every clock edge: no edge is lost |
| after how many clocks of reset does nothing that a reset sets depend on the start? (6 random starts) | **9** at most, nearly all after 6. The last: `fire_nv` in the self-guided filter |
| a reset of a sleeping decoder: when is it like one that was awake? | after 3 clocks |
| planted: the gate does not see the reset | caught before clock 1 |

So 9 clocks of `rst` are enough at power-up; that is a property of the decoder, not of the gate. The tool also lists what has **no** reset (15,462 signals, nearly all data). `recon_top`'s `p_valid` is among them (K60-293).

**The same on the netlist, for the one-hot states.** The RTL has no such states, so the tool above cannot see them: synthesis codes 56 state registers one-hot, and with no bit set, or several, most never return to a valid state by themselves. Only an edge with the reset up puts them right.
`tools/gate_powerup_net.py <chip dir>` runs the mapped netlist (928c6df, 254,774 registers, 242,525 of them behind the gate) for **the shortest reset of the data sheet, 16 clocks**. Every register, the gate's own included, every memory and every input is unknown at the start, a third value that spreads. What is known at the end is the same from every start.

| | `aresetn` low (power-up, or later) | CTRL bit 0, a decoder in any state, asleep or not |
|---|---|---|
| edges the gate lets through in the 16 clocks | **16** | **16** |
| one-hot registers with a reset, in one of their codes | 40 of 40, **after the first edge** | 40 of 40, **after the first edge** |
| `fmode_s` (12), no reset of its own | right after 6 clocks, through the pipeline | not cleared |
| `ws_ph` (4), no reset | not cleared | not cleared |
| the last register that a reset clears | after 11 clocks | after 7 clocks |
| registers that take longer than with the gate held open | 0 | 0 |
| registers that only a longer reset (64 clocks) would clear | 0 | 0 |
| planted: the gate held shut during the reset | caught: none of the 51 behind the gate is put right | caught: none of the 39 |

These figures are from before `dec_top` had reset registers of its own (K60-304). `aresetn` now reaches it one clock later, so its column should read one clock more (12 of 16; expected, to be measured on the next chip netlist). The tool then also wants one reset register for each engine and one for the rest in the netlist, and holds each at 0 in turn: that must be caught.

`ws_ph` and `fmode_s` hold data and are the same without the gate; the chip's flow now keeps the RTL's code for them (K60-293), so a run of today re-codes 40 and keeps 16 (seen in `fsm.tsv` on this branch). Any other one-hot register that is not put right fails the tool. So does a re-coded register that the log or the flow's `fsm.tsv` names and the tool does not read or find.
Without the gate the flow of 928c6df re-codes 57 registers (`docs/chip-state-codes.md`). The one that is not here is `mf_project`'s `as`: the gate reads it through a new output, `busy`, and yosys then keeps its binary code ("users of register don't seem to benefit from recoding"). Its four bits are right after the first edge too, and stay unknown with the gate held shut. It needs 29 GB and 11 minutes, once for every decoder run.

**The proof.** `GATE_TWIN=1` builds a second `dec_top` beside the first, on the clock that never stops (`tools/gate_twin.py`): its 43 outputs that `dec_host` uses, and 14 registers inside, are compared in every clock. An output that comes a clock later is a difference, so no frame can be longer.
PERF_VAL alone may differ, by no more than the clocks the gate was shut.

| planted fault | caught by, first |
|---|---|
| without write | the register copies' check |
| without frame | `rel_upto` in the twin |
| without flush | the picture ring's samples in the twin |
| without state | `fs_row_ready` in the twin |
| without tile (a tile with no frame) | an engine's idle count in the twin |
| without load | the check for a read beat while shut |
| without the reset | `frame_done_lvl` in the twin |
| the gate opens a clock late | a counter in the twin |
| a hold of 2, or of 3, over a one-clock reset | `hq`, a plane's header copy |

With the chip's hold of 64, `frame`, `flush`, `tile` and `load` are caught in `dec_host_gate_tile`, `state` in `dec_host_statelate` with a host that pauses, `write`, the reset and the late gate in `dec_host_gate`.

| suite | what it does |
|---|---|
| `dec_host_gate` | 182 register writes, the address at every clock from 5 before to 5 after the shut-off and 40 later; 14 in the very clock. No wait state: each answered as with the gate open. Refused CDF rows. Resets while shut. Four of the faults |
| `dec_host_gate_up` | the reset, above |
| `dec_host_gate_hold` | two clips with the twin and a host that pauses |
| `dec_host_gate_tile` | tiles without a frame, which do not start |
| `dec_host_gate_seg` | segment ids and filter-intra, a host that pauses |
| `dec_host_gate_64`, `dec_host_gate_64rc` | the chip's hold of 64, a host that pauses longer |

**40 whole-decoder suites passed with the twin** (2026-12-30, 928c6df, batch 38's RTL up to ac61852, hold 4, a host that pauses 300 clocks): every broken-stream suite, the refused starts (`dec_host_early_*`), `dec_host_quit`, late and failing AXI answers, the caches, held tiles, and clips of inter frames.
The gate shut in every one, between 2 times (`dec_host_cp_read`) and 2,689 (`dec_host_gen`). The nightly prints that number on each PASS line, and `GATE_NEED=n` fails a suite with fewer.
Two suites cannot run with the twin, because the bench's own random hold-ups inside `dec_top` differ in the two copies: `dec_host_hold2` and `dec_host_bad_held`. They run with the gate alone: 635 and 22 shut-offs, both pass.
After the merge with batch 38 at 9fbf6996 (K60-303, 2026-12-30) these ran again and pass: with the twin `dec_host_bad_values`, `dec_host_warm`, `dec_host_cp_inter` (8 bits), `dec_host_inter_bd10_pk10` (10 bits) and `dec_host_gate_tile`, 10 to 30 shut-offs each; `dec_host_gate`; and `dec_host_hold2` with the gate alone, 635.
At the chip's hold of 64: `dec_host_gate_64` and `dec_host_gate_64rc`, whole clips with a host that waits long enough. They shut 12 and 4 times, no difference.

**The clocks are the same.** `dec_host_cp_inter` (ten frames, a host that pauses) from one build, with the gate shutting (13 times) and with `+gate_open`: 774,544 clocks both times, and the two logs are the same line for line, times and counters included. Only the seconds of the machine differ.

**The chip run** (`bin/chip_synth.sh decoder -G REF_CACHE=16`, 928c6df, Nangate45, 1.0 ns). It is batch 38 up to ac61852 with the gate. There is no run of the same RTL without it; batch 38's own chip run is the one to compare.

| | 928c6df |
|---|---|
| worst slack at 1.0 ns | -1.246 ns |
| area after repair | 4,589,534 um2 |
| enable of the decoder's gate arrives | 0.492 ns after the edge, 0.471 ns to spare |
| its hold | 0.092 ns to spare |

**Which file each check reads.** "The netlist" means different files here:

| check | file |
|---|---|
| replay in lockstep (`tools/chip_lockstep.py`) | `words.il`: after yosys, in words, the memories cut out, before mapping |
| one-hot states under reset (`tools/gate_powerup_net.py`) | `netlist_rd.v`: mapped cells, after OpenROAD's repair |
| timing and area above | `netlist_rd.v` |
| power (`tools/chip_power_idle.py`) | none of them: yosys' word-level model, made from the RTL |

`netlist_rd.v` of this run had 67 nets without a driver (`net_drivers.py` had put their constants on new nets of nearly the same name, repaired in 162caca). The one-hot check ran again on the repaired file. **The timing figures come from the file before the repair** and were not repeated; none of the 67 nets lies in `u_gate`.

The gate is one CLKGATE_X1. 52,291 clock pins hang on its output, the library's gates of the registers' own enables among them, so those sit behind it, two gates in a row. No buffer was put into the clock (it is ideal here).
**What this does not show:** the decoder's gate sits at the root of the tree, so its clock comes earlier than a register's by the delay of the tree below it. At 330 MHz the enable has about 2.5 ns for that (scaled from the figure above). The layout has to confirm it.

**The netlist over the shut-off and the wake-up.** `tools/chip_lockstep.py` runs `words.il` of 928c6df beside the RTL, both with the chip's hold of 64 and a host that pauses 300 clocks (2026-12-30): `mf_small_8bit`, `inter_warp_8bit`, `inter_10bit`, `inter_masks_10bit`, all frames.
**1,657,501 clocks, 0 with a difference, the gate shut 35 times.** `lockstep.txt` in the run's folder keeps that number, and a replay in which the gate never shuts fails.

**Measured power** (2026-12-30, RTL 928c6df, the two frames of section 1, the same tool). The gate's own signal `shut` is taken from the run, so hold and wake-up are in it. mW over 1/60 s, registers with their clock tree, and memories:

| | key frame | inter frame |
|---|---:|---:|
| the frame's clocks | 3,819,329 (69 %) | 1,728,680 (31 %) |
| whole decoder, gate open all the time | 248.0 + 109.5 = 357.5 mW | 256.1 + 116.2 = 372.4 mW |
| **saved by the gate** (registers and tree + memories) | 68.5 + 24.5 = **93.0 mW** | 153.7 + 55.1 = **208.7 mW** |
| **whole decoder with the gate** | **264.5 mW** | **163.6 mW** |
| expected before it was built (97021eb, above) | 94.4 mW | 236.1 mW |
| after the frame the gate is shut | 100 % of the clocks | 100 % |
| registers or memories that change while it is shut | 0 clocks | 0 clocks |

- The inter frame saves 27 mW less than expected because there is less to save: what the memories of `dec_top` take while it waits went from 78.1 to 55.1 mW between 97021eb and 928c6df, the registers and their tree from 158.0 to 153.7.
- **Not measured again**: logic and leakage, 341 mW in both frames on 97021eb (744 and 759 less the 403 and 418 of registers and memories). The gate does not touch leakage. So there is no new total for the whole chip here.
- The clock tree is assumed and the memories' energy is modelled, as in the table of section 1.
- The model and the recordings differ in one bit, bit 23 of CFG (`WRITE_ONLY`: the model is the chip's build, the recording is not), in the 164 and 209 clocks in which it is on the read bus. All other outputs are the same in 3,819,326 and 1,728,677 clocks.

**A refused DEF_ADDR write** (K60-303: a number past row 1500 does nothing). Read: the write itself is the only reason to run. `hs_run` stays 0, so no row is on its way, `bus_idle` comes back, and reads do not wait.
Tested by name in `test_dec_host_gate.py`, `refused`: eight such numbers in both directions, into a sleeping decoder and right behind a row that is on its way. **Each costs what a write to a plain register costs: 5 clocks awake, 68 with the clock running (the hold of 64 in them), one wake-up, then shut again.** The row before it goes out whole.
The twin saw no difference. Planted: without the limit in the RTL number 1501 moves a row, and the test says so.
This also showed that the bench's own row number (0x605) was past the last row, so since K60-303 its two cases with a row would have moved none. They use row 1450 now, four groups on the bus.

**A read on its way when the clock stops** (K60-292's cut 4 reads the filter-intra store in `ipred` and the kept row of segment ids in `blk_ctx` through a register). Nothing can be lost: the address, the memory, its output register and all who use it have the same clock, and stop and go on together.
And no such read is under way when the clock stops: `ipred` reads for a block inside a tile, and the copy of the segment row behind the last superblock row (128 clocks, more than the hold) keeps `wbusy` up, on which the tile's end waits.
The twin tests both: the FSMs and read registers of `ipred` and of every engine's `blk_ctx` are compared in every clock, and a clock that stops with one of these FSMs not at rest ends the run. `GATE_TWIN_READS=ip` or `ctx` compares these alone. With the reason `tile` taken out (`dec_host_gate_tile`) each catches it by itself: `blk_ctx` in the clock of its first read, `ipred` in its first state.

**The ring of slots** (K60-266: `pic_ring` with its books `pic_slots`, both on the gated clock; `pic_flush`, which reads them, on the clock that never stops). Read in the RTL of b8b1f707, then run with the strips merged into batch 38 (123eb31a; results below):

| question | answer |
|---|---|
| who holds the clock behind the filters' end | `flush` (`dma_pend`) alone. A strip is in it from its token to its last write answer: queued (`fq_w != fq_r`), then in hand (`rows_out`) |
| is there a clock between `frame` and `flush` | no. The last strip leaves `pic_slots` in the clock in which `closed` rises; `frame_busy` falls one clock later at the earliest, and in that clock the token is in the queue |
| the last read and its data | the samples are on the bus two clocks after the read, the write answer comes later. `flush` is still up |
| the last slots given back (`free`) | one clock after the strip's last read: also long before the answer. So the books are level (`base` = `freed`) before the clock stops |
| what moves after `flush` fell | as before: `flushed_cnt` one clock later, `fb2_free` two. Also with the last strip, which counts two rows in two clocks: `flush` stays up for the second (`dn_r`) |
| `n_unit`, a register behind the header | one clock behind the header's register, as the planes' copies: the reason `write` and the hold cover it |
| a soft reset with strips unread | the reset opens the gate, ring and books are cleared; `flush` stays up until the bus has its answers |

No new reason to run is needed, and none can go. `flush` is up longer than the ring needs (until the answers, not the last read); that costs power only with slow memory.

What watches it: `dec_host` stops the simulation when the flush reads the ring or gives back a slot while the clock stands still. The twin compares the ring's request and read registers and all books in every clock, and stops when the clock has stood for three clocks with a slot not read.
`GATE_TWIN_READS=ring` compares these alone. `dec_host_gate_strips` runs that with slow writes and four slots, then takes `flush` out: this must be found.

Suites for the pair, with the twin and a host that pauses (`GATE_TWIN=1 TS_PAUSE=300`):

| suites | why |
|---|---|
| `dec_host_flushslow`, `dec_host_flushslow_pk10` | four slots, strips of 128, slow writes, reads refused: the ring is full at the filters' end |
| `dec_host_te4_holds`, `dec_host_gen_holds` | the ring full for long, eight and three slots |
| `dec_host_strip`, `dec_host_inter_bd10_pk10` | many strips a band; strips of 512, one a band |
| `bin/slot_ring.sh`: `sr`, `sr_slow`, `sr_eight`, `sr256_six` | two slots a unit, super-resolution, eleven, eight and six slots |
| `dec_host_strip_quit`, `dec_host_quit` | a soft reset at every phase of a strip |
| `dec_host_early_first`, `dec_host_early_rows` | the next frame's start with strips still in the ring |
| `dec_host_picberr`, `dec_host_bad_abort` | writes answered with an error; a reset with writes owed |
| `dec_host_warm`, `dec_host_warm_mf`, `dec_host_warm_pf`, `dec_host_warm_sr` | warm resets around a frame, in the motion field, the filters and super-resolution, the chip's sizes |
| `dec_host_gate_64rc`, `dec_host_gate_tile`, `dec_host_gate_strips` | the hold of 64; no frame; the planted fault |

Without the twin: `dec_host_hold2` (random hold-ups inside `dec_top`), `dec_host_poweron_10` (random start values).

Results (simulated, 2026-12-30):

| what | result |
|---|---|
| the 19 suites with the twin and the 4 cases of `slot_ring.sh` | all pass, 11,799,294 clocks compared, no difference; the gate shut in every one, 1 to 224 times |
| `dec_host_hold2`, `dec_host_poweron_10`, without the twin | pass |
| planted, `flush` taken out as a reason (`dec_host_gate_strips`) | caught by the twin's check of the books: "the clock stands still with slots not read yet: 12 given, 9 free again" |

The planted fault needs slow writes. With fast ones the ring is empty before the hold of 64 is over, and the fault would do no harm.

**The idle counters.** `R_IDLE`, `B_IDLE`, `W_nothing_offered` and the idle ones of motion compensation stop with the decoder on the chip, so they no longer count the clocks between the frame's end and the read. The sums still hold: `tools/perf_budget.py` and `tools/chip_budget.py` take the frame's clocks from the sum of the block FSM's states, which stands still in the same clocks,
and the difference is only in their "tail". `tools/host/pace.py` uses the tile's clocks alone. On the card nothing changes: the gate is a wire there.

**Which of the three a build has:** the chip's `config.txt` says `CLK_GATE CLKGATE_X1` (or `wire`), the image's `decoder:` line `CLK_GATE wire`, a simulation prints `[clk_gate] ... a real gate, latch and AND`.


## Limits

- Two frames of one clip, and one memory timing. How long the chain and the engines wait depends on the content and on which part is the slowest.
- The clock tree is about 59 of the 275 mW (inter), and is an assumption. With half of it the five gates save about 245 mW, with twice as much about 334.
- The netlist is 97021eb's, not batch 36's final one. Of what came after, only `sr_stream`'s read enable is taken into account.
- The first run of the key frame differed from the recording from clock 363,257 on: `rec_fifo`'s bypass was missing in the memory models. c467cd6 has the fix; all figures are from the run with it.

## Recommendation

Build, in this order:

1. **Gate 1, `dec_top` between frames**: 99 / 241 mW. More than everything else together, and the simplest.
2. **Gate 2, the tile engines**: 33 / 24 mW. The only one inside the frame that helps both kinds of frame.
3. **Gate 3, the filter chain by plane**: 35 / 3 mW, with the wake signal `i_ok`.
4. **Gate 4, the self-guided filter**: 8 / 7 mW for about 20 lines. It can be done first, to try the cell and the checks on something small.

Not worth it: the inter lanes (key frames only; the first to reconsider), transform, intra prediction, reconstruction as a whole, row store, picture ring, MV projection, frame-state loader and writer, `warp_setup`, `cfl`, super-resolution (its registers are 3 mW, gate 1 takes most of them).
For `mi_store`, `edge_line` and `recon_top` go on with **read enables**, up to 54 / 23 mW. After all this, **leakage is the next subject**, and it is a question of the memory macros, not of the RTL.
