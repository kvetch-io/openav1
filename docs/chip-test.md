# How each made chip is checked (K60-305)

A chip can have the right design and still be broken: a wire open, a cell stuck. This page is about finding that at the factory, for every single chip. Nothing of it is built into the decoder.
It has a survey of open tools, a trial on finished blocks, the memories on paper, the clock gates, and what has to be decided when.

Nangate45, typical corner, 3.03 ns (330 MHz). A trial: Nangate45 is not a process anybody makes chips in. Sizes in NAND2 are areas divided by 0.798 um2.

## What has to be decided, and when

**Before the RTL freeze: nothing in the decoder's RTL.** The test logic goes into the netlist after synthesis, and the memories' self-test stands around the memories.

- *Self-test of the memories is for the factory only* (decided 2026-12-30): no register in `dec_host`, no test at power-on.
- *Does the tightest block still meet 330 MHz with scan?* `itx2d`: yes, +0.119 ns with scan, +0.109 without (below).

**After the freeze:** exchange of the flip-flops, exchange of the clock gates, chains by place, multiplexers and engines at the memories, spare rows, patterns.

**What it costs, plainly.** The published size has no test logic. Scan alone adds about a tenth:

| version | logic, M NAND2 | flip-flops | clock gates | scan adds, M NAND2 | |
|---|---:|---:|---:|---:|---:|
| **to be frozen, most likely:** 55fb240b, repeatable flow | 5.125 | 264,921 | 8,729 | **0.536** | **10.5 %** |
| batches 38 and 39, eb990c1c | 5.136 | 265,999 | 8,797 | 0.538 | 10.5 % |
| batch 37, df569ef | 5.417 | 280,881 | 9,409 | 0.568 | 10.5 % |

