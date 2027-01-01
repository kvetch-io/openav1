# The over-full strip beside the tile engines (K60-277, 2026-12-29)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

**Recommendation: leave the parts where they are, plan one pin layout for all four engines, and send two groups of wires more slowly: the restoration record 8 bits at a time, and the CDF
read-back over the block record's wires.** In the model that empties the strip (525 tracks short to 11) and takes the router's total from 5,284 to 1,953.

**Both are built (batch 36, section 5).** On the real netlists of batch 35, before and after, the shortage by place falls from about 5,600 to about 590 tracks, the total from about 9,800 to 4,700, and the decoder is
13.8 kNAND2 smaller at the same clock. Sections 1 to 4 are the study as it was, before any RTL.

The strip is y 1,600 to 1,750 um, between engines 0 and 1 and in the 101 um channel (`way0`) between the engines and `lb`: engine 0 stands below `teg`, and all its wires go up through that channel.

**How to read the figures.** One routing run each of docs/chip-registers.md's netlist and plan: batch 34's logic, batch 33's outlines, pins where the model puts them, no cells, no clock, no power grid.
*Total* is the router's sum over the metal layers, each by itself (the 2,882 of that page). *By place* is its list of places where tracks are really short. They differ most when pins are bad: the extra is then
almost all on metal7, probably where metal5 still had room (my reading, not proven). Compare variants with each other; none of it says what a finished chip will have.

## 1. Which wires, and how often they change

965 tracks are short in the strip, by place, as reported: engine 0 to `teg` 559, `teg` to all engines 167, `teg` to engine 0 88, `dec_host` to all engines 61, the pair's register copy 55, the rest 34.

Changes measured on engine 0 with `CUT_PROBE=1` (`wire_probe` in `tb/cut_probe.sv`), `te4_tall_8bit`, 256x768, four engines: frame 0 (key, 65,225 bytes, engine at work 274,859 clocks) and frame 1 (inter, 8,669 bytes, 116,401 clocks).

| group | wires | frame 0 | frame 1 | |
|---|---:|---|---|---|
| engine to `teg`: block record, in two halves | 319 | 1,193 records | 672 records | least clocks from one to the next, any engine: 51 and 20 |
| restoration record | 84 | 4 changes | 3 | least gap 86 clocks |
| CDF row read back | 64 | 0 | 0 | only in a save; an engine at work is never read (checked in `tile_engines`) |
| transform record | 54 | 3,432 | 1,892 | gaps of 3 clocks and less |
| coefficients | 31 | 27,311 | 1,321 | often clock after clock |
| superblock row and column | 26 | 11 | 11 | |
| `teg` to all engines: default CDF rows | 257 | 1,501 rows | 1,501 rows | clock after clock, only at a tile's start |
| `teg` to each engine: its header | 26 of about 60 | 8, before the start | 8 | |

Two frames of one clip. The widest groups are the slowest.

## 2. What placement alone gives

| variant | total | by place | in the strip |
|---|---:|---:|---:|
| as reported | 2,882 | 2,299 | 965 |
| channel 50 um wider (0.5 % of the die) | 1,776 | 1,145 | 257 |
| channel 100 um wider (1.0 %) | 1,590 | 972 | 59 |
| `teg` in the middle of its column, `lb` on top | 47,204 | 19,246 | 35 |
| `teg` at the bottom, `lb` above | 171,455 | 17,116 | 81 |
| `teg` in two parts, `lb` between them | 553,127 | 30,003 | 3,318 |

Moving `teg` empties the strip and breaks something else: engines 2 and 3 then pass the same channel, or `lb` loses its way to the die's edge. The two-part `teg` was my own bad arrangement: 1,600 merged wires have
to pass `lb`. Two parts side by side with `lb` elsewhere were not tried, and the merge in two steps is not in the RTL. The second engine of each pair is mirrored in every run, the reported one included.

**The pins are the weakest point.** The model gives each engine its own best pins. An engine hardened once and placed four times has one layout:

| pins | total | by place | in the strip | with the channel 100 um wider: total | by place |
|---|---:|---:|---:|---:|---:|
| the model's | 2,882 | 2,299 | 965 | 1,590 | 972 |
| **one layout for all engines** | **5,284** | **4,682** | 525 | 2,573 | 1,956 |
| random on their edges, two seeds | 6,782, 6,942 | 1,444, 1,676 | 328, 551 | 6,410 (one seed) | 899 |
| in reverse order | 11,410 | 2,336 | 566 | 9,977 | 1,300 |

So bad pins move the total by up to four times, the shortage by place by up to two. **5,284 is the figure to compare with from here on**, if the engine is hardened once. (200 um wider with one layout: 1,980 and 1,379.)

## 3. Fewer wires

A register in the way shortens a wire and saves none. Only the slow groups can be narrowed. Modelled by taking the wires out of the netlist; clocks read from the RTL, area estimated from the flip-flops (10 NAND2 each), none of it built.

| | change | wires saved | clocks per block | area |
|---|---|---:|---|---:|
| r | CDF read-back on the block record's wires | 64 an engine | 0 | under 1 kNAND2 |
| l | restoration record, 8 bits a clock | 76 an engine | 0 (**too good: built, it is 0.28 clocks a record**, section 5); the record is there about 10 clocks later | about 3 kNAND2 (**built: 13.8 kNAND2 less**) |
| b | block record in four quarters | 160 an engine | 0; 2 clocks later when the store is empty. Two records are at least 4 clocks apart by the states of `blk_syntax`: it just fits | about 6 kNAND2 |
| d | default CDF rows in groups of 64 | 182, one set | 0; a tile's start takes up to 2,311 clocks, not 1,501. Two tiles an engine: 0.1 % of the shortest 4K frame we have | about 8 kNAND2 |

