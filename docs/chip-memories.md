# Chip memories: the arrays the RTL reads asynchronously (K60-184)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

> **Record of 2026-12.** Branch `k60-mem` is merged, and the whole decoder has been synthesised since. The figures that count now are the last row of [checkpoints/chip.csv](checkpoints/chip.csv): 407 MHz, 7.734 million NAND2 equivalents, 386,601 flip-flops, 276.7 Mbit (Nangate45, before layout, commit 32dbc94).

docs/chip-figures.md measured the decoder at 21.86 M NAND2-equivalents and 1,518,692 flip-flops as written
(Nangate45), and at 8.37 M and 269,050 if every array that is read asynchronously were a memory macro. On the FPGA
such an array is LUT RAM; in a standard-cell chip it is flip-flops and read multiplexers, because a compiled SRAM
takes its address at a clock edge. This file lists those arrays, says what each is, and records which were moved to
a registered read on branch `k60-mem`, with the measurements.

## Summary

- **The gap is 13.49 M NAND2-eq and 1,249,642 flip-flops in 51 arrays (1,257,336 bits).** Eight modules hold 90.8 %
  of it.
- **Seven conversions are on `k60-mem`.** By the census they cover **10.51 M of the 13.49 M (77.9 %)** and
  962,560 of the bits. No clock was added: every cycle count compared before and after is equal.
- **The whole decoder was not synthesised again** (one run is 60-80 GB and two hours, and one was running). The
  77.9 % is the census share of the converted arrays; what each conversion leaves behind (address and bypass
  registers) is in the block-level table below, measured.
- **About 89 kbit of the gap is not memory at all**: arrays of depth 2 to 8 that are pipeline stages and windows
  written as arrays. The `--async-macros` bound removes them, a chip cannot. The 8.37 M floor is low by their cost,
  which this work did not measure separately.
- Six entries need a decision (below). The largest is the inverse transform's transpose memory, 0.93 M.

## What a macro does, and what is built around it (K60-288)

A `csram_<n>` reads at the clock edge, when its enable is on, the word as it was before that edge's writes, and holds it. Nothing else. yosys takes more than that into a memory port: the
register of an address, a bypass or a reset beside the read. Until batch 36 `chip_mems.cc` left those out without a word, and the netlist was not the decoder: replayed with such macros,
f325a4e leaves the recorded key frame at clock 89,077 and does not come back. Now the pass builds them around the macro with yosys' own functions, before the macro is cut out:

| f325a4e, Nangate45, `REF_CACHE=16` | macros dropping it | which |
|---|---:|---|
| write-through | 10, 3,378 bits | `rec_fifo` blk_q (4) and tx_q (4), `mf_project` bq, `pic_flush` bq |
| reset of the read register | 38 | `mc_filt`'s coefficient ROMs (32), `cdef_stream` sv (3), `lf_stream` ctx_mem (3) |

(59 macros lacked the write-through in batch 35: the super-resolution buffers, g_beat and l_lvl no longer need it, K60-273.)

| | size, NAND2-eq | flip-flops | worst slack at 1 ns | with the wire-load model |
|---|---:|---:|---:|---:|
| f325a4e as it was | 5.980 M | 296,864 | -1.335 (428 MHz) | -1.496 (401 MHz) |
| with what was missing | 6.012 M | 300,256 | -1.335 (428 MHz) | -1.496 (401 MHz) |
| and without `arith_tree` (0fa8791, the flow now) | 5.976 M | 300,256 | -1.212 (452 MHz) | -1.362 (423 MHz) |

The last row's clock is not a gain: leaving `arith_tree` out numbers the cells anew, and the figures move by that much on their own. The netlist of that row is the
decoder: `tools/chip_lockstep.py` on it, 29 frames of `mf_small_8bit`, `inter_warp_8bit`, `inter_10bit` and `inter_masks_10bit`: "LOCKSTEP: 1640258 clocks, 0 with differences -> PASS".

+0.032 M, of it 0.023 in the four `rec_fifo`; the clock is the same, its worst path (`warp_setup`) has nothing to do with these memories.

It is in the flow, not the RTL: the RTL says what it means and is right, and the next array written that way is covered too. What the macro cannot do and the pass cannot build ends the run with an
error: a start content in a written memory, a write without a clock, a lower write port with priority, a first address other than 0; and any write-through or reset still there afterwards. `mems.tsv` has the bits in column `wt_bits`,
the resets in `rd_rst`.

Proof: `tools/chip_mems_check.py` (40 s; run it after a change to the pass) puts a memory for each property through the flow's steps and runs it beside its RTL; with the building taken out each of them
differs, and with the check left in the run is refused. The whole decoder: the ports of the RTL recorded while it decoded two 4K frames,
and the netlist (without the reference cache) run on the inputs, every output compared:

| | with what is built around the macros | without |
|---|---|---|
| key frame, the first 1,999,998 clocks | 0 differ | wrong from clock 89,077 |
| inter frame, 1,714,196 clocks | 0 differ | wrong from clock 43,831 |

(In the recordings one bit was set by hand: register 1, bit 23, in the 164 and 209 clocks that read it: they were made without `REG_COPIES`.)

**The lasting check: `tools/chip_lockstep.py <chip dir>`.** It binds the run's netlist, as it stands once the memories are cut out (`words.il`), beside the RTL in the decoder's
bench and compares every output at every clock, while the bench checks the pictures. No recording, so it holds for any commit and any `-G`. Its clips have key and inter frames of 8 and 10 bits with
CfL, warped blocks, OBMC, compound prediction, deblocking, CDEF and both restorations; the run fails if one of them is missing, and `lockstep.txt` says what was there. It is a job of its own in each
batch (see the head of the tool for time and memory). It does not cover what comes after the memories: Yosys' fine steps, ABC, the clock gates, OpenROAD.

