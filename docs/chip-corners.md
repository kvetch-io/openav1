# The chip's clock at the slow and the fast corner

Measured 2026-12-31 on batch 40's netlist (55fb240b) and on two finished layouts of older commits. Every other clock figure in this repository is Nangate45 at its typical corner.

## Result

**At this library's slow corner the decoder needs 8.81 ns: 113 MHz, where it needs 2.43 ns (411 MHz) at the typical one. 330 MHz is missed by a factor of 2.9, by 82 of 108 blocks and 123,348 of 396,465 path ends.** The worst block is the same, CDEF's direction search.

**That says more about the library than about the RTL.** Its slow corner makes an inverter 3.1 times slower than the typical one. In sky130, a process with real chips, a similar step (1.80 to 1.60 V) makes our symbol decoder 2.1 times slower at 100 C and 2.4 times at -40 C.
What can be said for any process:

- **The netlist holds 330 MHz as long as the slow corner is at most 1.25 times slower than the typical one** (3.03 / 2.433). Finished blocks have less: the tile engine 1.11, `itx2d` 1.04. Neither library stays below that. So "330 MHz at the typical corner" is not yet a clock to promise for every chip.
- No block stands out. The slow corner makes every block that needs more than 0.5 ns 3.2 to 3.8 times slower, so one repaired path would not help: the whole decoder moves with the process.
- **Hold:** both layouts meet it at the library's fast corner, the tile engine with 0.001 ns. At the slow corner the engine has one early end, -0.009 ns. At the colder fast corner the engine has 8 early ends, the worst -0.048 ns. Hold needs more margin than the layouts were given.

## The libraries

| name here | file of the release | supply | temperature | inverter driving four | times typical |
|---|---|---:|---:|---:|---:|
| typical | `NangateOpenCellLibrary_typical.lib` | 1.10 V | 25 C | 21.98 ps | 1 |
| slow | `NangateOpenCellLibrary_slow.lib` | 0.95 V | 125 C | 68.35 ps | 3.11 |
| slow, cold | `NangateOpenCellLibrary_worst_low.lib` | 0.95 V | -40 C | 19.38 ps | 0.88 |
| fast | `NangateOpenCellLibrary_fast.lib` | 1.25 V | 0 C | 13.49 ps | 0.61 |
| fast, cold | `NangateOpenCellLibrary_low_temp.lib` | 1.25 V | -40 C | 10.96 ps | 0.50 |

