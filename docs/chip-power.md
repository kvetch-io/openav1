# Chip power: where it goes, and what is burnt for nothing (K60-273, K60-283)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

Power figures from real activity: a budget of the whole decoder, then what led to it: the registers of five blocks that were clocked without need (2026-12-28,
af587c9) and the enables and gates put in since. 4K configuration, a clip's key frame and one of its inter frames, 330 MHz.
**Nangate45 is a research library: compare the figures with each other, and take the absolute ones only as rough.**

## The whole decoder: a budget at 330 MHz and 4K60

**About 1.0 W with batch 35, 2.1 W with batch 34, for the key frame and for the inter frame alike.** Nangate45, typical corner, no wires. A frame has 1/60 s = 5.5 M clocks:
the key frame works in 82 % of them, the inter frame in 31 %, the rest stands with its inputs held. The two cost the same because most of it does not depend on the work:
idle, batch 35 still takes 0.90 W.

mW over the 1/60 s (batch 34 = 7ef2451, before the enables and gates; batch 35 = 32efb70 with both):

| kind | batch 34, key / inter | batch 35, key / inter | batch 35 while it works, key / inter | what the figure rests on |
|---|---:|---:|---:|---|
| registers' clock | 922 / 922 | 248 / 253 | 250 / 288 | **measured** activity x library energy |
| clock tree | 426 / 426 | 114 / 117 | 115 / 133 | **assumed**: 0.46 x the row above (`msac` placed, the only tree there is) |
| logic, glitches in | 104 / 92 | 80 / 79 | 95 / 234 | **scaled**: mW a toggling register bit, from gate windows of seven blocks |
| memories, reads and writes | 386 / 390 | 314 / 321 | 319 / 391 | **measured** accesses x a **modelled** energy (CACTI 7) |
| leakage, logic | 134 / 134 | 123 / 123 | 123 / 123 | library, every cell of the netlist |
| leakage, memories | 148 / 148 | 139 / 139 | 139 / 139 | **modelled** (CACTI 7, low-power cells) |
| **all** | **2,120 / 2,111** | **1,017 / 1,031** | 1,041 / 1,308 | |

By block, batch 35, over the 1/60 s:

| block (copies) | registers + tree | logic | memory accesses | leakage | key | inter |
|---|---:|---:|---:|---:|---:|---:|
| tile engines, rest (4) | 35.1 | 3.0 | 81.2 | 18.6 | 137.8 | 132.8 |
| `dec_top`, `dec_host`, rest | 28.8 | 3.2 | 52.6 | 23.0 | 107.6 | 108.5 |
| `lr_stream` (3) | 47.5 | 20.2 | 12.0 | 14.6 | 94.4 | 99.4 |
| `coef_rd` (4) | 71.0 | 2.1 | 5.2 | 12.7 | 91.0 | 87.6 |
| `fc_top`, rest | 28.8 | 1.7 | 43.9 | 7.2 | 81.6 | 82.2 |
| `recon_top`, rest | 19.1 | 8.8 | 36.9 | 11.2 | 76.0 | 75.0 |
| row store | 5.7 | 2.1 | 11.8 | 53.2 | 72.8 | 69.2 |
| `blk_syntax` (4) | 39.6 | 0.2 | 1.9 | 15.6 | 57.2 | 57.3 |
| `blk_ctx` (4) | 5.2 | 0.2 | 44.8 | 6.5 | 56.6 | 56.2 |
| `sr_stream` (3), not used in this clip | 34.5 | 0.0 | 15.7 | 5.8 | 55.9 | 55.9 |
| `cdef_stream` (3) | 9.2 | 15.7 | 1.9 | 13.7 | 40.5 | 44.5 |
| picture ring | 0.6 | 0.8 | 1.4 | 32.7 | 35.6 | 36.1 |
| `mc_filt` (2) | 7.2 | 0.0 | 0.0 | 22.3 | 29.5 | 66.6 |
| `ipred` | 11.8 | 6.7 | 0.0 | 7.0 | 25.5 | 18.3 |
| `lf_stream` (3) | 9.5 | 6.1 | 0.9 | 5.9 | 22.5 | 22.9 |
| `itx2d` | 4.7 | 3.3 | 3.3 | 9.6 | 20.9 | 13.7 |
| `msac` (4) | 3.7 | 5.6 | 0.0 | 2.3 | 11.5 | 4.6 |

