# The same RTL gives the same gates (K60-309)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

**The point.** Until 2026-12-31 one Yosys process synthesised the whole decoder, and what it made of a module hung on the names it had met before. So a module nobody had touched came out with other
gates when something else changed: `cdef_dir` has the same RTL in df569ef and eb990c1c, was the slowest block both times, and the clock without wires went from 451 to 430 MHz. Now:

- **Every module is synthesised by itself**, in a Yosys process of its own, from a text that hangs on its circuit alone. Unchanged RTL gives the same gates, byte for byte.
- **Several orders are tried for each module and the best is kept** (`synth/chip/orders.tsv`), since the order of the cells in that text moves size and clock by some per cent for no reason.
- **A module that was made before comes from a store** (`~/chip/units`). After a change to one module only that one is synthesised.

## How it runs

`bin/chip_synth.sh` writes `flow.ys` as before. `tools/chip_modules.py` runs it in three parts:

1. **Front**: one Yosys reads the design up to the first `opt`. Then `chip_canon` (`synth/chip/chip_canon.cc`, a pass of our own) writes each module as a text: cells in an order made from their type, parameters,
   attributes and connections, private names numbered in that order, private wires made anew, ports by name.
2. **Units**: each different text goes through the rest of the flow alone, its submodules as empty shells. The decoder's 374 modules are 122 different texts.
3. **Merge**: the mapped modules get their names in the design back. `netlist.v`, `words.il`, `stat`, the `.tsv` lists and `yosys.log` are written as before. The number of a memory macro (`csram_<n>`) comes
   from its module's name and its place there, so it stays when a memory comes or goes elsewhere.

### What is promised

The same gates, byte for byte, as long as a module's circuit and the names in it stay. That holds for

- comments, blank lines, indentation, a line split in two, a statement moved to another place, if the front end makes the same cells of it;
- changes in other modules, the order of the files, the names Yosys makes up, the folder.

Until 2027-01-01 cells were ordered by their source position, and the position was part of the key that broke ties. Three comment lines in `fc_lfifo.sv` gave other gates, and the chosen order no longer applied:
the sum of the text had changed (found with K60-311, where 22 modules lost their order to lines that synthesis does not see). Now that commit (629b1199) and the one before it (3f3f502b)
give the same text in all 374 modules, and so does 629b1199 with three lines put at the top of each of its 112 source files.

The new order is one more draw, neither better nor worse on the whole. All 123 modules of e9f9d9c5 in order 0, new text against old: the time a module needs changes by +0.4 % in the mean (standard error 0.55 %),
with a standard deviation of 6.1 %; two of the old text's eight orders drawn at random differ by 5.3 % (4.1 to 7.1), their means by -0.8 to +1.1 %. Area after repair +0.02 %. `itx_unr` goes from 1.704 to 2.045 ns:
the 1.704 was the lucky draw described below. Every text sum has changed, so all orders have to be chosen again.

Not promised:

- **Names.** Renaming a signal, a register, a port or an instance gives another order, and so other gates. Names are what tells equal parts apart.
- **The same function written otherwise.** `a & b` and `b & a` are two texts.
- **Mirror images.** Where cells can be exchanged without a trace, one of them is taken as the first. If they really are mirror images, the text is the same whichever it is. Two parts that look alike
  from every cell and are not mirror images could still come out in two ways. `chip_canon` counts these choices in its log: the decoder (e9f9d9c5) has none in 376 modules.

`units.tsv` in the run's folder lists every module: the sum of its text, the sum of its gates, the order, and whether that order was chosen.

The key of a unit in the store is its text, the order, the flow's commands, our plugins, the library and the Yosys. Each stored file has its sum beside it and is checked when it is used.

## What made the old flow move

Measured on five modules (`cdef_dir`, `ipred`, `mv_stack`, `blk_syntax`, `mc_filt`) with the names met in another order, the cells numbered from elsewhere, or another module read first.

| cause | seen as |
|---|---|
| the front end makes cells in an order that hangs on names met before | `mv_stack` differs right after `hierarchy`, before `proc` |
| `wreduce` works in the order in which cell names were first met | known from K60-293 |
| `opt_merge`: which of two equal cells stays, and so its source line | the text of `ipred` and `mc_filt` moved until `chip_canon` ran before it |
| `opt_clean`: which name of a net stays, and how wide it is | `ipred`, cells numbered from 99,000 |
| private names of ROMs from `proc_rom` | `rename` leaves them alone |
| public names shared between modules, and the number the cells start from | other gates |