*Calculated* from the netlists' cell counts (`stat.json`) and the library's areas: a flip-flop goes from 4.522 to 6.118 um2, a clock gate gets 0.532 um2 more. *Measured* on two blocks laid out anew: +6.9 and +7.1 % of their cells; both have fewer flip-flops for their size than the decoder.
The self-test of the memories comes on top: about 0.78 M NAND2, 15 % (extrapolated from four blocks, [below](#size)). Together about 1.3 M, 26 %.

## What the layouts need

For the blocks that are laid out once more (the flat tile engine, `itx2d`, `ipred`, `sr_stream`), from the netlists of 55fb240b. All of it happens in the netlist; no RTL changes.

**1. When the flip-flops become scan cells: before the layout, on the block's `netlist_rt.v`.** That is after synthesis and its repair, before the layout's placement and repair. The layout then repairs, sizes and builds its clock tree with the scan cells' own delays, loads and areas in it.
Exchanged only afterwards, in the finished layout, `itx2d` fell from 0.109 to 0.039 ns; laid out with them it has 0.119.
The clock gates are exchanged in the same step.

**2. Who orders the chains: the placement, in two passes.**

1. `chip_scan.py insert <netlist_rt.v> scan0.v <block> --chains N`: chains in the order of the file.
2. `chip_lay.sh ... --netlist scan0.v --stages plan,place` in a directory of its own, only for the places.
3. Places of the flip-flops read from `place.odb`, then `chip_scan.py order places.txt order.txt --chains N`: one short tour, cut into N equal chains.
4. `chip_scan.py insert <netlist_rt.v> scan1.v <block> --order order.txt`. **This is the netlist that is laid out**, all stages from `plan`.

It costs one more placement (`itx2d`: 25 to 35 minutes) and shortens the chain from 215.7 to 97.7 mm there. OpenROAD can reorder inside one run (`scan_opt`); that was not tried in our flow, and the proof below would need the new order.

**3. Pins and number of chains.** One chain for about 1,000 flip-flops, a power of two:

| block | flip-flops | clock gates | chains | longest | new pins |
|---|---:|---:|---:|---:|---:|
| tile engine, flat | 17,731 | 606 | 16 | 1,109 | 33 |
| `itx2d` | 16,181 | 504 | 16 | 1,012 | 33 |
| `ipred` | 9,171 | 660 | 8 | 1,147 | 17 |
| `sr_stream` | 2,012 | 77 | 2 | 1,006 | 5 |

(Flip-flops of the block runs of 2026-12-30; those of 55fb240b may differ by a few.) The pins are `scan_en`, `scan_in[N-1:0]`, `scan_out[N-1:0]`. No clock and no reset of their own: the chain shifts on `clk`. They go where the block's other pins go.
`lay.tcl` leaves the paths from and to `scan_*` ports out of the timing, and times the chain from flip-flop to flip-flop, hold included.
The whole decoder comes to about 260 chains of this length. How many reach the outside is the top's choice: it joins blocks' chains end to end, 32 of about 8,300 for example. **Between two blocks the top needs a latch in the chain** (`DLL_X1`), because their clocks do not arrive together.

**4. Partial scan: no** (decided). It would change only the `--skip` of steps 1 and 4 and shorten the chains; pins stay. The figures are [below](#leaving-registers-out-of-the-chain): on `msac` it saves 1.5 to 4.5 % of the cells, and the more is left out, the longer the search for patterns, up to a thousand times.

**5. What shows that the function is unchanged with scan off.** `scan_en` and `scan_in` are 0 in all of them.

| step | check | state |
|---|---|---|
| netlist with scan against the one before | `chip_scan_same.py`: every register, gate, memory pin and port, by solver | works: `msac`, `sr_stream`, `itx2d` (3 min 40 s) |
| finished layout against the netlist with scan | `net_same.py`, stage `same` of every layout | works: `msac`, `itx2d` |
| the block with scan, in the decoder, on real streams | lockstep: `chip_lockstep.py` with this one block's netlist in place of its words | done for `itx2d`, see "What was shown"; the rest of the decoder runs as the netlist from before mapping (`words.il`) |
| the chain itself | all patterns shifted through the finished netlist, `scan_atpg.py --replay` | works for blocks without memories: `msac` |

The first two are proofs, for all inputs. The lockstep is a second, independent look, and need not hold up a layout.

**6. The self-test of the memories goes into the same layouts** (decided 2026-12-31), because its multiplexers stand at the memories' pins inside these blocks. **The four layouts wait for its generator**; the design is the next section. It adds four pins a block.

One command does steps 1 to 4 of the chains: `bin/chip_scan.sh <block> <synthesis dir> <work dir> <chains>` (tried on `sr_stream`: 105 seconds).

## Self-test of the memories: the design

*Decided 2026-12-31: factory only, in the same layout as scan, full scan. The generator is `tools/chip_mbist.py`; `bin/chip_scan.sh` runs it before the chains go in.*

**Where it goes in: into the netlist, beside scan. Nothing in `rtl/`.** `tools/chip_mbist.py` reads a block's `netlist_rt.v` and a table of its memories, writes the test logic as Verilog, has it synthesised, and splices it between the logic and the memories. Then `chip_scan.py` puts all registers, those of the self-test too, into the chains. The functional RTL and all its proofs stay as they are.

**One engine serves one laid-out block** (about 38 in the decoder): one controller with an address counter, and at each memory a collar. All memories of the block run at once; a memory smaller than the largest sits out the addresses it does not have. No test bus crosses blocks.

**The collar, per memory:**

- a multiplexer before every data, address and enable pin: from the logic, or from the engine
- a comparison at every output bit, eight bits into one register; one more register keeps "this memory failed"
- a multiplexer after every output bit: from the memory, or in scan from those registers

**Algorithm: March C-**, `w0; up(r0,w1); up(r1,w0); down(r0,w1); down(r1,w0); r0`, run twice: once with all bits equal, once with neighbours opposite.

| finds | how |
|---|---|
| bits stuck, bits that do not change | first run |
| wrong, missing or double address | first run |
| one cell disturbing another, in different words | first run, for single (unlinked) faults |
| two neighbouring bits of one word joined | second run |
| write enable stuck on or off, or joined to its neighbour | five more passes, only where a memory has more than one enable: 0 everywhere; 1 with every second enable; read; 0 with the others; read |

**Not found:** cells that lose their value over time, two ports disturbing each other in the same clock, faults that need another voltage or temperature. The factory's own memory test covers more; its vendor says what its memories need.

**Width, depth, latency** come from the table: any width, any depth, not only powers of two. The engine never reads and writes one word in the same clock, so what a memory then returns does not matter, and one-port memories need nothing special.

**The 50 ROMs:** every word is read once into a 24-bit signature and compared with a constant, which the generator computes from the ROM's content. A wrong ROM slips through once in about 17 million.

**Scan and self-test together.** In scan the memory is switched off and does not count: its outputs would be unknown, and what goes in would be unseen. So the collar's registers catch the memory's inputs, folded together, and drive its outputs. Without this, `sr_stream` falls from 99.4 to 88.9 % of faults found.
The same registers take the comparison as well while scanning. A comparison stuck at "equal" cannot show in the self-test as long as the memory is good; in scan it does.
The self-test's own registers are in the chain, so after a failed run "which memory" can be shifted out.

**Pins of a block, beside those of scan:**

| pin | |
|---|---|
| `mt_run` | 1 runs the self-test; 0 holds the engine in reset. In normal operation 0 |
| `mt_done`, `mt_fail` | result |
| `scan_test` | 1 for the whole scan test, capture included: memories off, collars in their place. In normal operation 0 |

At the top: `mt_run` by groups, to limit the current, all `mt_done` together, any `mt_fail`. While a test runs, the root clock gate has to be open: `test_mode`, [below](#clock-gates). Which package pins carry this is the top's choice and not settled.

**The table** has a line a memory: name of the cell, words, bits, ports, clocks from address to data, for each function the pin's name and whether it is active low, and what the memory brings along for a test. The Nangate45 models are one such table, made from `mems.tsv`; nothing of them is in the generator.

**Time** (calculated): 20 accesses a word, 25 with write enables. 2.5 ms for the deepest memory (32,768 words) at 330 MHz, 0.3 ms for the largest ROM. All blocks at once 2.5 ms.

### Size

Mapped cells, before placement; netlists of 2026-12-30:

| block | memories | collar inputs | outputs | NAND2 | for each pin |
|---|---:|---:|---:|---:|---:|
| `itx2d` | 48 | 2,776 | 2,048 | 28,656 | 5.9 |
| `tile_syntax` | 19 and a ROM | 2,117 | 1,630 | 22,606 | 6.0 |
| `sr_stream` | 7 | 639 | 489 | 6,876 | 6.1 |
| `ipred` | 4 | 384 | 320 | 4,467 | 6.3 |

The whole decoder (55fb240b) has 78,827 collar inputs and 50,164 outputs. At 6.0 for each that is **about 0.78 M NAND2, 15 % of the logic** (extrapolated from these four blocks, controllers included; before placement, which adds buffers).

**How many pins share a register.** Faults found in the block's own logic, by scan:

| pins a register | `sr_stream`, all 198,468 faults | `itx2d`, sample of about 18,500 | NAND2 `sr_stream` | NAND2 `itx2d` |
|---:|---:|---:|---:|---:|
| no collar | 88.93 % | 84.62 % (of 5,000) | 0 | 0 |
| 4 | 99.36 % | 99.22 % | 7,432 | 30,414 |
| **8** | **99.36 %** | **98.87 %** | 6,742 | 27,897 |
| 16 | 99.36 % | 97.71 % | 6,411 | 25,508 |
| 32 | 99.35 % | 96.0 % (of 4,654) | 6,488 | 25,636 |
| 64 | 99.17 % | 95.7 % (of 4,665) | 6,386 | 24,964 |

Eight it is: 16 saves a tenth of the collar and loses 1.2 points on `itx2d`, 4 costs a tenth more for 0.35. (The rows of 4, 8 and, on `sr_stream`, all were made before the comparison went into the scan registers, which adds 2 to 3 %.)

**Pins that come straight from a flip-flop** are 25,679 of the 78,827. Not catching them loses nothing in the block's logic but leaves the way from the logic through their multiplexers untested, by scan and by self-test: on `sr_stream` 955 faults more for 112 such pins, to save 366 NAND2. They are caught like the others.

**One register for both jobs**, comparison and scan, is what the collar has from the start.

**What a memory may bring along.** Some compilers put the test multiplexers inside the memory, some a way round for scan as well. The same blocks on a made-up memory with and without them:

| the memory has | `sr_stream` | `itx2d` |
|---|---:|---:|
| nothing | 6,936 | 28,870 |
| the multiplexers | 5,692 | 22,191 |
| the way round | 4,371 | 17,334 |
| both: what stays ours | 3,242 | 12,781 |

So with both, a little less than half stays. Sources read: the open IHP SG13G2 kit's memories (`RM_IHPSG13_*_bm_bist`, Verilog) have the multiplexers and no way round; Arm's leaflet for TSMC 40 nm G names an "Integrated BIST MUX" and no way round. Whether the compiler we will get has either is not known.
With multiplexers inside the memory, their side towards the logic is tested by neither scan nor self-test.

### Timing

**Placed, wires estimated, no clock tree yet**; netlists of 55fb240b's RTL with scan and self-test, 3.03 ns. Worst setup slack in ns:

| pins | `tile_syntax` | `itx2d` |
|---|---:|---:|
| addresses | 0.151 | 0.322 |
| write data | 0.523 | 1.251 |
| write enables (one multiplexer drives a whole net) | 0.873 | 2.046 |
| read enables | 0.106 | 1.556 |
| from the memory | 0.378 | 1.002 |

No memory is under 0.1 ns.

The same netlists placed without test logic, for what it costs:

| | `tile_syntax` without | with | `itx2d` without | with |
|---|---:|---:|---:|---:|
| worst path ending in the block, ns | 0.099 | 0.094 | 0.096 | 0.105 |
| cells, um2 | 236,800 | 288,450 (+22 %) | 383,219 | 434,632 (+13 %) |

The worst path hardly moves; the differences are of the size two placements differ by. Single memories lose more where there is room, up to 0.49 ns at an address of `tile_syntax`.

**Hold of the scan chains, with the allowance for variation on the chip** (late +5 % cells and +19 % wires, early -10 %, +10 % setup and hold; [chip-corners.md](chip-corners.md)). Measured on the finished layout of `itx2d` with scan: extracted wires, its own clock tree, RTL of 7b2b6d48, no self-test. Register to register at 3.03 ns:

| | setup ns | late ends | hold ns | early ends |
|---|---:|---:|---:|---:|
| without the allowance | +0.119 | 0 | +0.017 | 0 |
| with it | -0.153 (needs 3.183 ns) | 109 | -0.117 | 1,031 |

Of the 1,031 early ends 543 are scan inputs (worst -0.117 ns), 409 data inputs of flip-flops (-0.089) and 79 pins of memories (-0.072). What would remove the 543, calculated on this layout and not built:

| | scan inputs still early | cost |
|---|---:|---|
| **hold buffers**, set by the layout's hold repair with the allowance on | 0 | 788 `CLKBUF_X1`, 629 um2 |
| a lock-up latch before each: half a period more | 0 | 543 latches, 1,444 um2 |
| each hop turned round where that is better | 27, worst -0.037 ns | no cells, but the order is fixed before the clock tree is known |

- **Decided: hold repair with the allowance on.** The other 488 ends need it anyway. Lock-up latches only where chains of different blocks meet; that belongs to the top.
- One more buffer before those inputs delays 0.030 ns (median; 0.027 to 0.054): the library's table at the slew at each of them, 0.006 to 0.102 ns, and the load the layout's hold buffers have, 1.32 fF. With the allowance 0.027 ns. 371 hops need one, 172 two to five.
- The order does matter: at 526 of the 543 the receiving register's clock is the later one. But a chain cannot be turned hop by hop, so 27 is the best case, and an order after the clock tree would need the proof again.
- Further layouts are made with the allowance on.

**A two-clock exception, not made.** The two shortest paths into memories of the tile engine begin at header fields: `ihdr.order_hint_bits` to the address of the probability memory, `hdr.mi_rows` to the read enable of the motion vector memory. The header stands still from `tile_start` to `tile_done` (`tile_syntax` ends the simulation otherwise). Should an exception ever be needed, two things have to be shown first:

1. in the clock after either field changes, neither memory is read;
2. nobody uses the motion vector memory's output between that change and its next proper read. `mi_rows` feeds the read enable itself, so a late enable can start a stray read and overwrite the held output.

### What was shown

- **The function is unchanged** with `mt_run`, `scan_test` and `scan_en` at 0: `tools/chip_scan_same.py`, all registers, memory pins, ports, and each net behind a new multiplexer, while the self-test's registers hold anything. Swapped memory outputs, swapped inputs and a wrong gate at an input are refused.
- **Good memories pass, planted faults are found** (`tools/chip_mbist_check.py`: the mapped netlist in Verilator, memories with random content). Seventeen kinds of fault: cells stuck or not changing, address lines, a second word written, three couplings, neighbouring bits joined, write and read enables, output bits, wrong ROM words.

| block | memories | planted faults | found |
|---|---:|---:|---:|
| `itx2d` | 48 | 1,440 | all |
| `tile_syntax` | 19 and a ROM | 287 | all |
| `ipred` | 4 | 120 | all |
| `sr_stream` | 7 | 416 | all |
| `sr_stream` on the IHP kit's memories | 19 | 570 | all |
| `sr_stream` on the made-up kind | 7 | 208 | all |

  In the ROM two faults were planted: one wrong bit, one stuck address line. It is the only one of the 50 ROMs tried. On the IHP memories the good case also passes with the kit's own Verilog models.

- **The decoder decodes with it** (`tools/chip_lockstep.py --block`): `itx2d` as its 293,935 cells and memories, scan and self-test included, test pins low, in the decoder beside the RTL. Every output of the decoder compared in every clock, 1,050,815 clocks in all (table below): no difference.
  The rest of the decoder is the netlist before mapping. For Verilator the cells are written as assignments and registers; the tool proves each time that this text is the same logic as the cells. **It notices a wrong cell:** with the cell
  that drives `wr_vec[2]` giving the inverse (`--plant`, `--fault`), 149 of 37,326 clocks differ, the first in the samples the decoder writes to memory. Not tried: the other frames of these streams, and other blocks.

  | stream | frame, by number from 0 | clocks | different |
  |---|---:|---:|---:|
  | `inter_10bit` | 0 and 1 (a key frame, an inter frame) | 104,773 | 0 |
  | `inter_10bit`, the cell wrong | 2 | 37,326 | 149 |
  | `inter_10bit`, the same build, the cell right | 2 | 37,326 | 0 |
  | `natural_lf_cdef_lr_10bit`, 23 blocks with 64 points | 1 | 58,139 | 0 |
  | `natural_lossless_8bit`, lossless | 1 | 579,245 | 0 |
  | `mf_small_8bit` | 2 | 27,756 | 0 |
  | `inter_warp_8bit` | 2 | 120,120 | 0 |
  | `inter_masks_10bit` | 2 | 58,552 | 0 |
  | `inter_scaled_8bit` (no scaled block in this frame) | 2 | 30,511 | 0 |
  | `inter_scaled2_8bit`, 66 scaled blocks | 2 | 34,393 | 0 |


- **The engine's own faults:** scan finds 71 % of the 31,240 on `sr_stream`; of 200 drawn from the rest the self-test finds 161. Together 94 %, estimated from those 200: between 92.6 and 95.8 % (95 % interval).
- **Two more tables** (`tools/chip_mbist_other.py`): `sr_stream` on the IHP kit's two-port memories, 19 of them, with separate enables for memory, reading and writing and their own test pins; and on a made-up kind with active-low enables, data after one or two clocks, and every mixture of own test parts.

## Tools there are

Read on 2026-12-30, from their repositories. "Tried" means run here.

| tool | licence, state | what it does | with Nangate45 and a netlist of ours |
|---|---|---|---|
| OpenROAD `dft` | BSD-3, active | exchanges flip-flops, plans and orders chains by place | **tried:** exchanges nothing, because the library file has no `test_cell` groups. With them added to a copy: all 932 flip-flops of `msac` in 5 chains. Leaves clock gates as they are. No patterns |
| Fault (AUCOHL) | Apache-2.0, 0.10.0 of 2026-12-15, active | chain, patterns, share of faults found, JTAG | has a Nangate set-up; not tried. The Atalanta and PODEM it can call are not free for commercial use |
| Quaigh | Apache-2.0 / MIT, last change 2026-02 | patterns for logic in BLIF or Bench form | knows no standard cells; not tried |
| mbist_ctrl | Apache-2.0, last change 2022 | self-test of memories, spare rows | not tried |
| autoMBIST | licence not checked | self-test (March C-) for OpenRAM memories | not tried |

No open tool covers all of it for our netlist, so four small ones of our own did the trial. They are for finding out, not for a tape-out: one flat module, stuck-at faults only.

| | |
|---|---|
| `tools/chip_scan.py` | `order`: chains by place. `insert`: flip-flops and clock gates exchanged, chains connected. `--skip` leaves registers out, `--root` names the gate that `test_mode` opens. `gates`: which pin opens each clock gate |
| `tools/chip_scan_same.py` | proves that the netlist with chains does what the one before did while `scan_en` and `test_mode` are low |
| `tools/scan_atpg.py`, `.cpp` | patterns, and the share of stuck-at faults they find; what no pattern finds is proven so by a solver or counted as given up. `--replay` shifts the patterns through the real chain |

## Trial on `msac`

932 flip-flops and 30 clock gates, 4 chains of 233, laid out from plan to finished metal with the settings of the layout without scan. Netlist of 2026-12-30; pins timed against the estimated clock arrival, like the layout it is compared with.

| | without | with scan |
|---|---:|---:|
| cells um2 | 23,649 | 25,286 (+6.9 %) |
| setup slack ns | 0.573 | 0.490 |
| between registers ns | 1.053 | 0.978 |
| hold slack ns | 0.067 | 0.058 |

- Chain by place: 4.64 mm of straight wire, 8.17 mm in the order of the file.
- **Normal operation is the same**, proven for all 962 flip-flops and gates and 23 ports with `scan_en` low. A changed gate, D and SI exchanged, two outputs exchanged and a free `scan_en` are each refused.
- One mark of the second rule checker is left, METAL1.5, and no layout can remove it: Nangate's own `SDFF_X1` has it when checked alone. Of the library's 135 cells two have such marks (`synth/chip/lay/library_marks.tsv`); any other mark still counts.

**Faults found** (stuck-at, on the finished netlist): 

| | |
|---|---:|
| faults on the logic | 110,568 |
| found | 107,994 = **97.67 %** |
| no pattern can find them, proven | 2,574 |
| given up | 0 |
| patterns | 917 |

So everything that can be found is found. The rest sits in logic whose value never matters, for instance an input that another one always overrules. 6,886 more faults, on the clock, `scan_en` and the chain, are counted apart.

How the figure was checked:

- *Replay.* All 917 patterns shifted through the real chain of the finished netlist, in Verilator: 1,104,115 bits compared, none differ.
- *Planted.* 60 faults called "found": 60 show. 60 on the chain: 60 show. 4 called "untestable": none shows.
- *Second opinion on "untestable".* Another solver (z3) agrees on all 40 formulas given to it. The netlist proof (`chip_scan_same.py`) agrees on 7 "untestable" (the faulty netlist does the same) and 4 "found" (it does not).

## Is there room on the tight blocks

First only the cells exchanged in finished layouts, wires as they were, slack between registers:

| block | before ns | after ns |
|---|---:|---:|
| **`itx2d`** | 0.109 | **0.039** |
| `ipred` | 0.392 | 0.372 |
| `cdef_dir` | 0.622 | 0.602 |
| `blk_syntax` | 0.706 | 0.686 |
| `msac` | 1.053 | 1.009 |
| `sr_stream` | 1.341 | 1.319 |
| `mf_project` | 1.519 | 1.500 |

Hold stays met in all; the least is `itx2d`, 0.033 to 0.017 ns.

**`itx2d` laid out anew with scan.** Scan is the only difference: plan, placement and clock tree of the layout without it were repeated first and came out identical (cells, slacks, the places of all pins). 16,181 flip-flops, 504 clock gates, 16 chains, 97.7 mm of chain by place against 215.7 mm in file order.

| | without | with scan |
|---|---:|---:|
| cells um2 | 395,535 | 423,654 (+7.1 %) |
| setup slack ns | +0.109 | +0.119 |
| hold slack ns | +0.033 | +0.017 |
| wire m | 8.06 | 8.28 |
| KLayout marks of the layout | 0 | 0, after two rounds of `mend` |
| marks inside the library's `SDFF_X1` | none used | 1 kind |
| outputs over their largest load | 0 | 0 |
| same logic, normal operation | | proven |

The setup slack did not get better through scan: a new layout scatters by about that much. **No measurable loss at 330 MHz.** Hold is the tighter figure. Both are paths inside the block, which do not hang on the neighbours' clock. 

At the pins, against an assumed neighbour with the extracted clock arrival (0.752 ns; [how](chip-layout-itx.md#the-neighbours-clock)): setup +0.152 with scan and +0.132 without, hold +0.089 and +0.086. All ends met.

**With scan and self-test, routed** (2026-12-31, density 0.56, the same outline of 793.25 x 1187.2 um; before `col` had its copies and built without the allowance for variation; 5.5 hours on 4 threads):

| | without the allowance | with it |
|---|---:|---:|
| setup inside the block, ns | +0.090 | -0.238 (needs 3.268) |
| late ends | 0 | 186 |
| hold, ns | +0.029 | -0.135 |
| early ends | 0 | 1,706: 813 scan inputs (-0.129), 649 data inputs (-0.135), 244 pins of memories (-0.079) |
| setup at the inputs, ns | +0.714 | +0.489 |

- **It routes.** The global router ended with a warning of crowding, the detailed one came to 0 violations all the same, also after the repair of the antennas. Cells 442,835 um2, 4.5 % more than with scan alone. The logic is proven the same.
- **All 186 late ends begin at the register `col`**, which has two copies since ([chip-layout-itx.md](chip-layout-itx.md)).
- KLayout finds 9 marks (8 of spacing in metal3, 1 in metal1). They were not mended: the layout is replaced by one with the copies and with the allowance on.
- At the inputs: `tx_sz` and `res_buf` 0.45 ns after the clock, the others 1.0; the test's own pins are left out, they stand still in operation.

**With both tests, the copies of `col` and the allowance on** (2027-01-01, density 0.52, RTL of 2c418f6e, the same outline; routing 5.5 hours on 4 threads). **This outline and density are decided for `itx2d`.** Extracted wires, 3.03 ns:

| | without the allowance | with it |
|---|---:|---:|
| setup inside the block, ns | +0.413 | **+0.123** |
| hold inside, ns | +0.066 | **+0.015** |
| late / early ends inside | 0 / 0 | 0 / 0 |

- None of the 16,615 hops of the chains is early, the worst has 0.020 ns. Cells 451,241 um2, 1.9 % more than the layout before. 0 violations in the detailed router; KLayout finds 14 marks (12 of spacing in metal3, 2 in metal1), not mended. The logic is proven the same.
- All 507 clock gates in the finished netlist are opened by `scan_en`.
- **At the pins** it was built for assumed times (1.0 ns, a few pins 0.45). With the times of 8cb7382d's decoder, the allowance and the neighbours' clock at this block's mean arrival (0.940 ns):

  | | setup ns | late ends | hold ns | early ends |
  |---|---:|---:|---:|---:|
  | inputs | -0.048 | 2, from `res_row` | -0.108 | 107 |
  | outputs | +0.118 | 0 | -0.085 | 109 |
  | straight through | +0.561 | 0 | +0.022 | 0 |

  The next layout is made with these times from the placement on and with hold buffers at the pins. Whether that closes the 2 and the 216 is not shown yet.
- The self-test's 448 registers hang on one clock gate, which spreads the clock by 0.68 ns. It is met here. The layout splits such a gate by place; the generator does not.

## Leaving registers out of the chain

A flip-flop left out saves 1.596 um2 (2 NAND2). It is then only reached through the logic, with more than one clock between shifting in and out. `msac` before layout, 115,008 faults:

| left out | bits | cells saved, um2 | faults found with 1 clock | 2 clocks | 4 clocks |
|---|---:|---:|---:|---:|---:|
| nothing | 0 | 0 | 98.0 % (97.4 to 98.4) | | |
| `resp_cdf` | 240 | 383 (1.5 %) | 73.5 % (71.9 to 75.0) | 98.0 % (97.4 to 98.4) | 97.9 % (97.3 to 99.1), 25 open |
| all CDF registers | 480 | 766 (3.0 %) | 72.7 % (71.0 to 74.2) | 72.7 % (71.0 to 74.2) | 97.7 % (97.1 to 99.1), 31 open |
| those and `s1_cur` | 720 | 1,149 (4.5 %) | 66.9 % (65.2 to 68.6) | 72.6 % (71.0 to 74.2) | 96.1 % (95.3 to 99.1), 80 open |

*Estimated* from the same 3,000 faults for every entry, drawn at random; in brackets the 95 % interval. Open faults, where the solver gave up, count as not found in the lower end and as found in the upper. Four entries were also run on all 115,008 faults: 97.76, 74.12, 73.27 and 67.32 % with one clock, all inside their intervals.

**So a register left out needs patterns with as many clocks as the data takes to come out**, and then little is lost. The price is the search: 18 seconds for the 3,000 faults with full scan, 5.2 hours with 720 bits left out and four clocks.
Leaving out only `resp_cdf` costs nothing in found faults and four times the search, for 1.5 % of the cells. That is a choice for later: it changes a list of names, not a pin.

## Memories

**What is counted** (eb990c1c, `mems.tsv`, each checked by name against the instances in the netlist):

| | macros | bits | how tested |
|---|---:|---:|---|
| SRAM | 1,265 | 39,828,782 | self-test, written and read |
| ROM | 50 | 1,267,072 | self-test, read once into a signature |
| **together**, as `chip_figures.py` counts | **1,315** | | |
| tables that synthesis made into gates | 359, no macros | 5,933,696 | the scan chain, like any logic |
| small arrays made of flip-flops | 30, no macros | 58,668 | the scan chain |

A macro here is one instance in our netlist, not one bought memory. 67 SRAMs are wider than 144 bits (up to 1,080) and will be built from several, so a real chip has more of them; bits and pins stay about the same.
71 SRAMs have one port for reading and writing, 1,178 one of each, 16 two read ports. The scan chain does not see into any macro. All figures here are calculated, none is synthesised.

March C-, ten accesses a word, finds stuck cells, broken addresses and most couplings between cells.

| way | time a chip |
|---|---:|
| self-test, all memories at once, 330 MHz | 0.99 ms (32,768 words, the deepest) |
| self-test, 38 groups one after the other | 6.6 ms |
| self-test, one memory after the other | 67 ms |
| from outside on a 32-bit bus, 100 MHz | 0.12 s, and needs the same multiplexers |
| from outside through 400 / 100 / 32 scan chains, 50 MHz | 4 / 17 / 54 s |

**Self-test engines it is.** All at once draws the most current; groups are fast enough.

- **Size:** [the design](#self-test-of-the-memories-the-design) has it. An earlier 0.36 M left out the way round the memories during scan.
- **ROMs:** the largest has 100,320 words, 0.30 ms to read once; it runs beside the SRAMs.
- **Time at the pins:** a multiplexer in front of every input. Least slack into a memory: 0.438 ns in the finished `itx2d`, 1.135 ns in the whole decoder before layout, without wires.
- **Largest first:** 200 memories hold 59 % of the bits, 400 hold 79 %, 600 hold 87 %.

**Spare rows.** Assumed 0.2 um2 a bit, so 8.0 mm2 of memory; the published cells of 28 nm have 0.120 to 0.127 um2, without what stands around them. Chips lost to a broken memory, without spares:

| defects per cm2 (assumed) | 0.05 | 0.1 | 0.2 | 0.5 |
|---|---:|---:|---:|---:|
| chips lost | 0.4 % | 0.8 % | 1.6 % | 3.9 % |

Spare rows come with the bought memories and need fuses and a repair at power-on. Whether they pay depends on the factory's defect figure, which is not public: ask when a factory is chosen.

**What memories cost in found faults** around them, `sr_stream` (7 memories, 2,012 flip-flops): 

| faults found, 198,468 on the logic, one capture | |
|---|---:|
| the pins of the memories can be set and seen in the test | 99.36 % |
| they cannot: the memory is a wall | 88.93 % |

A tenth of this block's faults lies next to its memories. **So the multiplexers of the self-test have to serve the logic test as well:** a way round each memory, or a register at its pins that is in the chain. A second capture does not help (99.35 and 88.92 %).
Not replayed: the replay takes blocks without memories only.

## Clock gates

A gate that is shut while the chain shifts breaks the chain. So every gate gets a second input that opens it, `SE`: Nangate45 has `CLKGATETST_X1`, the same gate with that pin, 0.532 um2 larger.

- All 8,797 gates of eb990c1c are `CLKGATE_X1`, those of the flow and the one from `rtl/clk_gate.sv`. The exchange is made in the netlist; the RTL stays.
- `SE` is `scan_en`: open while shifting, the gate's own enable while capturing. So the enables are tested too.
- **One gate is different: the root gate**, which stops the decoder's clock between frames (`rtl/clk_gate.sv` in `rtl/idle_gate.sv`). Its `SE` is a pin of its own, `test_mode`, 1 for the whole of either test and 0 in
  operation. Decided 2026-12-31: made in the netlist (`chip_scan.py insert --root`), no pin through the RTL.
  - Why it: 8,252 of the other 8,728 gates and 1,310 memories get their clock through it. In a capture clock `scan_en` is 0; if the pattern in the registers happened to say "nothing to do", no register behind the root would take
    anything and the pattern would be lost for all of them. In the self-test `scan_en` is 0 all the time, and the memories would have no clock.
  - Why only it: every other gate stops a group of registers and nothing else. In the capture clock its own enable has to decide, because a wrong enable shows only by registers that took a value or did not. Held open, the
    logic of 8,728 enables would go untested. That is the price at the root: a fault in its own enable logic does not show at the gate.
  - `chip_scan.py gates` reads the finished netlist and says for every gate which pin opens it: `test_mode` where other gates or memories hang behind it, `scan_en` for all others. A gate without a pin, or with the wrong one, is an
    error. Decoder of 55fb240b: 8,729 gates, 1 by `test_mode`, 8,728 by `scan_en`. Planted on a netlist of two gates: the root on `scan_en`, both on `test_mode`, one left without a pin: each is reported. `bin/chip_scan.sh` runs it
    on every block.
  - Proven on the whole decoder of 55fb240b (flat netlist, 264 chains in file order, no self-test): with `scan_en` and `test_mode` 0 all 273,650 flip-flops and gates, 176,726 pins of memories and 93 ports do what they did
    before. 20 minutes, 40 GB. With `test_mode` left free the same proof says DIFFERENT, as it must.
- In a real process the cell in `rtl/clk_gate.sv` is replaced by one with a test pin: a line in the flow's cell map.

## What is not shown

- Stuck-at faults only. A factory also wants faults of delay, which need patterns at speed.
- Pins of a block count as reachable. In the chip they are inside; the neighbours' chains reach them.
- Faults on the clock, on `scan_en` and on the chain itself are counted apart: shifting a pattern through finds most of them.
- The whole decoder was given chains in its flat netlist only, in file order, for the proof of the root gate. It was not laid out with them, and no patterns were made for it.
- The joining of the blocks' chains and self-test pins at the top is not built.
- Voltage drop while all chains shift: not looked at.