- **Source:** the release v2010_12 of the Nangate Open Cell Library, [foss-eda-tools, freepdk45](https://foss-eda-tools.googlesource.com/third_party/freepdk45/), commit 356e90646f5e, `Front_End/Liberty/NLDM`. **Licence:** Apache 2.0, the `LICENSE` file there.
  The OpenROAD project's `test/Nangate45/Nangate45_{slow,typ,fast}.lib` (commit 94b7999a6c6f) are the same files: the typical one byte for byte, the other two but for the library's name in one line.
- **They are the same cells.** Checked cell by cell against the file our flow uses (OpenROAD-flow-scripts): the same 134 cells with the same areas, pins, functions and timing arcs; input capacitances differ by -6 to +3 % at the slow corner. Our file has one cell more,
  `TAPCELL_X1`, which has supply pins only and no timing; apart from it the typical files are equal.
- **The files state `process : 1.00` in all corners**, so what was assumed for the transistors is not in them.
- **The slow corner is strange.** At the same 0.95 V the cells are faster than typical at -40 C and 3.1 times slower at 125 C. I know of no reason in the files. It follows from how the library was characterised, with predictive transistor models and not with a measured process (its README).
  Treat 3.1 as this library's figure, not as what 45 nm does.

## The decoder before layout

`dec_host`, chip configuration, `netlist_rd.v` of `decoder-nangate45-55fb240b-rc16-rep`, read only. OpenSTA with `synth/chip/sta.tcl` as it is, the libraries exchanged. Ideal clock. Needed period in ns:

| corner | memories' model | without wires | with the wire model | MHz with it | ends that miss 3.03 ns |
|---|---|---:|---:|---:|---:|
| typical | as built | 2.273 | 2.433 | 411 | 0 |
| slow | times 3.11 | 8.213 | 8.814 | 113 | 123,348 |
| slow | not scaled | 8.213 | 8.814 | 113 | 122,031 |
| slow, cold | times 0.88 | 1.993 | 2.133 | 469 | 0 |
| fast | times 0.61 | 1.264 | 1.348 | 742 | 0 |
| fast | not scaled | 1.264 | 1.348 | 742 | 0 |

The typical row is the known figure, 2.273 / 2.433 ns, and the sum of all negative slacks agrees too (-31,221.953 and -40,046.008 ns).

Hold is not in this table: with an ideal clock it says little. It is in the layouts below.

### The blocks that miss 330 MHz at the slow corner

The 20 slowest of the 82, with the wire model and scaled memories. Copies of a block are merged.

| block | typical ns | slow ns | MHz | times | ends that miss |
|---|---:|---:|---:|---:|---:|
| `u_dec/u_fc/g_p[*].u_pl/u_cdef/g_dir.u_dir` | 2.433 | 8.814 | 113 | 3.62 | 2,608 of 3,352 |
| `u_dec/u_ts/g_e[*].u_ts/u_blk/u_mvs` | 2.354 | 8.614 | 116 | 3.66 | 5,064 of 10,596 |
| `u_dec/u_ts/g_e[*].u_ts/u_msac` | 2.374 | 8.491 | 118 | 3.58 | 2,272 of 3,848 |
| `u_dec/u_ts/g_e[*].u_ts/u_blk` | 2.250 | 8.371 | 119 | 3.72 | 9,034 of 20,568 |
| `u_dec/u_rc/u_itx` | 2.282 | 8.323 | 120 | 3.65 | 2,176 of 8,304 |
| `u_dec/u_mi` | 2.286 | 8.063 | 124 | 3.53 | 179 of 1,129 |
| `u_dec/u_rc/g_inter.u_mc` | 2.207 | 8.038 | 124 | 3.64 | 6,509 of 21,246 |
| `u_dec/u_rc/g_inter.u_lb/u_mc` | 2.207 | 8.038 | 124 | 3.64 | 6,468 of 21,247 |
| `u_dec/u_rc` | 2.277 | 7.938 | 126 | 3.49 | 8,858 of 15,748 |
| `u_dec/u_rc/g_ws.u_ws` | 2.176 | 7.868 | 127 | 3.62 | 835 of 1,433 |
| `u_dec/u_fc/g_p[*].u_pl/u_lr/u_sg/u_f` | 2.115 | 7.856 | 127 | 3.71 | 1,648 of 2,244 |
| `u_dec/u_rc/u_ip` | 2.133 | 7.763 | 129 | 3.64 | 8,857 of 10,290 |
| `u_dec/u_ts/g_e[*].u_q` | 2.273 | 7.749 | 129 | 3.41 | 692 of 11,524 |
| `u_dec/u_fc/g_p[*].u_pl/u_lf/g_cb[*].u_c` | 2.144 | 7.654 | 131 | 3.57 | 2,432 of 5,205 |
| `u_dec/u_fc/g_p[*].u_pl/u_lf/g_f[*].u_f` | 2.104 | 7.596 | 132 | 3.61 | 156 of 1,676 |
| `u_dec/u_fc/g_p[*].u_pl/u_sra` | 2.168 | 7.484 | 134 | 3.45 | 4,218 of 8,488 |
| `u_dec/u_fc/g_p[*].u_pl/u_lr/u_sg` | 2.075 | 7.470 | 134 | 3.60 | 541 of 9,014 |
| `u_dec/u_fc/g_p[*].u_pl/u_lr/u_v` | 2.033 | 7.457 | 134 | 3.67 | 838 of 1,158 |
| `u_dec` | 2.126 | 7.356 | 136 | 3.46 | 81 of 541 |
| `u_dec/g_fsw.u_fsw` | 2.115 | 7.293 | 137 | 3.45 | 82 of 1,256 |

The worst path of each of them at the slow corner. "gates" are the cells between the two registers. Names are those of the netlist, without the leading `u_dec/`:

| block | needed ns | gates | from register in | through |
|---|---:|---:|---|---|
| `u_fc/g_p[*].u_pl/u_cdef/g_dir.u_dir` | 8.814 | 37 | itself | itself |
| `u_ts/g_e[*].u_ts/u_blk/u_mvs` | 8.614 | 45 | `u_ts/g_e[*].u_ts/g_bands.u_mf` | `u_ts/g_e[*].u_ts/g_bands.u_mf > u_ts/g_e[*].u_ts/u_blk/u_mvs` |
| `u_ts/g_e[*].u_ts/u_msac` | 8.491 | 45 | `u_ts/g_e[*].u_ts/u_sq_k` | `u_ts/g_e[*].u_ts > u_ts/g_e[*].u_ts/u_cdf > u_ts/g_e[*].u_ts/u_sq_k > u_ts/g_e[*].u_ts > u_ts/g_e[*].u_ts/u_msac` |
| `u_ts/g_e[*].u_ts/u_blk` | 8.371 | 40 | itself | itself |
| `u_rc/u_itx` | 8.323 | 34 | itself | `u_rc/u_itx/u_row` |
| `u_mi` | 8.063 | 57 | `u_ts/g_e[*].u_q` | `u_ts/g_e[*].u_q > u_ts > u_dec > u_rc > u_dec > u_mi` |
| `u_rc/g_inter.u_lb/u_mc` | 8.038 | 34 | itself | itself |
| `u_rc/g_inter.u_mc` | 8.038 | 34 | itself | itself |
| `u_rc` | 7.938 | 58 | `u_ts/g_e[*].u_q` | `u_ts/g_e[*].u_q > u_ts > u_dec > u_rc` |
| `u_rc/g_ws.u_ws` | 7.868 | 52 | itself | itself |
| `u_fc/g_p[*].u_pl/u_lr/u_sg/u_f` | 7.856 | 33 | itself | itself |
| `u_rc/u_ip` | 7.763 | 41 | itself | itself |
| `u_ts/g_e[*].u_q` | 7.749 | 59 | itself | `u_ts/g_e[*].u_q > u_ts > u_dec > u_rc > u_dec > u_rc > u_ts > u_ts/g_e[*].u_q` |
| `u_fc/g_p[*].u_pl/u_lf/g_cb[*].u_c` | 7.654 | 35 | `u_fc/g_p[*].u_pl/u_lf/g_f[*].u_f` | `u_fc/g_p[*].u_pl/u_lf/g_f[*].u_f > u_fc/g_p[*].u_pl/u_lf` |
| `u_fc/g_p[*].u_pl/u_lf/g_f[*].u_f` | 7.596 | 45 | `u_fc/g_p[*].u_pl/u_lf` | `u_fc/g_p[*].u_pl/u_lf > u_fc/g_p[*].u_pl/u_lf/g_f[*].u_f` |
| `u_fc/g_p[*].u_pl/u_sra` | 7.484 | 51 | `u_fc/g_p[*].u_pl` | `u_fc/g_p[*].u_pl > u_fc/g_p[*].u_pl/u_sra > u_fc/g_p[*].u_pl > u_fc/g_p[*].u_pl/u_lr > u_fc/g_p[*].u_pl/u_sra` |
| `u_fc/g_p[*].u_pl/u_lr/u_sg` | 7.470 | 34 | itself | itself |
| `u_fc/g_p[*].u_pl/u_lr/u_v` | 7.457 | 34 | `u_fc/g_p[*].u_pl/u_lr` | itself |
| `u_dec` | 7.356 | 51 | `u_ts/g_e[*].u_q` | `u_ts/g_e[*].u_q > u_ts > u_dec > u_rc > u_dec` |
| `g_fsw.u_fsw` | 7.293 | 52 | `u_ts/g_e[*].u_q` | `u_ts/g_e[*].u_q > u_ts > u_dec > u_rc > u_dec > g_fsw.u_fsw` |

Five of the 20 start in the same register of the second tile engine's `u_q` (`u_ts/g_e[1].u_q/_14303_`) and go through `u_rc`: the worst paths of `u_mi`, `u_rc`, `u_q`, `u_dec` and `g_fsw.u_fsw`.

**What would still hold 330 MHz:** 26 blocks. The slowest of them are `u_dec/u_fc` itself without the blocks inside it (2.95 ns), `u_ctl` (2.86), `u_rg_rf` and `u_rg_rf2` (2.52) and the parts of `u_ts/g_e[*].u_es` (2.48).

## Two finished layouts

Final netlist, its own clock tree and its extracted wires (one corner of wires, the typical one), period 3.03 ns, from register to register. Here the pins do not count: their times are assumptions. OpenSTA with `synth/chip/sta_layout.tcl`.

| corner | memories' model | tile engine: setup ns | late ends | hold ns | early ends | `itx2d`: setup ns | late ends | hold ns | early ends |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| typical | as built | +0.306 | 0 | +0.029 | 0 | +0.109 | 0 | +0.033 | 0 |
| slow | times 3.11 | **-6.726** | 10,423 | -0.009 | 1 | **-6.994** | 15,531 | +0.038 | 0 |
| slow | not scaled | -6.726 | 10,201 | -0.009 | 1 | -6.994 | 15,485 | +0.038 | 0 |
| slow, cold | times 0.88 | +0.613 | 0 | +0.012 | 0 | +0.308 | 0 | +0.021 | 0 |
| fast | times 0.61 | +1.483 | 0 | **+0.001** | 0 | +1.253 | 0 | **+0.019** | 0 |
| fast | not scaled | +1.407 | 0 | +0.001 | 0 | +1.253 | 0 | +0.006 | 0 |
| fast, cold | times 0.50 | +1.804 | 0 | -0.048 | 8 | +1.584 | 0 | +0.006 | 0 |
| fast, cold | not scaled | +1.661 | 0 | -0.048 | 23 | not run | | | |

- **The set-up gives the known typical figures** of the tile engine: setup +0.117 ns, which is at an input, and hold +0.029 ns, register to register. `itx2d` gives its +0.109 and +0.033.
- **In MHz at the slow corner:** tile engine 102 (9.756 ns), `itx2d` 100 (10.024 ns). Typical: 367 and 342.
- **The tile engine's worst path at the slow corner** is the one of the typical corner: from the register that holds the kind of symbol asked for (`u_sq_k`) through the choice of probabilities into the symbol decoder (`u_msac`), 41 cells with the first register. The clock tree slows down with the rest: its mean delay goes from 0.881 to 2.547 ns.
- **The early ends** at the cold fast corner: six in `u_blk`, two in `u_ctx`. The worst goes from `u_blk` to `u_blk`, and the clock reaches its second register 0.207 ns after the first.
- **At the pins** of the tile engine, slow corner: setup -5.265 ns with the neighbours' times as they are (1.0 ns, reset 0.4 ns), -6.622 ns when they grow by 3.11 as well.
- The wires' resistance grows with temperature. With 1.39 times the resistance (copper, 100 C more, 0.39 % a degree: a textbook value, not this process's) the engine's setup goes from -6.726 to -6.738 ns. So the wires do not matter here.

