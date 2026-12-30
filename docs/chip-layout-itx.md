# The first blocks laid out: `mf_project` finished, `itx2d` (K60-297)

A block is taken from its synthesised netlist to finished metal: memories with an outline, power, placement, clock tree, wires, design rules, timing with the real wires, and a proof that the
logic is still the same. Nangate45 (FreePDK45), 330 MHz (3.03 ns), typical corner. A trial: Nangate45 is not a process anybody makes chips in.

**State.** `mf_project` (one memory, 9,408 cells) is finished with no violation. `itx2d` (48 memories, 282,000 cells) is placed and has its clock tree within timing; its wires are the open question.

In global routing the arrangement cut the wires over the tracks from 125,044 to 52,918 at the same area and settings (first solution, 30 / 20 % kept back); 20 rounds of the router's repair
leave 5,361. The plan's arrangement was not taken through those rounds to the end, so there is no such figure for it. **It has not been through detailed routing, and its timing with those wires is not met** (setup -1.044 ns, 1,120 violations; 0.066 ns and none before routing).

## The chain

`bin/chip_lay.sh <block> <synthesis directory> <output directory>`, stages `plan place cts grt drt final drc same pics`, each from the database of the one before. Block settings are in
`synth/chip/lay/<block>.tcl`, anything can be overridden with `--set`. `--set 'grt_iter 0'` stops after the global router's first solution (one to three minutes), to compare arrangements.

| stage | what | tool |
|---|---|---|
| plan | netlist, macros, antenna limits, outline, memories, pins, power, connection of the power checked | OpenROAD |
| place, cts | placement, buffers, sizing; clock tree, setup and hold repaired with 0.10 and 0.03 ns to spare | OpenROAD |
| grt, drt | global routing; detailed routing with antenna diodes until nothing is left | OpenROAD |
| final | filler, wires extracted, setup and hold with them | OpenRCX, OpenSTA |
| drc | the drawing against FreePDK45's metal, via and antenna rules, by a second tool | KLayout |
| same | laid-out netlist = synthesised netlist, as logic between registers and memories | ABC |

**Same logic, two ways** (the K60-288 guard takes a decoder, not a block): the proof above, and `tools/chip_power.py function`, which plays recordings of the decoder's simulation at the block's ports into the
netlist and compares every output in every clock.

## What is assumed

- **Memories** (`tools/chip_lay_macros.py`): outline from the area model of `synth/chip/sram_lib.py`, the one behind area and timing, rounded up to rows and tracks. Signal pins on one long side,
  on metal3; metal1 to metal4 blocked inside, metal5 and up free. Supplies on metal4. The macro has no contents: nothing inside it is checked.
- **Metal**: the block uses metal1 to metal6. Metal7 and up are the top level's.
- **Ports**: an input arrives 1.0 ns after the clock, an output is needed 1.0 ns before it; hold 0.10 and 0.0 ns.
- **Antennas**: 300:1 in each metal, no limit once a diffusion is connected, FreePDK45's rule. Nangate45's files carry no antenna data, so OpenROAD's own "0 violations" was empty. Gate and
  diffusion areas come from the cells' drawings; 0.1 um2 for the diode cell, 0.052 and 0.13 um2 for a memory's pins are assumed.
- **Not checked**: the transistor layers' rules (the cells are the library's), voltage drop, other corners, crosstalk.

## `mf_project`, finished

| | setup slack ns | setup violations | hold slack ns | hold violations |
|---|---:|---:|---:|---:|
| synthesised, no wires | 1.322 | 0 | 0.050 | 0 |
| placed, wires estimated | 1.165 | 0 | 0.050 | 0 |
| clock tree, wires estimated | 1.169 | 0 | 0.031 | 0 |
| global routing | 1.157 | 0 | 0.032 | 0 |
| **routed, wires extracted** | **1.166** | **0** | **0.044** | **0** |

Outline 0.045 mm2 inside the edge, 40.1 % of it beside the memory used. Detailed routing: 0 violations. KLayout: 0. Nets over the antenna limit: 0, after 42 diodes. Nets without a wire: 0. Clock arrival 0.25 to 0.33 ns.
Same logic: proven; one NAND turned into a NOR is rejected. The whole chain takes 9 minutes 16 seconds and 0.9 GB with 8 threads.

Warnings left: `PDN-0195` (two vias of VDD between metal4 and metal5 taken away where they would touch; the connection check that follows finds nothing open) and `GRT-0239` (nets of one end have no wire; the count of nets with
two ends and no wire is 0).