## The sums (K60-288)

The first lockstep run failed with the memories repaired. `arith_tree`, which turns sums into carry-save trees, builds the products inside a sum itself. For a signed product of a x b bits in a wider sum
it has to add -2^(a+b-1), sign-extended to the sum's width; the pinned Yosys (30d62572e) sets that one bit only, and the sum is 2^(a+b) too high. In `blk_syntax` the row
`CDF_CFL_ALPHA + (sign_u - 1) * 3 + sign_v` came out 64 too high. Fixed upstream in a1e8a7307 (2026-10-07). A second fault, sums linked by a shifted or partial result (8660eeb61, 2026-10-15), is
in the pinned version too; the decoder has no such case.

The recordings' replay above could not see it: that model leaves the arithmetic as the RTL has it.

**The step is gone from the flow**, and a run whose log has `arith_tree` ends with an error. With pass and helper of a later Yosys (f91aacab1: right sums) three blocks were synthesised with and
without it; f325a4e, slack at 1 ns with pin loads / with the wire-load model:

| | area with it, um2 | without | slack with it, ns | without |
|---|---:|---:|---:|---:|
| `blk_syntax` | 128,856 and 129,308 | 128,170 and 128,204 | -1.153 / -1.304 and -1.159 / -1.300 | -1.089 / -1.247 and -1.165 / -1.319 |
| `mc_filt` | 365,599 | 366,267 | -0.954 / -1.087 | -0.964 / -1.074 |
| `recon_top` | 1,686,681 | 1,670,603 | -1.248 / -1.395 | -1.281 / -1.439 |

(Two numberings of the cells for `blk_syntax`; `mc_filt` is the same in both; `recon_top` one only.)

`tools/chip_sums_check.py` compares sums before and after a step exactly, as polynomials of their bits, not by simulation. f325a4e, whole decoder:

| step | sums made | right | wrong | not decided |
|---|---:|---:|---:|---:|
| `arith_tree` of the pinned Yosys (until 0fa8791) | 2,220 | 2,212 | 8: `blk_syntax`, two in each of four engines | 0 |
| `arith_tree` of f91aacab1 (tried, not used) | 2,220 | 2,220 | 0 | 0 |
| `alumacc`, which merges the sums now | 11,153 | 11,153 | 0 | 0 |

The 8 wrong sums did not move the old figures measurably: `blk_syntax` with them is 129,148 and 128,314 um2, -1.180 / -1.333 and -1.132 / -1.281 ns, inside the spread of the two numberings.

`--test` is the flow's permanent test of it (14 small sums; run it after a change of the pin or of the steps). `--random N` puts small random expressions through `booth` and `alumacc`, each step against
the one before with Yosys' SAT solver: 2,000 expressions, of which `booth` changed 729 and `alumacc` 1,875, all proven equal. `booth` on products larger than 7 x 7 bits is covered by the lockstep run
only (K60-293).

## How the census was made

`tools/chip_memories.py <as-written run> <async-macros run> --notes docs/chip-memories-notes.tsv` (new), from the two
whole-decoder Nangate45 runs of docs/chip-figures.md: atium `~/chip/decoder-nangate45-fad07b1` and
`~/chip/decoder-nangate45-fad07b1-am` (`main` at fad07b1).

- **Bits = flip-flops as written**: an array that stays logic costs one flip-flop a bit.
- **NAND2-eq as written** is measured per module: the module's own logic area in the as-written run less the same
  module's in the `--async-macros` run, times its instances. It is shared among a module's arrays in proportion to
  their bits, so the column is exact per module and apportioned per array.
- The totals reproduce chip-figures.md: the tool prints "the gap between the two runs is 13.49 M NAND2-eq and
  1,249,642 flip-flops".
- **The commit measured is not the branch's base.** `k60-mem` starts at 36f8a3d (k60-clk). Its own as-written
  listing (`~/chip/decoder-nangate45-36f8a3d/mems.tsv`, from the run that was in progress) has 1,227,448 bits read
  asynchronously in 50 arrays. The differences from fad07b1 are `cfl` (its three 1024-deep arrays are gone; two
  120 x 64 arrays `H0` / `H1` instead) and the shapes of `cdef_dir` / `cdef_row` stage registers. Every array
  converted here is the same in both. There is no `--async-macros` run of 36f8a3d, so the gate figures are
  fad07b1's.

## The classes

- **(a)** the read can be registered at no cost in clocks: the address is known a clock earlier, or the word was
  captured by a register in the same clock anyway.