## The same step in another process

`msac`, our symbol decoder, before layout, without wires, with libraries that come with their corners. Both netlists were mapped and repaired for the typical corner. They are two versions of the block, so compare only the ratios.

| process | corner | needed ns | times typical |
|---|---|---:|---:|
| sky130 hd | typical, 25 C, 1.80 V | 6.419 | 1 |
| | slow, 100 C, 1.60 V | 13.365 | **2.08** |
| | slow, -40 C, 1.60 V | 15.223 | 2.37 |
| | slow, -40 C, 1.40 V | 28.768 | 4.48 |
| | fast, -40 C, 1.95 V | 4.036 | 0.63 |
| Nangate45 | typical | 1.533 | 1 |
| | slow | 5.614 | **3.66** |
| | slow, cold | 1.380 | 0.90 |
| | fast | 0.900 | 0.59 |

With sky130's 2.08 to 2.37 in place of Nangate's 3.6 the decoder would need 5.1 to 5.8 ns, 198 to 173 MHz. At sky130's 1.40 V it would be slower still. That is a ratio of one process put on another; take it as an orientation, not as a result.

## Assumed

- **The memories.** Their Liberty models are ours, with one set of times and no corner. Access time, setup time, hold time (the layouts' model has one) and output edge were multiplied by the inverter's ratio in the table above: a memory is assumed to follow supply, temperature and process as logic does.
  It does not decide the result: the worst paths have no memory in them. With scaling the slowest path into a memory needs 7.75 ns, without it 7.64 (`u_q`).
- **Hold at the memories' inputs.** The decoder's model has none. The layouts' model has 0.05 ns, a guess of ours, and it was scaled with the rest. Unscaled, 15 inputs of memories in `u_ctx` are early as well at the cold fast corner, by 0.011 ns at most.
- **The wire model is that of the library**, the same in all five files. At the typical corner it is already too fast by up to 24 % on finished blocks ([chip-layout-itx.md](chip-layout-itx.md)).
- **Left out, as in all our figures:** variation across the chip, clock uncertainty, a drop of the supply inside the chip. Signing off takes these as well, and they all cost clock.

## Not known

- **What the flow would reach if it aimed at the slow corner.** The netlist and both layouts were sized for the typical one. A netlist mapped and repaired with the slow library would be faster there and larger. Not tried.
- The ratio of the process a chip would be made in. That figure is needed first: it decides whether 330 MHz stays the plan.
- Slow and fast corners of the wires: the extraction rules we have are for one.

## Again

```
python3 tools/chip_corner_libs.py <out> <typical .lib> <run>/macros.lib slow=<release>/NangateOpenCellLibrary_slow.lib fast=<release>/NangateOpenCellLibrary_fast.lib
```

writes the libraries of each corner and the scaled memories, and prints the ratios. Then OpenSTA, from the container of `bin/dock.sh`: `synth/chip/sta.tcl` for a netlist (its environment is set in `bin/chip_synth.sh`), `synth/chip/sta_layout.tcl` for a layout (its own first lines).
The runs of this page are on the build machine in `~/runs/corners`, the calls in `~/runs/corners/scripts`, the libraries in `~/chiplib/nangate45-corners`.