ABC and `share` were not tried one by one. It does not matter which pass is sensitive any more: each gets the same input in a fresh process.

**`rename -enumerate` right after `proc` is not enough.** Of the five it held for `cdef_dir` alone, and only until a real second module went through the flow with it. It also cost 1.4 to 3.0 % of area.

## The choice of the orders

Order 0 is the text as written, order k its cells shuffled with seed k (`reorder` in `tools/chip_modules.py`). Each draw is measured by itself (`tools/chip_draws.py draw`): 1 ns clock, OpenROAD's
`repair_design`, no wires, ports at the clock edge, submodules as shells without timing.

The rule, written before the draws were made, N = 8 (orders 0 to 7):

- **T**, a module with a cell on any path that needs at least 85 % of the slowest path's time in the repaired decoder (`tools/chip_near.py`): the least needed time. Draws within 1 % of it count as
  equal, and the smallest of them wins.
- **A**, all others: the smallest after repair, if it is no slower than order 0 or stays under 85 % of the slowest path.

**A changed module** has a text that is not in `orders.tsv` (the file is keyed by the sum of the text, so an old choice cannot stick to it). It gets order 0. The run says so: `config.txt` has the line
`orders_not_chosen <count> of <modules>: <names>`, and the last lines of `bin/chip_synth.sh` repeat it as `NOT ALL ORDERS CHOSEN`. A figure from such a run is quoted with that line. `tools/chip_draws.py missing`
draws and chooses for those texts alone.

**976 draws of 122 modules** (93522363, 2026-12-31; 82 min with 5 processes). Needed time and size move by the order alone: between the least and the most of eight orders 7.5 % of the time (median of the
modules that need more than 1 ns) and 1.8 % of the area (median of those above 3,000 um2). The widest is `itx_unr`: 1.704 to 2.183 ns, 272,062 to 296,966 um2.

The ten T modules, each alone, after repair; ns, without wires:

| module | order 0 | least to most of 8 | chosen |
|---|---:|---|---:|
| cdef_dir | 2.442 | 2.273 to 2.507 | 2.273 |
| blk_syntax | 2.178 | 2.075 to 2.211 | 2.091 |
| mc_filt | 2.143 | 2.072 to 2.143 | 2.072 |
| warp_setup | 2.094 | 2.023 to 2.210 | 2.032 |
| mv_stack | 1.758 | 1.712 to 1.854 | 1.729 |
| msac | 1.709 | 1.663 to 1.752 | 1.663 |
| mf_band | 1.589 | 1.500 to 1.589 | 1.500 |
| tile_syntax | 1.520 | 1.520 to 1.665 | 1.520 |
| sym_seq, two variants | 0.413, 0.380 | 0.402 to 0.419, 0.366 to 0.386 | 0.403, 0.366 |

**Why not 16.** Orders 8 to 15 were drawn for the ten T modules and `itx_unr`, `ipred`, `recon_top`. `cdef_dir` gets 2.257 instead of 2.273 ns: within the 1 %, so the choice stays, and the decoder's clock with it.
The sizes gain 0 to 0.7 %. 330 MHz is 3.03 ns.

## The whole decoder