- **(b)** needs a pipeline stage, a bypass that costs clocks, or more read ports than a memory has.
- **(c)** stays flip-flops on a chip too. The line used: **under 1,024 bits, or 8 entries deep or fewer**. 1,024 bits
  is the line the chip flow already draws for macros (`--min-bits`, docs/chip-figures.md "Memories are counted, not
  built"); it is the flow's line, not a memory compiler's, because no compiler is open for these libraries. Depth 8
  or less is a register stage or a window: its "address" is a pipeline phase, and all entries are usually read at
  once.
- **(d)** a FIFO. None of the entries covering 90 % of the gap is one: the FIFOs of the design
  (`fc_lfifo`, `rec_fifo`) already read through a register.

## Census

Arrays of at least 1,024 bits in total; "a" = asynchronous read ports. Sorted by cost.

| module | array | width x depth | reads / writes | instances | bits = flip-flops as written | kNAND2-eq as written | % of gap | cumulative % | kind | class | status |
|---|---|---|---|---:|---:|---:|---:|---:|---|---|---|
| mv_mem | written | 1024 x 64 | 2a / 1 | 4 | 262,144 | 3,359.9 | 24.9 | 24.9 | row bitmap (64 rows x 1024 flags), read-modify-write + lookup | a: both reads known a clock early; one bypass stage | CONVERTED: two 1024 x 64 memories |
| lf_cbuf | mem | 192 x 64 | 1a / 1 | 18 | 221,184 | 2,306.1 | 17.1 | 42.0 | column buffer of a filter stage (192-bit blocks by row) | a: read captured by registers in the same clock / address a clock ahead | CONVERTED in cdef_stream (192 x 64 x 6 a plane) and lf_stream (192 x 32 x 5 a plane); the 30 x 32 strength buffers stay flip-flops (960 bits) |
| lf_feed | top_e | 46 x 1024 | 1a / 1 | 3 | 141,312 | 1,354.8 | 10.0 | 52.0 | line buffer (one entry a block column, carried band to band) | a: read issued with the block request | CONVERTED: 46 x 1024 memory |
| lf_cbuf | mem | 192 x 32 | 1a / 1 | 15 | 92,160 | 960.9 | 7.1 | 59.2 | column buffer of a filter stage (192-bit blocks by row) | a: read captured by registers in the same clock / address a clock ahead | CONVERTED in cdef_stream (192 x 64 x 6 a plane) and lf_stream (192 x 32 x 5 a plane); the 30 x 32 strength buffers stay flip-flops (960 bits) |
| recon_top | mask_bank | 57344 x 2 | 2a / 2 | 1 | 114,688 | 960.8 | 7.1 | 66.3 | compound mask store, eight banks of 2048 x 7, registered reads | a: already synchronous; the front end misread a two-dimensional array | CONVERTED: one array a bank |
| itx2d | g_bank[*].mem | 22 x 64 | 1a / 1 | 64 | 90,112 | 934.2 | 6.9 | 73.2 | transpose memory: 64 banks of 64 x 22, row or column access | a in structure (rd_r <= rotated read), timing unknown | NEEDS A DECISION (1) |
| pal_syntax | cmap_uv | 3 x 4096 | 1a / 1 | 4 | 49,152 | 527.3 | 3.9 | 77.1 | palette colour-index map | a | CONVERTED (see cmap_y) |
| pal_syntax | cmap_y | 3 x 4096 | 1a / 1 | 4 | 49,152 | 527.3 | 3.9 | 81.0 | palette colour-index map, registered read behind a multiplexer | a: one array, plane in the address | CONVERTED: with cmap_uv one 3 x 8192 memory |
| coef_rd | nz_mem | 32 x 256 | 2a / 1 | 4 | 32,768 | 516.8 | 3.8 | 84.9 | bitmap of non-zero coefficients (rows of 32), read-modify-write + lookup | a: address known a clock before the store | CONVERTED: two 32 x 256 memories |
| coef_rd | lev | 4 x 1024 | 6a / 1 | 4 | 16,384 | 258.4 | 1.9 | 86.8 | level map of the block, six neighbours read in one clock | b: six read ports | GONE (K60-292): 128 places, registers |
| cfl | Lbuf | 15 x 1024 | 1a / 1 | 1 | 15,360 | 163.5 | 1.2 | 88.0 | luma region store (replaced on the head by two 120 x 64 arrays H0 / H1) | not classified: changed since the measured commit | NEEDS A DECISION (3) |
| blk_ctx | seg_prev | 48 x 64 | 1a / 1 | 4 | 12,288 | 155.1 | 1.1 | 89.1 | line buffer of segment ids (48-bit words), two words read in one clock | a with two copies; 3,072 bits an engine | a memory with K60-292 (4) |
| cdef_stream | win | 768 x 4 | 6a / 12 | 3 | 9,216 | 136.7 | 1.0 | 90.1 | the 4 x 4 block window, every entry read every clock | c: registers, not a memory (depth 4) | stays flip-flops |
| cfl | dc | 12 x 1024 | 1a / 1 | 1 | 12,288 | 130.8 | 1.0 | 91.1 | luma region store (replaced on the head by two 120 x 64 arrays H0 / H1) | not classified: changed since the measured commit | NEEDS A DECISION (3) |
| cfl | luma | 12 x 1024 | 4a / 1 | 1 | 12,288 | 130.8 | 1.0 | 92.1 | luma region store (replaced on the head by two 120 x 64 arrays H0 / H1) | not classified: changed since the measured commit | NEEDS A DECISION (3) |
| mi_store | g_cdb[*].mem | 4 x 256 | 1a / 1 | 12 | 12,288 | 130.6 | 1.0 | 93.1 | CDEF index store, 256 x 4 | c: 1,024 bits each | stays flip-flops; decision 6 |
| ipred | fi_buf | 96 x 128 | 3a / 1 | 1 | 12,288 | 118.6 | 0.9 | 93.9 | filter-intra patch store, four neighbours read in one clock | b: four read ports | a memory with K60-292 (5) |
| cdef_stream | ctxw | 576 x 4 | 6a / 3 | 3 | 6,912 | 102.5 | 0.8 | 94.7 | carried rows of four window columns | c: depth 4 | stays flip-flops |
| sr_stream | prod | 704 x 2 | 2a / 2 | 6 | 8,448 | 68.7 | 0.5 | 95.2 | pipeline registers (depth 2) | c: depth 2 | stays flip-flops |
| mc_filt | vp | 1600 x 2 | 1a / 2 | 2 | 6,400 | 59.7 | 0.4 | 95.6 | filter pipeline registers and windows (depth 2 to 4) | c: depth 2-4 | stays flip-flops |
| mc_filt | hp | 672 x 4 | 2a / 2 | 2 | 5,376 | 50.2 | 0.4 | 96.0 | filter pipeline registers and windows (depth 2 to 4) | c: depth 2-4 | stays flip-flops |
| lf_feed | left_e | 46 x 32 | 1a / 1 | 3 | 4,416 | 42.3 | 0.3 | 96.3 | register file (one entry a block row) | c: 1,472 bits | stays flip-flops |
| mc_filt | vsamp | 512 x 4 | 2a / 2 | 2 | 4,096 | 38.2 | 0.3 | 96.6 | filter pipeline registers and windows (depth 2 to 4) | c: depth 2-4 | stays flip-flops |
| recon_top | bdf_m | 34 x 128 | 2a / 1 | 1 | 4,352 | 36.5 | 0.3 | 96.9 | bitmap of filled rows, read-modify-write | c/a: 4,352 bits, two reads | stays flip-flops; decision 6 |
| mc_filt | vwin | 448 x 4 | 2a / 2 | 2 | 3,584 | 33.4 | 0.2 | 97.1 | filter pipeline registers and windows (depth 2 to 4) | c: depth 2-4 | stays flip-flops |
| cdef_dir | sq_r | 660 x 4 | 2a / 2 | 3 | 7,920 | 31.6 | 0.2 | 97.4 | pipeline registers (depth 2 to 8) | c: depth 2-8 | stays flip-flops |
| mc_filt | hsamp | 384 x 4 | 2a / 2 | 2 | 3,072 | 28.7 | 0.2 | 97.6 | filter pipeline registers and windows (depth 2 to 4) | c: depth 2-4 | stays flip-flops |
| lr_stream | wl | 168 x 8 | 1a / 2 | 3 | 4,032 | 28.1 | 0.2 | 97.8 | pipeline registers (depth 2 to 8) | c: depth 2-8 | stays flip-flops |
| lr_stream | abr | 620 x 2 | 1a / 2 | 3 | 3,720 | 26.0 | 0.2 | 98.0 | pipeline registers (depth 2 to 8) | c: depth 2-8 | stays flip-flops |
| dec_host | ih_w | 32 x 64 | 2a / 3 | 1 | 2,048 | 21.8 | 0.2 | 98.1 | host register file, 64 x 32 | c: 2,048 bits, register interface | stays flip-flops |
| mc_filt | htap | 288 x 4 | 2a / 2 | 2 | 2,304 | 21.5 | 0.2 | 98.3 | filter pipeline registers and windows (depth 2 to 4) | c: depth 2-4 | stays flip-flops |
| mc_filt | vtap | 288 x 4 | 2a / 2 | 2 | 2,304 | 21.5 | 0.2 | 98.5 | filter pipeline registers and windows (depth 2 to 4) | c: depth 2-4 | stays flip-flops |
| cdef_row | termC | 752 x 2 | 2a / 2 | 3 | 4,512 | 19.1 | 0.1 | 98.6 | pipeline registers (depth 2) | c: depth 2 | stays flip-flops |
| cdef_dir | part_r | 180 x 8 | 3a / 2 | 3 | 4,320 | 17.2 | 0.1 | 98.7 | pipeline registers (depth 2 to 8) | c: depth 2-8 | stays flip-flops |
| cdef_row | tB | 576 x 2 | 2a / 2 | 3 | 3,456 | 14.6 | 0.1 | 98.8 | pipeline registers (depth 2) | c: depth 2 | stays flip-flops |
| mc_lane | sq | 375 x 4 | 2a / 1 | 1 | 1,500 | 14.6 | 0.1 | 98.9 | four-entry queue | c: 1,500 bits, depth 4 | stays flip-flops |
| recon_top | bq | 638 x 2 | 3a / 1 | 1 | 1,276 | 10.7 | 0.1 | 99.0 | performance counters and small register files | c: under 2 kbit | stays flip-flops |
| ipred | fi_m_r | 532 x 2 | 1a / 2 | 1 | 1,064 | 10.3 | 0.1 | 99.1 | pipeline register pair | c: depth 2 | stays flip-flops |
| itx_unr | dn_9 | 88 x 16 | 2a / 3 | 1 | 1,408 | 9.5 | 0.1 | 99.2 | stage registers of the unrolled transform (88 x 16 ... 22 x 64, up to 13 reads) | c: 1,408 bits each, several read ports | stays flip-flops |
| itx_unr | dn_0 | 176 x 8 | 2a / 3 | 1 | 1,408 | 9.5 | 0.1 | 99.2 | stage registers of the unrolled transform (88 x 16 ... 22 x 64, up to 13 reads) | c: 1,408 bits each, several read ports | stays flip-flops |
| itx_unr | dn_7 | 176 x 8 | 4a / 3 | 1 | 1,408 | 9.5 | 0.1 | 99.3 | stage registers of the unrolled transform (88 x 16 ... 22 x 64, up to 13 reads) | c: 1,408 bits each, several read ports | stays flip-flops |
| itx_unr | dn_6 | 22 x 64 | 3a / 5 | 1 | 1,408 | 9.5 | 0.1 | 99.4 | stage registers of the unrolled transform (88 x 16 ... 22 x 64, up to 13 reads) | c: 1,408 bits each, several read ports | stays flip-flops |
| itx_unr | dn_5 | 176 x 8 | 3a / 3 | 1 | 1,408 | 9.5 | 0.1 | 99.5 | stage registers of the unrolled transform (88 x 16 ... 22 x 64, up to 13 reads) | c: 1,408 bits each, several read ports | stays flip-flops |
| itx_unr | dn_4 | 22 x 64 | 7a / 8 | 1 | 1,408 | 9.5 | 0.1 | 99.5 | stage registers of the unrolled transform (88 x 16 ... 22 x 64, up to 13 reads) | c: 1,408 bits each, several read ports | stays flip-flops |
| itx_unr | dn_3 | 44 x 32 | 4a / 2 | 1 | 1,408 | 9.5 | 0.1 | 99.6 | stage registers of the unrolled transform (88 x 16 ... 22 x 64, up to 13 reads) | c: 1,408 bits each, several read ports | stays flip-flops |
| itx_unr | dn_2 | 22 x 64 | 13a / 26 | 1 | 1,408 | 9.5 | 0.1 | 99.7 | stage registers of the unrolled transform (88 x 16 ... 22 x 64, up to 13 reads) | c: 1,408 bits each, several read ports | stays flip-flops |
| itx_unr | dn_1 | 22 x 64 | 7a / 2 | 1 | 1,408 | 9.5 | 0.1 | 99.7 | stage registers of the unrolled transform (88 x 16 ... 22 x 64, up to 13 reads) | c: 1,408 bits each, several read ports | stays flip-flops |
| itx_unr | dn_8 | 176 x 8 | 3a / 4 | 1 | 1,408 | 9.5 | 0.1 | 99.8 | stage registers of the unrolled transform (88 x 16 ... 22 x 64, up to 13 reads) | c: 1,408 bits each, several read ports | stays flip-flops |
| recon_top | perf_mc | 32 x 32 | 3a / 2 | 1 | 1,024 | 8.6 | 0.1 | 99.9 | performance counters and small register files | c: under 2 kbit | stays flip-flops |
| recon_top | perf_bst | 32 x 32 | 1a / 3 | 1 | 1,024 | 8.6 | 0.1 | 99.9 | performance counters and small register files | c: under 2 kbit | stays flip-flops |
| recon_top | perf_rs | 32 x 32 | 1a / 3 | 1 | 1,024 | 8.6 | 0.1 | 100.0 | performance counters and small register files | c: under 2 kbit | stays flip-flops |

totals: 51 arrays, 1,257,336 bits read asynchronously; the gap between the two runs is 13.49 M NAND2-eq and 1,249,642 flip-flops (the modules' own logic, summed over instances).

per module (measured, not apportioned):

| module | instances | async bits | flip-flops in the gap | kNAND2-eq in the gap | NAND2-eq a bit |
|---|---:|---:|---:|---:|---:|
| mv_mem | 4 | 262,144 | 262,144 | 3,359.9 | 12.8 |
| lf_cbuf | 51 | 313,344 | 313,344 | 3,266.9 | 10.4 |
| lf_feed | 3 | 145,728 | 145,728 | 1,397.1 | 9.6 |
| pal_syntax | 4 | 98,304 | 98,304 | 1,054.7 | 10.7 |
| recon_top | 1 | 123,388 | 122,854 | 1,033.6 | 8.4 |
| itx2d | 1 | 90,112 | 90,112 | 934.2 | 10.4 |
| coef_rd | 4 | 49,152 | 49,152 | 775.2 | 15.8 |
| cfl | 1 | 39,936 | 39,936 | 425.0 | 10.6 |
| mc_filt | 2 | 27,136 | 25,288 | 253.2 | 9.3 |
| cdef_stream | 3 | 16,128 | 16,056 | 239.3 | 14.8 |
| blk_ctx | 4 | 12,288 | 12,312 | 155.1 | 12.6 |
| mi_store | 3 | 12,288 | 12,288 | 130.6 | 10.6 |
| ipred | 1 | 13,352 | 13,081 | 128.9 | 9.7 |
| itx_unr | 1 | 14,080 | 14,075 | 95.0 | 6.7 |
| sr_stream | 6 | 8,448 | 8,448 | 68.7 | 8.1 |
| lr_stream | 3 | 7,752 | 6,744 | 54.1 | 7.0 |
| cdef_dir | 3 | 12,240 | 9,048 | 48.8 | 4.0 |
| cdef_row | 3 | 7,968 | 7,200 | 33.7 | 4.2 |
| dec_host | 1 | 2,048 | 2,050 | 21.8 | 10.7 |
| mc_lane | 1 | 1,500 | 1,478 | 14.6 | 9.7 |

## What was converted

All on `k60-mem`, each its own commit. `rtl/sram_1r1w.sv` (new) is the wrapper: one write port, one registered read
port with an enable (the output holds without it), the old word on a same-address read and write. It keeps the array
in distributed RAM on the FPGA (`BLOCK = 0`) or asks for block RAM (`BLOCK = 1`), and the chip flow takes it as one
macro. `COLLIDE = 0` makes a same-address read and write an error in simulation, so a suite that passes shows the
user never does it.

Block-level Nangate45 (`bin/chip_synth.sh <module>`, 1 ns target, with `repair_timing`; run directories atium
`~/chip/k184/`). "Needed ns" is 1 ns less the worst slack: path delay plus setup, before layout.

| # | conversion (commit) | block synthesised | NAND2-eq before / after | flip-flops before / after | macro bits added | needed ns before / after (MHz) | worst path from the new macro's output | clocks |
|---|---|---|---:|---:|---:|---|---|---|
| 1 | `mv_mem.written` (1bce26c) | `mv_mem`, ML2R 6, ML2C 10 (the decoder's 1024 x 64) | 848,371 / 18,815 | 65,770 / 1,274 | 131,072 | 1.000 / 0.807 (1000 / 1239) | lookup copy: arrival 0.759 ns, slack +0.215; fill copy: 0.493 ns, +0.482 | equal |
| 2 | `cdef_stream` column buffers (c8e5d44) | `cdef_stream`, defaults (192 x 64 x 6, as the decoder) | 1,210,851 / 441,132 | 87,809 / 14,081 | 73,728 | 1.986 / 1.999 (504 / 500) | none among the ten worst paths; both worst paths are inside `u_dir` | equal |
| 3 | `lf_feed.top_e` (eb88028) | `lf_feed`, defaults (46 x 1024, as the decoder) | 481,939 / 30,506 | 49,425 / 2,413 | 47,104 | 2.667 / 2.394 (375 / 418) | arrival 0.377 ns, slack +0.598 | equal |
| 4 | `lf_stream` column buffers (53bd686) | `lf_stream`, defaults (192 x 32 x 5, as the decoder) | 624,635 / 305,966 | 41,237 / 9,750 | 30,720 | 2.091 / 2.231 (478 / 448) | `g_cb[3].u_c` to `g_av[1].u_f`, 37 cells: 2.116 ns, slack -1.116: second to the block's worst | equal |
| 5 | `pal_syntax` colour maps (a39129b) | `pal_syntax`, defaults | 282,751 / 19,105 | 25,765 / 1,186 | 24,576 | 1.887 / 1.987 (530 / 503) | the read data goes straight to the output `pm_idx`; address pins met with +0.535 | equal |
| 6 | `recon_top` mask banks (0da4cef) | `recon_top`, defaults (with its children) | 5,306,105 / 3,930,800 | 312,188 / 197,389 | 114,688 | 4.098 / 4.023 (244 / 249) | worst path is in `u_cfl` in both; the banks' address pins: slack -0.127 (1.127 ns) | equal |
| 7 | `coef_rd.nz_mem` (8fdec18) | `coef_rd`, defaults | 224,903 / 124,637 | 13,741 / 5,554 | 16,384 | 1.958 / 1.896 (511 / 527) | lookup copy to output `q_data`: arrival 0.598 ns (0.351 before), slack +0.402 | equal |

Read from `mem_chipsum.sh` over the run directories (`a-base-mv_mem`, `a-new-mv_mem`, `c-base-cdef_stream`,
`c-new-cdef_stream`, `b-base-lf_feed`, `b-f1-lf_feed`, `b-base-lf_stream`, `b-f2-lf_stream`, `p-base-pal_syntax`,
`p-new-pal_syntax`, `p-base-recon_top`, `p-mk-recon_top`, `a2-base-coef_rd`, `a2-new-coef_rd`), e.g.
"c-new-cdef_stream: 441132 NAND2-eq, 14081 flip-flops ... wns_ns -0.999".

- The seven blocks together: 8,979,555 NAND2-eq before, 4,870,961 after at these parameters. `recon_top`'s saving is
  larger here (1.38 M) than its census share (0.96 M): the block run is at default parameters and with
  `repair_timing`, the census at the decoder's.
- Where the needed time moved by 0.1 ns or so with the worst path elsewhere (`pal_syntax`, `lf_stream`), the cause
  was not found; it is the size of run-to-run mapping differences seen on other blocks.
- `coef_rd`'s `q_data` leaves the block 0.25 ns later than before; what reads it in the decoder was not timed.

Notes per conversion:

1. **`mv_mem.written`** (the largest entry). Two copies of the 64 x 1024 bitmap. The lookup copy is read at
   `rd_row`, the column registered beside it and the bit picked after: the same value in the same clock as the old
   read-then-register. The fill's copy is read a clock ahead at the row the fill writes next, with one bypass stage
   for the word written the clock before (the fill's own previous bit, or a clear of that row).
2. **`cdef_stream` column buffers** (192 x 64, six a plane). The word was captured in the same clock by four
   different registers, so the address moved a clock ahead instead (`ld_r_n`, the loader row's next value).
   One change in bits no output depends on: with 4-wide CDEF blocks the window's fourth column is no longer read
   and loads as zero (it can still be arriving, and reading it would be a same-address read and write).
3. **`lf_feed.top_e`** (46 x 1024). Read with the request for a column's first block; the word rides in the request
   queue as a new field.
4. **`lf_stream` column buffers** (192 x 32, five a plane). The stage-1 registers `b3_1 / b2_1 / b1_1` and the
   window's `w3` are now the memory outputs behind the registered slot select. `w2` takes a column's first block a
   state later (B_P1), before the window is first used.
5. **`pal_syntax` colour maps.** One 3 x 8192 array with the plane as the top address bit, where two arrays shared
   an output register through a multiplexer.
6. **`recon_top` mask banks.** Already registered reads; as one two-dimensional array in a loop the chip flow's
   front end saw a 2 x 57,344-bit array without a read register. One array a bank, in a generate scope.
7. **`coef_rd.nz_mem`** (32 x 256). As 1: two copies; the read-modify-write address is known a clock before the
   store and a store never follows a store, so no bypass.

### Same-address read and write

A compiled two-port SRAM usually leaves the read undefined when the same address is written in the same clock.

| memory | does it happen | what the design needs |
|---|---|---|
| `mv_mem` lookup copy `u_wl` | yes | the old word: a read-first macro (`COLLIDE = 1`) |
| `mv_mem` fill copy `u_wm` | yes, constantly | nothing: the bypass replaces the read word every time (a variant returning inverted data on collision passes) |
| `coef_rd` lookup copy | yes (the check fires in tile_syntax at 32,460 ns with `COLLIDE = 0`) | the old word: read-first |
| `cdef_stream`, `lf_feed`, `lf_stream` | no: `COLLIDE = 0` never fired in any suite or lock-step run | nothing |
| `pal_syntax` cmap, `recon_top` mask banks | not checked (inline arrays, as before the change) | as before the change |

### Tests

Before = the untouched checkout at 36f8a3d (atium `~/openav1-wt-mem-base`), after = the commit. Every line below is
`TESTS=1 PASS=1 FAIL=0` in both, and the benches' cycle lines are identical unless said.

| suite | simulated ns (before = after) | what was compared | covers |
|---|---:|---|---|
| tile_syntax_screen | 8,298,721 | 36 "OK ... cycles" lines identical | pal, mv_mem, coef_rd |
| tile_syntax_plain | 1,907,871 | 18 lines identical | mv_mem, coef_rd |
| dec_top_small | 9,408,651 | 31 "cycles" lines identical (head with all seven) | all |
| dec_host_gen | 2,599,091 | 12 `[rate]` lines identical, e.g. "frame: 32587 clocks" | all |
| dec_host_inter | 14,223,791 | 50 `[rate]` lines identical | all |
| dec_host, natural_lf_cdef_lr_10bit | 1,971,851 | 10 `[rate]` lines identical | all, 10-bit |
| dec_inter (recon), inter_mask frames 0-3 / 3-7 | 21,143,671 / 22,840,961 | 28 `[rate]` / cycles lines identical (0-3) | the decoder around the mask banks; not the banks (below) |
| dec_inter, inter_mask2 / inter_ii frames 0-3 | 25,654,291 / 21,514,981 | "OK" lines identical (mask-bank commit) | as above |
| mask banks, old statements beside new (`tools/ls_mask_bank.sh 36f8a3d`, 3 seeds x 2,000,000 clocks) | | "LOCKSTEP OK mask_bank seed 1: 2000000 clocks, 8 banks, 5332493 writes, 249457 / 251850 of them beside a read of the same entry on port 0 / 1" | mask banks |
| fc_top_unit | 6,237,981 | "OK" line with its statistics identical | cdef_stream, lf_feed, lf_stream |
| fc_plane unit / odd / real, fc_top odd / real | cycles 550,415 / 757,060 / 492,289, 536,394 / 456,580 (fc_top_real: fork B only) | statistics identical (per conversion) | cdef_stream, lf_feed, lf_stream |
| cdef_stream unit / inter / fmt / nl4 / 444 / real4 | 1,799,882 / 499,562 / 614,772 / 586,212 / 651,722 / 852,972 | cycles 15,013 / 3,967 / 9,572 / 9,564 / 7,127 / 9,497 on both | cdef_stream |
| lf_stream unit / short / chroma, at TS_H 132 and 140, lf_stage unit / short | | "OK lines (all statistics, cycles included) identical"; lf_stage_unit `'cycles': 103523` | lf_feed, lf_stream |
| coef_top_unit (bench extended, now a nightly suite) | 1,666,710 | "reads beside writes: 92229 checked, 3815 in the clock of the write, 665 in the clock after" on old and new | coef_rd |
| mv_mem_unit (new bench and suite) | 600,001 | "OK 59994 clocks compared, blocks: 7172, lookup of the bit written in the same clock: 14594, ..." on old and new | mv_mem |
| lock-step lf_feed, 3 seeds x 3,000,000 clocks | | "LOCKSTEP OK lf_feed seed 1: 3000000 clocks, 1717 bands, 594426 blocks out, 82950 with a top edge applied" | lf_feed |
| lock-step lf_stream, 4 runs x 3,000,000 clocks | | "LOCKSTEP OK lf_stream LUMA 1 seed 1: 3000000 clocks, 11226 bands (4109 of 1 to 3 block rows)" | lf_stream |

The first eight rows were run again on the branch head with all seven conversions together (jobs `mem-j-*`, logs in
atium `~/openav1-wt-mem/logs/mem/j-*.log`); the others on the conversion's own commit. Verilator `-Wall` lint of
`dec_top`: 397 warnings before and after, "same warnings". `tools/check_decl_order.py`: clean.

Deliberately wrong variants:

| conversion | variant | result |
|---|---|---|
| mv_mem | no bypass / bypass for fills only / read address not advanced at a row's end / write-first memory | mv_mem_unit fails at clock 14 / 278 / 42 / 18 |
| cdef_stream | address not ahead; no read in P_PIX; one column fewer | `assert got == exp` |
| cdef_stream | 4:4:4 half-line ignored | fails on the 4-lane build only |
| cdef_stream | save row stuck | "the stage stopped taking blocks" |
| cdef_stream | read while idle; read all four columns | the `COLLIDE = 0` check |
| cdef_stream | wrong short-band branch (`p_first > p_last`) | **passes: no bench reaches it** |
| lf_feed | memory output used at the pop; plain registered read at the head | lock-step fails at clock 1226; the collision check. **The first passes lf_stage_unit and lf_stage_short** |
| lf_stream | `w2` loaded in B_P0; unregistered slot select; no `w3` gate; pass B's read at pass A's row in a stall | lock-step fails at clocks 250 / 21 / 370 / 258 |
| pal_syntax | plane bit of the read address stuck at 0 | tile_syntax_screen: "plane 1: 1779 colour-map mismatches" |
| coef_rd | no merge; bit index not registered; write-first memory | coef_top_unit fails |
| coef_rd | read one clock late | caught by the collision check only |
| recon_top mask banks | bank 3's second port reads the first port's address; bank 5 written at bank 4's address; write-first read | `tools/ls_mask_bank.sh` fails at clock 0 / 3 / 4. **The decoder suites do not catch a wrong mask-bank read**: three variants passed dec_inter on inter_mask frames 0 to 7 |

Lock-step benches (`tools/lockstep.sh <module> <git ref>` and `tools/ls_mask_bank.sh <git ref>`, new): the old module from git beside the new one, random
stimulus, every output compared every clock. They are one-time evidence against 36f8a3d, not nightly suites.

### FPGA (out-of-context Vivado synthesis, U200 part, reports in atium `~/chip/k184/ooc/`)

| module | LUT before / after | LUT as memory | registers | block RAM tiles | warnings |
|---|---:|---:|---:|---:|---|
| `mv_mem` (a tile engine's) | 3,925 / 4,923 | 2,344 / 2,344 | 161 / 3,250 | 0 / 0 | same kinds; one `Netlist 29-101` gone |
| `cdef_stream` | 42,803 / 45,259 | 1,339 / 1,339 | 14,079 / 15,025 | 16 / 16 | same kinds; `Synth 8-3917` (port driven by constant 0) 35 to 83 |
| `lf_feed` | 1,854 / 2,175 | 821 / 973 | 310 / 352 | 0 / 0 | identical |
| `lf_stream` | 30,402 / 30,581 | 680 / 680 | 4,765 / 4,953 | 11 / 11 | identical |
| `pal_syntax` | 2,850 / 2,064 | 528 / 16 | 1,177 / 1,170 | 0 / 1 | identical |
| `recon_top` | 164,510 / 163,795 | 8,736 / 8,732 | 37,265 / 37,241 | 168.5 / 168.5 | same kinds less `Synth 8-7186` (100 gone) |
| `coef_rd` | 5,360 / 5,472 | 1,024 / 1,088 | 1,450 / 1,507 | 6.5 / 6.5 | identical |

- `mv_mem` costs the FPGA +998 LUT and +3,089 registers a tile engine (the two 1024-bit read words and the bypass
  word are registers now).
- `cdef_stream`'s +2,456 LUT are all in its top level; the cause was not found. The 48 new `Synth 8-3917` are the
  same kind as before, not read one by one.

Block RAM grows by one RAMB36 a tile engine (four in the decoder) for the palette map; nowhere else. No new warning
kind in any run.

## Decisions left

1. **`itx2d` transpose memory (0.93 M, 6.9 %).** 64 banks of 64 x 22 bits, each bank read at its own address, the
   words rotated by the row or column index and then registered (`rd_r <= rd_vec`). A registered read moves the
   six-level rotator from before the register to after it, in front of the multiply by 2896 that loads the engine.
   Not measured. And 64 macros of 1,408 bits are small for a compiler. Choose between: 64 small macros with the
   rotator after them (a timing run first), a different arrangement of the transpose memory for the chip, or
   flip-flops.
2. **`coef_rd.lev` (0.26 M).** Done with K60-292: a coefficient's context reads only levels of the last few diagonals (rows, columns), so
   128 places of 4 bits hold all that is read ([gate-census.md](gate-census.md)).
3. **`cfl`.** The arrays measured (0.43 M at fad07b1) no longer exist on the head; `H0` / `H1` (120 x 64 each,
   7,680 bits) replaced them. Classify after a block run of the current `cfl`.
4. **`blk_ctx.seg_prev` (0.16 M).** Done with K60-292: one copy of 48 x 64 an engine with a registered read; the second word is kept from the read before it.
5. **`ipred.fi_buf` (0.12 M).** Done with K60-292: the neighbours' samples come from registers, and four memories of 32 x 80 with a registered read hold the store.
6. **Where the flip-flop line is.** `mi_store.g_cdb` (12 arrays of exactly 1,024 bits), `recon_top.bdf_m`
   (4,352 bits), `lf_feed.left_e` (1,472 bits) and the 960-bit strength buffers of `lf_stream` sit at the line.
   They need a memory compiler's area for 1-4 kbit to decide, which is not available here.
7. **`lf_stream`: a register after the macro?** The stage-1 blocks now come out of a macro through a 5-to-1
   multiplexer into `lf_filt`: 2.116 ns with the placeholder 0.305 ns access time, second to the block's worst path
   (2.231 ns). If a real macro is slower, re-registering costs 4 x 192 flip-flops and a clock in pass A.
8. **Read-first macros** for the two lookup copies (table above), or hold the colliding write back in the wrapper.
9. **`mv_mem`'s 1024 x 64 shape** is wide and shallow; a compiler may want it as several narrower macros.
10. **`sram_1r1w` read enable in `cdef_stream`** is high for every clock of a block column; narrowing it to address
    changes would save read power and needs an argument about writes to a held address.

## Not proven

- The decoder's new total. No whole-decoder run was made on `k60-mem`.
- No formal equivalence: registers moved, so `tools/equiv_rtl.sh` does not apply. The evidence is the suites, the
  model and lock-step benches, and the wrong variants they catch.
- Macro timing is the flow's placeholder (0.305 ns clock to output, 0.050 ns setup in Nangate45).
- `cdef_stream`: the short-band branch of the new read address (`p_first > p_last`) is reached by no bench; a wrong
  variant of it passes.
- `mv_mem`'s model bench ran with one seed at a 32-column bitmap.
- The lock-step stimulus is random, not a stream.
- The mask banks inside the decoder on a stream that uses them (see "Found on the way").
- Gate-level replay against a Vivado netlist, and the card.

## Found on the way

- The nightly's `cdef_stream_nl4`, `_444` and `_real4` suites have been running the 8-lane build: `CDEF_NL` did not
  reach the `cdef_stream` build in `tb/runner.py`. Fixed on this branch (9486e6d).
- The existing deblock suites cannot see a wrong band-above entry in `lf_feed` (a wrong variant passed
  `lf_stage_unit` and `lf_stage_short`); the lock-step bench does.
- `mv_stack_tb` is in no nightly suite.
- **The masked-compound streams do not check the mask banks.** Three deliberately wrong mask-bank reads passed
  dec_inter on `inter_mask_8bit` frames 0 to 7, and a probe printed no mask write or read in frame 1 of
  `inter_mask_8bit` or `inter_mask2_8bit`. The mask-bank change is therefore proven by a bench of its own
  (`tools/ls_mask_bank.sh`: the old and the new statements cut verbatim from the two versions of `recon_top.sv`, both
  read ports of all eight banks compared every clock), not by a stream.
  Found out since (K60-191, 2026-12-14, `tools/mask_census.py`): `inter_mask_8bit` holds one masked block (an 8x8
  DIFFWTD in frame 3) and `inter_mask2_8bit` nine wedge blocks, in frames 5 and 7, so the frames 0 to 3 of the table
  above hold none; `inter_ii_8bit` has eight inter-intra blocks. The difference-weighted masks are reached by the
  `mf_tall` streams of `dec_host_band` (880 to 2,281 blocks each since 2026-12-26, when generated pictures replaced
  the first ones; 494 to 1,574 before). For wedge and inter-intra there is now
  `inter_wedge_8bit` (108 wedge, 532 inter-intra blocks) in `dec_inter`, and the nightly's `mask_census` step fails
  if a mask stream loses its blocks.
