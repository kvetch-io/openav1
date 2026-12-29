# The over-full strip beside the tile engines (K60-277, 2026-12-29)

**Recommendation: leave the parts where they are, plan one pin layout for all four engines, and send two groups of wires more slowly: the restoration record 8 bits at a time, and the CDF
read-back over the block record's wires.** In the model that empties the strip (525 tracks short to 11) and takes the router's total from 5,284 to 1,953. No RTL has been changed for this page.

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
| l | restoration record, 8 bits a clock | 76 an engine | 0; the record is there about 10 clocks later | about 3 kNAND2 |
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

After l + r: synthesis and routing of the real netlist again, on batch 35 and with outlines of its own.
