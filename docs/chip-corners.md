# The chip's clock at the slow and the fast corner

Measured 2026-12-31 and 2027-01-01 on batch 40's netlist (55fb240b) and on two finished layouts of older commits. Every other clock figure in this repository is Nangate45 at its typical corner. The question here is what is left of it where a chip is signed off: slow transistors, 10 % less supply, hot or cold.

## Is 330 MHz plausible?

| process | answer | because | weakest assumption |
|---|---|---|---|
| 16/12 nm FinFET | **yes** | about 1.8 ns expected at the slow corner for our slowest finished block, 3.03 allowed | two steps of other people's designs: Ariane takes us to 22 nm, a Snitch cluster from there to 12 nm, and the two clusters are not the same one |
| 22 nm FD-SOI (GF 22FDX) | **yes** | 2.2 to 2.3 ns expected (430 to 450 MHz); 2.7 ns with clock uncertainty and ageing on top, 2.96 if variation is counted a second time | that our open-source flow loses nothing against the commercial one behind both Ariane figures; that version of Ariane and its memories differ between the two; the chip used fast, leaky transistors |
| 28 nm (bulk HPC, or FD-SOI) | **probably, not shown** | cores of the same class are published at 870 to 960 MHz at the slow corner, as Ariane is in 22 nm | no design was found that is published in 28 nm at the slow corner and in Nangate45, so "the same class" stands in for a measurement |
| 40/45 nm | **tight to no** | our slowest finished block has 4 % to spare at Nangate's typical corner, and the slow corner of a published 55 nm process costs 1.7 | that a real 40 nm process is no faster than Nangate45 at its typical corner. One paper states a typical FO4 of 10.9 ps for UMC 40 nm, half of Nangate45's; then it is "tight" |
| 130 nm (sky130, IHP SG13G2), 180 nm (GF180) | **no** | `cdef_dir` alone needs 10.172 ns (IHP), 17.545 (sky130) and 34.026 (GF180) at the slow corner, without wires | none that matters: measured here, missed by a factor of more than 3 |
| ASAP7 (predictive 7 nm) | yes, but no chip can be made in it | `cdef_dir` needs 2.183 ns at SS, without wires | its transistor model is a prediction |

**330 MHz does not need a change of plan for 22 nm or 16/12 nm.** For 28 nm the next step is a run of one block with a foundry's library, which needs an agreement with the foundry. At Nangate45's own slow corner the decoder does 113 MHz; that corner is 3.1 times slower than typical, where the published processes are at 1.3 to 1.7, so it is not used for the answer.

Where the numbers come from is in the sections below.

## The design in units that carry over

FO4 is the delay of an inverter that drives four of its kind. Here it is the library's smallest inverter in a chain, without wires, from the library's own tables (`tools/chip_fo4.py`): 21.98 ps in Nangate45 typical, 68.35 ps slow. A path keeps about the same number of FO4 in another process, as long as wires do not dominate.

| block | typical, no wires | typical, wire model | slow, no wires | slow, wire model |
|---|---:|---:|---:|---:|
| `u_dec/u_fc/g_p[*].u_pl/u_cdef/g_dir.u_dir` | 103 | 111 | 120 | 129 |
| `u_dec/u_ts/g_e[*].u_ts/u_msac` | 100 | 108 | 116 | 124 |
| `u_dec/u_ts/g_e[*].u_ts/u_blk/u_mvs` | 100 | 107 | 117 | 126 |
| `u_dec/u_mi` | 98 | 104 | 111 | 118 |
| `u_dec/u_rc/u_itx` | 97 | 104 | 114 | 122 |
| `u_dec/u_rc` | 97 | 104 | 109 | 116 |
| `u_dec/u_ts/g_e[*].u_q` | 96 | 103 | 105 | 113 |
| `u_dec/u_ts/g_e[*].u_ts/u_blk` | 95 | 102 | 114 | 122 |
| `u_dec/u_rc/g_inter.u_mc` | 94 | 100 | 109 | 118 |
| `u_dec/u_rc/g_ws.u_ws` | 92 | 99 | 107 | 115 |

- **330 MHz allows 138 FO4 at Nangate45's typical corner and 44 at its slow one.** The slowest path has 111, the slowest finished block (`itx2d`) 133.
- So the decoder runs at 330 MHz in a process whose FO4 is at most **about 23 ps at the slow corner** (3,030 ps / 133), if the path keeps its count there. In ASAP7 and IHP it does (measured below).
- Measured in its own FO4 a path gets 15 to 20 % longer at Nangate's slow corner: gates with transistors in series suffer more there than the inverter does.

