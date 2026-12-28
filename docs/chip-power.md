# Chip power: what the registers burn for nothing (K60-273)

A first power figure from real activity, taken to find registers that are clocked without need. Measured 2026-12-28 on
af587c9: five blocks of the 4K configuration, on a clip's key frame and one of its inter frames, at 330 MHz.
**Nangate45 is a research library: compare the figures with each other, and take the absolute ones only as rough.**

## Result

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
- These five hold 65 k of the decoder's 386,601 flip-flops. `recon_top` and the other large holders were not measured.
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

With nothing to do (inputs held) the logic's switching power is zero and the whole register clock power stays: 2.2 mW for `msac` by OpenSTA, against 2.24 by hand (923 x 7.34 fJ x 330 MHz).
`mc_filt` spends the whole key frame that way: 52 mW of clock and 9 of leakage. The windows are busier or quieter than the frames' average; they are not frame figures. `ipred` and `cdef_stream` have the register census only.

## Enables and clock gates (K60-283)

The missing enables of the table above were put in, but for `ipred`'s and `msac`'s (`itx_unr`, `itx2d`, `mc_filt`, `cdef_dir`, `cdef_row`, and the memories' read enables), and
`bin/chip_synth.sh` makes clock gates on nangate45, by default since batch 35 (`tools/chip_check.py` too; its record keeps gated runs apart as `nangate45+cg`). The two belong together: **without gates an enable is a hold multiplexer a bit, the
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