RTL of 93522363 (the same as eb990c1c's), `REF_CACHE=16`, Nangate45, 1 ns target, `repair_design` only. Measured 2026-12-31, before layout.

| run | needed, no wires | needed, wire model | area after repair, um2 |
|---|---:|---:|---:|
| old flow, one process (eb990c1c) | 2.326 ns, 430 MHz | 2.463 ns, 406 MHz | 4,630,805 |
| order 0 everywhere | 2.442 ns, 410 MHz | 2.605 ns, 384 MHz | 4,673,532 |
| order 1 everywhere | 2.273 ns, 440 MHz | 2.433 ns, 411 MHz | 4,676,452 |
| **chosen orders** | **2.273 ns, 440 MHz** | **2.433 ns, 411 MHz** | **4,618,817** |

**This flow is not claimed to be faster.** 430 against 440 MHz is one draw of the old flow against one chosen draw of the new one, and lies inside the old flow's own scatter (about 0.1 ns, [chip-figures.md](chip-figures.md)).
What it brings is that the figure stays where it is until the RTL of the slowest block changes. Order 1 reaches the same clock because `cdef_dir`, the slowest block, has order 1 in the choice too; the choice is 1.2 % smaller.

**Batch 40** (55fb240b: `mc_filt` is the only change to synthesised RTL). Eight orders were drawn for `mc_filt` (2.062 to 2.258 ns; order 2 chosen, 2.062 ns, 324,911 um2).

| run | needed, no wires | needed, wire model | area after repair, um2 |
|---|---:|---:|---:|
| old flow | 2.326 ns, 430 MHz | 2.463 ns, 406 MHz | 4,627,405 |
| chosen orders | 2.273 ns, 440 MHz | 2.433 ns, 411 MHz | 4,617,657 |

With the chosen orders `cdef_dir` comes first (2.273 ns alone, 2.273 in the decoder). Then come paths through several modules: `tile_syntax` / `sym_seq` / `msac` 2.198, `mv_stack` / `mf_band` 2.189.

## What is checked

| check | what it says | result (93522363) |
|---|---|---|
| `tools/chip_text_check.py`, in every run | the text that was synthesised, read back by Yosys, is the module it was written from: every cell and net put on its partner and compared, nothing left over | 374 of 374 modules, 437,598 cells, 6,032,852 nets; 82 s with 2 processes |
| `tools/chip_text_check_test.py` | 14 mistakes planted in the writer and in the shuffle, each called out | 14 of 14 |
| `tools/chip_repeat_check.py` | the texts stay the same under eight disturbances, and a module synthesised twice in two places has the same gates | PASS; with `--plant` (cells left in Yosys' order) it fails |
| `tools/chip_repeat_check.py diff A B` | two runs: same text, order and flow but other gates is an error | see below |
| the whole run again from an empty store | the same files, byte for byte | batch 40: `netlist.v`, `words.il`, `netlist_rd.v` (after repair), `units.tsv` and the lists are equal |
| `synth/chip/net_same.py`, in every run | the repaired netlist is the logic of `netlist.v` | 374 of 374 modules |
| `tools/chip_lockstep.py` | the netlist decodes like the RTL in every clock | 1,625,170 clocks, 0 with differences; batch 40: the same four streams 1,625,170, two streams with scaled references 852,694, and Argon's test10111 (scaled 128 x 128 blocks with two references) 277,466, all 0 |
| `tools/gate_powerup_net.py` | every state register is reset or shown not to need it | OK, 93522363 and batch 40 |
| `tools/chip_repeat_check.py lines`, nightly (`chip_text_lines`) | `fc_lfifo`, `mv_stack` and `mc_filt` with comment lines at the top, comment lines in the middle, two lines split, and all of it: the same text; with all of it, synthesised from an empty store, the same `netlist.v`. One gate more: another text | PASS; with `--plant` (the source position counts) it fails |

Run `chip_text_check_test.py` and `chip_repeat_check.py` (about 4 min each) after a change to `chip_canon.cc`, `chip_modules.py` or the Yosys.

**Does a change elsewhere still move a module?**

| compared with 93522363 | synthesised | same gates |
|---|---|---|
| one line of `pal_syntax.sv` changed | `pal_syntax` alone; 121 texts from the store | 370 of 374; the other four are the four `pal_syntax` |
| 55fb240b (batch 40, `mc_filt.sv` differs) | `mc_filt` alone; 121 texts from the store | 372 of 374; the other two are the two `mc_filt` |
| df569ef (batch 37, 31 files of `rtl/` differ) | 25 texts; 90 from the store | all 258 whose text is the same, `cdef_dir` among them; 41 have another text |

**Time and memory** of a whole run (`REF_CACHE=16`, `--no-repair-timing`), by ramq, containers counted:

| store | synthesis | whole run | peak |
|---|---:|---:|---:|
| full (93522363, 2 jobs) | 174 to 203 s | 2,474 s | 13.6 GB |
| empty (batch 40, 6 jobs, other work on the machine) | 707 s | 2,960 s | 14.2 GB |
| the old flow's one process | 2,505 s | | 14.6 GB |

## Judging a change: `tools/chip_check.py`

Which of two versions of a block is faster cannot be read from one netlist a side. Since K60-310 the check makes orders 0 to 7 of both sides and judges the **mean** of the eight needed times; more than 4 % is SLOWER.
It shows the best of the eight too, since that is about what the decoder gets.

How often a verdict is wrong, from the 976 draws (58 modules above 1 ns; two sets of orders drawn from a module's eight, the second made slower by the given amount):

| judged on | the same RTL called slower | +6 % seen | +8 % seen | +10 % seen |
|---|---:|---:|---:|---:|
| the worse of two (until K60-310) | 10.8 % | 77.4 % | 88.4 % | 95.0 % |
| the best of eight | 3.8 % | 91.4 % | 96.2 % | 98.2 % |
| the median of eight | 2.8 % | 87.1 % | 96.7 % | 99.3 % |
| **the mean of eight** | **1.0 %** | **92.2 %** | **98.8 %** | **99.7 %** |

The best of eight is worse than the mean because it hangs on one lucky draw: `itx_unr` has 1.704 ns in order 0 and nothing below 1.98 in the fifteen others that were tried. A loss of 4 % is a coin toss (49.8 %).

Tried on (2026-12-31, needed ns, mean and range of the eight orders):

| change | before | after | verdict | right? |
|---|---|---|---|---|
| `mc_filt`, batch 39 to 40 (93522363, 55fb240b) | 2.113 (2.072 .. 2.143) | 2.123 (2.062 .. 2.258) | SAME | yes; two orders said SLOWER |
| `cdef_dir`, RTL unchanged (df569ef, 93522363) | 2.400 (2.273 .. 2.507) | the same eight figures | SAME | yes |
| `msac` with five gates more in its longest path, put there on purpose | 1.719 (1.663 .. 1.752) | 1.885 (1.837 .. 1.912) | SLOWER, 9.7 % | yes |
| the same with three gates | 1.719 | 1.785 (1.744 .. 1.860) | SAME, 3.8 % | a loss, but under the limit |
| `warp_setup`, cf19e1f back to e33f6ac, whose loss K60-221 found in the decoder | 2.081 (1.980 .. 2.168) | 2.553 (2.388 .. 2.664) | SLOWER, 22.7 % | yes |

The figures of every module at batch 41 are in [chip-references.tsv](chip-references.tsv): mean, least and most of the eight orders, 98 rows for 81 modules (a module used with several sets of parameters has a row for each).
A module with its submodules has the path of the slowest of them: `cdef_dir`'s 2.369 ns is also the figure of `cdef_stream`, `fc_plane` and `fc_top`. `ref_cache` and `reg_tap` ran at their own defaults: `chip_check.py` elaborates
the decoder without `REF_CACHE=16` and without `REG_COPIES=1` (`tools/chip_params.py` reads the first of `bin/chip_synth.sh`'s two lines of options), so it finds neither there. `qm_rom`'s only parameter is a file name, which is not a number. `qm_rom`, `scan_rom` and `seg_band` are one memory each: 0.305 ns is the model's delay of a memory, not of logic.

## What it does not do

- **Repeatable is not better by itself.** A change inside a module still redraws that module, by the spread above. Its order has to be chosen again (`chip_draws.py missing`), else it runs with order 0.
- **The choice looks at one module at a time.** A path through two modules is seen in two halves. The slowest such path is named above.
- **Repair still sees the whole decoder.** OpenROAD's `repair_design` runs on the merged netlist. Its buffers in a module may differ when something else changes; that was not measured.
- The figures from before (`docs/checkpoints/chip.csv`, up to eb990c1c) come from the old flow. `tools/chip_check.py`'s records from before are not compared with new ones (`+f3`), nor those
  from before the order without source positions (`+f4`).
- `orders.tsv` is for Nangate45 at its typical corner. The other libraries, and every library with `--corner slow`, get order 0 unless `--order` names another.
- **The store has a limit of 40 GB** (`LIMIT` in `tools/chip_modules.py`; 8.5 GB held 1,140 units). Every run ends by removing the units that were not used for longest, never one used in the last day.
  A folder in it can be deleted at any time; it is made again.

## To choose

After a change, for the changed modules alone:

```
bin/chip_synth.sh decoder --no-repair-timing -G REF_CACHE=16 --out D
python3 tools/chip_near.py D --out D/near.tsv
python3 tools/chip_draws.py missing D --near D/near.tsv --out synth/chip/orders.tsv --table D/draws.tsv
bin/chip_synth.sh decoder --no-repair-timing -G REF_CACHE=16 --out E
```

All of them:

```
bin/chip_synth.sh decoder --no-repair-timing -G REF_CACHE=16 --out D --order 0
python3 tools/chip_near.py D --out D/near.tsv
python3 tools/chip_draws.py draw D --orders 0-7 --jobs 5                     # 82 min
python3 tools/chip_draws.py choose D --orders 0-7 --near D/near.tsv --out synth/chip/orders.tsv --table D/draws.tsv
```