| process | FO4 typical | FO4 slow | slow / typical | FO4 that 3.03 ns allows, slow |
|---|---:|---:|---:|---:|
| Nangate45, 0.95 V 125 C | 21.98 ps | 68.35 ps | 3.11 | 44 |
| ASAP7, 0.63 V 100 C | 19.55 ps | 29.31 ps | 1.50 | 103 |
| IHP SG13G2, 1.08 V 125 C | 61.39 ps | 96.68 ps | 1.57 | 31 |
| sky130 hd, 1.60 V 100 C | 80.29 ps | 137.51 ps | 1.71 | 22 |
| sky130 hd, 1.60 V -40 C | 80.29 ps | 142.66 ps | 1.78 | 21 |
| GF180 9 tracks, 4.5 V 125 C | 237.66 ps | 415.18 ps | 1.75 | 7 |

## What is published

Every source in this section was opened and the sentence read there. No FO4 delay at a slow corner was found for 28, 22, 16 or 12 nm.

**The same design in Nangate45 typical and in 22 nm slow** is the one comparison that carries the answer. It is Ariane (CVA6), an open 64-bit RISC-V core:

- Nangate45, typical corner, commercial tools, routed: TILOS' [MacroPlacement](https://github.com/TILOS-AI-Institute/MacroPlacement/blob/main/Flows/NanGate45/ariane133/README.md) gives "Clock Period: 1.3ns" with a worst slack after routing of -0.090 to -0.165 ns. So it needs 1.39 to 1.47 ns. Its scripts load `NangateOpenCellLibrary_typical.lib`, the library we use, for the slow and for the fast view.
- 22FDX, slow corner: "The design has been signed-off at 902 MHz at 0.72 V, 125 C, SSG", with a check for variation on the chip ("AOCV") and cells of 75.34 % low and 24.66 % super low threshold ([Zaruba and Benini](https://arxiv.org/pdf/1904.05442)). That is 1.11 ns.
- **So 22FDX slow is 0.76 to 0.80 of Nangate45 typical.** Applied to us: the netlist with the wire model 2.433 ns becomes 1.84 to 1.94, the layout of `itx2d` 2.921 ns becomes 2.21 to 2.33 ns.
- The same paper counts "a gate delay of 30" in its worst paths, 37 ps a gate. Our longest paths have up to 59 gates: 2.2 ns. (The count says nothing of each gate's size.)

**How much slower the slow corner is:**

| source | process | slow | typical | ratio |
|---|---|---|---|---:|
| [Snitch cluster](https://arxiv.org/pdf/2002.10143), signed off | GF 22FDX | 755 MHz, 0.72 V -40 C | 1.06 GHz, 0.8 V 25 C | 1.40 |
| [Ara, "New Ara"](https://arxiv.org/pdf/2210.08882) | GF 22FDX | 920 MHz, 0.72 V 125 C | 1.34 GHz, 0.80 V 25 C | 1.46 |
| [MemPool](https://arxiv.org/pdf/2012.02973) | GF 22FDX | 480 MHz, 0.72 V 125 C | 700 MHz, 0.80 V 25 C | 1.46 |
| [Spatz cluster](https://arxiv.org/pdf/2309.10137) | GF 12LPP | 950 MHz, 0.72 V 125 C | 1.26 GHz, 0.80 V 25 C | 1.33 |
| [TeraPool](https://arxiv.org/pdf/2508.06176) | GF 12 nm | 634 MHz, 125 C; the paper says 0.88 V | 875 MHz, 0.8 V 25 C | 1.38 |
| [SiFive E31, product sheet](https://3020607.fs1.hubspotusercontent-na2.net/hubfs/3020607/SiFive-RISCVCoreIP.pdf?t=1512606290763) | TSMC 28 nm HPC | "Worst: 900 MHz" | "Typical: 1.45 GHz" | 1.61 |
| SiFive E31, same sheet | UMC 55 nm LP | 320 MHz | 540 MHz | 1.69 |
| [SiFive U54, brochure](https://sifive-china.oss-cn-zhangjiakou.aliyuncs.com/%E5%85%AC%E5%8F%B8%E5%AE%A3%E4%BC%A0%E5%86%8C/company%20brochure%202019%20v2.pdf) | 28 nm HPC | "Worst: 960MHz" | "Typical: 1.5GHz" | 1.56 |

- SiFive names its worst corner for other cores of that brochure: `ssg_0p81v_m40c_cworst`, 0.81 V and -40 C.
- **28 nm FD-SOI:** the [CVA6 manual](https://docs.openhwgroup.org/_/downloads/cva6-user-manual/en/cv32a6_v0.1.0/pdf/) asks that the core "should run at more than 900 MHz ... on 28FDSOI technology in the worst case frequency corner with the fastest threshold voltage". That is a requirement, not a result.
- **From 22 to 12 nm:** 755 to 950 MHz for clusters of the same family, a factor of 0.79. With it the 2.21 to 2.33 ns of `itx2d` become 1.76 to 1.85 ns.
- **Hot or cold?** In 28 nm both are checked. A [thesis on a TSMC 28HPC+ chip](https://tesidottorato.depositolegale.it/bitstream/20.500.14242/379368/1/Tesi_Dottorato_Malanchini_Mirco.pdf) says "the limiting case occurs at the slowest operating corner (SS, -40 C, 0.81 V)". In the same place it has its setup figure at 125 C.

**FO4 at the typical corner**, for orientation: [Stillmaker and Baas](http://vcl.ece.ucdavis.edu/pubs/2017.02.VLSIintegration.TechScale/VLSI-Scaling-Stillmaker.pdf) simulate 10.9 ps at 45 nm, 9.8 at 32, 9.66 at 20 and 6.12 at 16, with predictive models, nominal supply, and neither variation nor temperature. [COMPOSE](https://arxiv.org/pdf/2606.21454) states 10.9 ps for UMC 40 nm and 3.24 ps for TSMC 12 nm.
Those two are, to the digit, the first paper's values for 45 and 10 nm, so they may not be a second measurement. By all of them Nangate45's 21.98 ps is slow for its size.

## Measured: three blocks sized for the slow corner

`msac`, `mv_stack` and `cdef_dir`, synthesised and repaired twice in each library, once with the typical and once with the slow file (`bin/chip_synth.sh --corner slow`), without wires, register to register. The clock aimed at is 45.5 FO4 of the library and corner, out of reach in all of them, so that the tools try equally hard. `msac` and `mv_stack` were run with four orders of the cells each and the best is given, `cdef_dir` with one.

| library | block | sized and timed typical, ns | the same netlist at the slow corner | sized for the slow corner, ns | slow / typical | gained by sizing for slow |
|---|---|---:|---:|---:|---:|---:|
| Nangate45 | `msac` | 1.512 (69 FO4) | 5.487 | 5.428 (79 FO4) | **3.59** | +1.1 % |
| Nangate45 | `mv_stack` | 1.509 (69 FO4) | 5.560 | 5.588 (82 FO4) | **3.70** | -0.5 % |
| Nangate45 | `cdef_dir` | 2.172 (99 FO4) | 8.030 | 7.739 (113 FO4) | **3.56** | +3.6 % |
| ASAP7 | `msac` | 1.055 (54 FO4) | 1.599 | 1.584 (54 FO4) | **1.50** | +0.9 % |
| ASAP7 | `mv_stack` | 1.073 (55 FO4) | 1.621 | 1.556 (53 FO4) | **1.45** | +4.0 % |
| ASAP7 | `cdef_dir` | 1.442 (74 FO4) | 2.182 | 2.183 (74 FO4) | **1.51** | 0.0 % |
| sky130 hd | `msac` | 6.444 (80 FO4) | 12.809 | 12.703 (92 FO4) | **1.97** | +0.8 % |
| sky130 hd | `mv_stack` | 7.479 (93 FO4) | 15.147 | 15.228 (111 FO4) | **2.04** | -0.5 % |
| sky130 hd | `cdef_dir` | 8.923 (111 FO4) | 17.928 | 17.545 (128 FO4) | **1.97** | +2.1 % |
| IHP SG13G2 | `msac` | 4.564 (74 FO4) | 7.156 | 7.129 (74 FO4) | **1.56** | +0.4 % |
| IHP SG13G2 | `mv_stack` | 4.631 (75 FO4) | 7.319 | 7.346 (76 FO4) | **1.59** | -0.4 % |
| IHP SG13G2 | `cdef_dir` | 6.509 (106 FO4) | 10.148 | 10.172 (105 FO4) | **1.56** | -0.2 % |
| GF180 | `msac` | 12.973 (55 FO4) | 23.909 | 24.124 (58 FO4) | **1.86** | -0.9 % |
| GF180 | `mv_stack` | 12.332 (52 FO4) | 22.884 | 23.306 (56 FO4) | **1.89** | -1.8 % |
| GF180 | `cdef_dir` | 18.331 (77 FO4) | 33.832 | 34.026 (82 FO4) | **1.86** | -0.6 % |

- **Sizing for the slow corner gives back next to nothing: -2 to +4 %**, and four orders of the same cells differ by 1 to 8 % among themselves. On Nangate45 it is +1.1, -0.5 and +3.6 %. So timing the typical netlist at the slow corner is a fair measurement, and a second synthesis is no way out.
- **Slow / typical is 1.45 to 2.04 in the four other kits**, and 3.6 to 3.7 in Nangate45. That confirms its slow corner as the odd one. 1.45 to 1.6 (ASAP7, IHP) agrees with the published 1.3 to 1.7.
- **FO4 carries over only roughly.** `msac` needs 54 to 80 FO4 by library, `cdef_dir` 74 to 111. `mv_stack` 52 to 93. Nangate45 is in the middle each time (69, 99, 69), and the others are up to 25 % below and 35 % above it. The FO4 limit above is a guide of that quality.
- At the slow corner `cdef_dir` needs 17.545 ns in sky130, 10.172 in IHP and 34.026 in GF180, where 3.03 are allowed; in ASAP7 2.183, without wires.
- The libraries: [IHP-Open-PDK](https://github.com/IHP-GmbH/IHP-Open-PDK) e73adb40 (Apache 2.0), GF180 9 tracks and ASAP7 from [OpenROAD-flow-scripts](https://github.com/The-OpenROAD-Project/OpenROAD-flow-scripts) (GF180 at 81d3e8f3; that folder has no licence file of its own, the kit's own repository is Apache 2.0), sky130A from the installed kit. None of the three blocks has a memory in it.

## What signoff takes on top

| allowance | size | source |
|---|---:|---|
| clock uncertainty | 5 % of the period after routing, 10 % at placement, 15 % in synthesis | [NOLO](https://vlsicad.ucsd.edu/Publications/Conferences/307/c307.pdf), table II, 28 nm FD-SOI |
| variation on the chip | 10 % | the derates of the same table II, used there "in the absence of AOCV tables": late +5 % on cells and +19 % on wires, early -10 % on both, +10 % on setup and hold times. What they cost us is measured below |
| ageing | 10 % in ten years, as a flat figure | [KU Leuven](https://lirias.kuleuven.be/retrieve/f664c311-7f0a-4ddc-9332-1f47e6f6e2eb), the design it compares with |
| supply drop | the slow corner has 10 % less supply already; 39 mV at worst on the 28 nm chip of the thesis above, 4 % of 0.9 V | that thesis; its effect on delay is not given |

**What those derates cost, measured** on the two finished layouts at the typical corner, register to register (OpenSTA, the shared part of the clock tree not counted against itself):

| layout | needed, no derates | late derates only | all derates | hold: none | hold: all derates |
|---|---:|---:|---:|---:|---:|
| tile engine | 2.724 ns | 2.911 | 2.987 (+9.7 %) | +0.029 ns | -0.096, 2,680 early ends |
| `itx2d` | 2.921 ns | 3.129 | 3.203 (+9.7 %) | +0.033 ns | -0.080, 533 early ends |

So a layout that is to pass with such derates needs them during the layout, for hold above all. Ours were made without.

**Range: 5 % to 27 %.** The lower end is the clock uncertainty after routing alone (1 / 0.95). The upper end adds variation and ageing: 1.097 x 1.10 / 0.95 = 1.27. The loss through the supply drop is not in it, since no figure was found.
Ariane's 902 MHz has its check for variation inside. So for 22 nm uncertainty and ageing are what is left: 2.33 x 1.10 / 0.95 = 2.70 ns. Counting variation a second time gives 2.96 ns, still under 3.03.

## If more margin is needed: how many paths

Margin here is 3.03 ns over what a path needs at Nangate45's typical corner, with the wire model. The netlist has 1.25. 396,465 path ends:

| FO4 | 0-10 | 10-20 | 20-30 | 30-40 | 40-50 | 50-60 | 60-70 | 70-80 | 80-90 | 90-100 | 100-110 | over 110 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| ends | 76,341 | 65,115 | 83,917 | 46,395 | 38,854 | 30,177 | 27,291 | 15,301 | 10,170 | 2,612 | 288 | 4 |

| margin | longest path allowed | ends to shorten | blocks | most of them in |
|---:|---:|---:|---:|---|
| 1.25 | 110 FO4 | 3 | 1 | `cdef_dir` |
| 1.4 | 98 | 423 (0.1 %) | 12 | `cdef_dir`, `u_mvs`, `u_blk`, `msac` |
| **1.5** | 92 | **2,052 (0.5 %)** | 20 | `u_sra`, `u_blk`, `u_ip`, `cdef_dir`, `u_mvs` |
| **2.0** | 69 | **30,471 (7.7 %)** | 53 | `u_ip`, `u_mvs`, `u_rc`, `u_blk` |
| **2.5** | 55 | **67,368 (17 %)** | 65 | `u_rc`, `u_blk`, `u_ip`, `u_mvs` |

- An end is a data input of a register or a pin of a memory; the four tile engines count four times, and a bus of 64 bits is 64 ends. So 1.5 is work on single paths in 20 blocks. 2.0 is a further pipeline stage in half of the decoder's blocks.
- **Needed for 22FDX:** 0.80 (process) x 1.24 (the most that the wire model was short on a finished block) x 1.05 to 1.27 (allowances) = 1.04 to 1.26, and 1.15 with variation counted once. The netlist has 1.25. So nothing has to be cut by this estimate, but at its upper end there is nothing left either.

## Hold, and Nangate45 in short

- At Nangate45's slow corner the decoder needs 8.81 ns, 113 MHz, where it needs 2.43 ns (411 MHz) at the typical one: 82 of 108 blocks and 123,348 of 396,465 path ends miss 330 MHz.
- **Hold:** both layouts meet it at the library's fast corner, the tile engine with 0.001 ns. At the slow corner the engine has one early end, -0.009 ns. At the colder fast corner the engine has 8 early ends, the worst -0.048 ns. Hold needs more margin than the layouts were given.

## Nangate45 at its corners: the libraries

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

## Assumed

- **The memories.** Their Liberty models are ours, with one set of times and no corner. Access time, setup time, hold time (the layouts' model has one) and output edge were multiplied by the inverter's ratio in the table above: a memory is assumed to follow supply, temperature and process as logic does.
  It does not decide the result: the worst paths have no memory in them. With scaling the slowest path into a memory needs 7.75 ns, without it 7.64 (`u_q`).
- **Hold at the memories' inputs.** The decoder's model has none. The layouts' model has 0.05 ns, a guess of ours, and it was scaled with the rest. Unscaled, 15 inputs of memories in `u_ctx` are early as well at the cold fast corner, by 0.011 ns at most.
- **The wire model is that of the library**, the same in all five files. At the typical corner it is already too fast by up to 24 % on finished blocks ([chip-layout-itx.md](chip-layout-itx.md)).
- **Left out, as in all our figures:** variation across the chip, clock uncertainty, a drop of the supply inside the chip. They cost clock as well; what they take is in "What signoff takes on top".

## Not known

- **The ratio of the process a chip would be made in.** Everything on 28 nm and below here comes from other people's designs.
- A layout sized for the slow corner. The gain in synthesis is small (above); after layout it was not tried.
- What our open-source flow loses against the commercial tools behind the published clocks.
- Slow and fast corners of the wires: the extraction rules we have are for one.

## Again

```
python3 tools/chip_corner_libs.py <out> <typical .lib> <run>/macros.lib slow=<release>/NangateOpenCellLibrary_slow.lib fast=<release>/NangateOpenCellLibrary_fast.lib
```

writes the libraries of each corner and the scaled memories, and prints the ratios. Then OpenSTA, from the container of `bin/dock.sh`: `synth/chip/sta.tcl` for a netlist (its environment is set in `bin/chip_synth.sh`), `synth/chip/sta_layout.tcl` for a layout (its own first lines).
For a block sized at the slow corner: `bin/chip_synth.sh msac --lib ihp --corner slow --clock-ps 4399 --no-clock-gates`. The kits are in `~/chiplib/corner-kits`.
The runs of this page are on the build machine in `~/runs/corners`, the calls in `~/runs/corners/scripts`, the libraries in `~/chiplib/nangate45-corners`.
