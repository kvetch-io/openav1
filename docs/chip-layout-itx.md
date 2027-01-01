# Blocks laid out: `itx2d` and eight more (K60-297)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

A block is taken from its synthesised netlist to finished metal: memories with an outline, power, placement, clock tree, wires, design rules, timing with the real wires, and a check that the
logic is still the same. Nangate45 (FreePDK45), 330 MHz (3.03 ns), typical corner. A trial: Nangate45 is not a process anybody makes chips in.

**Finished means all of:** 0 marks of the second rule checker (KLayout), setup and hold met on extracted wires with the real clock tree, no output over its maximum capacitance, and the final netlist shown to be the same logic.

**Hold met inside the block, and at its pins against an assumed neighbour; between blocks it is shown at the top.** A block's outputs are held for a reader that needs no hold time; a memory needs some ([below](#hold-between-blocks-to-be-shown-at-the-top)).

**State, 2026-12-31.** Finished at 3.03 ns: `itx2d`, `ipred`, `sr_stream`, `cdef_dir`, `msac`, `blk_syntax`, `mc_filt`, a whole tile engine in one piece ([below](#a-whole-tile-engine-laid-out-flat)), and `mf_project`, the small one the chain was proven on. `itx2d` has the least to spare: +0.109 ns.

**With an allowance for variation across the chip only two of them pass: `cdef_dir`, laid out with it, and `msac`.** All others miss hold, `itx2d` also setup ([below](#with-variation-across-the-chip)). "Finished" and "met" on this page mean without it where nothing else is said.

`mc_filt` and `cdef_dir` are of batch 40's netlist 55fb240b-rc16-rep (the synthesis flow of K60-309). That netlist was run in lockstep with the RTL before it was mapped to gates: 1,625,170, 852,694 and 277,466 clocks, 0 differences, among them 36 scaled blocks, three of 128 x 128 with two references. `mc_filt` needed one round of mending: 12 marks, 6 corners filled.

**None of this is a figure for the whole decoder.** Each block stands alone, with assumed times at its pins (table below). The long wires between blocks are not in it; docs/chip-floorplan.md estimates those.

## What it asks for before the freeze

**Of the RTL: nothing.** No finished block misses 330 MHz, and none needed a change. Three things stay on the list as levers, not as requests:

1. *Copies of `itx2d`'s rounding and clamp selects for every eight lanes.* The longest path of the finished block starts at the register `col`: 18 of its 38 cells are buffers that spread it over the 64 lanes, 1.180 of 2.812 ns. Allowed a clock later
   (124,289 stores of two recordings: none differed). Not needed at 330 MHz.
2. *One write rotator for both of `itx2d`'s memories*: 3,760 NAND2 less, proven equal to the two of today. Too small a gain for its own risk.
3. *`tx_sz` to `t_less`*, from port to port without a register: 0.872 ns inside the block on extracted wires (measured on the square run). Whoever joins them outside has 2.16 ns for the way there and back.

**Of the floorplan: it had to change, and has.** Several parts were drawn smaller than what they hold, and none of the blocks below in the outline it was laid out in ([chip-floorplan.md](chip-floorplan.md#where-it-stands-batch-39-eb990c1c-2026-12-31)). The plan now takes the finished blocks with their outlines and pins; the die grows
from 67.9 to 70.7 mm2, and the thinnest crossing between blocks goes from +0.505 to +0.375 ns. Three rules besides:

1. **No pin of a block above a memory at its edge.** The plan keeps metal5 and 6 over a block's memories for the top (`m56_over_macros`), metal1 to 4 are the memory's: such a pin has no way in. `mc_filt`, same outline and memories, the version before K60-300: pins anywhere, 66,073 wires
   over the tracks after 50 rounds, 28,430 of 29,290 places without a single track; all pins on the upper side, a neck between the memories at 900 to 1,060 um; **pins on all edges that no memory covers: 0**.
2. **Memories at the edges, pins inward, none in the middle**: they are a wall (table under `itx2d`).
3. **The width goes with the 39.4 um pitch of the power bars**, or a memory misses a supply. The check in `plan` finds it.

**Of the flow:** synthesis' buffers out before placement, measured capacitances instead of `setRC.tcl`, 20 % to spare on every load. These three, not the design, took `itx2d` from 43,569 wires over the tracks and -0.031 ns to finished.

## Results

Setup and hold from extracted wires (OpenRCX) and the real clock tree. "Inside" is the longest path between two registers or memories of the block; it does not depend on the assumed times at the pins.

| block | outline um | cells mm2, memories mm2 | used beside memories | routed wire m | setup ns | hold ns | **with derates**: setup, hold ns (ends missed) | inside ns / MHz | KLayout, over capacitance, late ends | same logic |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| **`itx2d`** | 793 x 1,187 | 0.396, 0.109 | 48.2 % | 8.06 | **+0.109** | +0.033 | **-0.173 (223), -0.080 (533)** | 2.921 / 342 | 0, 0, 0 | yes |
| `ipred` | 793 x 799 | 0.205, 0.015 | 33.6 % | 3.25 | +0.392 | +0.047 | +0.161, **-0.055 (571)** | 2.638 / 379 | 0, 0, 0 | yes |
| `mc_filt` | 832 x 2,087 | 0.324, 0.674 | 30.9 % | 5.79 | +0.199 | +0.038 | +0.095, **-0.083 (1,426)** | 2.421 / 413 | 0, 0, 0 | yes |
| `sr_stream` | 316 x 764 | 0.042, 0.099 | 30.6 % | 0.65 | +0.970 | +0.030 | +0.927, **-0.042 (50)** | 1.689 / 592 | 0, 0, 0 | yes |
| `cdef_dir`, laid out with derates | 532 x 532 | 0.148, none | 53.5 % | 1.69 | +0.266 | +0.081 | **+0.139, +0.033** | 2.498 / 400 | 0, 0, 0 | yes |
| `msac` | 219 x 218 | 0.024, none | 52.2 % | 0.19 | +0.591 | +0.063 | +0.480, +0.035 | 1.977 / 506 | 0, 0, 0 | yes |
| `blk_syntax` | 720 x 760 | 0.129, 0.259 | 46.2 % | 2.50 | +0.307 | +0.054 | +0.195, **-0.034 (114)** | 2.324 / 430 | 0, 0, 0 | yes |

The tile engine in one piece ([below](#a-whole-tile-engine-laid-out-flat)): +0.117 and +0.029 ns; with derates **-0.072 (15 ends, all at inputs, whose times are assumed; register to register +0.043) and -0.096 (2,694)**. With the inputs' real times no input is late ([pins](#the-pins-with-real-times)).

**Pushed further, at 2.30 ns (435 MHz),** three blocks were tried once, not finished (slacks at pins still with the estimated arrival, [below](#the-neighbours-clock)): `msac` misses by 0.021 ns (4 ends), register to register 1.844; `cdef_dir` by 0.263 (464 ends, from the assumed 1.0 ns at its inputs), inside 2.310; `blk_syntax` by 0.014 (3 ends), inside 2.094,
with 4 KLayout marks and 2 outputs over their capacitance left. So these three have room above 330 MHz, `itx2d` has next to none.

`itx2d` step by step:

| | setup slack ns | hold slack ns | violations |
|---|---:|---:|---:|
| synthesised, no wires | 0.135 | 0.050 | 0 |
| placed, wires estimated | 0.105 | 0.050 | 0 |
| clock tree | 0.114 | 0.050 | 0 |
| global routing, repaired | 0.096 | 0.050 | 0 |
| **routed, wires extracted** | **0.109** | **0.033** | **0** |

(0.135 without wires is a path through the pins with their assumed times, not the block's own, which has 1.205 to spare there.) Clock arrival 0.74 ns on average, estimated; 0.77 extracted.

Before layout, the same blocks (ns, no wires / with the wire-load model):

| block | inside the decoder's netlist | alone, as synthesised for the layout |
|---|---:|---:|
| `cdef_dir` | 2.215 / 2.356 | 1.961 / 2.086 |
| `msac` | 2.212 / 2.359 | 1.533 / 1.633 |
| `blk_syntax` | 2.156 / 2.299 | 1.784 / 1.910 |
| `itx2d` | 2.084 / not taken | 1.825 / 1.959 |

**Where the longest path goes** (extracted wires, real tree, 3.03 ns). Wires themselves are a small part; what they cost sits in the buffers that drive them.

| block | register | gates | buffers | wires |
|---|---:|---:|---:|---:|
| `itx2d` | 0.122 | 1.338 (20) | 1.180 (18) | 0.172 |
| `ipred` | 0.147 | 1.587 (28) | 0.753 (12) | 0.116 |
| `mc_filt` | 0.114 | 1.923 (32) | 0.158 (2) | 0.030 |
| `sr_stream` | 0.175 | 1.056 (21) | 0.317 (4) | 0.015 |
| `cdef_dir` | 0.117 | 2.102 (36) | 0.138 (2) | 0.031 |
| `msac` | | 1.424 | 0.369 | 0.013 |
| `blk_syntax` | 0.182 | 1.567 (28) | 0.533 (6) | 0.037 |

## What the wires cost: five ways to count them

The same placed netlist, the same clock tree, only the model of the wires changes. Longest path in ns.

| wires | `itx2d`, first run (square) | its outputs over the maximum | `itx2d`, finished | `ipred` | `blk_syntax` | `msac` | `cdef_dir` |
|---|---:|---:|---:|---:|---:|---:|---:|
| none | 2.140 | 0 | 2.302 | 2.147 | 2.037 | 1.795 | 2.129 |
| wire-load model of the library | 2.318 | 76 | 2.495 | 2.360 | 2.289 | 2.011 | 2.260 |
| from the placement, OpenROAD's `setRC.tcl` | 2.929 | 20 | 2.737 | 2.524 | 2.276 | 1.963 | 2.449 |
| from the placement, capacitance as measured here | 3.112 | 1,082 | 2.879 | 2.664 | 2.411 | 2.004 | 2.540 |
| **extracted from the finished metal** | **3.061** | **1,516** | **2.921** | **2.638** | **2.324** | **1.977** | **2.498** |

- **The wire-load model is 2 % off for the small blocks (`msac`, `blk_syntax`), 10 % for `cdef_dir`, 11 % for `ipred`, 15 to 24 % for `itx2d`, always too fast except on `msac`.** It knows nothing of the distance across a block of a millimetre.
- **`setRC.tcl` has 1.22 times too little capacitance** (125,120 nets above 5 um; metal2 to 6: 1.24, 1.24, 1.26, 1.17, 1.08; measured 0.103, 0.129, 0.150, 0.128, 0.123 fF/um). Its resistance is right to 1.3 %. The flow now uses the measured
  values (`rc_measured`), and repairs with 20 % to spare on every output's limit (`cap_margin`).
- That was the cause of the 1,516 outputs over their maximum: the repair believed they were within it, and 918 of them show when the measured values are used. With them and the 20 % the finished run had 1. Half are over by 9 % or less, 90 % by 21 % or less, the worst by 54 %.

## `itx2d`: buffers, not pins, not the outline

The first runs of this block had more wires than tracks. The cause was neither its pins nor its outline.

Synthesis had put buffers into the netlist before anything had a place. The placer then has to serve them. Taking them out before placement (`drop_buffers`) and letting the placer buffer what it placed:

| wires over the tracks, first solution of the global router (square outline) | 50 / 25 % kept back | 30 / 20 % |
|---|---:|---:|
| with synthesis' buffers | 250,964 | 43,569 |
| without them, same pins | 45,641 | 12,614 |
| without them, pins spread over all sides | 63,307 | 14,242 |

"Kept back" is the share of the tracks on metal2 and 3 / on metal4 to 6 that the global router leaves to the detailed one. The wire goes from 11.73 to 9.39 m. **Do the same for every block, and for the decoder: its published 5.417 M NAND2 hold 0.135 M of such buffers;
the repair after placement adds 0.534 M (+9.9 %, commit df569ef).**

![with synthesis' buffers and without](chip-layout/itx2d-buffers.png)

![placed](chip-layout/itx2d-placed.png)
![crowding after global routing, 100 % is dark red](chip-layout/itx2d-crowding.png)
![routed](chip-layout/itx2d-routed.png)
![the edge of a memory, routed](chip-layout/itx2d-memory-edge.png)

**The outline of the plan of that time (`s70`) stays for this block.** Without the buffers both route with nothing over the tracks: 793 x 1,187 um with 9.73 m of wire, +0.095 ns setup and +0.029 ns hold after global routing; 971 x 970 um with 9.67 m, +0.102 and +0.030 ns. An earlier version of this page asked for the square; that is withdrawn.

**Where the memories stand still matters.** Measured with the buffers in, so the numbers are too high, but the order holds (same area unless said):

| outline um | memories | 50 / 25 % | 30 / 20 % |
|---|---|---:|---:|
| 793 x 1,187 | two columns at the edges (the plan) | 334,048 | 125,044 |
| 793 x 1,187 | four columns, two of them in the middle | 503,228 | 244,813 |
| 881 x 1,070 | four columns | 417,383 | 172,301 |
| 971 x 970 | four columns | 408,484 | 181,112 |
| 971 x 970 | edges, five a side in a second rank | 284,035 | 62,252 |
| the same, cells spread | the same | 264,441 | 52,449 |
| the same, cells spread | the same, 40 um between those of the second rank | 252,575 | 52,918 |
| 1,010 x 1,026 (+10 % area) | edges, second rank close together | 210,330 | 37,926 |
| 1,010 x 1,026 (+10 % area) | edges, second rank with gaps | 200,692 | 33,046 |

### `col` in three registers (K60-305, 2026-12-31)

`col` says whether the row or the column pass runs. In the finished layout of `itx2d` with scan chains, timed with the derates of [chip-corners.md](chip-corners.md), all 109 late ends began at this one register: 92 through the
length of the pass (`n_l`, worst -0.153 ns), 17 through the shift on the write path (-0.056). Half of such a path went into the buffers of `col`'s net. Since then `col` has two copies, `col_n` (length and class of the pass) and
`col_w` (write path), set at the same edge (`rtl/copy_ff.sv`: a module, because yosys merges equal registers). In the mapped netlist they are two more flip-flops, 16,180 -> 16,182.

Before and after, one layout each: same order of cells (5), density 0.52, derates on, no test logic, 3.03 ns. Clock tree built, **wires estimated, not routed**. Worst slack in ns:

| paths | before | after |
|---|---:|---:|
| from `col` and its copies | 0.021 | 0.118 (`col_w`), 0.135 (`col_n`), 0.533 (`col`) |
| from other registers, to registers and memories | 0.129 | 0.124 |
| from `res_buf`, 1.0 ns after the clock at the pin | -0.078 | 0.077 |
| from any input pin, `res_buf` at 0.45 ns | 0.403 | 0.613 |
| hold, all | 0.050 | 0.049 |

- `col` is now level with the other registers. Its gain may be larger: the repair stops at about 0.10 ns of margin.
- With that pin time the block's worst end is 0.021 before and 0.118 after. The late ends at `res_buf` were the 1.0 ns assumed for a pin without a known driver, not `col`'s doing. Its driver is a register of `recon_top` (`a_buf`): 0.114 ns at the pin in 55fb240b's decoder, times 1.32 for real wires, 0.18 for the
  wire between the blocks (the figure of `tx_sz`, not measured for this pin) and 0.10 for the clock make 0.43.
- Placed, estimated wires, no clock tree, there was no gain: from `col` 0.135 before, 0.103 after. Both are at the repair's margin.
- It is one sample of each. The layout that showed the fault was routed and had scan chains; a routed one with the copies is still to come.

In simulation `itx2d` compares the copies with `col` in every clock from the first reset; the nightly's `itx2d_copy` loses each of them in turn.

## What is assumed

**Times at the pins.** The results at the pins depend on them; "inside" does not.

| block | input arrives after the clock | output is needed before the clock | from |
|---|---:|---:|---|
| `itx2d`, `cdef_dir` | 1.0 | 1.0 | assumed |
| `msac` | 0.85 | 1.0 | input: decoder 0.577 ns, times 1.32 and rounded up; output assumed |
| `blk_syntax` | 0.3 | 0.5 | assumed |
| `ipred` | 1.55 | 1.0 | input: decoder 1.177 times 1.32; output assumed |
| `sr_stream` | 0.3 | 1.0 | input: decoder 0.220 times 1.32; output assumed |
| `mc_filt` | 0.2 | 2.0 | both: decoder 0.102 and 1.492 times 1.32, rounded up |

Hold: inputs change 0.10 ns after the clock at the earliest, outputs may change at once. "Decoder" is the netlist of the whole decoder (928c6df), timed without wires. There two of the assumptions are too kind: the longest path into `itx2d` has spent 1.662 ns when
it enters (0.260 more inside), into `blk_syntax` 1.165 (0.940 inside). As whole paths they are short: **the longest path from register to register across the pins of any of these blocks is 2.138 ns** (into `msac`). The finished blocks' own paths grew by 1.10 to 1.27 times from no
wires to extracted ones; 1.32 times 2.138 is 2.82 ns, within 3.03. The long wires between blocks come on top and are not in that.

### The pins with real times

Calculated 2027-01-01 with `tools/chip_pin_times.py`, for the four blocks whose times were assumed and which the whole decoder's netlist has in this form: the neighbour's gates from 55fb240b (factor 1.32 for the wires inside it), the wires of plan `b41t`, derates on both sides. Worst slack in ns, pins that miss in brackets. The tile engine against the worst of its four places.

| block | | setup, clocks at the same moment | hold | setup, neighbour's clock 0.13 off | hold |
|---|---|---:|---:|---:|---:|
| tile engine | in | +0.083 (0) | +0.035 (0) | -0.047 (1: `rst`) | -0.095 (338) |
| | out | +0.272 (0) | -0.041 (37) | +0.142 (0) | -0.171 (220) |
| `mc_filt` | in | +0.556 (0) | +0.047 (0) | +0.426 (0) | -0.083 (235) |
| | out | +0.664 (0) | -0.046 (30) | +0.534 (0) | -0.176 (343) |
| `ipred` | in | +0.792 (0) | +0.002 (0) | +0.662 (0) | -0.128 (103) |
| | out | +0.022 (0) | +0.027 (0) | -0.108 (1: `rd_set`) | -0.103 (189) |
| `sr_stream` | in | +0.028 (0) | +0.010 (0) | -0.102 (1: `out_ready`) | -0.120 (102) |
| | out | +0.377 (0) | +0.073 (0) | +0.247 (0) | -0.057 (64) |

So the tile engine's 15 late inputs came from the assumed times. Early outputs remain, 37 and 30 pins (under the assumed times 13 and 238), and many more pins are early once the clocks differ: that is the hold buffers the next layouts put in. 0.13 ns is half of what the tree is allowed
([chip-floorplan.md](chip-floorplan.md#the-clock-between-the-blocks-calculated-2027-01-01)). The layout files of the tile engine, `sr_stream` and `itx2d` have such times now, with 0.175 ns instead of 0.13 (the crossings are made for 0.35); the finished layouts were made without them. They are to be made again from the frozen netlist.

- **Memories** (`tools/chip_lay_macros.py`): outline from the area model of `synth/chip/sram_lib.py`, the one behind area and timing, rounded up to rows and tracks. Signal pins on one long side,
  on metal3; metal1 to metal4 blocked inside. Supplies on metal4. The macro has no contents: nothing inside it is checked.
- **Metal**: a block uses metal1 to metal6; metal7 and up are the top level's. Metal5 and 6 over a block's memories are the top's too (`over_macros 1`), except in `blk_syntax`, which is itself a part of a larger block.
- **A memory's hold time, 0.05 ns**: a value put in by hand, on every input. Setup and access time come from the area and timing model, this one from nowhere. The real process' memory compiler replaces it. The skew of 0.10 ns between blocks is assumed as well, until the chip has a clock tree.
- **Clock**: ideal at the block's pin, no uncertainty, no variation between cells. One corner.
- **Antennas**: 300:1 in each metal, no limit once a diffusion is connected, FreePDK45's rule. Nangate45's files carry no antenna data, so OpenROAD's own "0 violations" was empty. Gate and
  diffusion areas come from the cells' drawings; 0.1 um2 for the diode cell, 0.052 and 0.13 um2 for a memory's pins are assumed.
- **Not checked**: the transistor layers' rules (the cells are the library's), voltage drop, other corners, crosstalk.

## With variation across the chip

Two cells of one chip are never equally fast. The usual allowance: the late path is counted slower, the early one faster, whichever way that hurts. No figure exists for Nangate45, so those of a published 28 nm flow are used: late cells 1.05, late wires 1.19, early cells and wires 0.90, setup and hold times 1.10 ([chip-corners.md](chip-corners.md), with the source). The part of the clock
tree that both registers share is not counted against itself. The neighbour's clock at the pins is a fixed number and gets no allowance, so at the pins only this block's half is counted.

**Since 2027-01-01 `lay.tcl` repairs with these derates on** (`--set 'derate 0'` for a comparison). Every finished block gets both lines, `routed` without and `derated` with them. The blocks made before were not repaired for it; all but `msac` miss hold.

**What it costs, on `cdef_dir`,** same netlist, same outline, up to the repaired global route: 45 hold buffers instead of 40, cells 148,131 instead of 148,139 um2, so nothing that can be told from chance. The block has no memory and a tree of 0.4 ns. Blocks with trees twice as long and 1,400 to 2,700 early ends today (`mc_filt`, the tile engine) will pay more; that is not measured.

**`itx2d` misses setup because of one register.** All late ends start at `col`, which says row or column pass: with its paths left out the block has +0.142 ns from register to register, +0.097 at the pins, and no late end.

- A late path holds 19 buffers on average, 1.28 ns of it, and 0.20 ns of wires. `col` drives a large part of the block.
- Its clock and the receivers' come from two trees that part behind the first buffer, one of them lengthened by ten delay buffers. Only 0.010 ns is shared, so the derates of the two clocks alone take 0.12 ns.
- **What would help:** copies of `col` (RTL, being tried), or an earlier clock at this one register: 0.173 ns at least, the paths into it have 1.651 to spare, hold behind it 0.145, so a few small buffers there. Not tried. The flow has no option for it; the register's clock pin would be hung on a higher branch after the clock tree.
- **What would not:** a larger outline or a lower density. 48 % of the area beside the memories is used, and wires are not where the time goes.
- Its 533 early ends are spread over 472 registers, 49 of them worse than 0.05 ns: work for the hold repair.

## The neighbour's clock

A block's pins are timed against an imagined neighbour whose clock arrives when this block's own tree does on average. **Until 2026-12-31 that average was taken from the estimated tree and kept after extraction.** The extracted tree is up to 0.085 ns earlier (`itx2d`'s is 0.028 later),
so pins were judged against the wrong moment. Paths inside a block do not depend on it. All timed again from their extracted wires (`--stages time`), in ns, ends below 0 in brackets:

| block | arrival ns, estimated / extracted | inside setup, old = new | inside hold, old = new | pin setup, old | new | pin hold, old | new |
|---|---:|---:|---:|---:|---:|---:|---:|
| `itx2d` | 0.741 / 0.769 | +0.109 (0) | +0.033 (0) | +0.132 (0) | +0.132 (0) | +0.058 (0) | +0.086 (0) |
| `ipred` | 0.626 / 0.584 | +0.392 (0) | +0.047 (0) | +0.367 (0) | +0.409 (0) | +0.042 (0) | +0.059 (0) |
| `sr_stream` | 0.438 / 0.421 | +1.341 (0) | +0.030 (0) | +0.970 (0) | +0.970 (0) | +0.065 (0) | +0.048 (0) |
| `cdef_dir`, first layout | 0.473 / 0.438 | +0.622 (0) | +0.024 (0) | +0.122 (0) | +0.157 (0) | +0.025 (0) | +0.059 (0) |
| `msac` | 0.285 / 0.267 | +1.053 (0) | +0.071 (0) | +0.573 (0) | +0.591 (0) | +0.067 (0) | +0.063 (0) |
| `blk_syntax` | 0.498 / 0.475 | +0.706 (0) | +0.054 (0) | +0.307 (0) | +0.307 (0) | +0.039 (0) | +0.062 (0) |
| `mf_project` | 0.304 / 0.295 | +1.571 (0) | +0.044 (0) | +1.166 (0) | +1.175 (0) | +0.062 (0) | +0.053 (0) |
| `mc_filt`, version before K60-300 | 0.955 / 0.895 | +0.539 (0) | +0.005 (0) | +0.253 (0) | +0.193 (0) | -0.012 (1) | +0.048 (0) |
| `mc_filt`, batch 39 | 0.962 / 0.886 | +0.680 (0) | +0.005 (0) | +0.316 (0) | +0.240 (0) | -0.055 (55) | +0.021 (0) |
| `mc_filt`, 55fb240b `-rep` | 0.922 / 0.861 | +0.609 (0) | +0.038 (0) | +0.260 (0) | +0.199 (0) | -0.006 (42) | +0.055 (0) |
| `cdef_dir`, with derates | 0.431 / 0.400 | +0.532 (0) | +0.081 (0) | +0.235 (0) | +0.266 (0) | +0.111 (0) | +0.120 (0) |
| `tile_syntax` flat | 0.965 / 0.881 | +0.306 (0) | +0.029 (0) | +0.033 (0) | +0.117 (0) | -0.015 (3) | +0.069 (0) |

"Pin" is the worst of inputs, outputs and paths straight through. **How the table was checked:** the assumed arrival moved by 0.050 ns more, on each of the ten: the slack at inputs and outputs moves by 0.050, setup and hold in opposite directions, inside and straight through by nothing.

- **No finished block misses a setup or a hold at its pins.** No miss of the old reckoning was a real shortfall: all of them, 1 and 3 ends here, 57 in `mc_filt` before its repairs and 44 in the engine's first layout, are outputs that only the imagined neighbour's clock made early.
- **It is still an assumption.** The real neighbour's clock comes from the top's tree, which does not exist yet. `mc_filt`'s outputs bear a neighbour 0.055 ns later than the average; 0.10 ns of skew is more than any block has at all its pins. That is what the next section leaves to the top.
- `tile_syntax`: `rst` is assumed at 0.4 ns; it has 0.227 ns to spare, so it may arrive at 0.62.

## Hold between blocks, to be shown at the top

A block's outputs are held to the clock's edge at the mean arrival of its own tree, [extracted](#the-neighbours-clock): the reader has the same clock, no hold time and nothing in front of its register. Where that fails and the reader is known, the block's `.tcl` names
what the reader really adds (`out_min_of`), and pins nobody reads (`unread`). Skew between two blocks, 0.10 ns assumed, is in neither; the wire between them helps and is not counted. These ends therefore wait for the top:

| block | pins | after the clock's edge, on extracted wires | behind the pin, over the register's hold time | left at equal clock | with 0.10 ns of skew, before any wire |
|---|---|---:|---:|---:|---:|
| `mc_filt` | `h_buf_busy[1:0]` to the reference fetches | +0.160 | 0.027 | 0.187 | +0.09 |
| `mc_filt` | `h_seq[2:0]` to the luma reference fetch | +0.137 | 0.044 | 0.181 | +0.08 |
| the engine, flat | `rec_w` to the event stores | 0.086 | -0.050 | 0.036 | **-0.06** |
| the engine, flat | `tx_rec` to the event stores | 0.109 | -0.020 | 0.089 | **-0.01** |

The engine's readers are memories, which want their inputs held for 0.05 ns (assumed in the memories' models). **"No hold time" is therefore too kind for any output that ends in a memory.** Which outputs of the finished blocks do (`bin/chip_hold_out.sh`, netlist of e73c0fad, before the last changes of the RTL; no wires; one of the four engines, the others are copies):

| block | output signals | with less than nothing in front of the reader | of them into a memory | the worst, ns | where |
|---|---:|---:|---:|---:|---|
| `blk_syntax` | 1,479 | 923 | 248 | -0.050 | addresses of the motion field, vector and saved-context memories |
| `sr_stream`, first of each plane | 101, 102, 102 | 3, 3, 3 | 3, 3, 3 | -0.027 | |
| `sr_stream`, second of each plane | 88, 48, 48 | 82, 44, 44 | 82, 44, 44 | -0.050 | line and tag of the strip buffer |
| `cdef_dir` | 30 | 3 | 3 | -0.050 | `dw_info` |
| `mc_filt`, two instances | 116, 374 | 43, 19 | 0 | -0.023 | registers right behind the pin |
| `ipred` | 203 | 10 | 0 | -0.020 | registers right behind the pin |
| `itx2d` | 313 | 8 | 0 | -0.021 | registers right behind the pin |
| `msac` | 254 | 0 | 0 | +0.013 | |

"In front" is the delay of the gates behind the block's pin, less what the register or memory wants its input held for. How late the pin itself is, and the wire, come on top and help: the table names candidates, not violations.
Hold is met inside those blocks; between blocks it is shown at the top.

**Rule for the top.** A signal that goes from a block's pin into a memory reaches the memory no earlier than 0.18 ns after the clock's edge: 0.10 ns of skew, 0.05 ns of hold time of the memory, 0.03 ns of margin (the margin every block is repaired with). What the pin and
the wire do not bring, small buffers at the top do, where the distance is known; none go into the blocks for it. For a register instead of a memory: skew, the register's own hold time and the same margin.

`mc_filt`'s five pins are the only ones of the finished blocks whose hold counts on what is behind them. **The 0.044 ns behind `h_seq` belongs to the netlist 55fb240b-rc16-rep**; the older flow's netlists had 0.092 there and 0.027 behind `h_buf_busy`, where this one has 0.044. The layout is held for the smaller of each. Any new netlist has to be read again (`bin/chip_hold_out.sh`).
In the layout of batch 39 both pins left before the clock's edge (-0.006 and -0.014 ns) and would have missed with 0.10 ns of skew; with hold planned at 0.070 they no longer do, even without what is behind them. Until 2026-12-31 this table said 0.058 behind `h_buf_busy`: that is bit 0's, bit 1 has 0.027.
It also counted from the estimated arrival, which made every output look too early, the engine's by 0.085 ns.
`mc_filt`'s `out_pix4_b` (40 pins) has no reader: `recon_top` leaves it open. The column "behind the pin": OpenSTA over the netlist of e73c0fad, no wires. Batches 38 (197b5aae) and 39 (eb990c1c) give the same list: the same outputs short into memories, none new.

## The reset

One gate drives the reset of the whole decoder: `rst = !aresetn || ctrl[0]` in `dec_host`, no register behind it, no copy in any block. It leaves the host 0.187 ns after the clock and goes to 38 units of the cut. All but the engines need 0.93 ns or less
of the clock and have at least +1.22 ns left on slow wires. The engines need 1.8 ns in the netlist, 2.06 ns in the layout of the engine below.

| engine 0, 6.3 mm from the host, 0.10 ns of skew | slack ns |
|---|---:|
| slow wires around the blocks | **-0.44** |
| metal7/8 over the blocks, wire assumed in the plan | +0.23 |
| metal7/8, wire routed and extracted (0.212 ns) | **about +0.47** |
| a register near the engine, `rst_e <= !aresetn \|\| next ctrl[0]`, slow wires | about +0.7 |

These are sums of the layout's path and the plan's wire, not a timing run of both together. The register keeps every clock of `ctrl[0]`; after power-on the decoder leaves `aresetn` one clock later than the host. It is to go into the RTL (K60-289).
**`aresetn` itself is not timed in any of these figures**: no port has an input delay. At 0 ns and without wires it has 1.26 ns left through the gate, so it has to come from a register beside the host.

## Fourteen crossings of the floorplan, as real wires

2,239 signals between the parts of the plan (netlist of e73c0fad), 0.4 to 8.9 mm long, with repeaters where cells can stand, routed in detail over the plan and extracted (`bin/chip_wire_trial.sh`). 0 violations, 0 cells over a limit. 98 % of the 7.38 m of wire is on metal7 and 8, the rest are stubs on metal5 and 6.
Power bars as in OpenROAD-flow-scripts on metal7, the same assumed on metal8: with the 20 % kept back they take 30 % of the two layers.

| crossing | signals | longest mm | wire measured, longest ns | assumed in the plan ns | least slack in the plan ns | the same with this wire measured ns |
|---|---:|---:|---:|---:|---:|---:|
| engine 0 to the merge | 352 | 3.61 | 0.215 | 0.243 | +0.512 | +0.597 |
| merge to reconstruction | 881 | 3.83 | 0.269 | 0.122 | +0.558 | **+0.511** |
| to the luma motion fetch (`mi_store`) | 103 | 3.76 | 0.161 | 0.187 | +0.567 | +0.701 |
| the row store's answer | 250 | 8.73 | 0.464 | 0.444 | +1.179 | +1.243 |
| the row store to the V chain | 160 | 8.86 | 0.593 | 0.383 | +2.062 | +1.852 |
| reset to engine 0, need from the netlist | 1 | 4.95 | 0.212 | 0.422 | +0.722 | +0.932 |

At 3.03 ns, 0.10 ns of skew taken off, the other wires of a path as the plan has them on metal7/8. The rest of the fourteen have more. Around the blocks on the lower layers the same paths missed by up to 0.28 ns; **on metal7 and 8 all of these are met, the thinnest by +0.51 ns. That is with 2,239 signals routed, of 15,702 that cross between parts; with every neighbouring track taken it would be about +0.3 ns (an estimate, below).** A wire with its repeaters takes 0.043 to 0.051 ns a mm in the median, the plan
assumed 0.067.

**Is there room for all of them?** Global route of all 15,702 signals over the floorplan, netlist e73c0fad (`bin/chip_top.sh`, stage `all`). Metal7 and 8 carry a power grid (1.4 um bars every 30 um) and 20 % of their tracks are kept back; on metal5 and 6 half the tracks are assumed to be free, not measured. No repeaters are in it, and it is a global route: it counts tracks, it draws no wires.

| layer | used, first plan | over its tracks (router's total) | used, second plan | over its tracks |
|---|---:|---:|---:|---:|
| metal5 | 14.6 % | 91,563 | 14.4 % | 32,605 |
| metal6 | 12.4 % | 2,465 | 12.0 % | 1,090 |
| metal7 | 14.1 % | 523,642 | 10.3 % | 30,001 |
| metal8 | 3.0 % | 863 | 2.7 % | 478 |

**The first plan does not route.** Tracks are plenty over the whole die, but 12,544 of the router's cells ask for more than they have, most of them in a strip along the lower edge of the tile engines (y 6.48 to 6.76 mm). The signals named most often there are the frame settings: 1,023 wires from each of the two register copies (`cpe0`, `cpe1`), each copy serving two engines. The plan had each copy inside one engine and the pins of all four engines on the same side, so these wires left at the bottom and ran sideways to the next engine. That is the floorplan's fault, not the RTL's.

**The second plan** mirrors every second engine (the layout is still one) and turns the frame-setting pins to the gap between the two engines of a pair, where the register copy is to stand. Metal7 is then over by 30,001 instead of 523,642, by at most 5 tracks in one cell instead of 38; 11,239 cells are still over. **It does not route either.** What is left lies over intra prediction and the transform and belongs to neither: intra prediction stands between the host and all that is left of it. By count of tracks beside power and reserve, metal7 has room for about 885 wires over that block; 773 run there, and 181 more on what is open of metal5. They are reference data from the host to the line buffers, events and read-back from the merge, engine 3's records. Intra prediction itself has 312 signals, all with reconstruction.

**The third plan** also moves intra prediction to the left of the merge, so that host and merge are neighbours, and routes the 109 signals that are late on the lower layers first and alone on metal7 and 8 (0 over), the rest around them. Over the tracks: metal5 12,830, metal6 615, metal7 21,108, metal8 214, in 10,635 cells, nearly all by one wire. The move costs two paths from engine 0 0.085 ns on the plan's slow wires. On metal7 and 8 it costs next to nothing: the fourteen crossings routed in detail on this plan too (0 violations, extracted) have at least +0.471 ns at 3.03 ns with 0.10 ns of skew, merge to reconstruction again; engine 0 to merge has +0.646 (+0.645 on the second plan), the farthest answer of the row store +1.203.

Those two plans were stopped after 3 rounds of the router. **With 20 rounds (2 h 13 min) the third plan is left with 670 crowded cells instead of 10,635**: over the tracks metal5 236, metal6 272, metal7 17,673, metal8 97. (The router counts twice: its totals are by layer, its list of crowded cells by direction, metal5 and 7 together. By the list the excess is 863 wires; metal7's total is high because it is over in places where metal5 beside it is not.) So there was room over intra prediction and at the host, and the router needed the time. **It is still not a clean route:** more than half of the excess, 454 of 863, sits on one small block, the motion field projection: 811 pins around 222 x 41 um. It has to stand among the host's cells, not as a block of its own; the plan for the final netlist has it so. Next are the DRAM ports' wires over the luma restoration block (154); the plan assumes these ports on the right edge of the die.

**The same on batch 39 (eb990c1c, 2026-12-31; its lockstep passed: 1,625,170 clocks, 0 with differences), with parts that hold what they have.** Everything by `bin/chip_top.sh`. A first run of the same day had a plan in which some parts were smaller than their contents and the finished blocks had other outlines than their
layouts ([chip-floorplan.md](chip-floorplan.md#where-it-stands-batch-39-eb990c1c-2026-12-31)); its figures stand beside the new ones to show what that hid. In the new plan the finished blocks have the outlines and the pins of their layouts, each copy mirrored for the shortest wires.

| crossing | longest mm | wire ns, longest | **least slack ns**, 3.03 ns with 0.10 of skew | faulty plan: longest mm | faulty plan: slack |
|---|---:|---:|---:|---:|---:|
| merge to reconstruction | 4.45 | 0.408 | **+0.375** | 3.24 | +0.505 |
| engine 3 to merge | 7.04 | 0.334 | **+0.493** | 2.36 | +0.746 |
| engine 0 to merge | 4.55 | 0.202 | +0.645 | 3.90 | +0.675 |
| reconstruction to luma's mode store | 3.33 | 0.159 | +0.711 | 3.62 | +0.706 |
| reconstruction to merge | 3.89 | 0.297 | +0.745 | 3.42 | +0.805 |
| reconstruction asks the row store | 1.50 | 0.082 | +1.027 | 2.29 | +1.070 |
| the row store's farthest answer to reconstruction | 7.59 | 0.475 | +1.205 | 8.77 | +1.205 |
| the row store's farthest answer to V | 11.49 | 0.746 | +1.711 | 8.85 | +1.966 |
| reset, host to the register at engine 0 | 1.43 | 0.058 | +2.265 | 6.60 | +2.048 |

Fourteen crossings with 2,240 signals, routed in detail on metal7 and 8 and extracted: **0 violations in both plans.** The five not listed have +1.387 or more. All wires of the top together, from the global route: 33.0 m, longest 17.8 mm (31.3 m and 16.6 mm).

**All 15,075 signals at once: 84 crowded cells of the router's grid, against 5 in the faulty plan**, 82 over by one wire, 2 by two. Global route, 20 rounds, 89 minutes, the 127 signals that are late on the lower layers first and alone on metal7 and 8 (0 over). So this is not a clean route.

| layer | used | over its tracks (router's total) | used, faulty plan | over, faulty plan |
|---|---:|---:|---:|---:|
| metal5 | 9.4 % | 36 | 15.1 % | 3 |
| metal6 | 15.8 % | 11 | 12.5 % | 1 |
| metal7 | 9.6 % | 63,990 | 8.5 % | 13,195 |
| metal8 | 6.7 % | 4 | 2.5 % | 0 |

- **37 of the 84 lie at the host and the edge of the die below it,** and the trial made them itself: it had lined up the die's 2,103 pins from the host's middle to the right, so the DRAM ports' wires ran 1 mm sideways. The pins now stand across from their cells, and these 37 are gone on batch 40.
- **47 lie at the left edge of the column with the line buffers, transform and luma filter.** The signals named most there are the engines' records and definitions, and in 9 cells the same DRAM wires. They stayed on batch 40, 49 of them, for another reason:
- **Batch 40 (55fb240b, same die, the frame settings' registers in their strips): 49 crowded cells,** 46 over by one wire, 3 by two. The trial itself had put the line buffers' 436 wires to reconstruction on neighbouring tracks, 250 um of edge. Pins of blocks not laid out yet now stand up to four tracks apart: 5 cells. With 157 um instead of the plan's gap above the line buffers
  as well: **1, over by one wire.** Not zero. Batch 41's smaller plan has none ([chip-floorplan.md](chip-floorplan.md)).
- Metal7's total is counted by layer; the cell list takes metal5 and 7 together. On batch 38 the difference was wires that bunch on metal7 where metal5 beside them is empty.

**This is a global route: no repeaters, no clock tree, half of metal5 and 6 assumed free.** A detailed route of the whole top has not been done.

**Registers without a place.** Beside each pair of engines stand their copy of the frame settings (1,118 registers, 4,873 cells; 1,023 signals to both engines) and a reset register for each engine, 2,240 registers in all. In this run they have no place: their wires end at the engine's edge, so **the length assumed from them to the engine is zero**. Since batch 40 they have a strip of their own
in the middle of the channel between the two engines, 2,157 x 28 um, a third full, 36 um free on both sides. Estimated from pin to pin: 54 um at the median, 1.6 mm for 10 of the 1,024 signals to each engine, whose pins are on its far edge; 2.6 and 5.8 mm at most from the host to the strips. The die stays as it is.

**New at the edge of the die in batch 39:** `irq` and `idle`, each straight from a register of the host, and `dbg_read_en` into it: three wires among the 2,103 between host and edge.

**Where the DRAM ports stand is the integrator's choice.** About 2,100 wires go between the host and the edge of the die (all the AXI ports and the control port). In this plan the host stands at the lower edge and the ports below it, 1.3 mm of edge. None of the ports has a time yet: what the memory controller needs is open.

**What this does not show:** the neighbours are only these 2,239 signals, not all 15,075. Extracted, the wires have 0.108 fF/um with their repeaters' inputs; with every track of the layer taken it is 0.168 to 0.197. Were every wire slower in that proportion (1.7 times, an estimate), the worst path, merge to reconstruction, would keep about +0.1 ns: thin.

**What it asks of the floorplan.** The trial routed with 3 um of a block's edge for each wire that goes up to metal7/8 (engine 0: 352 signals, 1.1 of its 1.93 mm) and with repeaters two abreast, 5.6 um between rows. Packed 1.4 um apart it kept thousands of violations; how close they may really stand was not
measured. Repeaters need metal5 and 6 free around them, to step aside from the power bars: without that about half of the violations left were pins under a bar.

## A whole tile engine, laid out flat

`tile_syntax` in one piece, 20 memories, `blk_syntax` and `msac` dissolved in it. **A finished block since 2026-12-31**, by all four conditions, with one assumption of weight: **the reset arrives 0.4 ns after the clock**, from a register beside the engine (in the RTL since batch 39; where it stands and how long its wire is, is not laid out).

| | |
|---|---:|
| outline um | 2,157 x 1,523 |
| cells | 151,092, 0.246 mm2 |
| memories mm2 | 1.925 |
| used beside the memories | 18.4 % |
| routed wire m | 4.50 |
| longest path from register to register, extracted | 2.724 ns = 367 MHz |
| setup ns, late ends | +0.117, 0 |
| hold ns, early ends | +0.029, 0 |
| KLayout marks, outputs over their capacitance | 0, 0 |
| same logic | yes |

**Against its two parts laid out alone:** `blk_syntax` has 430 MHz and `msac` 506, the engine 367. Its longest path starts at a register outside both (`u_sq_k`) and ends in `msac`: layouts of the parts cannot show it. Their cells take the same area in the engine as alone, 0.119 and 0.023 mm2, without the buffers.
The rest of the engine was not laid out as blocks, so there is no engine made of separate blocks to compare with.

A first layout (371 MHz) had 10 KLayout marks and 3 outputs over their capacitance. The second, with `rst` at 0.4 instead of 1.0 ns and hold planned with 0.060 instead of 0.030 ns, had 6 marks: one corner, and a via of the power grid that breaks its own rules. A strap of metal5 covers 0.02 um of a memory's
supply there; moving the memory by 1.4 um did not help. **One mending:** the corner filled, the 73 vias taken out by name (`tools/chip_lay_mend.py`; the power grid is whole without them). 3.4 hours on 4 threads, 7.5 GB.

## Room for the test logic

Whether the outlines have room for scan chains and the self-test of the memories: [chip-floorplan.md](chip-floorplan.md#room-for-scan-and-memory-self-test-calculated).

## Which RTL each layout is of

**`mc_filt` and `cdef_dir` are made from 55fb240b-rc16-rep**, the flow of K60-309: each module is synthesised by itself and keeps its gates as long as its text is the same ([chip-repeat.md](chip-repeat.md)). Their layouts stay valid while these sums in `units.tsv` do: `mc_filt` 189f42e06cd1fa1aa6369316104424050a671cd7, `cdef_dir` 4d1eb238f13c61c276c8f77e9eb437e599cc0973.
**All others have the gates of the old flow**; in the new netlist they have other gates (compared by kind of gate, without buffers). `itx2d`, `ipred`, `sr_stream` and the tile engine will be laid out once more, from the frozen netlist, with scan, the memories' self-test and the derates.

| block | laid out from | since then, up to batch 39 (eb990c1c) |
|---|---|---|
| `itx2d` | 7b2b6d4 | casts written out (22e4ae45); the netlist before and after them is byte for byte the same (K60-293) |
| `ipred` | 162cacac | checks for simulation only (2504e58f) |
| `mc_filt`, `cdef_dir` | 55fb240b (batch 40), `-rep` | made from it |
| `sr_stream` | 162cacac | nothing |
| `blk_syntax`, `msac` | 928c6df | nothing |
| `tile_syntax`, the engine flat | 6814cc44 | nothing |

## Repeating a layout

Each finished block's `.tcl` holds the settings its finished run used; `calls.txt` and `used/` in a run's folder keep each stage's whole call and its scripts. Plan, placement and clock tree were run again from the repository alone; cells after the clock tree:

| block | finished run | again |
|---|---:|---:|
| `itx2d` | 263,367 | 263,367 |
| `mc_filt` | 219,455 after global routing | not run |
| `ipred` | 143,739 | 143,739 |
| `cdef_dir`, first layout | 109,390 | 109,390 |
| `blk_syntax` | 79,201 | 79,201 |
| `sr_stream` | 28,355 | 28,355 |
| `msac` | 16,372 | 16,372 |

Routing was not repeated. `ipred` was placed before the rule that keeps pins off the memories at the edge, so it has pins there (`pins_clear 0` in its `.tcl`); it routed all the same. With the rule it comes to 143,707 cells and +0.340 ns after the clock tree instead of +0.366.

## The chain

`bin/chip_lay.sh <block> <synthesis directory> <output directory>`, stages `plan place cts grt drt final drc same mend wires pics late time`, each from the database of the one before. Block settings are in
`synth/chip/lay/<block>.tcl`, anything can be overridden with `--set`. `--set 'grt_iter 0'` stops after the global router's first solution (one to three minutes), to compare arrangements.

| stage | what | tool |
|---|---|---|
| plan | netlist, macros, antenna limits, outline, memories, pins, power, connection of the power checked | OpenROAD |
| place, cts | synthesis' buffers out, placement, buffers, sizing; clock tree, setup and hold repaired | OpenROAD |
| grt | global routing, then up to three rounds of setup and hold repair on the routed wires | OpenROAD |
| drt | detailed routing with antenna diodes until nothing is left | OpenROAD |
| final | filler, wires extracted, setup and hold with them | OpenRCX, OpenSTA |
| drc | the drawing against FreePDK45's metal, via and antenna rules, by a second tool | KLayout |
| same | laid-out netlist = the one that went in | `net_same.py`; what it calls different goes to a proof (ABC) |
| mend | what KLayout still marks: a square of metal at a corner, a diode at a net; then final, drc and same again | `chip_lay_mend.py` |

**The router's own "0 violations" is not enough.** It had 0 on `itx2d` where KLayout found 29 marks: 27 at 8 corners, where two wires meet with 10 nm offset and leave a step below the minimum width, and 2 nets over the antenna limit.
`mend` closes them. Every checker here has a case that must fail and does: a planted antenna, spacing and width error; a NAND turned into a NOR; a copied clock gate with another enable.

**Two bits of the decoder's netlist had no driver** in `blk_syntax`, found by the logic check after layout; 67 in the whole decoder (928c6df and df569ef), 7 of which should be 1. The mapping lost constants of flattened buses. `synth/chip/net_drivers.py` finds and restores them and
is in the chip flow since 162caca.

**Warnings that stay, and why**

| warning | what it is |
|---|---|
| `PDN-0195` | vias of a supply taken away where they would touch; the connection check after it finds nothing open |
| `GRT-0239` | nets with one end have no wire. Nets with two ends and no wire: 0, counted (`unwired.txt`) |
| `GRT-0243` | the global router could not repair every antenna; the stage after it does, 0 nets are left |
| `GRT-0281` | the clock and the tied-off net have thousands of ends; the clock gets its tree afterwards |
| `RSZ-0062` | not every end reached the wanted reserve of 0.10 ns; none is late |
| `RSZ-2021`, `GPL-0998`, `GPL-0999`, `GPL-0323` | a buffer found no place in one round, the placer went back to its best state; the result is judged by the figures above |
| `CTS-0041` | nets of copied clock gates with one sink are left as they are |
| `DRT-0120` | the tied-off net has many ends; it routes |

## `mf_project`, the smallest one

One memory and 9,408 cells, taken first to prove the chain.

| | setup slack ns | setup violations | hold slack ns | hold violations |
|---|---:|---:|---:|---:|
| synthesised, no wires | 1.322 | 0 | 0.050 | 0 |
| placed, wires estimated | 1.165 | 0 | 0.050 | 0 |
| clock tree, wires estimated | 1.169 | 0 | 0.031 | 0 |
| global routing | 1.157 | 0 | 0.032 | 0 |
| **routed, wires extracted** | **1.166** | **0** | **0.044** | **0** |

Outline 0.045 mm2 inside the edge, 40.1 % of it beside the memory used. Detailed routing: 0 violations. KLayout: 0. Nets over the antenna limit: 0, after 42 diodes. Clock arrival 0.25 to 0.33 ns.
Same logic: proven. The whole chain takes 9 minutes 16 seconds and 0.9 GB with 8 threads.

![placed](chip-layout/tiny-placement.png)
![routed](chip-layout/tiny-routed.png)
![the edge of the memory, 24 x 16 um](chip-layout/tiny-memory-edge.png)

## Hours and memory, and the whole decoder

8 threads, from the netlist to the checked drawing. `itx2d` 3.9 hours and 12.8 GB (detailed routing 1.9 h, KLayout 25 to 30 min each time, mending 0.9 h); `ipred` 3.5 h, 7.4 GB; `blk_syntax` 1.6 h, 4.4 GB; `cdef_dir` 1.2 h, 4.7 GB;
`sr_stream` 0.7 h, 2.4 GB; `msac` 0.2 h, 1.3 GB; `mc_filt` 3.7 h on 3 to 4 threads on a loaded machine, 10.7 GB, 0.6 h of it one mending.

**The decoder, estimated:** its cells are 5.417 M NAND2 or 4.3 mm2, 3.4 times those of the seven blocks (1.27 mm2, 17 hours). Block by block that is about 60 hours of 8 threads, 15 hours with four blocks at a time, at most about 15 GB each. As one flat
piece it was not tried. Not in it: the top level, whose wires on metal7 and up are a task of their own, and repeats.

## Other blocks: how many wires fit

Metal2 to metal6 have 23.1 m of track in a mm2 (12.4 up, 10.7 across). Routed wire for each mm2 that is not memory:

| block | m per mm2 | |
|---|---:|---|
| `itx2d` | 9.8 | fits, tightest |
| `blk_syntax` | 8.9 | fits |
| `cdef_dir` | 5.9 | fits |
| `mc_filt` | 5.4 | fits |
| `ipred` | 5.3 | fits |
| `sr_stream` | 4.7 | fits |
| `msac` | 4.2 | fits |

**Up to 10 m per mm2 (42 % of the tracks) routes at the plan's 50 % use, without synthesis' buffers, with memories at the edges and pins clear of them.** Above that nothing is measured. Blocks not laid out, by older placements (half the outline of every net, with
synthesis' buffers): `lr_stream` 3.7 to 6.0, `lf_stream` 5.9, `mc_lane` 5.1, `cfl` 4.4 m per mm2: no trouble expected. **Still open: the tile engine around `blk_syntax` and `msac`** (61 % of its outline are memories) **and `cdef_stream` around `cdef_dir`.**