(The four columns in the middle are the key frame's. The second super-resolution stage of each plane, for the boundary lines, is in `fc_top`, rest.)

Of the memory accesses, **285 mW are 259 ports that are read in every clock** whether the answer is used or not; all other accesses together are 34 mW (key) and 105 mW (inter) while the decoder works.

### How far to trust it

- **Measured**: how often every register word is clocked and every memory port accessed, in the whole decoder at the chip's parameters, on recorded inputs: the first 2,000,000 clocks of the key frame and the whole inter frame
  (1,729,487 clocks), a random clock in eight; idle is 40,000 clocks with the inputs held. The model's outputs equal the recording in every clock. The key frame's other 2.5 M working clocks are taken to be like its first 2.0 M.
- **Energies** are the library's for flip-flops and gates (within 10 % for the registers: the model has a few more than the netlist). CACTI's for the memories are the weakest figure: with fast
  periphery instead of low-power the accesses are 699 mW, not 314, and the leakage 2.2 W, not 0.14. The figure assumes low-power memories, which at 330 MHz are fast enough.
- **Logic** is scaled. mW a register bit that toggles in a clock, from 1,500 clocks of the gates with their delays:
  `mc_filt` 0.022, `itx2d` 0.029, `cdef_stream` 0.082, `blk_syntax` 0.084, `msac` 0.097, `lr_stream` 0.137, `coef_rd` 0.19. The others get 0.08; with 0.02 or 0.19 for them the sum is 55 to 124 mW, not 80.
  New windows: `cdef_stream` 33.3 mW (18.6 without glitches) and `lr_stream` 41.9 (15.6) on the inter frame, no output different from the recording. `coef_rd` (1.07 mW) and `blk_syntax` (0.48) differ in a constant output bit.
- **Clock tree**: a factor of two either way (57 to 230 mW). **Wires** are not in: a wire-load model adds 25 % to `msac`'s switching power, 10 % to its logic. DDR and its controller, pads and the SoC's fabric are not in either.
- Together: **0.75 to 1.6 W** for batch 35, as long as the memories are low-power ones. The ratio between the batches is better known than either.

What idle blocks burn, and what a gate on a whole block would save: [chip-idle.md](chip-idle.md). (There the whole key frame was recorded: it works for 72 % of the 1/60 s, not 82 %.)

### The five largest items that are left

Before batch 36 (which takes some of the first, below); mW over the 1/60 s.

| # | item | mW | what it would take |
|---|---|---:|---|
| 1 | memories read in every clock | 285 | a read enable for each: 259 ports. The nine largest groups are 211 of it. RTL, a reader at a time, no clock lost |
| 2 | leakage of the memories | 139 | the row store is 52 of it, the picture ring 31, `dec_host`'s 19: fewer bits (one band less in the row store), or memories with a sleep mode for the 18 to 69 % of a frame that is idle |
| 3 | leakage of the logic | 123 | nothing in RTL. A library with high-threshold cells for the paths that have time, and power gating; Nangate45 has neither |
| 4 | registers with an enable of fewer than 8 bits | 88 + 41 tree | `coef_rd`'s level map is 46 of it: words of eight levels. `blk_syntax` has 16, `dec_top` 13, in many small registers |
| 5 | registers without an enable | 80 + 37 tree | `lr_stream` 30, the tile engines 12, `recon_top` 9, `fc_top` 8: valid bits as in K60-283. Super-resolution's 32 (+ 15 tree) have an enable that is on when nothing comes: stop it when the frame has none |

`ipred`'s and `msac`'s enables are not among them: all of their clocked registers together are 8.2 and 2.8 mW.

The macros of batch 35's chip runs lacked the write-through that 59 of them need: neither its area nor its delay nor its power is in the figures above. Since K60-288 the flow builds it
([chip-memories.md](chip-memories.md)).

Tool: `tools/chip_power_budget.py` (`build`, `run`, `report`, `budget`; recordings of the decoder's ports from `chip_power_rec.py`, block `dec_host`). The build takes 1.5 h and 7 GB, a run 27 min.

> **No chip netlist made before 0fa8791 (2026-12-29) decodes.** Two things were wrong in the flow. The memory macros were left without the new word when a word is read in the clock it is written, and
> without resets of read registers (59 macros in batch 35, 10 and 38 read ports in f325a4e); and the pinned Yosys' `arith_tree` made 8 sums wrong, the CfL alpha rows of `blk_syntax`. Shown on
> f325a4e's netlist; the earlier ones have the same faults and were not each run. Their sizes and clocks are of a decoder with the first kind of logic missing. **The RTL, the simulations and every
> result on the cards are not touched**: none of them uses this flow. Since then `tools/chip_lockstep.py` runs a decoder netlist beside the RTL, and `tools/chip_scoreboard.py` takes no figures
> from one that has not passed ([chip-memories.md](chip-memories.md), K60-288).

## Batch 36: memories read when used, super-resolution standing still, the level map in words

Same method, same recordings, mW over 1/60 s with gates, low-power memories (CACTI-based, no wires). Measured on batch 35's RTL with the seven changes put in, so
that every output can be compared with the recording: **0 of the key frame's first 1,999,998 clocks and 0 of 1,729,485 of the inter frame differ; no clock is lost.**

| | registers | clock tree | logic | memories | leakage | all |
|---|---:|---:|---:|---:|---:|---:|
| key frame, batch 35 | 247.5 | 114.3 | 79.6 | 313.7 | 261.8 | 1016.9 |
| key frame, with the changes (*) | 177.0 | 81.7 | 79.7 | 143.8 | 261.5 | **743.7** |
| inter frame, batch 35 | 252.9 | 116.7 | 79.0 | 320.5 | 261.8 | 1030.9 |
| inter frame, with the changes | 182.9 | 84.4 | 79.0 | 151.3 | 261.5 | **759.1** |

(*) Both key frame rows: the replay covers the first 2.0 M of the frame's 4.52 M working clocks; the other 2.5 M are taken to be like them.

| change | before, key frame | after |
|---|---|---|
| super-resolution (`sr_stream`, six stages) | buffers 30.2, line tags 0.6 or more, registers 23.6 in three of the stages | buffers 0, registers 1.1 |
| `rec_fifo` blk_q | 32.4 | 0.2 |
| `mv_mem`, three stores | 35.7 | 0.1 |
| `lr_bstore`, boundary lines | 26.0 | 0.4 |
| `blk_ctx` l_lvl | 22.7 as a memory | no memory: registers 3.6 -> 12.5, gated |
| `ref_fetch` g_beat | 21.9 | 0 (inter frame 2.0) |
| `coef_rd` lev | registers of the block 48.6 | 3.1 |

Area by part, kNAND2 (against 7a22535): `tile_syntax` 412 -> 407 (in it `coef_rd` 109 -> 91, `blk_ctx` 67 -> 79), `sr_stream` 80 -> 77 and 39 -> 35, `fc_plane` 828 -> 831;
`rec_fifo`, `ref_fetch` and `mv_mem` as before. Needed clock: `tile_syntax` 2.242 -> 2.283 ns, its worst paths in `blk_syntax` and the symbol decoder; no other part is slower beyond the scatter.

**The enable in the RTL is not yet the enable of the memory.** The first form of `sr_stream` had `if (rd)` on six processes that wrote slices of one array; yosys did not find the memories'
output registers, moved the address register into the port and read in every clock. Only this count showed it. Give each memory a read register of its own, and look for "merging output FF" in
yosys.log. `rec_fifo`'s bypass, on the other hand, goes into the port as a write-through read, which the chip flow's macro does not have: 11 macros need it now, 59 in batch 35 (K60-288 builds it).

## The first five blocks

Clock power of the flip-flops alone, mW. "Now" is the netlist as `bin/chip_synth.sh` makes it: it has no clock gates, an enable
is a multiplexer in front of a flip-flop that is clocked every cycle.

| block | frame | now | (a) gates on the enables the RTL has, net (gates' own cost) | (b) enable missing + enable too wide, at most | (c) word really changes |
|---|---|---:|---:|---:|---:|
| `msac` | key | 2.59 | **1.95** (0.10) | 0.12 + 0.20 | 0.21 |
| | inter | 2.59 | **2.25** (0.09) | 0.13 + 0.04 | 0.06 |
| `ipred` | key | 52.6 | **44.5** (2.5) | 3.4 + 0.3 | 1.5 |
| | inter | 52.5 | **45.1** (2.5) | 4.5 + 0.0 | 0.1 |
| `cdef_stream`, luma | key | 33.3 | **15.6** (0.5) | 14.8 + 0.0 | 1.8 |
| | inter | 33.3 | **14.9** (0.5) | 12.1 + 0.0 | 5.2 |
| `mc_filt` | key (idle) | 51.8 | 18.8 (0.7) | **31.2** + 0.0 | 0.0 |
| | inter | 52.0 | 13.2 (0.7) | **17.4** + 0.8 | 18.6 |
| `itx2d` | key | 42.5 | 2.5 (0.1) | **30.7** + 1.0 | 6.0 |
| | inter | 42.4 | 3.3 (0.1) | **35.4** + 0.3 | 1.3 |
| all five | key | 182.8 | **83.3** (4.0) | 80.2 + 1.5 | 9.5 |
| | inter | 182.8 | **78.8** (4.0) | 69.5 + 1.1 | 25.3 |

(The rest of a row is the cost of the gates and groups too small for one.)

- **(a) is the largest single item, and needs no RTL work.** (b) is almost as large, and it is all in the pipelines: `itx2d`, `mc_filt`, `cdef_stream`.
- These five hold 65 k of the decoder's 308,625 flip-flops.
- A gate pays from **2 bits** on when the enable is on up to a third of the time, from 7 bits at 80 %, from 13 at 90 % (CLKGATE_X1, 7.5 fJ
  a clock off and 11.2 on; a flip-flop with its clock pin 8.49 fJ; one gate for 32 bits).
- yosys has a `clockgate` pass that does (a): tried in K60-283, below.

## Missing enables

Savings are net of the gates, mW, key / inter frame, with the duty measured for the enable that is named (not the perfect enable of the table above).

| # | registers | where | bits | enable that would do | on, key / inter | saves, key / inter |
|---|---|---|---:|---|---:|---:|
| 1 | engine levels `dn*`, `dt*` | itx_unr.sv:976 | 11,655 | the valid bit beside the data: `ld_v && netp`, then `uq_v[k]` (itx2d.sv:515) | 14.1 % / 4.8 % | **27.1 / 30.2** |
| 2 | samples, products and sums of the vertical filter: `vsamp`, `vtap`, `vp`, `vs` | mc_filt.sv:924, 927, 936, 945 | 6,168 | `v1_v && v1_c`, `v2_v`, `v3_v` | 0 / 40.4 % | **16.8 / 9.7** |
| 3 | the same of the horizontal filter: `hsamp`, `htap`, `hp`, `hs` | mc_filt.sv:851-868, 874, 881 | 3,916 | `h1_v && h1_em`, `h2_v`, `h3_v` | 0 / 46.2 % | **8.9 / 4.6** |
| 4 | direction search `part_r`, `sq_r`, `cost_r`, `var_o` | cdef_dir.sv:45, 48, 76, 121 | 3,334 | `v_in`, `v1`, `v2`, `v3` | 2.6 % / 7.5 % | **8.8 / 8.4** |
| 5 | line filter `tB`, `termC`, `partD`, `mn*`, `mx*`, `ctr*`, `out` | cdef_row.sv:97, 138, 167, 187 | 2,536 | `v_in`, `vB`, `vC`, `vD` | 20.5 % / 59.6 % | 5.4 / 2.6 |
| 6 | parked prediction `pl_q1`, `v2_pred`, `v3_pred`, `v4_pred` | mc_filt.sv:510, 921, 933, 940 | 1,088 | the stage's valid and a mode that uses it (`>= 2`) | 0 / 11.0 % | 3.0 / 2.6 |
| 7 | filter-intra products `fi_m_r` | ipred.sv:937 | 952 | a patch is issued (what sets `fq_v`) | 3.8 % / 0.2 % | 2.5 / 2.6 |
| 8 | write register `wr_lo_r`, `wr_hi_r` | itx2d.sv:276, 277 | 1,088 | `wr_all \|\| wr_one`; `wr_all` for the high half | 29.6, 16.4 % / 6.4, 5.1 % | 2.2 / 2.8 |
| 9 | engine input `dx*` | itx_unr.sv:56 | 864 | `rd_v` | 16.0 % / 4.9 % | 2.0 / 2.2 |
| 10 | read copies `prl_q1`, `sl_q1` | mc_filt.sv:509, 510 | 576 | the read's valid | 0 / 46.2 % | 1.6 / 0.8 |
| 11 | `ld_row`, `st_row` (enable too wide: loaded in every streamed pass) | itx2d.sv:773, 776 | 1,216 | also `!netp` and `rd_v` / `ld_v` | 1.9 % / 0.1 % | 0.9 / 0.2 |
| 12 | `srd_q1`, `pdr_q1`, `prd_q1` (scaled prediction only) | mc_filt.sv:508 | 172 | `!h1_q`, `!v1_q` | taken as 0: no scaled prediction, not measured | 0.5 / 0.5 |
| 13 | output registers `out_pix16`, `out_be16` | ipred.sv:725 | 176 | `s_valid \|\| fe_v` | 36.8 % / 2.1 % | 0.3 / 0.5 |
| 14 | `win`, `wcnt`, `p_w`, `p_b`, `pad` | msac.sv:228, 238 | 53 | `resp_valid` or a refill | 18 % / 4.5 % | 0.1 / 0.1 |

- Together, about 80 mW on the key frame and 68 on the inter frame, of the 183 that the five blocks' registers take now. Items 1 to 5 are 84 % and 82 % of it.
- Items 2 and 3 could go further: `htap` and `vtap` change once a run except in warp and scaled runs. Loading them once a run would save 3.0 mW on the
  inter frame where the valid bit saves 1.3 (both filters).
- In mc_filt all these assignments stand in the `else` of `if (rst)`, so yosys reports an enable: it is `!rst`, on in every clock.
- The enables in the table are read from the RTL and their duty is measured. All but rows 7, 13 and 14 (`ipred`, `msac`) were put in and checked in K60-283, below.
- The duty in items 13 (key) and 14 is one measured signal taken for the whole condition.

## Memories

**SRAM power is not in any figure above**: Nangate45 has no macros. What was counted is how often each port is enabled.

| memory | read enable | the data is used |
|---|---|---|
| `cdef_stream.ctx_mem`, 1024 x 480 (cdef_stream.sv:110) | every clock | 0.6 % of the clocks on the key frame, 1.9 % on the inter frame (state `P_CTXW`) |
| `mc_filt.g_patch`, 8 of 864 x 40 (mc_filt.sv:477) | every clock | at most 46 % inter, never on the key frame |
| `mc_filt.g_strip`, 4 of 568 x 64 (mc_filt.sv:484) | every clock | the same |
| `mc_filt.pred_m0..3`, 256 x 68 (mc_filt.sv:506) | every clock | 13 % inter, never on the key frame |
| `itx2d.g_bank`, 32 of 32 x 34 (itx2d.sv:216) | every clock | 16 % key, 5 % inter (`rd_v`) |
| `itx2d.g_res`, 16 of 64 x 60 (itx2d.sv:319) | every clock | not measured |

**Modelled, order of magnitude only:** with 10 pJ for a 64-bit read of an 8 KB cache in 45 nm (Horowitz, ISSCC 2014, figure 1.1.9), the reads nobody uses would be
about 24 mW in `ctx_mem` and 28 (inter) to 44 mW (key) in `mc_filt`: as much as the registers. The macros here are not that cache. A
read enable for `ctx_mem` is one state comparison.

## Whole blocks: registers, logic, leakage

1,500 clocks of the netlist, mW at 330 MHz, no wires. Logic is OpenSTA's combinational internal + switching power. The factor is what the gates' delays (glitches) add to it, **taken for each block**.

| block, window | registers' clock | logic, no glitches | glitch factor | logic with glitches | leakage | outputs that differ from the recording |
|---|---:|---:|---:|---:|---:|---|
| `msac`, key frame | 2.6 | 2.06 | 1.62 | 3.33 | 0.64 | 0 |
| `itx2d`, key frame (engine loaded in 10.3 % of the clocks) | 42.5 | 11.9 | 1.85 | 21.9 | 9.4 | 0 |
| `itx2d`, inter frame (4.1 %) | 42.4 | 1.85 | 1.52 | 2.82 | 9.4 | in 89 clocks (started in mid-frame) |
| `mc_filt`, inter frame (products in 72 %, 79 % of the clocks) | 52.0 | 21.5 | 1.56 | 33.5 | 8.8 | 0 |
| `cdef_stream`, inter frame, the frame's first window (netlist of 2026-12-31, below) | 23.0 | 16.4 | 1.97 | 32.2 | 7.0 | 0 |

With nothing to do (inputs held) the logic's switching power is zero and the whole register clock power stays: 2.2 mW for `msac` by OpenSTA, against 2.24 by hand (923 x 7.34 fJ x 330 MHz).
`mc_filt` spends the whole key frame that way: 52 mW of clock and 9 of leakage. The windows are busier or quieter than the frames' average; they are not frame figures. `ipred` has the register census only.

**`cdef_stream` again (2026-12-31, K60-309).** Its read enable `rd_en` made the older recording unusable for today's RTL, so there is a new one: frame 3 of 4thTTlsnjFo, 600,000 clocks. The register model repeats it with no mismatch.
RTL 55fb240b, module by module flow (docs/chip-repeat.md), luma's parameters (`CW` = 10, `NBMAX` = 32, `NL` = 8, `SUB` = 0), **no clock gates**, clocks 18,000 to 19,499, replayed from the idle time before the frame's first band.

| netlist of the same RTL | registers' clock | logic, no glitches | logic with glitches | leakage | outputs that differ |
|---|---:|---:|---:|---:|---:|
| module by module flow (now) | 23.0 | 16.4 | 32.2 | 7.0 | 0 |
| old flow | 23.0 | 16.5 | 32.5 | 7.0 | 0 |

The change of flow does not change the power. The estimate above keeps 33.3 and 18.6, from another window and an older netlist. These are 1,500 clocks of one clip: one window of one frame,
not a mean.

**A start in mid-frame needs the line memory's content.** A second window (clocks 241,000 on, started cold at 238,000) differed from the recording in 246 of 1,500 clocks on both netlists, in the direction bits of `dw_info`. The cause is the start, not the netlist. The mapped
netlist of the module by module flow, without delays, on the whole recording (measured 2026-12-31):

| start | outputs that differ | in the second window | last one |
|---|---:|---:|---:|
| clock 0, the whole recording | 0 | 0 | |
| cold at 238,000 | 6,467 clocks | 246 | 284,754 |
| cold at 191,100 | 6,645 | 0 | 237,841 |
| clock 0, `ctx_mem` alone set to zero at 238,000 | 5,781 | **246** | 284,754 |

`ctx_mem` holds the lines above the band, written in the band before. A cold start has zeros there until the next band has written it, about 47,000 clocks later; then nothing differs any more. So a window is good when it starts before the frame's first band, or
a whole band after the start. The second window's figures are not used. The old flow's netlist was not run again this way; it has the same RTL and the same 246 clocks.

## Enables and clock gates (K60-283)

The missing enables of the table above were put in, but for `ipred`'s and `msac`'s (`itx_unr`, `itx2d`, `mc_filt`, `cdef_dir`, `cdef_row`, and the memories' read enables), and
`bin/chip_synth.sh` makes clock gates on nangate45, by default since batch 35 (`tools/chip_check.py` too; its record keeps gated runs apart as `nangate45+cg`, and since 0fa8791 the flow's number behind it, `+f2`). The two belong together: **without gates an enable is a hold multiplexer a bit, the
flip-flop is clocked all the same, and `itx2d` grows by 33 kNAND2 (456 -> 489); with gates it is as large as before the enables (455).**

Register clock power that is left when every enable drives gates, mW, same recordings (net of the gates' own cost):

| block | key: before -> after | inter: before -> after |
|---|---:|---:|
| `itx2d` | 40.0 -> **3.5** | 39.1 -> **2.6** |
| `mc_filt` (one of two) | 33.0 -> **2.3** | 38.8 -> **20.7** |
| `cdef_stream`, luma | 17.7 -> **3.4** | 18.5 -> **7.5** |

Memories, share of clocks with a read: `ctx_mem` 100 -> 0.7 % key, 2.0 % inter; `mc_filt`'s patch and strip memories 100 -> 0 % key, 55.6 % of the
busy clocks inter, `pred_m*` 15.3 %. The residual memory of `itx2d` (`res_re`, from `recon_top`) was not measured: the recordings have no such port.

### What the flow does

- An enable with at least 8 flip-flops gets CLKGATE_X1 cells instead of multiplexers, at most 32 flip-flops a gate. The cell may drive 60.7 fF; 32 clock pins are
  30 fF, the other half is left for their wire. `repair_design` does not buffer clock nets: unsplit, one gate in `itx_unr` drove 592 flip-flops.
- **A synchronous reset that wins over the enable is ORed into the enable, and ANDed into the data** (`synth/chip/gate_sdffe.v`), so the gate is open in reset. yosys `clockgate`
  would leave such flip-flops out, without a word. Those whose enable wins over the reset it takes as they are: their reset is written to need the enable.
- The frame memory's own clk2x flip-flops stay ungated (`fm_edge_flops.py` knows some of them by their hold multiplexers). Those of its UltraRAM stand-in (`chip_ram_2rw`, 11,520 of
  the 249,557) are gated: clk2x reaches them through a port called `clk`.
- `--no-clock-gates` is there for the netlist comparison below and for the gate-level activity runs, whose tools have no model of a gate; not for figures.
- 60 gates in the loop filter have an enable that ABC finds constant after the gates are made. They stay: dropping them needs a pass of its own.
- Not done: scan (a test enable on every gate), clock-tree synthesis with gates, any other library.

| block | flip-flops gated | enables | gates | kNAND2, no gates -> gates | needs ns, no gates -> gates | latest enable needs |
|---|---:|---:|---:|---:|---:|---:|
| `msac` | 863 of 923 | 6 | 30 | 29.9 -> 28.2 | 1.709 -> 1.691 | 0.84 |
| `mc_filt` | 17,545 of 17,699 | 95 | 598 | 435 -> 398 | 1.910 -> 1.971 | 1.05 |
| `itx2d` | 14,912 of 15,125 | 79 | 504 | 489 -> 455 | 2.162 -> 2.089 | 1.50 |
| whole decoder | 249,557 of 308,625 (81 %) | 4,769 | 10,431 | 6,500 -> **6,054** | 2.289 -> 2.310 | **2.20** |

The decoder's "no gates" side is batch 34 (7ef2451), **without the new enables**; its gated side (32efb70) has them. The blocks are compared on the same RTL.
Timing neither gained nor lost clearly: endpoints that need over 2.25 ns are 96 on both sides, over 2.0 ns 1,813 -> 3,608; `ipred` 2.08 -> 2.27 and the loop filter 2.14 -> 2.27 got slower, `blk_syntax`
2.28 -> 2.18 and `cdef` 2.19 -> 2.13 faster. One run a side, so this is not told apart from the synthesis' own spread (`ipred` alone: 2.162 without gates, 2.108 with).

### Timing of the enables

CLKGATE_X1 holds its enable in a latch that is open while the clock is low, and the library checks the enable against the **rising** edge: it has the whole period, less the
gate's lead. In a clock tree a gate gets its clock before the flip-flops behind it do. Slack of the latest enable at 330 MHz (3.03 ns), wire load model on, ns:

| block | gate with the flip-flops | 0.2 ns ahead | 0.4 ns ahead |
|---|---:|---:|---:|
| `msac` | 2.15 | 1.95 | 1.75 |
| `mc_filt` | 1.92 | 1.72 | 1.52 |
| `itx2d` | 1.40 | 1.20 | **1.00** |
| whole decoder | 0.57 | 0.37 | **0.17** |

No enable misses. The decoder's row is one run (0.4 ns ahead); its other two follow from it, as the slack falls one for one with the lead in all three blocks. The loop filter's 60 gates with a constant enable have no path. The latest in the decoder are in `sr_stream`, the super-resolution stage (`u_sra`, 84 gates a plane over 1.6 ns), whose data paths are also the decoder's longest; then `fc_plane`'s `u_ff` (1.90), `recon_top` (1.88)
and `itx_unr`'s first levels (1.77). (`synth/chip/sta_gates_early.tcl`. The leads are assumed, no tree was built; CLKGATE_X1 takes 0.18 ns with 30 fF of pins and as much wire, 0.11 without the wire.)

At a faster clock than 330 MHz the super-resolution enables are the first to miss: with wires and 0.4 ns of lead they need 2.86 ns.

### Proof

- **RTL**: under `HELD_JUNK=1` (tb/runner.py) a register whose enable is off is filled with random bits, so anything that uses it without its valid shows. 36 suites pass so, unit benches included, and four decoder suites have every log line at the simulated time of 7ef2451. An enable one clock late
  is caught in each block and in each of the memories' enables.
- **Netlist** (`chip_power.py function`): the netlists with and without gates, outputs of every clock. Registers and memories start at 0 and at two random fillings, drawn from the name of each register's net, so that both netlists start alike.

| block | recording | clocks from zero / from random | gated against ungated | against the recording |
|---|---|---:|---|---|
| `msac` | key | 3,000,001 / 3,000,001 | the same in every clock, all three starts | from zero 0 clocks differ |
| | inter | 1,738,657 / 1,738,657 | the same | 0 |
| `itx2d` | inter | 1,000,000 / 300,000 | the same | 0 |
| | key | 1,000,000 / 300,000 | the same | 0 |
| `mc_filt` | inter | 600,000 / 200,000 | the same | 222,634 clocks, the same as the RTL (equal digests), none in an output under its valid |
| | key (idle) | 300,000 / 300,000 | the same | 0 |

- From random registers the outputs differ from the recording, with and without gates in the same way: `msac` until clock 8,070 (key) and 14,554 (inter), `itx2d` in `res_data16` until 37,810 and 20,488: registers and
  memories without a reset, until they are first loaded. `mc_filt` differs to the end of its window (tags, samples and `h_seq`); whether always without a valid was not looked at.
- `msac` was replayed through Verilator too, with the gate's latch as a latch: the same digests.
- **Planted fault**: the reset left out of the enable (`gate_sdffe.v`). `msac` then differs from every start, to the last clock; from zero in 2,989,455 of 3,000,001.

## Method

1. `tools/chip_power_rec.py` writes a recorder that is bound to the blocks' ports in the decoder simulation (`POW_REC=<file>`, tb/runner.py): the inputs and outputs of every clock, run-length coded.
   Clip 4thTTlsnjFo, 4K: frame 3 whole (1,738,657 clocks) and the first 3,000,000 clocks of frame 0.
2. **Census** (`chip_power.py build`, `census`): the flow's own yosys script up to the memories, flip-flops with their enables, each replaced by one that counts the clocks in which it is
   clocked, in which its word changes, and its bits' toggles. Replayed over the whole recording; every output is compared: 0 mismatches in all ten runs.
3. **Gates** (`chip_power_glitch.py`): `netlist_rd.v` in Icarus with one delay a cell (OpenSTA's, the mean of its arcs), then without delays; the activity goes to OpenSTA. `chip_power.py gates` and `power` do the same without delays through Verilator, for small blocks.
   Start the gates where the block is idle and nothing is under way, and trace from its first activity on: a run that starts in mid-block has wrong states and counts nothing real.
   Every pin must be annotated: OpenSTA silently puts its default activity where it finds none, and the tool stops then.

Limits:

- Register power comes from the library's table (7.34 fJ a clock when D = Q, 7.8 when it changes, 1.15 for the clock pin), not from OpenSTA: that treats D, Q and QN as independent and gives too little for registers that change.
- The census has up to 11 % more bits than the netlist (18,475 against 17,681 in `mc_filt`, 11,869 against 10,665 in `cdef_stream`): the synthesis merges and drops some.
- **Not in: the clock tree, wires, SRAM.** One block (`msac`) was placed with a clock tree: OpenROAD gives its 80 buffers and their nets 1.2 mW beside registers of 2.6. Gates would save part of that too. In the same report
  the registers' own power is half of the figure used here; that was not explained, so the tree's figure is loose.
- One clip, one bit depth, two frames.

## Running it

`chip_power_rec.py`'s docstring has the recorder's use; then, with a `bin/chip_synth.sh --no-clock-gates` run of the block at the decoder's parameters in `<synth>` (`function`: a gated one):

    python tools/chip_power.py build <block> <synth> <work> --only census
    python tools/chip_power.py census <block> <work> <recording.rle.zst> <tag>
    python tools/chip_power.py function <block> <synth> <work> <recording.rle.zst> --against <synth without gates>
    python tools/chip_power_glitch.py <block> <synth> <work> <recording.rle.zst> <tag> --start <idle clock> --from N --clocks 1500

`mc_filt` needs a synthesis with `--min-bits 10000`, so that its filter tables stay logic. The gate run takes 15 to 30 minutes a window for 250,000 cells and up to 2 GB of trace, deleted at the end.