| with one pin layout for all engines | total | by place | in the strip |
|---|---:|---:|---:|
| today's wires | 5,284 | 4,682 | 525 |
| **l + r** | **1,953** | **1,453** | **11** |
| b + l + r | 1,126 | 679 | 5 |
| b + l + r + d | 782 | 325 | 0 |
| b + l + r + d, channel 100 um wider | 743 | 258 | 0 |

With bad pins b + l + r gives 6,125 and 505 (random, one seed) and 8,518 and 853 (reversed): the total stays high, the shortage by place is a third of today's.

## 4. Recommendation

1. **One pin layout for the engine** from now on, in the model and in every figure.
2. **l + r.** Two small changes, no clock per block, about 4 kNAND2 by estimate. They do more than 100 um of channel, which costs 1 % of the die.
3. **b only if the next real netlist still needs it.** It rests on the 4 clocks between two records, which are read and not proven; that proof comes first.
4. **Not d, not a wider channel, not another place for `teg`.** What is left after b + l + r is mostly `lb`'s wires to the die's edge, another matter.

After l + r: synthesis and routing of the real netlist again, on batch 35 and with outlines of its own. Done, below.

## 5. l + r built and routed (2026-12-29)

**Restoration record.** `lr_send` in `tile_syntax` sends it on 9 wires instead of 85, a byte a clock: 3, 6 or 8 bytes by its type. `lr_merge` in `tile_engines` collects it and keeps one waiting record an engine; the queue of
eight records an engine is gone. **`lr_syntax` waits when a record is ready while the one before is still being sent.** Measured: 1,092 clocks for 3,949 records in the suite with the most of them (`tile_pair`), 4 for 38 in
`dec_host_inter`; section 3 had said none. That one waiting record is enough is proven for one, two and four engines (`tb/formal/lr_queue.py`): records end at least 4 clocks apart. No record is on its
way at a block record, a tile's start or its end: asserted in `tile_syntax` and `tile_engines`.

**CDF read-back.** The group stands on `rec_w[63:0]` (`blk_half` until K60-291). Asserted: an engine that is read back does not decode, no block record meets a group, and the engine selected stays the same until its data has come.

**Block records are at least 20 clocks apart** in every suite run so far; `tile_syntax` prints the least (`[recgap]`) and stops the simulation below 4. That is evidence for b, not a proof. (Since K60-291 the record travels as 190 bits and up to four words of 120, and the store holds what follows until the last word is in: docs/block-record.md.)

| whole decoder, Nangate45, reference caches in, wires estimated | a5fbbf9 | 4bcf29b |
|---|---:|---:|
| needed period, no wires / wire-load model | 2.217 / 2.406 ns | 2.217 / 2.406 ns |
| the engines' worst | 2.212 ns | 2.212 ns |
| `teg`'s worst | 1.871 ns | 1.916 ns |
| cell area after `repair_design` | 5,422,879 um2 | 5,411,866 um2 (-13.8 kNAND2) |
| signals between units | 29,392 | 28,832 |

**Routing.** Batch 35's own cell and memory areas, the same outlines and one pin layout for all engines on both sides. The seed is OpenROAD's `set_global_routing_random -seed`, with the tracks' numbers left as they are.

| | before, seed 1 | seed 2 | after, seed 1 | seed 2 |
|---|---:|---:|---:|---:|
| total | 9,631 | 9,986 | **4,876** | **4,573** |
| by place | 5,357 | 5,894 | **650** | **523** |
| of it, wires from an engine to `teg` | 4,046 | 4,282 | 136 | 134 |
| of it, wires from `teg` to an engine | 674 | 762 | 61 | 25 |
| wires from an engine to `teg`: number | 2,380 | 2,380 | 1,820 | 1,820 |
| their length | 4,895 mm | 4,903 mm | 3,389 mm | 3,386 mm |

The gain is many times the difference between two seeds. The strip of section 1 (y 1,600 to 1,750) no longer says much: with `teg` beside engine 0 it has 30 and 37 short before, 1 and 3 after.

**These totals do not compare with the 5,284 and 1,953 above**: other netlist, other outlines, other floorplan. The old tree with batch 35's areas gave 29,277 and 30,345 before the change, most of it from two faults of the model that have
nothing to do with the engines' wires: the 1,072 ports of `hst` were packed at the finest pitch on the far side of engine 3, and `teg` ended 680 um above engine 0. Put right for both sides: every port on the bottom edge below its part, 1 um
apart (I know of no chip constraint against it: no document here fixes the ports' side); `hst` at the bottom, `teg` above it and beside all four engines; each reference cache with the fetch that reads through it.
A first attempt gave 23,042 and 19,807, with `ip` cut off below `itx`; the tree used:

    (H (V ts:1 miy) (V (H (H (V (V hst (H way0 teg)) ycdef) (V (H lb (H way1 mc)) (V rcg (V (H ip itx) (V (H ysr yg) (H ylr ylf)))))) (V rs (H uch:1 miu:1))) fb2))

What is left after the change is mostly metal7, by layer only, and no longer the engines. As before: no cells, no clock, no power grid; it compares variants and does not say what a finished chip will have.
