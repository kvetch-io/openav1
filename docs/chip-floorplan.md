# The whole decoder as a chip: cut list and top floorplan (K60-236)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

Step 2 of 5 towards a laid-out decoder; step 1, single blocks, is docs/chip-layout.md. Nangate45, typical corner. Decoder:
commit 32dbc94, 4K configuration with four tile engines. **Every figure from that netlist is of one tile an engine (TPE = 1)**: cells, wires,
needed clocks, and all that is computed from them. The decoder after batch 31 has two (TPE = 2); see section 1. **On paper**: areas, positions and wire delays here are computed from
tables, not laid out. What is measured and what is assumed is listed at the end.

![floorplan](../synth/chip/floor/plan-now.svg)

## Where it stands: batch 39 (eb990c1c, 2026-12-31)

> **Corrected on 2026-12-31.** The plan of batches 38 and 39 gave several parts less than they need: one factor made room for the channels of all parts, so only the sum was right. Its figures are out of date: 8.24 mm of die, +0.505 and +0.427 ns, 5 crowded cells. What they hid is in
> [chip-layout-itx.md](chip-layout-itx.md#fourteen-crossings-of-the-floorplan-as-real-wires), beside the new ones. The RTL is not concerned.
>
> | part | outline mm2 | needs mm2 | |
> |---|---:|---:|---|
> | luma super-resolution | 0.133 | 0.211 | its cells would fill 128 % of the room beside the memories: impossible |
> | chroma's mode stores, each | 0.310 | 0.392 | the memories alone are 0.311: impossible |
> | intra prediction | 0.360 | 0.454 | 63 % used beside the memories instead of 50 % |
> | luma's deblocking filter | 0.438 | 0.524 | 54 % |
> | inverse transform | 0.861 | 0.956 | 55 % |
> | row store | 25.4 | 23.9 | too large |
>
> The others were 0 to 11 % short. **Nor are these the outlines the finished blocks were laid out in**, those are of the earlier plan `s70`: tile engine 2,157 x 1,523 um (plan 1,929 x 1,502), `itx2d` 793 x 1,187 (740 x 1,163), `ipred` 793 x 799 (367 x 980), `sr_stream` 316 x 764 (182 x 732),
> `mc_filt` 832 x 2,087 (1,546 x 916). 
>
> **In today's plan** the finished blocks have their own outlines (`fixed.tsv`) and their own pins (`fixed_pins.tsv.gz`), every other part its area and room for its memories, placed one by one (`tools/chip_floor_shapes.py`). The die is 2.9 mm2 larger. `tools/chip_floor_check.py`, in the nightly, stops at a part
> that does not hold what it has. The registers beside each pair of engines stand in a strip in the channel between them (`cut.tsv`, kind `strip`); the run on eb990c1c was made without it.

**The picture and the files in `synth/chip/floor/` are of eb990c1c (lockstep passed), and nothing is planned on top of that netlist: the memory work is in it.** `bin/chip_top.sh <decoder run> <out>`
makes everything below from one netlist.

- **Die 8.41 mm square, 70.7 mm2** (assumed: 60 um ring, 100 um channels, the memory model's areas). Memories 40.2 mm2 with 41.1 Mbit, of them 1.3 ROM; cells 4.1 mm2, 2.66 million.
  Since e73c0fad only the previous picture's store has changed much: 23.6 to 2.7 Mbit (the finished picture leaves in strips).
- **Every second engine is mirrored**, and the copies of the frame registers stand in the gap of their pair; the motion field projection stands among the host's cells; one reset register stands at each engine and one at reconstruction (in the RTL since batch 39).
- **All signals at once do not route clean on eb990c1c: 84 cells of the router's grid are over their tracks**, 82 by one wire, 2 by two (global route, 20 rounds, a power grid on metal7 and 8, 20 % of their tracks kept back, half of metal5 and 6 assumed free, no repeaters). 37 of them come from where the trial had put the die's own pins, since changed. **On batch 40 (55fb240b) 49 cells were over, so that is not clean either**; with the pins of the blocks not yet laid out spaced, 5, and with a wider gap above the line buffers as well, 1, over by one wire. As first drawn the plan was over in 12,544 cells.
- **Some whole paths are late on metal5 and 6**, the worst by 0.657 ns at 3.03 ns with 0.10 ns of skew, from the host to reconstruction and back, twice in one clock; engine 3 through the merge to the row store by 0.515 (computed). On metal7 and 8 the worst has +0.422. Fourteen crossings,
  the thinnest among them, are routed there in detail and extracted: 0 violations, at least +0.375 ns, with only these 2,240 signals in the layer.
- **Open risks of the top, and what would settle each:**

| risk | what is known | what settles it |
|---|---|---|
| the global route is not clean | 84 crowded cells on eb990c1c, 49 on 55fb240b, 1 at best there | batch 41's plan had none, without its netlist: the same run on that netlist; then a detailed route |
| the wires between blocks are slower than measured | the fourteen crossings were routed with nothing beside them. With every neighbouring track taken their capacitance is 1.7 times as high (estimate); merge to reconstruction then keeps about +0.1 ns of its +0.375 | a detailed route of all signals together, with repeaters, extracted |
| hold and skew between blocks | the blocks are held for a neighbour with the same clock arrival | a clock tree over the whole top |
| the DRAM ports | no time given, no pads | the memory controller's times |
| memories | areas and times of a model, not of a foundry | a real process |

### Batch 41: the smaller row store (planned and routed once, no netlist yet)

![plan b41](../synth/chip/floor/plan-b41.svg)

The row store keeps 3.93 instead of 15.73 Mbit (K60-266 F2): 192 memories of 40 bits, luma 64 of 1,024 words, chroma 128 of 256. By the shape model its memories go from 19.0 to 3.1 mm2. **The die goes from 8.41 to 7.11 mm square, 70.7 to 50.6 mm2.** The finished blocks keep their outlines, none is turned. Not a pair of parts is late at 3.03 ns with 0.10 ns of skew, even on the slow
lower layers (today one is).

| from the row store to | today mm | batch 41 mm | wire ns today, metal5 and 6 / 7 and 8 | batch 41 |
|---|---:|---:|---:|---:|
| reconstruction | 6.14 | 3.09 | 1.09 / 0.41 | 0.55 / 0.21 |
| U and V chain | 5.25 | 2.22 | 0.93 / 0.35 | 0.39 / 0.15 |
| luma chain | 5.83 | 2.93 | 1.04 / 0.39 | 0.52 / 0.20 |
| line buffers | 6.66 | 4.27 | 1.18 / 0.45 | 0.76 / 0.29 |

**With room for what is known to come the die is 7.21 mm square, 52.0 mm2:** scan and self-test in every part (next section) and a row store 10 % larger; the same arrangement, distances within 0.1 mm of these. State `b41t`. A plan of 51.5 mm2 was left: the row store stood 5.2 and 5.6 mm
from the V and luma chains there, as far as today, and no register of the store holds their requests.

![plan b41t](../synth/chip/floor/plan-b41t.svg)

Distances as the plan counts them, to the farthest memory. Assumed: the memories of the shape model, the netlist's other parts and crossings as in 55fb240b. The branch of F2, synthesised as a block (work in progress): the store's cells 54,988 instead of 52,551 um2, +5 %, inside the 10 % kept free; 528 bits in, 733 out.

**Routed once, with the room (state `b41t`), wires of 55fb240b-rc16-rep:**

| | batch 40's plan | batch 41's plan |
|---|---:|---:|
| die | 8.41 mm square | 7.21 mm square |
| all signals at once, crowded cells | 49 (1 with pins spaced and a wider gap) | **0** |
| used on metal5, 6, 7, 8 | 8.3, 15.6, 8.8, 6.8 % | 14.2, 23.9, 6.6, 10.0 % |
| wire, longest | 31.2 m, 17.9 mm | 31.6 m, 19.3 mm |
| fifteen crossings in detail: violations | 0 | 0 |
| least slack at 3.03 ns, measured wire | +0.368 (merge to reconstruction) | +0.539 (the same) |
| row store's answer to reconstruction | 7.59 mm, 0.434 ns | 4.70 mm, 0.193 ns |
| row store's answer to V | 11.49 mm, 0.682 ns | 3.51 mm, 0.158 ns |

"All signals" is a global route: no repeaters, no clock tree, half of metal5 and 6 assumed free. The slacks take the gates of 55fb240b, so those at the row store are the old store's gates with the new wires. To be run again on the netlist of batch 41.

State `b41` of `synth/chip/floor/changes.tsv`.

### Room for scan and memory self-test (calculated)

Both come into the blocks before they are laid out for good (K60-305, [chip-test.md](chip-test.md)). **Calculated, not laid out:** no part leaves the range of what has been routed, but `itx2d` comes to its upper end. "Used" is the cells' share of what the memories leave in the part's outline; cells of 55fb240b's netlist after repair.

- Scan: 1.6 um2 for each flip-flop (scan cell against plain one in this library). +9.6 % over the decoder, the self-test's own registers included.
- Self-test: about 0.7 M NAND2 by the design in chip-test.md, itself calculated, shared among the parts by the input pins and output bits of their memories. +12.6 % of the repaired cells.

| part | cells mm2 | memory inputs / outputs | scan | self-test | used today | with both |
|---|---:|---:|---:|---:|---:|---:|
| `itx2d` | 0.401 | 2,656 / 2,048 | +6.6 % | +5.4 % | 0.48 | **0.54** |
| luma CDEF, with `cdef_dir` | 0.309 | 1,546 / 1,440 | +6.9 % | +4.7 % | 0.44 | 0.49 |
| line buffers and chroma filter (`mc_lane`) | 0.384 | 4,017 / 3,623 | +9.1 % | +9.1 % | 0.39 | 0.46 |
| chroma chain, each | 0.386 | 5,539 / 4,875 | +9.7 % | +12.3 % | 0.35 | 0.43 |
| luma restoration | 0.213 | 1,492 / 1,400 | +6.3 % | +6.6 % | 0.37 | 0.42 |
| host | 0.161 | 1,657 / 1,509 | +17.0 % | +9.4 % | 0.32 | 0.40 |
| luma deblocking | 0.076 | 1,242 / 1,160 | +4.8 % | +15.5 % | 0.33 | 0.40 |
| `ipred` | 0.222 | 368 / 320 | +6.6 % | +1.9 % | 0.36 | 0.39 |
| reconstruction | 0.355 | 3,766 / 2,800 | +10.4 % | +8.4 % | 0.31 | 0.37 |
| luma's `sr_stream` | 0.043 | 615 / 489 | +7.6 % | +13.8 % | 0.30 | 0.37 |
| `mc_filt` | 0.332 | 1,929 / 1,575 | +8.3 % | +5.0 % | 0.31 | 0.35 |
| merge and event stores | 0.093 | 5,072 / 5,370 | +14.4 % | +51.6 % | 0.15 | 0.24 |
| tile engine, each | 0.252 | 2,016 / 1,620 | +11.4 % | +6.8 % | 0.18 | 0.22 |

The rest stays below 0.21. The row store gets 2.4 times the cells it has, 25,600 inputs, and is still at 0.04.

- **`itx2d`: measured with scan alone,** in this very outline: 0.516 used, 0 violations, setup +0.119 and hold +0.017 ns on extracted wires (K60-305). With the self-test on top it is not measured. The fullest block finished so far, `cdef_dir`, has 0.53, but hardly any memories. To stay at 0.516 `itx2d` would need about 37,000 um2 more: 31 um in width or 47 in height.
- **Open: the delay in front of and behind the memories.** One multiplexer before and one after each memory, in normal operation. Not in any figure here.
- **Open: the wires of the self-test** inside a block, from its engine to every memory.
- **The pins fit.** Scan asks 33 at the engine and at `itx2d`, 17 at `ipred`, 5 at `sr_stream`, the self-test four more. The fullest edges have 1,900 of 3,800 places taken (engine) and 420 of 1,400 (`itx2d`). About 260 chains add some 500 slow signals to the top's 15,075.

### The clock between the blocks (calculated, 2027-01-01)

Every block gets its clock through a tree of its own, and the trees hang on one across the chip. Two registers in different blocks therefore never see the clock at the same moment. This section says how far apart they may be (from the netlist), how far apart a tree puts them (calculated), and
what follows. **The trunk has been routed by itself; a whole tree of the top does not exist yet.**

**In short.** Trunk 0.10 ns at the worst pair of parts (measured), tree inside a block 0.20 (measured on `itx2d`, clock wires only), about 0.23 with the signals' wires beside it (scaled): together **0.33 ns at the worst pair, if every large block gets a tree like `itx2d`'s**. The crossings are made for 0.35 (K60-317).
It holds only if each block's clock is evened out once more after all its wires are routed; without that round it is about 0.41 to 0.44. One balanced tree to today's blocks comes to 0.4 to 0.6 ns. Hold needs small buffers, no latch and no register.

**What the crossings bear.** OpenSTA over the whole decoder 55fb240b, 3.03 ns, derates on ([chip-layout-itx.md](chip-layout-itx.md#with-variation-across-the-chip)), every part with a clock of its own, all at the same moment (`bin/chip_skew.sh`). The slack of a pair of parts is then what its clocks may differ by.
Wires between the parts: measured at the fifteen crossings routed in detail; else the plan's for setup, **none for hold**, so hold is worse here than it will be. Wires inside the parts: a factor on the cells, as this netlist has none. 120,813 ends between parts:

| clocks apart, ns | setup misses, ends (pairs of parts) | hold misses, ends (pairs) | of these, buffers cannot save |
|---:|---:|---:|---:|
| 0 | 7 (3) | 0 | 0 |
| 0.10 | 35 (5) | 4,555 (47) | 0 |
| 0.20 | 108 (8) | 18,428 (95) | 2 |
| **0.27** | **190 (8)** | **44,230 (107)** | **4** |
| 0.31 | 236 (9) | 57,071 (113) | 59 |
| 0.40 | 504 (10) | 99,659 (119) | 1,005 |
| 0.52 | 1,466 (11) | 118,793 (125) | 464, and the 1,466 |

A buffer helps hold and costs setup at the same end; where not enough setup is left it cannot save it. At 0.27 ns it takes at most 139,000 buffers of 0.027 ns (assumed: one BUF_X1, early), about 0.11 mm2, 0.2 % of the die.

**The factor for the wires inside decides the verdict on setup, so it was measured on each finished block:** the longest path between two registers after layout over the longest before (ideal clock, no derates, `tools/chip_wire_factor.py`).

| block | longest before, ns | after | factor | half of all ends above 1 ns grew by less than |
|---|---:|---:|---:|---:|
| `cdef_dir` | 2.048 | 2.441 | 1.19 | 1.09 |
| `mc_filt` | 1.931 | 2.301 | 1.19 | 1.15 |
| `sr_stream` | 1.306 | 1.632 | 1.25 | 1.17 |
| tile engine | 2.077 | 2.613 | 1.26 | 1.28 |
| `msac` | 1.533 | 1.989 | 1.30 | 1.18 |
| `blk_syntax` | 1.784 | 2.363 | 1.32 | 1.25 |
| `ipred` | 1.858 | 2.677 | 1.44 | 1.27 |
| `itx2d` | 1.825 | 2.853 | 1.56; 1.40 without the register `col` | 1.22 |

The five that are parts of the plan get their own factor (`synth/chip/floor/inside.tsv`). The others are not laid out and get **1.32, which I hold to be right and not cautious**: two of eight blocks are above it, and reconstruction and the merge lie spread between memories as the tile engine and `itx2d` do. 1.15, tried as
the kind case, is below all eight. Against it speaks only that the tools stop shortening a path once it fits, so a block's growth is partly what it was allowed.

| slowest paths between parts | slack, own factors | all 1.32 | all 1.15 | |
|---|---:|---:|---:|---|
| engines' event queue > merge > reconstruction > luma `mi_store` | **-0.152** | -0.152 | +0.228 | reaches +0.27 only below a factor of 1.13; being changed (K60-317) |
| the same > reconstruction | **-0.046** | -0.046 | +0.329 | the same |
| the same > frame switch | **-0.034** | -0.034 | +0.315 | the same |
| coefficient queue > merge > address of the quantiser matrix | **+0.062** | +0.018 | +0.309 | below a factor of 1.17; being changed (K60-317) |
| `itx2d` > reconstruction | **+0.062** | +0.255 | +0.598 | with `itx2d` at 1.40 about +0.19 (interpolated) |
| reconstruction > `itx2d` | +0.283 | +0.338 | +0.670 | |
| luma chain > `sr_stream` | +0.391 | +0.307 | +0.621 | |

**The fifteen crossings with derates** (setup and hold at the receivers' pins, clocks at the same moment, measured wires, factor 1.32). The early figures of this page, +0.539 and more, had no derates and no wires inside the blocks; each line here is the worst whole path through the crossing, so `mi_store`, `merge_rc` and `rc_merge` show the event queue's path:

| crossing | setup | hold | crossing | setup | hold |
|---|---:|---:|---|---:|---:|
| mi_store | **-0.152** | +0.106 | bank_ask_y | +1.652 | +0.158 |
| merge_rc | **-0.152** | +0.195 | bank_hold_y | +1.434 | +0.239 |
| rc_merge | **-0.144** | +0.112 | bank_ask_v | +1.682 | +0.183 |
| engine0_merge | +0.121 | +0.112 | bank_hold_v | +1.325 | +0.210 |
| engine3_merge | +0.093 | +0.096 | bank_data_v | +1.800 | +0.254 |
| rs_ask | +0.442 | +0.127 | qpel_mi | +0.895 | +0.179 |
| rs_answer | +0.926 | +0.217 | rst_reg0 | +2.269 | +0.206 |
| | | | rst_engine0 | +0.653 | +0.166 |

Hold is met at all fifteen while the clocks agree, and lost at the first of them from 0.10 ns on.

**What the trees do.** Measured on the finished blocks' extracted trees: when the clock reaches a register, in ns after the block's pin. With derates the late end is 1.062 times the plain time, the early end 0.90 times; that alone is 0.16 ns for each ns of tree two registers do not share.

| block | registers | plain: mean (from, to) | latest with derates | earliest | apart | nine in ten within |
|---|---:|---:|---:|---:|---:|---:|
| tile engine | 17,789 | 0.883 (0.70, 1.05) | 1.15 | 0.63 | **0.52** | 0.31 |
| `mc_filt` | 17,107 | 0.861 (0.73, 1.01) | 1.07 | 0.65 | 0.42 | 0.30 |
| `itx2d` | 16,228 | 0.770 (0.63, 0.88) | 0.93 | 0.57 | 0.36 | 0.27 |
| `ipred` | 9,176 | 0.585 (0.47, 0.66) | 0.70 | 0.42 | 0.28 | 0.21 |
| `cdef_dir` | 3,300 | 0.401 (0.33, 0.50) | 0.53 | 0.30 | **0.23** | 0.15 |
| `sr_stream` | 2,019 | 0.422 (0.34, 0.49) | 0.52 | 0.31 | 0.21 | 0.17 |

"Apart" counts the earliest register of one block against the latest of an equal one.

| tree for the top | not shared | two registers in different blocks apart, ns |
|---|---|---:|
| **A.** One balanced tree from the centre, shallow blocks padded to the deepest | up to 7.2 mm of branch, 0.30 ns (0.066 of derates), and the block's whole tree | 0.4 to 0.6 |
| **B.** A trunk (spine) on the thick upper metals past every block, one tap a block | the block's whole tree | 0.4 to 0.5 |
| **C.** The same trunk, a tap for every 3,300 registers or so: about 80 taps for 266,000 clock pins | a tree like `cdef_dir`'s and 1 mm of trunk | **0.23 to 0.27** |

0.23 to 0.27 is `cdef_dir`'s or `sr_stream`'s "apart" (0.21, 0.23) plus 0.02 to 0.04 for the trunk. Assumed in it: 0.042 ns a mm of branch, as the fifteen crossings' repeated wires have; 1.12 as the late factor of a branch, half cells, half wires; taps that agree to 0.01 to 0.03 ns; a 3,300-register piece of a large block with a tree like
`cdef_dir`'s, **although its registers stand further apart**; the worst register of one block meeting the worst of the other, which is cautious. Not looked at: the trunk's power, and the supply's drop, which moves the clock too.

**What follows.**
- Tree C, evened out. Crossings are made for 0.35 ns (K60-317). A and B would need hundreds of ends shortened and still leave up to 1,000 that no buffer saves.
- RTL: the two paths above to +0.27 or better. `itx2d` > reconstruction misses it too with `itx2d`'s own factor.
- Blocks are laid out with half of the 0.27 at their pins (0.13 ns), since they count their own tree's half themselves. The hold buffers then stand inside the blocks.
- No block laid out so far has several taps; all large ones are to be made again anyway.

**Trial, step 1: `itx2d`'s tree with five taps (2027-01-01). It does not keep to 0.27 ns; the calculation above was too kind.** `itx2d` with the two copies of `col`, from its placed state with derates (47 % used, before scan and self-test); tree built and repaired with derates as always. Then the clock's 3,600 nets
alone routed in detail (0 violations) and extracted (`synth/chip/lay/taps.tcl`, `clock_wires.tcl`). 16,230 registers and memory clocks; ns after the tap, all taps at the same moment:

| | plain: mean (from, to) | earliest, latest with derates | apart | registers next to the block's pins: apart |
|---|---:|---:|---:|---:|
| one pin at the edge, as now | 0.633 (0.53, 0.76) | 0.48, 0.82 | 0.34 | 0.32 |
| one tap in the middle | 0.573 (0.47, 0.74) | 0.42, 0.78 | 0.36 | 0.35 |
| five taps | 0.407 (0.26, 0.52) | 0.24, 0.55 | 0.31 | 0.26 |
| five taps, each delayed so that the means agree (calculated) | 0.444 | 0.27, 0.55 | **0.28** | 0.26 |

- The five pieces alone: 0.20, 0.28, 0.25, 0.20, 0.19 apart. Three are as good as `cdef_dir` (0.23), two are not. So the assumption holds on average and not for the worst piece.
- It is the number of taps that helps, not the place of the one.
- 14,912 of the 16,230 sit behind clock gates (about 600 cells other than flip-flops hang on the block's clock). Ways of 6 to 18 buffers and gates end side by side; `clock_tree_synthesis` builds a tree for each gate and evens them out only roughly. That is the cause of the spread (tested below).
- Inside, five taps cost nothing: after the repair, with the clock's extracted wires, setup +0.410 instead of +0.424, hold -0.069 at 398 ends instead of -0.066 at 526 (to be repaired on routed wires in either case), cells 392,032 instead of 393,315 um2.
- **The wires are a little too good.** Without the signals beside them the clock arrives at 0.86 of the estimate; in the finished `itx2d` with all wires it was 0.96. Scaled by that (1.12, assumed to hold for the spread too), 0.28 becomes 0.31.

So for the whole chip, with 0.02 to 0.04 for the trunk as assumed above: **0.33 to 0.35 ns between the worst registers, 0.31 to 0.33 counting only those next to the pins**, not 0.23 to 0.27. What that asks of the crossings is in the table at the top: at 0.31 ns 236 ends miss setup and buffers cannot save 59 more.

**Trial, step 1 again: ten taps, and the ways to the clock gates evened out (2027-01-01).** Same `itx2d`, same method. Evened out (`synth/chip/lay/even.tcl`): a gate, or the flip-flops that share a net without one, gets small buffers in front of it until it arrives with the latest; first with estimated wires,
then once more on the extracted ones, after which the clock is routed and extracted again. All runs: 0 violations of the clock's routing, no setup miss inside. Flip-flops 16,182, memories 48.

| ten taps, all at the same moment | plain: mean (from, to) | apart with derates, all | **flip-flops only** | clock's power, mW |
|---|---:|---:|---:|---:|
| tree as OpenROAD makes it | 0.35 (0.24, 0.52) | 0.34 | 0.33 | 35.3 |
| evened out on estimated wires | 0.543 (0.48, 0.67) | 0.27 | 0.18 | 45.0 |
| **and on extracted wires** | 0.564 (0.52, 0.67) | 0.24 | **0.15** | 45.9 |
| gates as the ends of the tree, no buffers behind them, evened out on estimated wires | 0.556 (0.42, 0.66) | 0.31 | 0.29 | 31.2 |
| and on extracted wires | 0.596 (0.48, 0.66) | 0.26 | 0.24 | 32.7 |

(One pin as now: 0.34 and 35.2 mW. Power: every gate open, no recorded activity; compare the figures with each other only.)

- **More taps alone do nothing:** ten are 0.34 apart, five were 0.31.
- **It is the way to the gates, not the gates.** What hangs on one gate arrives within 0.03 ns. The 506 gates themselves arrive between 0.27 and 0.52 ns (five taps), with 3 to 9 buffers in front of them. Each by itself, five taps, derates: pins behind gates 0.31 apart, pins without one 0.20. Evened out: 0.15 and 0.21, and the 0.21 are memories.
- **What is left are the 48 memories' clocks,** up to 0.67 ns where the flip-flops end at 0.59. The cause was the evening-out itself, see the next trial.
- **Fewer, larger gates:** the 504 gates have only 89 different enables, so 89 gates would do, for 10 to 512 flip-flops each (half of them 111 or fewer). Behind these, trees of very different size would follow, which is the same unevenness one step later. They would save clock power, not spread. **One gate a tap** has no signal to use: no enable holds
  for a whole piece; it would have to be a new "block idle" signal. Not tried, and not needed for the spread.
- **Price:** about 8,000 clock cells more and 30 % more clock power with the usual tree. With the gates as the ends of the tree 7 % less power than now, but a few gates reach their flip-flops over long wires (up to 0.11 ns apart behind one gate), which costs 0.09 ns of spread. Cells of the block +1.7 and +1.0 %.

**The memories' clocks, and the tree with less power evened out further (2027-01-01).** The evening-out had put a weakest buffer (CLKBUF_X1) in front of four memory clock pins at once, which took 0.27 ns. Now the last buffer before a memory, or before more than four pins, is a CLKBUF_X3, and every memory clock pin has a way of its own.
From the third round on extracted wires on, a gate is moved by the middle of its flip-flops' times and no longer by the latest. Gates as the ends of the tree, ten taps; every round routed (0 violations) and extracted again:

| rounds on extracted wires | plain: from, to | apart with derates | flip-flops only | memories only | clock's power, mW |
|---:|---:|---:|---:|---:|---:|
| 0 | 0.37, 0.59 | 0.27 | 0.27 | 0.13 | 30.8 |
| 1 | 0.42, 0.59 | 0.23 | 0.23 | 0.11 | 32.4 |
| 2 | 0.45, 0.59 | **0.20** | 0.20 | 0.12 | 32.6 |
| 3 | 0.50, 0.61 | 0.20 | 0.20 | 0.12 | 33.0 |

- 0.20 ns with 6 % less clock power than the tree as it is now (35.2 mW). The usual tree, evened out, takes 45.9; it had 0.15 between flip-flops, and was not repeated with the memories' cure.
- The third round gains nothing: what is left is the 0.11 ns inside one gate with far flip-flops, and the derates, which alone are 0.09 ns.
- Setup inside the block +0.409 ns, 0 misses. Hold misses at 600 ends (worst -0.124 ns). The hold repair runs after the evening-out, on global wires; **it was not run on this state**.

**Is the evening-out honest? Measured on wires it was not made with.** `itx2d`'s finished layout with scan and self-test (0.527 used), 16,677 clock pins, its clock not evened out: once its real wires, with all signals, and once its clock routed alone as in the trials above.

- With all wires the clock arrives 1.151 times as late (mean 0.904 instead of 0.785 ns). The 1.12 assumed before was too kind.
- After that factor single pins are still off by -0.064 to +0.063 ns, nine in ten by -0.044 to +0.028.
- Put onto the evened-out tree (calculated, as that tree has not been routed with its signals): 0.20 becomes 0.23 by the factor and **0.31 to 0.34 by the single pins' errors**. So a tree evened out on its clock wires alone does not keep what it shows. The round that counts is the one after the block is routed in full.
  That such a round brings it back to 0.23 is expected from the rounds above and not shown: a full route of `itx2d` takes about four hours.

**Step 2, the trunk alone (2027-01-01), on plan `b41t`.** `tools/chip_trunk.py`: from the middle of the die to 166 taps in the 25 parts, one for about 1,630 registers. Halved again and again, 100 buffers (BUF_X16, X32 and repeaters) where cells can stand between the blocks, wires on metal7 and 8, 150 mm.
Routed in detail with 0 violations, extracted, nothing over its load or slope limit. Assumed: the taps stand on a grid in their part (`itx2d`'s where its trial had them), 3 fF a tap, and no signals beside the wires.

- The clock reaches the taps after 0.50 to 0.68 ns (mean 0.534), over 7 to 11 buffers.
- **Worst pair of parts that exchange signals: 0.100 ns apart** (v chroma store > reconstruction), with derates, the common part of the way not counted, and the taps' plain times made equal (calculated, with small delays). Assumed had been 0.02 to 0.04.
- Between taps of the same part up to 0.090 ns (an engine, reconstruction, chroma's deblocking and CDEF, `teg`), `itx2d` 0.043. The blocks' own timing has to bear that too; no block layout has counted it so far.
- **The copies have to be made equal in the trunk and not inside the block.** The four engines are one layout, but the first one's taps come at 0.55 to 0.68 ns and the fourth's at 0.51 to 0.55. The same holds for the two chroma stores.
- Fewer taps (85) or more taps a buffer do not help: 0.110 and 0.118 against 0.118 for this tree, all three on estimated wires.

**Both together, against what each pair bears** (`tools/chip_trunk.py crossings`, factors of each block's own; the trunk's figure of each pair plus the tree inside, the worst register of one against the worst of the other, which is cautious):

| tree inside a block | worst pair | setup misses, ends | hold: not to be saved at the end register |
|---|---:|---:|---:|
| 0.20 (as measured, clock wires only) | 0.300 | 202 | 18 |
| **0.23 (with signals' wires)** | **0.330** | **252** | **67** |
| 0.25 | 0.350 | 267 | 147 |

The setup misses at 0.23: engines' event queue (`teg`) > reconstruction 123, `itx2d` > reconstruction 63, engines > reconstruction 35, reconstruction > `itx2d` 16, `teg` > luma `mi_store` 8 and > host 7. All of these are K60-317's pairs or end in the same logic; the counts are of the netlist before that change. Of the 67 hold ends 45 are reconstruction >
`itx2d`, 21 `itx2d` > reconstruction, 1 reconstruction > row store; the buffer at the block's pin (below) is the way out for most.

**Hold at 0.35 ns: which ends buffers cannot save.** 177 when the buffer stands right at the end register. In all 177 the early and the late path start at different registers, so the buffer may stand earlier, where the signal enters the receiving block, and delays only the early one in most cases. Counted there, over all 31,855 pins between parts:

| clocks apart, ns | setup misses | hold: not at the end register | not at the block's pin either | crossings of the last column |
|---:|---:|---:|---:|---|
| 0.20 | 108 | 2 | 0 | |
| 0.27 | 190 | 4 | 2 | reconstruction > `itx2d` |
| 0.31 | 236 | 59 | 11 | reconstruction > `itx2d` 10, luma restoration > `sr_stream` 1 |
| 0.35 | 293 | 177 | 27 | reconstruction > `itx2d` 15 (`itx_data`), `itx2d` > reconstruction 7 (`res_data16`), luma chain > `sr_stream` 2, and one each: luma restoration > `sr_stream`, reconstruction > row store (`fb_re`), host > reconstruction |

The 177 by crossing: reconstruction > `itx2d` 112, `itx2d` > reconstruction 38, engines > reconstruction 26, reconstruction > row store 1. Setup of the same pairs is being shortened (K60-317), which gives the buffers room; not counted again.

**The buffer at the pin is now part of the layout** (`pin_hold 1` in the layout files of `itx2d`, `sr_stream` and the tile engine): before the general hold repair, an input that comes too early gets its delay right behind the pin, in front of everything it drives, if setup there has the time. Their pins have real times, with 0.175 ns (half of 0.35) for the neighbours' clocks.
Tried on `sr_stream` up to the clock tree: 837 buffers behind 134 inputs; 15 early inputs had no time for it and are left to the general repair; after it 0 hold misses (+0.022 ns) and 1 setup miss of 0.001 ns. Reconstruction, the row store and the host part, where the rule is needed too, have no layout yet.

**Everything from here on is of 32dbc94 and its planned states `s70` and `s29`.** It is kept for its method and its reasons; its figures are not today's. The tables, trees and pictures of those
states: commit 4f100e2f, `synth/chip/floor/`.

## In short (32dbc94)

- **24 parts: 20 hardened blocks from 15 layouts, and four groups of cells left loose at the top.** No part has more than
  361 k cells. The parts add up to the netlist exactly: 3,952,580 cells, 1,186 macros, 277.93 Mbit.
- **The die is 9.8 mm square (96 mm2) with the memories at 69 Mbit, and 7.2 mm square (52 mm2) at 29.** As built today
  (277 Mbit) the parts alone need 380 mm2. Cells are 5.8 mm2 of it in every case.
- *(The next two points are of commit 32dbc94 and out of date: note at section 5.)*
- **330 MHz: every crossing of weight fits, with ordinary wires.** The tightest of them is reconstruction reading the row store: 1.97 ns before
  any wire, 5.0 mm of wire, 2.91 ns against 3.03. It needs no register. The margin is thin: docs/no-fb0.md expects 2.10 ns in the whole
  decoder, and then it is 3.04 ns with ordinary wires, 2.56 with wires on the thick upper metals. Four address bits to `mi_store` are over by 0.09 ns.
- **At 2.50 ns (400 MHz) 22 pairs of parts are over with slow wires, five with fast ones.** Those five are at 2.26 to 2.64 ns without any wire.
- **As wired today the plan does not route.** 3.8 % of the grid cells ask for more tracks than they have, up to 2.6 times. If each part keeps
  its own copy of the frame registers (request 5) and the blocks leave metal5 and metal6 free over their memories, it is 0.4 %, up to 1.8 times.
  That is close, and still not routed. These are estimates of mine; OpenROAD's router gave up on today's wiring, on exactly those registers' wires.
- **The area is only as good as the memory model.** Nearly every memory has one read and one write port, and what that costs
  over a single-port memory (x 1.3) is assumed. At x 2.0 the 96 mm2 become about 134.

## The tables and the tool

Everything is computed by `tools/chip_floor.py` from `synth/chip/floor/`. When a number changes, change it there and run
`plan` again; the drawing and the OpenROAD coordinates follow.

| file | what |
|---|---|
| `units.tsv` | the 46 units the netlist is cut into (input of `tools/chip_cut_wires.py`) |
| `measured/units.tsv`, `macros.tsv`, `bundles.tsv` | that tool's output: cells, memories, signals between units |
| `measured/hard.tsv` | the hardening runs of step 1 |
| `cut.tsv` | which units make a part; hard or loose |
| `changes.tsv`, `logic.tsv` | memories and cells of a state that is planned but not in the netlist, each line with its source. Empty since batch 38: the only state is `now` |
| `needs.tsv` | crossings whose logic a planned state changes, with the clock they need. Empty |
| `measured/cross.tsv.gz` | the slack of every signal between units (`bin/chip_cross.sh`) |
| `params.tsv` | utilisation, wire delay, targets, each with its source |
| `tree-<state>.txt` | the floorplan: which parts share a side. Sizes follow from the areas |
| `plan-<state>.svg`, `.tcl`, `.tsv` | results: drawing, OpenROAD coordinates, positions |

The hardened figures were checked again on 2026-12-29 (K60-297): OpenROAD's clock tree step can leave a clock pin without any net, unreported (`mf_project` with `--cts`: a memory's write
clock). The ten `block.v` of the step 1 runs have no clock gates and no register or memory without a clock, so these figures stand. Since then `synth/chip/clock_again.tcl` reconnects such a
pin, and the run stops if any other pin lost its net.

    python3 tools/chip_floor.py cut --state now      # sums against the netlist, fails if they differ
    python3 tools/chip_floor.py plan --state now     # positions, crossings, drawing, coordinates
    python3 tools/chip_floor.py search --state now   # look for a better tree (minutes)
    python3 tools/chip_floor.py trial /tmp/t --copies   # crowding, and the files for the router
    python3 tools/chip_floor.py trial /tmp/t --copies --fewer 1   # CDF rows over 62 wires; 2: also the block record over 319

## 1. The cut list (state s70)

| part | kind | module | cells | cell area mm2 | macros | Mbit | macro area mm2 | outline mm2 | what |
|---|---|---|---:|---:|---:|---:|---:|---:|---|
| ts0 | hard | tile_syntax | 221,278 | 0.361 | 18 | 2.31 | 2.04 | 3.35 | tile engine 0 |
| ts1 | hard | tile_syntax | 219,383 | 0.362 | 18 | 2.31 | 2.04 | 3.35 | tile engine 1 |
| ts2 | hard | tile_syntax | 219,383 | 0.362 | 18 | 2.31 | 2.04 | 3.35 | tile engine 2 |
| ts3 | hard | tile_syntax | 219,725 | 0.362 | 18 | 2.31 | 2.04 | 3.35 | tile engine 3 |
| itx | hard | itx2d | 288,084 | 0.404 | 49 | 0.11 | 0.13 | 1.05 | inverse transform |
| ip | hard | ipred | 214,139 | 0.332 | 0 | 0.00 | 0.00 | 0.73 | intra prediction |
| mc | hard | mc_filt | 304,464 | 0.434 | 33 | 0.89 | 0.72 | 1.86 | luma motion compensation filter |
| lb | hard | mc_lane | 335,947 | 0.488 | 37 | 0.92 | 0.80 | 2.08 | chroma motion lane, its filter and reference fetch |
| ycdef | hard | cdef_stream (luma) | 249,565 | 0.350 | 8 | 0.67 | 0.57 | 1.48 | luma CDEF |
| ylf | hard | lf_stream (luma) | 88,817 | 0.113 | 6 | 0.43 | 0.35 | 0.69 | luma deblocking |
| ylr | hard | lr_stream (luma) | 130,386 | 0.190 | 7 | 0.77 | 0.60 | 1.17 | luma loop restoration |
| ysr | hard | sr_stream (luma) | 57,380 | 0.082 | 7 | 0.15 | 0.12 | 0.33 | luma super-resolution, picture lines |
| uch | hard | fc_plane (chroma) | 359,711 | 0.536 | 41 | 1.87 | 1.54 | 3.11 | U filter chain, whole |
| vch | hard | fc_plane (chroma) | 361,310 | 0.537 | 41 | 1.87 | 1.54 | 3.11 | V filter chain, whole |
| pj | hard | mf_project | 40,577 | 0.058 | 1 | 0.00 | 0.00 | 0.13 | motion field projection |
| rs | hard | fc_rstore | 16,495 | 0.028 | 192 | 15.73 | 12.27 | 15.40 | row store |
| fb2 | hard | frame_mem_uram | 24,128 | 0.056 | 144 | 23.59 | 18.40 | 23.13 | final-picture ring |
| miy | hard | mi_store (luma) | 17,855 | 0.037 | 19 | 4.59 | 5.21 | 6.59 | block information, luma |
| miu | hard | mi_store (chroma) | 17,855 | 0.037 | 18 | 1.08 | 1.10 | 1.45 | block information, U |
| miv | hard | mi_store (chroma) | 17,855 | 0.037 | 18 | 1.08 | 1.10 | 1.45 | block information, V |
| rcg | loose | - | 195,488 | 0.301 | 50 | 1.68 | 1.82 | 2.94 | reconstruction: glue, small units, line above a row |
| yg | loose | - | 41,769 | 0.071 | 18 | 1.22 | 1.13 | 1.56 | luma chain: feed, boundary lines, output; what the planes share |
| teg | loose | - | 52,465 | 0.094 | 17 | 2.68 | 2.22 | 2.99 | merge of the tile engines, their event stores and queues |
| hst | loose | - | 81,779 | 0.137 | 7 | 0.81 | 0.64 | 1.10 | registers, stream and DRAM ports, frame state, sequencer |
| **sum** | | | 3,775,838 | 5.768 | 785 | 69.38 | 58.40 | 85.76 | |

- **One layout serves the four tile engines, one the two chroma chains, one the two chroma `mi_store`s.** `tile_syntax` has no
  parameter that differs between engines, and the filter chain takes its plane as an input. The netlist's cell counts differ
  by under 1 % because the synthesis ran on each copy separately.
- The luma chain is cut into its filters, because whole it is 565 k cells. A chroma chain is 361 k and stays whole.
- `rs`, `fb2`, `miy`, `miu` are memory arrays with little logic.
- The 371 k loose cells are glue between blocks. They are one placement job, of the size of the largest block.
- `fb0` (130 k cells, 70.8 Mbit) is in state `now` only. States s70 and s29 are without it (K60-255): no part, no memory, no cell of it, and its read wires go to the row store.
- **TPE.** With two tiles an engine (from batch 31 on) `ts`, `teg` and `hst` get more state: a second tile's contexts and windows, eight lanes. Those rows of the
  table, their wires and their needed clocks are the ones to count again; the filters, prediction and the memories of `rs`, `fb2` and `mi_store` do not depend on it.

## 2. The wires

20,894 signals join the parts once `fb0` is gone (27,519 between the netlist's 46 units, before grouping and with `fb0`). The table lists pairs with 150 signals or more. "Out of logic" means the
driver is not a flip-flop, so part of the clock is gone before the wire starts.

| from | to | signals | out of logic | need, worst ns | need, median ns |
|---|---|---:|---:|---:|---:|
| hst | rcg | 3864 | 4 | 2.640 | 0.347 |
| hst | ts0 | 1974 | 586 | 1.818 | 0.314 |
| hst | ts1 | 1974 | 586 | 1.796 | 0.315 |
| hst | ts2 | 1974 | 586 | 1.767 | 0.315 |
| hst | ts3 | 1974 | 586 | 1.919 | 0.315 |
| ts0 | teg | 1091 | 250 | 2.128 | 0.329 |
| ts1 | teg | 1091 | 250 | 2.129 | 0.329 |
| ts2 | teg | 1091 | 250 | 2.128 | 0.329 |
| ts3 | teg | 1091 | 250 | 2.128 | 0.329 |
| hst | die | 829 | 199 | - | - |
| teg | rcg | 790 | 764 | 2.453 | 0.709 |
| hst | yg | 759 | 27 | 1.117 | 0.161 |
| hst | pj | 694 | 5 | 1.231 | 0.543 |
| rcg | mc | 589 | 404 | 1.618 | 1.169 |
| die | rcg | 518 | 518 | - | - |
| die | lb | 516 | 516 | - | - |
| hst | uch | 500 | 14 | 0.836 | 0.161 |
| hst | vch | 500 | 14 | 0.836 | 0.161 |
| yg | ylr | 489 | 92 | 2.152 | 0.816 |
| mc | rcg | 463 | 9 | 2.521 | 1.000 |
| rcg | rs | 401 | 401 | 1.497 | 1.059 |
| teg | hst | 390 | 386 | 1.919 | 0.928 |
| rcg | lb | 362 | 66 | 1.109 | 0.207 |
| itx | rcg | 337 | 336 | 1.810 | 1.390 |
| pj | hst | 310 | 6 | 1.160 | 0.184 |
| yg | uch | 272 | 20 | 1.117 | 0.131 |
| yg | vch | 272 | 20 | 1.117 | 0.131 |
| rs | rcg | 252 | 252 | 1.974 | 0.690 |
| yg | ylf | 238 | 18 | 2.339 | 0.168 |
| ip | rcg | 234 | 0 | 2.070 | 0.876 |
| ylf | yg | 203 | 2 | 1.036 | 0.307 |
| rs | uch | 192 | 192 | 0.624 | 0.624 |
| rs | vch | 192 | 192 | 0.624 | 0.624 |
| rs | yg | 192 | 192 | 0.774 | 0.774 |
| ylf | ycdef | 192 | 0 | 0.220 | 0.218 |
| yg | ycdef | 184 | 35 | 2.256 | 1.492 |
| yg | ysr | 168 | 56 | 2.152 | 0.324 |
| hst | teg | 151 | 15 | 1.502 | 0.131 |
| lb | rcg | 150 | 96 | 1.238 | 0.868 |

What this says about places:

- **The tile engines sit round `teg`** (their merge and queues), 1,091 signals each.
- **`hst` drives the most wires, 1,974 to an engine and 3,864 to reconstruction, but nearly all are registers written before
  a frame.** They count for tracks and not for the clock, if they are treated as such (request 5).
- **`mc`, `itx` and `ip` sit at `rcg`.** `itx`'s answer comes straight out of a memory and its select logic.
- **The row store is wanted by everybody**: reconstruction and all three chains read it, none of it from a register.
- **`mi_store` has few wires, but some are late**: the luma filters send it addresses that need up to 2.26 ns. The first plans put it far away and
  missed 3.03 ns there by 0.44 ns. Now it is 2.9 mm from CDEF.
- `fb2` can be far away.

## 3. The memories

**How they are modelled.** `synth/chip/sram_lib.py` gives a memory's area, height and access time from its width and depth. The
formula is fitted to the 26 `fakeram45` macros that OpenROAD-flow-scripts ships for Nangate45. Those are themselves estimates
of a generator, not silicon. Arrays are cut at 2048 words and 128 bits. One read and one write port: x 1.3 area, ASSUMED.

**Is it believable?**

| | um2 a bit | source |
|---|---:|---|
| this model, large single-port array | 0.45 to 0.60 | fit; `fakeram45_2048x39`: 206.9 x 219.8 um = 0.57 |
| a 6T cell at 45 nm, alone | 0.346 | Intel's 45 nm announcement (153 Mbit test chip) |
| a 6T cell at 45 nm, alone | 0.242 | a 45 nm bulk foundry process, from a paper's abstract |
| a whole 45 nm two-port macro (8T) | 1.5 | 667 kbit/mm2, 45 nm SOI, ISSCC 2010; read in a search summary, not in the paper |
| **this plan, all memories, s70** | **0.84** | 58.4 mm2 / 69.4 Mbit |

- Single port: yes. 0.45 to 0.60 is a cell of 0.25 to 0.35 filling 55 to 75 % of a macro.
- **Two ports: uncertain, and that is nearly all of ours.** A real 8T macro may be anywhere from 0.8 to 1.5.
- Narrow memories cost far more a bit: the 48 memories of 5 bits in the three `mi_store`s hold 0.98 of their 6.75 Mbit and take 1.79 of their 7.40 mm2.

| factor for one read and one write port | memories mm2 | die mm2 |
|---|---:|---:|
| 1.0 (single port, or time-shared) | 45.4 | 80 |
| **1.3 (assumed)** | 58.4 | 96 |
| 2.0 | 88.9 | 134 |

(die: parts scaled at 80 % macro utilisation, plus the same 10.4 mm2 of channels and ring.)

**The states.**

| state | Mbit | macros | memories mm2 | parts mm2 | die mm |
|---|---:|---:|---:|---:|---:|
| as built, 32dbc94 | 277.9 | 1,186 | 293.2 | 380.2 | - |
| s70 | 69.4 | 785 | 58.4 | 85.8 | 9.81 |
| s29 | 28.8 | 737 | 24.9 | 43.9 | 7.20 |

The 69.4 and 28.8 Mbit are summed here from single arrays; docs/chip-memory-size.md arrives at 69.5 and about 29 its own way.
Of s70's changes, the motion-field band and the four-lane macros of the row store are designs, not built.

**`fb2` with fewer ports and fewer lines (request 3).** Two ideas act on the same array: one read and one write at `clk` (this plan assumes it), and a ring of 288 lines
instead of 384, which the memory work has as a model result, not built (its figure of 10.6 Mbit counts 72-bit words; at 10 bits a sample it is 5.9). They fit together: the two banks are
the even and the odd groups of four samples, so the bank depends on x alone and the ring's length on y alone. At 2,048 words a memory holds 4 lines of a bank in luma and 8 in chroma,
and 288 lines divide by both.

| `fb2`, 10 bits a sample | Mbit | memory mm2 |
|---|---:|---:|
| 384 lines, two reads and two writes | 23.6 | 28.3 |
| 384 lines, one read and one write (this plan) | 23.6 | 18.4 |
| 288 lines, one read and one write | 17.7 | 13.8 |
| 384 lines, single port | 23.6 | 14.2 |
| 288 lines, single port | 17.7 | 10.6 |

**Built on 2026-12-28 with single ports** (`rtl/pic_ring.sv`, K60-265, docs/frame-memory.md). Synthesised alone at the decoder's parameters (4167b4a against 19fbe2c, two
numberings): 144 macros of 4096 x 40 with one port, 14.2 mm² by the model against 28.3 with two reads and two writes; logic 21.0 kNAND2-eq and 893 flip-flops; the worst path needs 0.75 ns.
The picture no longer waits for two write ports: UEQSkaqrMZA at 4K, card-like DRAM, takes 1,548,582 clocks instead of 1,576,638 for frame 0 (key frame) and
1,557,656 instead of 1,585,591 for frame 3, pictures identical (0a8d6aa against 19fbe2c).
What was counted before it was built:

- **Reads: one a bank, always.** The flush asks for `fl_x` and `fl_x + 4` (`dec_top`), and it starts every line at 0 and steps by 8 (`dec_host`).
- **Writes: not always.** `fc_out` deals two groups a clock to two ports without looking at x. Both groups of one segment are neighbours and go to different banks. Groups of two
  planes may meet in one. Then one waits in `fc_out`'s FIFO, or the deal is made by bank. **Counted** (`tb/fb2_probe.sv`, `tools/fb2_ports.py`): on two small clips
  (10 bit with every filter; super-resolution) one clock in three with writes has both in one bank, one in six with V's banks swapped. Dealt by bank, `fc_out`'s FIFOs get 47 deep of 64.
  **A whole 4K frame says the same** (UEQSkaqrMZA frame 3, 10 bit, the card's configuration): 1,555,200 clocks with writes, each with two; 518,400 of them (one in three) in one bank, 252,032 (one in six) with V's banks
  swapped. Dealt by bank the FIFOs get 47, 16 and 15 deep (Y, U, V), a segment waits at most 107 clocks and nothing overflows: **the deal by bank costs no clock**, with the segments arriving as they did.
- **V's banks swapped (bank = x / 4, inverted for V): take it, it is free on the read side.** U and V come at the same column, so written together they always meet in one bank (all 9,434 such clocks of the two clips, all 266,363 of the 4K frame); swapped, never.
  Luma still meets a chroma plane in half the cases (6,002 of 11,970 clocks in the one, 2,788 of 6,042 in the other). The flush reads one plane at a time, the groups at x and x + 4 with x a multiple of 8: one from each bank,
  swapped or not. The two halves of V's data change places. Each memory holds one plane, so that is a crossing of wires at V's memories, no gate (read, not synthesised). K60-263's new flush engine keeps the rule: agreed with its author,
  and its bench checks x. Counted again with it (f9e234a, the same three runs, pictures bit-exact): every one of 1,610,986 reads is such a pair, none has both groups in one bank; the writes are the same to the clock.
- **Single port may be possible**: the flush reads rows that are final and the chain writes later ones, so one memory should never be read and written in the same clock, if rows are released in
  whole memories (4 lines luma, 8 chroma). A ring released by what a band wrote ends 19 lines above the row and would have to round. **In the 4K frame it holds:** in 1,446,977 clocks
  the flush read while the chain wrote, in none of them the same memory of 2,048 words. With K60-263's flush engine, which reads
  in almost every clock (1,555,167 of 1,555,200 reads right behind the one before): **again none, in 1,462,881 clocks** with both. The writes were 12 to 43 memories ahead in luma and 3 to 10 in chroma. This stream
  has rows of 64 lines, so the ring in use is 192 lines, 48 and 12 memories: it came within 5 and 2 of its end. The count compares picture lines and would not see a clash across that end; there was none, the distance never reached it.
  **Today's rules exclude a clash, with a slow DRAM too** (read in `dec_top`, no run with a full ring): a row is released to the flush when no band writes it any more, and `hold_fc` lets the chain start band r only when row r - `FRAME_WIN2`,
  the last user of its slot, is flushed. K60-263's engine reports a row flushed only at the write answer to its last burst, so after its last read (its author, from the code of f9e234a); a suite with a full ring is planned there. A slot is 64 or 128 lines of luma and 32 or 64 of chroma, always whole memories. A ring released by lines (288 lines) loses this unless it rounds to whole memories.

**What changes at 29 Mbit** (`plan-s29.svg` of commit 4f100e2f). `fb2` goes from 23.1 to 2.0 mm2, the row store from 15.4 to 2.1, luma's `mi_store` from
6.6 to 1.1. The memory arrays stop shaping the floorplan: the tile engines (13.4 mm2) become the largest group. The row store is 2.5 mm
from reconstruction and not 5.0, and its answer arrives at 2.79 ns with slow wires. **A register
that exists only for s70's distances would be waste at s29.** Shapes at s29 are made up; only the sums come from the plan.

## 4. The floorplan (state s70)

| part | x, y mm | w x h mm | shape |
|---|---|---|---:|
| ts0 | 0.11, 0.11 | 2.16 x 1.52 | 1.4 |
| ts1 | 0.11, 1.73 | 2.16 x 1.52 | 1.4 |
| ts2 | 0.11, 3.36 | 2.16 x 1.52 | 1.4 |
| ts3 | 0.11, 4.98 | 2.16 x 1.52 | 1.4 |
| itx | 3.70, 1.01 | 0.79 x 1.19 | 1.5 |
| ip | 3.70, 0.11 | 0.79 x 0.80 | 1.0 |
| mc | 4.59, 0.11 | 0.83 x 2.09 | 2.5 |
| lb | 2.37, 0.11 | 1.23 x 1.61 | 1.3 |
| ycdef | 2.37, 5.17 | 1.23 x 1.12 | 1.1 |
| ylf | 4.85, 5.28 | 0.58 x 1.01 | 1.8 |
| ylr | 3.70, 5.28 | 1.05 x 1.01 | 1.0 |
| ysr | 3.70, 4.41 | 0.32 x 0.76 | 2.4 |
| uch | 5.52, 4.05 | 2.81 x 1.07 | 2.6 |
| vch | 5.52, 5.22 | 2.81 x 1.07 | 2.6 |
| pj | 3.70, 4.06 | 0.32 x 0.25 | 1.3 |
| rs | 5.52, 0.11 | 4.17 x 3.84 | 1.1 |
| fb2 | 2.37, 6.39 | 7.33 x 3.31 | 2.2 |
| miy | 0.11, 6.60 | 2.16 x 3.09 | 1.4 |
| miu | 8.44, 4.05 | 1.26 x 1.07 | 1.2 |
| miv | 8.44, 5.22 | 1.26 x 1.07 | 1.2 |
| rcg | 3.70, 2.30 | 1.73 x 1.66 | 1.0 |
| yg | 4.12, 4.06 | 1.31 x 1.11 | 1.2 |
| teg | 2.37, 1.82 | 1.23 x 2.35 | 1.9 |
| hst | 2.37, 4.27 | 1.23 x 0.80 | 1.5 |

- **Method.** A slicing tree: the die is cut in two again and again, each side as large as its parts. Simulated annealing looks for
  the tree with the least wire, a signal out of logic counting six times, a frame register 0.15, and a crossing over 3.03 ns
  counting heavily. Three searches of 0.9 M moves ended at 135, 135 and 148 m of weighted wire, with different plans. **This is a good plan, not the best.**
- **Part area** = memories / 0.80 + cells x 1.106 / 0.50. 1.106 is measured (what `repair_design` adds to the decoder), 0.50 is what
  step 1 closed with, 0.80 is assumed. Step 1's blocks with memories came out 29 to 40 % larger than this (`mc` 2.40 mm2 against 1.86,
  `ylr` 1.62 against 1.17), because its packer filled only half of the area with cells and memories together.
- **Pins** go on the side that faces the block at the other end, on metal5 (left, right) and metal6 (top, bottom), 0.56 um apart.
  `tools/chip_floor.py trial` writes them with positions. **Copies of one layout have all their pins on one side**, for the engines the right one.
  With each pin on its own best side the lowest engine sent 3,113 signals up through the 20 um gap to the next engine, and the router could not resolve it.
- **Metals.** Blocks use metal1 to metal6, **but only metal1 to metal4 over their memories**. Step 1's abstracts
  block metal1 to metal4 only, but no block with memories has been routed yet, so what it needs of metal5 and 6 is open. Metal7 and metal8 belong to the top and pass over blocks. Metal9 and metal10 carry power.
  Nangate45's pitches: 0.28 um on metal5 and 6, 0.8 um on 7 and 8.
- **In total there is wire enough**: the top needs 78 m, metal7 and metal8 have 240 m of tracks over the die. **Locally there is not.** `trial` lays
  every net on a 100 um grid and counts tracks (60 % of metal7 and 8 everywhere, 50 % of metal5 and 6 where nothing blocks them, both assumed):

  | | grid cells over their tracks (across and up counted apart) | worst |
  |---|---:|---:|
  | as wired today, channels of 20 um, metal5 / 6 taken by every hardened part | 11.9 % | 5.2 |
  | with request 5 | 3.7 % | 2.4 |
  | with request 5, channels of 100 um | 2.8 % | 3.9 |
  | with request 5, metal5 / 6 open over the blocks' memories | 0.7 % | 1.5 |
  | **all three (this plan)** | **0.4 %** | **1.8** |
  | this plan without request 5 | 3.8 % | 2.6 |

  What is left lies round the tile engines, `teg` and `lb`. The search does not see crowding; `lb` between the lowest engine and `teg` is a mistake it made.
- **The 1,305 wires in one cell are the frame registers.** OpenROAD's router stopped there on today's wiring (cells of 2.85 um; the plan with channels of 20 um). The cell
  is at (2.23, 1.04) mm, on the right edge of the lowest engine beside `lb`. Its congestion report shows one trunk running up the pin side of all four engines, up to 1,617 wires
  in a cell that has room for a few, and all of them come from `hst` to the four engines: 1,156 of them go on to `rcg`, 214 to `yg`. Next, far behind,
  are the lowest engine's own 389 signals to `teg`, which have to pass the same place. No other pair of parts is in that trunk.
- **Another placement does not replace request 5.** The same estimate, channels of 100 um, metal5 and 6 open over memories:

  | plan | as wired today, over / worst | with request 5 |
  |---|---:|---:|
  | this plan, engines in one stack | 3.8 % / 2.6 | 0.4 % / 1.8 |
  | engines two by two | 3.2 % / 2.3 | 0.3 % / 1.7 |
  | `lb` moved away, below `ycdef` | 6.8 % / 2.3 | 0.6 % / 1.7 |
  | `hst` between `teg` and `lb` | 5.6 % / 2.6 | 0.6 % / 1.9 |
  | engines two and two, left and right of `teg` and `hst` (`--pairs`, searched) | 3.3 % / 2.5 | **0.2 % / 1.5** |

  The best placement takes a sixth off; the copies take off nine tenths, in every plan. A register that all four engines read must pass all four, wherever they stand.
  With the copies in, the last plan is the better one, half the crowding for the same clock (one pair over 3.03 ns with slow wires, none with fast). **The router says the opposite** (section 7, item 1): three times this plan's overflow. What it lacks: its cells of 100 um each average over some 35 of the router's, so wires bunched at a part's pins or in one strip (the metal6 wires up through `teg`) count as spread out. **Do not choose a placement by it**; the tool says so too.
- **Power**: ASSUMED, not designed. A ring of 60 um, straps on metal9 and metal10 over the whole die, down to each block's own metal4
  straps and across each memory. OpenROAD-flow-scripts' standard grid also takes metal7 inside blocks; here it must not, or the top loses
  that layer for its wires. No voltage-drop figure exists.
- **Clock**: enters at the middle of the south edge, runs on metal7 and metal8 to the middle of the die and from there as an H-tree
  to the clock pin of each block. Every block has its own tree behind that pin. The delay inside a block's tree differs from block to block,
  so the top tree must balance against it. ASSUMED: 0.10 ns for skew and jitter together. `clk2x` left with request 3 (K60-284).

### Wire delay

`tools/chip_wire.py` computes it: a wire with a buffer every so often, Nangate45's own delay tables for the buffers, OpenROAD-flow-scripts'
resistance and capacitance for the wire, the spacing chosen for the least delay.

| layer | ns a mm | used for |
|---|---:|---|
| metal3 | 0.21 | the flow's default for signals: **wrong for the top** |
| metal5, metal6 | 0.14 | "slow": wires in the channels between blocks |
| metal7, metal8 | 0.05 to 0.06, buffer every 3 to 4 mm | "fast": wires over the blocks |

Times 1.2 for detours (assumed). Fast wires still need places for their buffers: at 3 to 4 mm the channels are enough.

**Correction (K60-297, 2026-12-30): these wires are too light.** The capacitance comes from the same `setRC.tcl` that turned out 1.22 times too small against extracted
wires (one crowded block, `itx2d`; resistance checked and right; see the note in [chip-layout.md](chip-layout.md)). With the measured values `tools/chip_wire.py` gives:

| layer | ns a mm as used | with the measured capacitance | |
|---|---:|---:|---|
| metal3 | 0.207 | 0.230 | measured |
| metal5 / metal6 | 0.137 / 0.140 | 0.148 / 0.146 | measured |
| metal7 / metal8 | 0.049 / 0.043 | 0.056 / 0.049 | ASSUMED: the same 1.22, nothing was routed there |

A buffered wire gets slower by 4 to 14 %, less than its capacitance grows, because part of the delay is the buffers' own. What rests on it: the wire delays and "with the slow
wire" columns of section 5, the pairs over a target there and in "In short", and the wire part of the requests in section 6. `plan` run again with 0.151 and 0.069 ns a mm (the
parameters 0.140 and 0.060 times the ratios above; 0.151 is metal5's, the slower of the two) counts, at 69 Mbit:

| | as printed | with the measured capacitance |
|---|---:|---:|
| pairs over 3.03 ns, slow / fast wires | 1 / 0 | 2 / 0 |
| pairs over 2.50 ns, slow / fast wires | 22 / 5 | 25 / 6 |
| row store to reconstruction, slow wires | 2.91 ns | 2.98 ns |

The second pair over 3.03 ns is one signal of `hst` to `rcg`, at 3.04 ns. The row store's answer still fits, but with the 2.10 ns that docs/no-fb0.md expects it would be 3.11 ns
with slow wires, not 3.04. The tables and `params.tsv` are left as they were. Wires at the top with more space between them would have less capacitance than inside a crowded block.

## 5. Crossings and the clock

> **Out of date, do not quote (2026-12-30, K60-297).** This section's table, the clock lines of "In short" and the requests of section 6 are of commit **32dbc94**. The RTL has changed at the very crossings that were thin:
> the row store to reconstruction needs 1.24 ns before wires and no longer 1.97 (75362db, [no-fb0.md](no-fb0.md)); `hst` to reconstruction is 50 wires and no longer 3,864
> (`REG_COPIES=1`, [chip-registers.md](chip-registers.md)). The wires are too light as well (correction above). A table from the netlist of batch 38 replaces it.

Two targets: 3.03 ns (330 MHz, the bar of docs/chip-clock.md) and 2.50 ns (400 MHz, about where the decoder stands before layout).

The table lists the pairs that miss a target, out of `plan`. Signals over a target are counted twice: with the slow wire, and after the slash with the fast one.
"Need" is the longest path of the pair before any wire, from flip-flop or memory through both parts to flip-flop or memory.

| from | to | signals | out of logic | mm | wire ns, slow / fast | need without wires ns | with the slow wire ns | over 1st target | over 2nd target | |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| hst | rcg | 3864 | 4 | 1.66 | 0.28 / 0.12 | 2.64 | 3.02 | 0 / 0 | 28 / 20 | for the 2nd target |
| hst | ts0 | 1974 | 586 | 5.04 | 0.85 / 0.36 | 1.82 | 2.76 | 0 / 0 | 36 / 0 | for the 2nd target, or over the blocks |
| ts0 | teg | 1091 | 250 | 2.97 | 0.50 / 0.21 | 2.13 | 2.73 | 0 / 0 | 10 / 0 | for the 2nd target, or over the blocks |
| ts1 | teg | 1091 | 250 | 2.89 | 0.48 / 0.21 | 2.13 | 2.71 | 0 / 0 | 10 / 0 | for the 2nd target, or over the blocks |
| ts2 | teg | 1091 | 250 | 2.89 | 0.48 / 0.21 | 2.13 | 2.71 | 0 / 0 | 10 / 0 | for the 2nd target, or over the blocks |
| ts3 | teg | 1091 | 250 | 3.60 | 0.60 / 0.26 | 2.13 | 2.83 | 0 / 0 | 10 / 0 | for the 2nd target, or over the blocks |
| teg | rcg | 790 | 764 | 1.84 | 0.31 / 0.13 | 2.45 | 2.86 | 0 / 0 | 32 / 13 | for the 2nd target |
| mc | rcg | 463 | 9 | 0.90 | 0.15 / 0.06 | 2.52 | 2.77 | 0 / 0 | 2 / 2 | for the 2nd target |
| rs | rcg | 252 | 252 | 5.00 | 0.84 / 0.36 | 1.97 | 2.91 | 0 / 0 | 48 / 0 | for the 2nd target, or over the blocks |
| yg | ylf | 238 | 18 | 0.66 | 0.11 / 0.05 | 2.34 | 2.55 | 0 / 0 | 4 / 0 | for the 2nd target, or over the blocks |
| ip | rcg | 234 | 0 | 2.18 | 0.37 / 0.16 | 2.07 | 2.54 | 0 / 0 | 1 / 0 | for the 2nd target, or over the blocks |
| yg | ycdef | 184 | 35 | 1.07 | 0.18 / 0.08 | 2.26 | 2.54 | 0 / 0 | 4 / 0 | for the 2nd target, or over the blocks |
| rcg | miy | 127 | 16 | 7.50 | 1.26 / 0.54 | 1.76 | 3.12 | 4 / 0 | 11 / 0 | register, or over the blocks |
| rcg | hst | 93 | 58 | 1.66 | 0.28 / 0.12 | 2.52 | 2.90 | 0 / 0 | 18 / 12 | for the 2nd target |
| ycdef | miy | 28 | 28 | 2.94 | 0.49 / 0.21 | 2.26 | 2.85 | 0 / 0 | 18 / 8 | for the 2nd target |

- **330 MHz: one pair misses it with slow wires, none with fast ones**: four address bits to luma's `mi_store`, by 0.09 ns.
- **400 MHz: 22 pairs miss it with slow wires, 5 with fast ones.** Those five need shorter logic, not better wires: they stand at 2.26 to 2.64 ns with none.
- The longest crossings are 7.5 mm (reconstruction to luma's `mi_store`) and 7.2 mm (`fb2` to the luma chain and to the host side): 1.3 ns slow, 0.5 ns fast.
- The row store's distance cannot be planned away. Of its 5.0 mm, 4.1 are inside the array, to its farthest memory. The 1.97 ns start in the memory (row store of 4ce5f99, docs/no-fb0.md at 1371102) and
  were measured with every memory answering in 0.305 ns, whatever its depth. A deep macro may be slower.
- The clock needed by a path between two parts was measured with everything at the netlist's own drive strengths. A layout re-sizes; step 1 saw 0.95 to 1.09 times.
- **`fb0`'s own input paths are left out**: they are the slowest of today's netlist (up to 2.66 ns at its doubled clock) and go with it. The row store registers its writes,
  which need 0.9 to 1.2 ns. Its read request is taken to need what `edge_line`'s takes now, 1.50 ns.

## 6. RTL requests

Nothing here is built. The branches of the helpers now changing `rtl/` were read for the row store (`k60-254-rsport`); the others only by name.

| | request | why | cost in clocks | when |
|---|---|---|---|---|
| 1 | **Row store's answer to reconstruction**: nothing. The select copies of 4ce5f99 were enough | 1.97 ns + 0.84 + 0.10 = 2.91 ns, under 3.03. Wires on metal7 / metal8 are the reserve (2.43) | none | **open until the next whole synthesis**, no RTL: `rs` is expected 6 % slower there (2.10), which makes 3.04 against 3.03 with ordinary wires. The plan puts this net on metal7 / metal8, where it has 0.5 ns to spare |
| 2 | Row store as three modules, one a plane | **Weak.** With each plane in a block of its own the luma answer still needs 3.11 ns: luma alone is 2.6 x 4.0 mm. Chroma gets to 2.85 ns | none | **no** |
| 3 | **`fb2` with one read and one write port at `clk`**, banks by even and odd groups. **The plan's area assumes this.** | **done, K60-265 (one port in all) and K60-284.** Before: two of each at `clk2x`. Without it `fb2` is 28.3 mm2 of memory and not 18.4, and the chip has a second clock | to be counted: two planes' writes can meet in one bank (section 3) | before `fb2` is hardened, together with the ring of 288 lines |
| 4 | `mi_store`: a register in front of the address arithmetic of `cd_clr` / `cd_we` (it sits behind it now), and for 400 MHz one at CDEF's `rd2_row`, `rd2_col` | 3.12 ns; 2.85 ns | none for the first if no reader looks one clock later (not checked); +1 clock a CDEF look-up for the second | **not now**; on the list for 400 MHz. At 330 MHz the four bits need a wire on metal7 / metal8 |
| 5 | **Frame registers: each part keeps its own copy** and all are written over one bus of about 47 wires | 1,388 of `hst`'s 1,974 signals to each engine and 3,860 of its 3,864 to reconstruction are such registers. The copies take them off the top: 50 m of wire instead of 78. They also end the 2.64 ns path of 28 `hdr` bits | two for each start, about eight a frame. 7,500 to 12,500 more flip-flops, at most 0.08 mm2 of cells. Design: docs/chip-registers.md | designed, not built; before `ts` is hardened, because it changes its pins |
| 6 | `rst`: a register in each block | one net over the whole die | none | with 5 |
| 7 | Remove the test outputs `blk_rec`, `tx_rec` of `tile_engines` | the merge of 684 bits an engine ended in logic that nothing reads (`dec_host` left those ports open). It saves that merge, not wires across the top: `blk_rec` still goes to each engine's event store, which sits beside the merge. The 514 unread bits of `ev_blk` are inside `teg` too and stay | none | **done**, commit fb180c8 on this branch |

**3 and 5 are the ones that matter.** 3 is about area, 5 about whether the top routes.

## 7. The run plan

Heavy jobs wait for a go. Times and memory come from step 1's seven runs (`python3 tools/chip_floor.py jobs`): at most 19 s
and 12.7 kB a thousand and a cell to the clock tree, 20 kB an instance with global routing.

| layout | copies | cells | macros | hours to the clock tree | peak GB, clock tree | peak GB, global route | measured |
|---|---:|---:|---:|---:|---:|---:|---|
| ts | 4 | 221,278 | 18 | 1.2 | 3.8 | 6.1 | from the line above |
| itx | 1 | 288,084 | 49 | 0.9 | 3.9 | 7.7 | yes |
| ip | 1 | 214,139 | 0 | 0.8 | 3.3 | 6.0 | yes |
| mc | 1 | 304,464 | 33 | 0.7 | 4.0 | 8.0 | yes |
| lb | 1 | 335,947 | 37 | 1.0 | 4.3 | 8.8 | yes |
| ycdef | 1 | 249,565 | 8 | 1.3 | 4.2 | 6.8 | from the line above |
| ylf | 1 | 88,817 | 6 | 0.5 | 2.1 | 3.1 | yes |
| ylr | 1 | 130,386 | 7 | 0.4 | 2.5 | 4.0 | yes |
| ysr | 1 | 57,380 | 7 | 0.3 | 1.7 | 2.3 | from the line above |
| uch | 2 | 359,711 | 41 | 1.9 | 5.6 | 9.3 | from the line above |
| pj | 1 | 40,577 | 1 | 0.2 | 1.5 | 1.9 | from the line above |
| rs | 1 | 16,495 | 192 | 0.1 | 1.2 | 1.4 | from the line above |
| fb2 | 1 | 24,128 | 144 | 0.1 | 1.3 | 1.6 | from the line above |
| miy | 1 | 17,855 | 19 | 0.1 | 1.2 | 1.4 | from the line above |
| miu | 2 | 17,855 | 18 | 0.1 | 1.2 | 1.4 | from the line above |
| top | 1 | 371,501 | 92 + 20 blocks | 2.0 | 5.7 | 9.6 | from the line above; the wires across the die are not in it |

Order:

1. **The empty floorplan**: black boxes, pins, real nets, global routing. Tried twice with channels of 20 um and metal5 / 6 blocked over
   every hardened part. It loads (1 s, 0.16 GB). The global router takes 12 GB. As wired today it ended in an error, 1,305 wires through one grid
   cell (GRT-0229, limit 1,300; section 4 says whose); with request 5 it was stopped after 29 minutes in its second round of removing overflow. **Third try: it routes, not yet without overflow.** Request 5 in,
   channels of 100 um, metal5 / 6 open over memories. 15,541 nets, 33.9 m of wire, 20 minutes, 13 GB. After its three rounds of removing overflow 100,265 wires too many are left, summed
   over the grid cells: 0.85 % of what the wires use (9 % of the tracks). 89 % of it is on metal5 and 6. At the worst spots 10 wires want 7 tracks of a cell of 2.85 um. They lie beside `teg`, where
   the wires between it and `ts0` and `ts3` and the ones from `hst` to the engines share the channel, and round `uch`, `vch` and their `mi_store`s (the report lists 20,000 places,
   not all). As it stands, detailed routing would leave shorts there. 
   **Fourth try, the engines in pairs (`--pairs`): worse.** The same nets, tracks and three rounds:

   | | this plan | in pairs |
   |---|---:|---:|
   | overflow left, wires summed over grid cells | **100,265** | 290,915 |
   | of what the wires use | 0.85 % | 2.3 % |
   | on metal5 / 6 / 7 / 8, thousands | 33 / 56 / 5 / 6 | 6 / 253 / 10 / 22 |
   | wire | 33.9 m | 36.5 m |

   Placement alone does not clear metal5 and 6. In pairs, all that `hst` exchanges with the south edge (829 wires to the DRAM and host pins) and with two of the engines runs up and down through `teg`, on metal6.

   **Where this plan's overflow is, and what would relieve it** (`tools/chip_floor_overflow.py`; shares of the 20,000 places the report lists, so not of everything; the last column is reasoned, not routed):

   | place | share | wires | relief |
   |---|---:|---|---|
   | over `uch` and `vch` | 37 % | their own to and from `miu`, `miv` | **pins moved.** The tool puts all pins of a copied block on one side, the left one; the `mi_store`s are on the right. The side only has to be the same in both copies, wire by wire: pins to `miu` / `miv` on the right |
   | `lb`'s left part and the channel to `ts0` | 14 % | `ts0` to `teg` | `teg` begins above `ts0`: fewer wires (below), or `teg` as a narrow strip along all four engines, with `lb` to its right |
   | `ycdef` | 8 % | `ts3` to `teg` | the same at the other end |
   | `teg` | 11 % | all four engines to `teg` | fewer wires |
   | the channel beside the engines | about 15 % | `hst` to all four engines, 576 | a wider channel (100 um has about 250 tracks up and down for them on metal6 and 8), or fewer wires |
   | `itx` | 6 % | `ip` to and from reconstruction | `ip` beside `rcg` |

   **The 1,091 wires from each engine to `teg`**, by name in the netlist of 32dbc94:

   | | wires | does each engine need its own? |
   |---|---:|---|
   | block record `blk_rec` | 637 | yes, all four write at once. But one record a block: sent in two clocks it is 319. Checked below: it costs nothing |
   | CDF rows read back `rb_data` | 246 | **no.** One engine is read at a time, between tiles, and the row leaves for DRAM 64 bits a clock. 62 wires in four clocks, or one bus passed from engine to engine |
   | restoration unit `lr_rec` | 84 | yes, but rarely used: could take two clocks |
   | transform record, coefficients | 85 | yes, every clock |
   | the rest | 39 | |

   Read-back in four clocks and the block record in two make 1,091 about 590. In the bundle to all four engines, 246 of the 576 are CDF rows for the load (`def_data`), which arrive from DRAM 64 bits a clock:
   62 wires would do there too. The motion field's 224 are needed as they are. In its LEF a hardened part's own share of metal5 / 6 is one piece in its middle.

   **Fifth try, this plan with two of the reliefs: better than half gone, still not clean.** Pins of `uch` and `vch` to their `mi_store` on the right side (149 each, the same in both copies), CDF rows over 62 wires to the
   engines and back (`--copies --fewer 1`; 14,437 nets, 21 minutes, 13 GB):

   | overflow left | total | metal5 | metal6 | metal7 | metal8 | of what the wires use | wire |
   |---|---:|---:|---:|---:|---:|---:|---:|
   | third try | 100,265 | 32,640 | 56,279 | 5,005 | 6,341 | 0.85 % | 33.9 m |
   | **this one** | **42,740** | 2,717 | 27,615 | 5,745 | 6,663 | 0.42 % | 29.7 m |

   Over `uch` and `vch` nothing is left. The report now lists every place (16,509, under its limit). `lb` has 42 % of it (four fifths `ts0` to `teg`), `ycdef` 13 % (nine tenths `ts3` to `teg`),
   `teg` 14 %, `ts0` and `ts1` near their right edge 13 % (the bundle from `hst` to all engines and `ts0` to `teg`), `itx` 6 % (DRAM to `rcg`, `ip` to and from `rcg`). By wires, two thirds are engine to `teg`.
   So the end engines' wires to `teg` are what is left: `teg` spans `ts1` and `ts2` but only the edges of `ts0` and `ts3`, and `lb` and `ycdef` stand in the way with one or two free tracks a cell. Next: the block record over 319 wires (`--fewer 2`,
   files made, not routed), and `teg` as a strip along all four engines if that is not enough.
   *`ip` beside `rcg` was left out.* `ip` and `itx` stand in one column under `rcg` with `itx` on top, and `itx` has more wires to it (452 against 392): changing places moves the crowding and does not remove it. Side by side they would fit
   under `rcg` in width (1,690 of 1,725 um) only if `mc` goes elsewhere, which is a new tree and not a change of coordinates.

   **What fewer wires cost in clocks** (measured with `CUT_PROBE=1`, `tb/cut_probe.sv`; no RTL changed):

   *CDF rows, 1,501 a frame.* Better 64 wires than 62: DRAM's beats are 64 bits, four a row, and 62 would need every row cut anew.

   | | today | over 64 wires |
   |---|---:|---:|
   | load, before a frame's first tile | 6,041 clocks; no two rows closer than 4 clocks | the same and one or two: the beats pass as they come |
   | save, after the context tile's row | 9,012 clocks: 24 a group of four rows, 4 of them reading, 16 writing | 13,500 if the reading (then 16) still comes first; about today's or less if the group is written while it is read, both at 64 bits a clock |
   | copy at a tile's start | inside `cdf_store`, 1,501 clocks or twice that | the same, no wire of the top is in it |

   Clocks from `mf_small_8bit`, 8 frames, all equal, DRAM model with 32 clocks of latency and no stalls. The number of rows does not depend on the picture's size: the card's counter
   reads the same 6,004 beats for a 4K frame. The worst case, 4,500 clocks more a frame, is 0.3 % of a usual 4K frame (1.46 M clocks with a tile busy) and 0.08 % of the worst one of the six clips (5.33 M).
   The host waits for a save between tile rows, so this time is lost, not hidden; written while read, nothing is lost.
   *One shared bus for the read-back:* yes. `tile_engines` selects one engine (`rb_sel`), a save reads one engine, a tile is not running there, and `cdf_store` holds the row until the next read,
   so an engine needs a selection of 64 out of 246 and no register. The bus can pass from engine to engine, gated by the engine's number, with a register in each; the row's delay (`SV_WAIT`) grows by those clocks.
   The load needs the row together before it is written: 192 flip-flops in each engine, or a `def_mem` of four memories of 64 bits.

   *Block record in two halves.* 22,429 records of `tile_syntax_inter` (six streams, Argon among them), `_plain` and `_screen`:

   | from a record to | least clocks |
   |---|---:|
   | the next record of the same engine | **20** |
   | the first transform record behind it | 1, in 47 % of the blocks |
   | the next superblock start | 5 |

   So **no queue is needed**, a queue of one would stay empty: the record stands still in the engine's register until the next one (never seen to change), and the second half follows a clock after the first.
   What must be right is the order, because the transform record comes in that same clock. The event ("a block record") is pushed with the first half, as today; the record's memory is written a clock later.
   The reader already waits for the record (`out_valid` needs `b_ov`). Two counts are then needed: `tx_ack`'s reservation counts the record from its first half, the reader's fetch from its second.
   `pal_y` and `pal_uv` go in the first half, `tile_engines` counts colour maps by them. Cost: one clock when the store is empty and reconstruction waits, else none.
   Not checked: streams of 4K size; the shortest path in `blk_syntax` was not derived from the code, 20 is what these streams show.
2. **Synthesis of the decoder after the memory work** (80 GB, one job; hours). Everything below needs it, or it hardens memories that are
   about to go. Until then steps 3 and 4 can be rehearsed on blocks that do not change.
3. **`rs` and `miu`**: small in cells, mostly macros. They test the macro array flow, which nothing has tested yet.
4. **`itx`, `ip`, `mc`, `lb`, `ylf`, `ylr`** again, now with this plan's outlines and pin positions. Measured before without them.
5. **`ts`, `uch`, `ycdef`, `ysr`, `pj`, `miy`, `fb2`**. `ts` counts four times, so it comes first.
6. **Abstracts and timing models** of all blocks. Step 1's runs write them (`block.lef`, `block.lib`); nothing has read them back yet.
7. **The top**: 371 k cells, 92 memories, 20 blocks. Place, clock tree, repair, global route.

The top's global routing needs more than its line says: the router took 12 GB for the empty die of 90 mm2 alone, so reserve 24 GB.
Two block jobs side by side fit in 20 GB; the block layouts are about 9 h of work in a row, so 5 h in pairs.

### What can go wrong

- **`repair_timing` does not finish.** It did not at 900 k cells. The top's 371 k are under the 376 k that worked, but its nets are ten times longer.
- **OpenROAD's own errors.** RSZ-2007 and RSZ-2008 on nets at macros, worked round by `--keep-nets @macros`; `rtl_macro_placer` crashes
  on our flat netlists, so macros need our own packer.
- **`place.tcl` estimates every signal on metal3** (`set_wire_rc`). At the top that is four times too slow, and the repair would add thousands of buffers. It needs a layer by length.
- **Congestion** at 50 % utilisation: `ipred` and `cfl` overflowed when placed for wire length only. The routed figure of a block with
  real memory pins does not exist.
- **The timing models of blocks with memories** carry the memory model's access time, which is as uncertain as its area.
- **Four engines from one layout**: the pins sit in one place for all four. They stand in a row here for that reason; mirroring them in pairs is possible.

## What is measured, what is assumed

**Measured** (netlist or runs): cells, macros, bits; signals between parts and whether a register drives them; step 1's run times, memory, utilisation;
cell growth in repair. The clock each crossing needs without wires: OpenSTA on the decoder's repaired netlist, memories timed by shape
(`bin/chip_cross.sh`, 36,572 of 41,804 signal ends timed; the rest lead nowhere or to unconstrained ports). One figure in `needs.tsv` comes from docs/no-fb0.md. All of it at one tile an engine.

**Computed by a model**: memory area and access time; wire delay.

**Assumed**: the shares of tracks the top gets, and channels of 100 um; the factor for two ports; 80 % macro utilisation; detour 1.2; skew 0.10 ns; channel and ring widths; how far a wire runs inside a loose part or
a memory array (a quarter and half of its half perimeter); power and clock distribution; that a hardened block needs no extra time from its pins inwards;
all shapes of s29.

**`fb2` with a full ring (slow DRAM), counted on batch 34** (K60-265, `tb/fb2_probe.sv`, memories of 4,096 words by their place in the ring): `dec_host_flushslow` and `_pk10` stand
1,349,818 and 142,219 clocks with the ring full; no memory is read and written in one clock, there, in eight other decoder suites or in 1,462,886 clocks with both in UEQSkaqrMZA frame 3
at 4K. The same count for a ring one slot shorter gives 672,324 clocks in that frame. The super-resolution and tile-column suites never read and write in one clock at all, so they say nothing about this.

**Not looked at**: slow and fast corners (hold at the crossings: "The clock between the blocks" above), voltage drop, test logic, pads and the DRAM interface's own macro.