![placed](chip-layout/tiny-placement.png)
![routed](chip-layout/tiny-routed.png)
![the edge of the memory, 24 x 16 um](chip-layout/tiny-memory-edge.png)

## `itx2d`

48 memories of two shapes (32 of 34 bits x 32, 16 of 60 bits x 64), 282,000 cells, 0.41 mm2 of them, 0.11 mm2 of memories in 0.94 mm2: 50 % of the area beside the memories is used. The coefficients' valid bits (32 x 32, 1,600 data
pins) are flip-flops, by the rule of docs/chip-memories.md for arrays with fewer than 4 bits for each data pin.

**Arrangements.** Wires over the limit after the global router's first solution, all at the same area. "Kept back" is the share of the tracks on metal2 and 3 / on metal4 to 6 that the global router leaves to the detailed one.

| outline um | memories | 50 % / 25 % kept back | 30 % / 20 % |
|---|---|---:|---:|
| 793 x 1,187 | two columns at the edges (the plan) | 334,048 | 125,044 |
| the same, cells spread | the same | 334,953 | 116,940 |
| 793 x 1,187 | four columns, two of them in the middle | 503,228 | 244,813 |
| 881 x 1,070 | four columns | 417,383 | 172,301 |
| 971 x 970 | four columns | 408,484 | 181,112 |
| the same, cells spread | the same | 372,485 | 149,640 |
| 971 x 970 | edges, five a side in a second rank | 284,035 | 62,252 |
| the same, cells spread | the same | 264,441 | 52,449 |
| **the same, cells spread** | **the same, 40 um between those of the second rank** | **252,575** | **52,918** |
| 1,010 x 1,026 (+10 % area) | edges, second rank close together | 210,330 | 37,926 |
| the same | second rank with gaps | 200,692 | 33,046 |

With 20 rounds of the router's own repair at 30 / 20 %: 35,831 without the gaps, **5,361 with them**, of 4,737,000 track pieces.

- The outline of the plan is too tall: the engine's 64 lanes lie one above the other and their wires run upwards, 101 % of those tracks against 80 % of the ones across.
- The first solution hides what the gaps bring; the repair shows it. Compare arrangements after five or ten rounds, not before.
- As long as wires are over the limit, the global router takes the double spacing from the clock's first level, five nets at a time, and begins its rounds again. This block's clock tree is therefore built without that spacing.

![placed](chip-layout/itx2d-new-placement.png)
![wires upwards, before](chip-layout/itx2d-jam-up.png)
![wires upwards, now](chip-layout/itx2d-new-up.png)

**Still open:** detailed routing, the late paths after global routing (the worst run through 25 buffers in a row, built by synthesis before anything had a place), and what the rule about metal5 and 6 over the memories costs.


## Where its wires are

12,025 nets longer than 200 um (half the outline of the net) hold 4.79 m of the 9.06 m of all 280,000. `tools/chip_lay_nets.py` tells each by the registers, memories and ports before and behind it.

| what | nets | metres | across | up |
|---|---:|---:|---:|---:|
| inside the unrolled engine | 3,999 | 1.53 | 0.42 | 1.11 |
| write rotators to the transpose banks (0.70), the residual store (0.35), both (0.13) | 2,776 | 1.17 | 0.61 | 0.55 |
| read rotator of the banks, zero bits, pre-scale, to the engine | 1,506 | 0.58 | 0.29 | 0.30 |
| control of rounding, clamp and select before the write register | 943 | 0.50 | 0.07 | 0.43 |
| addresses, enables, turn of the rotators | 803 | 0.40 | 0.11 | 0.29 |
| data of rounding, clamp and select | 773 | 0.22 | 0.03 | 0.19 |
| residual store to the port | 599 | 0.18 | 0.10 | 0.08 |
| clock tree, other | 626 | 0.20 | 0.05 | 0.15 |

(In the first arrangement, 793 x 1,187 um.)

## Other blocks

Wire after placement (half the outline of every net) for each mm2 that is not memory. The other blocks are K60-196's, in square outlines at half the area used, with the memories where the placer put them.

| block | outline um | wire m | m per free mm2 |
|---|---|---:|---:|
| `itx2d`, here | 793 x 1,187 | 8.92 | 10.7 |
| `itx2d`, K60-196 | 1,072 x 1,072 | 8.47 | 8.3 |
| `lr_stream` without memories | 654 x 654 | 2.57 | 6.0 |
| `ipred` | 867 x 867 | 4.50 | 6.0 |
| `lf_stream` | 986 x 986 | 3.63 | 5.9 |
| `mc_lane` | 1,641 x 1,641 | 9.66 | 5.1 |
| `lr_stream`, two runs | 1,277 x 1,277 | 5.20, 3.78 | 5.0, 3.7 |
| `mc_filt` | 1,554 x 1,554 | 7.62 | 4.5 |
| `cfl` | 196 x 196 | 0.17 | 4.4 |

**A rule of thumb.** Metal2 to metal6 have 23.1 m of track in a mm2 (pitch 0.19, 0.14, and three times 0.28 um), 12.4 up and 10.7 across. A routed wire is 1.36 times as long as half its net's outline here
(12.1 m against 8.92). At the plan's 50 % of area used:

- up to about 6 m of placed wire per free mm2 (8 routed, 35 % of the tracks): no trouble expected;
- 9 to 11 m (12 to 15 routed, 53 to 63 %): only with the right outline and the memories out of the way; `itx2d` is here;
- above that: more area.

By this none of the blocks in the table is in `itx2d`'s trouble: `mc_filt`, `mc_lane`, `lr_stream`, `ipred` and `lf_stream` need half as much.

**Next to be looked at: the tile engine, then `cdef_stream`.** For them there are only K60-185's placements, of an old commit and with memories without a size: 8.6 and 7.8 m per mm2. That is an upper bound (the
same runs say 9.5 for `ipred`, 6.0 with the later flow), but the tile engine has a second reason: 61 % of its outline in the plan are memories (2.04 of 3.35 mm2), and none of its wires may pass over them. Where they
stand decides more than the area does. A placement and a first global route of `tile_syntax` with outlines for its 18 memories answers it in under an hour.

The average also hides a local jam, as the upper left corner of the first arrangement shows.

## What the layout asks for

**Of the floorplan** (proposal, docs/chip-floorplan.md is not changed):

1. `itx` square, about 971 x 970 um, not 793 x 1,187. The same area. Overflow by arrangement: the table above.
2. Memories at the edges, their pins inward, none in the middle. The plan keeps metal5 and 6 over a block's memories for the top (`m56_over_macros`), metal1 to 4 are the memory's: no wire of the block passes, so memories in
   the middle are a wall. A second rank needs gaps as wide as the memories themselves.
3. No block pins above a memory: the same rule leaves them no way in.
4. The width goes with the pitch of the power bars, or a memory misses a supply (the check in `plan` finds it).

**Of the RTL** (on paper only, no RTL was changed; whether any of it is needed is said in the result above):

1. *Rounding and clamp selects, a copy for every eight lanes.* The 64 lanes before `wr_lo_r` and `wr_hi_r` take their shift from `col`, `l_lossless` and `l_rowshift`, their clamp from `l_bd`: 943 long nets,
   0.50 m, nearly all upwards. Decoded once and kept in a register for each group of eight lanes, a group is reached by a few wires. A clock later is allowed:
   - `l_lossless`, `l_rowshift`, `l_bd` and the sizes are written in `S_IDLE` at `start` only. A vector is stored in `S_STRM` when `sto_v` is up, which takes a read of the banks and at least one level of the engine
     after `S_GSZ`; in `S_FLAT` at `fcnt` 2.
   - `col` changes with `start`, and with `fin0`, the clock of a pass's last store, when the state goes to `S_GSZ`: the next store is again a read and an engine level away.
   - Seen: at 124,289 stores of two recordings, with 15,135 changes of the selects between them, none differed from its value one clock or two clocks before.
   - Synthesis merges equal registers (`opt_merge`), so the copies need `(* keep *)` or a hierarchy that is kept, and the check that eight are still there belongs into the flow.
   - `S_DC` does not use this path. `coef_data` or a lane's value is chosen by `state` in the same clock, which stays as it is.
2. *One write rotator for both memories* (listed only: too small a gain for its own risk, unless the wires need it). `wr_lo_r` and `wr_hi_r` are turned by 32 for the transpose banks and, separately, by 16 for the residual store. A turn by 32 is a turn by 16 of pairs and then a choice in each pair:
   element b of a pair comes from the other half when `s[4] ^ (b < s[3:0])`. So the residual store's rotator, 68 bits wide instead of 60, serves both. Proven equal to the two rotators of today (ABC; a planted `<=` for `<` is
   found). The rotators alone: 7,861 cells and 13,461 um2 today, 5,835 and 10,460 shared: **3,000 um2 or 3,760 NAND2 less**, of the block's 395,000 um2. Its wires: today's rotators have 9,280 multiplexer outputs, the shared
   one 5,440. 1.17 m of long wires hang on these rotators; how much of it goes was not measured.
3. *`tx_sz` to `t_less`*, from port to port without a register: the figure with extracted wires is still to come.

