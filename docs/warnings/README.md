# Warnings: the rule, the census, the waivers

The rule (2026-11-16): every warning any stage of the pipeline prints is either fixed, or waived in
`waivers.txt` with a reason that points at a section of this file. A build or a nightly that prints a warning
with no waiver fails. Nothing is counted without being read.

Why: two bugs in one week sat in warnings that were counted, not read. A port connection used before its
declaration (Synth 8-6901, 2026-11-09) tied a hold signal to 0 through three green test rungs. A hold exception
anchored at the wrong clock (TIMING-29 in the methodology report, 2026-11-16) left 245 real hold violations
behind a clean timing summary, and two images decoded wrongly for two days.

## Stages and how each is checked

| stage | what prints | how it is checked | state |
|---|---|---|---|
| Verilator simulation builds (`tb/runner.py`) | `-Wall`, warnings are errors | three kinds switched off globally: UNUSEDSIGNAL, UNUSEDPARAM, PINCONNECTEMPTY | to do: switch them on, see "Simulator" |
| declaration order | `tools/check_decl_order.py` | hard gate in the nightly and the gate script since 2026-11-09 | clean |
| Vivado synthesis, every run | `WARNING: [Synth 8-...]` in each `runme.log` | `tools/warn_census.py --waivers docs/warnings/waivers.txt --gate` | `bin/image.sh` runs it after every image (`bin/build_warnings.sh`) and reports in the log and on the build ticket; it does not stop a build yet |
| Vivado implementation | opt / place / route messages, `impl_1/runme.log` | same | same |
| methodology (`report_methodology`) | TIMING-*, CLKC-*, LUTAR-* ... | same; TIMING-29 is on no waiver, so the census stops on it (until K60-284 a check of its own, `HOLD_ANCHOR`, stopped the build; the decoder has no multicycle paths any more) | same |
| routed DRC | DPIP-*, DPOP-*, REQP-* ... | same | same |
| out-of-context synthesis for the netlist gate (`synth/vivado/run.sh`) | Synth 8-* | to do: the census reads image builds only | open |
| Tiny Tapeout flow (separate repository) | Yosys / OpenROAD / magic | to do | open |
| Python and shell tooling | interpreter warnings | to do | open |

Vivado stops printing a message kind after 100 instances per process. That makes every count
below a lower bound (45 kinds were cut off in the first census). The hook
`fpga/u200/msg_limit.tcl` in every synthesis run and in `impl_1` lifts the limit. Two things had to be right (both 2026-12-25/26):

- It must be set on the out-of-context runs, the decoder's among them. They did not exist yet when `build.tcl` set it, so only
  `synth_1` and `impl_1` had it. `create_ip_run` now makes them first (14 runs on the U250 design).
- It must reach the child processes over which Vivado splits the synthesis of a larger module. The parameter
  `messaging.defaultLimit` does not; a limit by message ID does, if it differs from the parameter. The PCIe block's synthesis: 19
  cut-offs without a hook, 13 with the parameter alone, 0 with both, and then 11,431 warnings instead of 98. No whole image has
  been built with it yet.

`~/.Xilinx/Vivado/2025.2/Vivado_init.tcl` on the build machine sets the parameter for every other Vivado run (child processes read
it too); the image builds do not need it. Vivado 2025.2.1 reads the directory `2025.2`, not `2025.2.1`, where the file lay unread from
2026-11-16 to 2026-12-25.

The census reports any kind that was still cut off, and `--gate` fails on it.

## Owners

`tools/warn_census.py` sorts every message by who can fix it:

- **decoder**: our RTL (the `sys_host_0`, `sys_rfb_0`, `sys_pg_0`, `sys_clkgen_0` runs, and report lines that name one of them).
- **shell**: our block design, constraints and flow (`synth_1`, `impl_1`, the reports), its top-level wiring included.
- **vendor**: AMD's XDMA, DDR4 controller, SmartConnect, reset and debug blocks. Their RTL is not ours to change;
  these are waived by kind after one reading each, never fixed.

A CRITICAL WARNING or an ERROR is never waived. Lines without a message ID count under the ID `no-id`. Vivado prints some kinds that
can be a wrong circuit as INFO (undriven net 8-3848, undriven pin 8-3295, use before declaration 8-6901, index out of range 8-324):
for our own RTL the census counts them whatever their severity.

## The waivers: u250-k8b29m90-32dbc94 (read 2026-12-25)

The backstop for every reading here: this image decodes 165 of 165 clips bit-exact on the card. It is no proof that a warning is
harmless, only that nothing these clips use is broken. 40 kinds were still cut off at 100 in this build (see "Stages"), so the
lists of the decoder's 8-6014, 8-3936 and 8-3917 are not complete: sys_host_0's own summary counts 1063 warnings, its log prints 396.
The rest is read on the first build without the cut-off; the waivers are by signal, so what is new there shows as open.

### Decoder: the kinds that can hide a fault

- **Synth 8-7032**, byte-write pattern on a 34-bit memory (32; 38 bits in this image, before 10-bit samples only): `itx2d` `g_bank[b].mem`, two parts with a write enable each. This
  kind was a wrong circuit once (WF-83), and the repaired memory draws the same line. So the waiver rests on the netlist, not on the
  message: `tools/ram_we_check.py <build dir>` reads the write enable of every bit (32 banks, 0 wrong on this image; it fails on a
  netlist with one enable changed). The gate and the block gate stop at this warning on any other memory (`--log`), and on wrong
  enables of this one.
- **Synth 8-6014**, unused register removed: profiling counters only test benches read (`perf_st`, `perf_sym`), variables local to a
  clocked block, fields of a stored record that this reader does not use. `msac` `resp_valid` is removed because `s1_v` is the same
  register: all four engines in the netlist drive the port from `s1_v_reg`.
- **Synth 8-3936**, register trimmed: each signal's uses were read against the bits kept; the reason is on its waiver line. Two needed more:
  - `rec_fifo` `sc_t` 32 -> 31 bits looks like a lost queue slot. The count it feeds (`nb_found`) was extracted from the netlist and
    compared with the RTL's rule on 262,144 random vectors, every slot forced in turn: 0 differences.
  - `recon_top` `base_x` / `base_y` 15 -> 6 bits while `have_l` / `have_a` compare the whole value. In the netlist both flags are
    built from the block record directly, with all 15 bits of `t.x` / `t.y`. Compared with the RTL's rule on 262,144 vectors (four
    seeds, single-bit differences in every position included): 0 differences. With a 6-bit compare about 18 % would differ.
- **Synth 8-3332**: bits 17 to 47 of the lower DSP block of a wide product (`ref_fetch`, `warp_setup`), which go to the upper block
  through the cascade; and one register synthesis made itself for `mi_store`'s cascaded block RAM.
- **Synth 8-3917**, port driven by a constant: the AXI constants `ref_fetch` assigns, a rounding of 3 or 5, a reference number up to 7.
  The remaining ones carry names synthesis invents where it splits a module (`P[3]`, `O1101[2]`, `p_0_out[6]`), different in every
  build. Two older images (k8b2990-4aa4490, k8b2890-6009c0a) name some of them: `mv_stack` `cand_w[0]` and `[7]` (twice a 5-bit length),
  `blk_ctx` `u_h4[5]` (a transform side is at most 16 units) and `a_msk2[6]` (the sum inside the neighbour mask; no mask register
  in the netlist has a constant input). For `cdef_stream` and `recon_top`: **not identified, rests on the bit-exact card
  runs**. What is known: the `cdef_stream` ones are 4-bit values, all but one wholly constant and a multiple of 4, the `recon_top` ones low bits that are 0
  and one constant 16; no RTL name leads there. The waiver takes only such invented names, so a port of the RTL that turns
  constant stays open.
- **Synth 8-13161 / 8-5730**, memory without a load: the second copy of `lf_info` in the two chroma `mi_store`s. Only luma's second read
  port is connected in `dec_top`. The luma store has its copy: 128 UltraRAMs against 64 in each chroma store.
- **REQP-1860 / 1861**, `OREG_CE` not tied high with `USE_EXT_CE = FALSE`: `frame_mem_uram` and `mf_band`. By AMD's simulation model
  the pin is ignored in this mode and the output register loads after a read access only. Reads happen at the mid-cycle edge, so
  the register changes there and nowhere else, which is what the multicycle exception assumes. The comments in
  `frame_mem_uram` still describe the pin as the mechanism. `mf_band` was rebuilt without the pin on 2026-12-26 (K60-253),
  `frame_mem_uram` is gone since 2026-12-28 (K60-265).

### Decoder: advice

DPIP-2, DPOP-3 and DPOP-4 (DSP registers), 8-6057 and 8-6013 (UltraRAM registers) and the RAM pipeline lines say a path could be
faster; the timing report judges that. 8-4767: two small memories in flip-flops (64 x 4 bits, 80 samples); the waivers name them,
so a new one stops the census. 8-6841: `mv_mem` is deeper than 4,096 words, one enable a RAM. CLKC-30 / 56: the decoder's MMCM is fed
by the DDR4 controller's clock buffer; nothing is timed between its input and its output, and every crossing to another clock is asynchronous.
RTGT-1: about 6 LUTs.

### Shell

- **8-7071 / 8-7023**, open ports of the block design's instances: all 30 are outputs nothing here uses, waived by port name. The
  8-7023 waivers contain the counts, so one more open port shows twice.
- **IP_Flow, BD, filemgmt, Vivado 12-7122, Vivado 12-25895, Power 33-332**: packaging and tool settings; reasons in the file.
- **Vivado 12-1815, 12-1023**: caused by our own scripts (the I/O standard of transceiver pins; an empty answer to "which nets are
  unrouted"). Fixed 2026-12-25 in `reports.tcl` and `skewfix.tcl`, gone with the next image, so not waived.
- **TIMING-9** says only that some crossing has no double register. `report_cdc` on this image's routed design (read 2026-12-25)
  lists 3,347 rows; 410 have a synchroniser (CDC-3, CDC-9), no row starts or ends in the decoder (`sys_i/host`). The others:
  - CDC-15, 2,935 rows: the data side of FIFOs between two clocks (`sc_mem` 2,483, `rf_ddr_bridge` 128, JTAG 32, debug hub 4), read only
    after the pointer has crossed through its synchroniser; and 288 in the PCIe transceiver's clock measurement.
  - CDC-11, 1 row, "Critical": the PCIe reset goes to several synchronisers in the decoder's clock, one in the reset block `rst_dec` and
    one in each SmartConnect. They can let go a few clocks apart. That does no harm: the decoder does nothing before the host
    writes its registers, long after both.
  - CDC-6, 1 row: status bits in the JTAG master.
- **Timing 38-436**: `report_bus_skew` on the same design: 62 constraints, all met, the smallest slack 2.605 ns.

Since 2026-12-25 every build writes both reports (`impl_cdc.rpt`, `impl_bus_skew.rpt`) and the census reads them: a crossing without a waiver is
open, a bus skew miss is an error that cannot be waived. The TIMING-9 waiver rests on that.

### Vendor

One reading a kind. Most lines say that an option of the IP is off: registers, bits, ports and memories it does not need. The others are the IP's
own constraint and waiver files naming objects that are gone or many, and advice on I/O and reset cells inside the IP. Kinds that name
a fixed object are waived for that object only.

## First census: u200-fc3rf16te2e100p-c86eb7f (2026-11-16, lower bounds, no waivers)

decoder 3462 printed, shell 27, vendor 1148. The file is `census-u200-fc3rf16te2e100p-c86eb7f.md`.

### Decoder kinds and what happens to each

| kind | printed | reading | treatment |
|---|---:|---|---|
| Synth 8-324 index out of range | 14 | `lf_top.sv` picked filter taps through `w8[int'(k) + 3]`, out of range for unmodified positions | FIXED 81fdcd4 (constant indices; 7 suites pass). A cast index is what Vivado built differently in `lr_stream` on 2026-11-15 |
| REQP-1860 / REQP-1861 | 384 + 384 | `frame_mem_uram` sets `USE_EXT_CE_A/B = "FALSE"` and still drives `OREG_CE` with the phase: in that mode the pin is ignored and the output register follows the read access. Function is the same while reads happen only at the mid-cycle edge, and the netlist replays pass, but the comment describes a mechanism that is not the one in use | OPEN: either `USE_EXT_CE = "TRUE"` (what the comment and the simulation model say) or tie the pins high and correct the comment; needs a netlist replay and an image |
| DPIP-2, DPOP-3, DPOP-4 | 1126, 524, 602 | DSP blocks without input / output / multiplier registers: performance advice | to read per block: where the path is timing-critical, register; elsewhere waive by block |
| DPREG-7 | 1 | `u_rc/p_1_out`: dynamic OPMODE may form an unregistered feedback path | OPEN: to read |
| Synth 8-6014, 8-3332, 8-3936, 8-3917 | cut off at 100 each | registers and bits removed or tied because nothing reads them | each one is either dead RTL (delete) or a configuration-dependent leftover; follows the simulator's UNUSEDSIGNAL work |
| Synth 8-4767 RAM built from registers | 4 | `mi_store.sv:163/164`, `fb_fetch.sv:82` (two): the known four, small. `rec_fifo`'s two (`kind_q`, `taken_q`: 32 entries, read at every entry by the scan) carry `ram_style = "registers"` since 2026-11-22 and no longer report | to waive with sizes, or give them `ram_style`; a NEW line of this kind stays a stop (2026-11-14; it stopped the first version of the early block take, whose row compare put a 32 x 13 queue in flip-flops) |
| Synth 8-6841 byte-wide write enable not used | 24, then 50 | READ 2026-11-24 on u200-k4rg16-d2a8ac9: 48 lines are the row store's memories (`fc_rstore`, `g_p[..].g_l[..].g_c[..].mem_reg`; 24 before its memories were split in two for the second write stream, 2026-11-24) and 2 are `mv_mem_reg`. Vivado's reason, the same for all 50: the memory is deeper than 4,096 words (address width 13 or 15), so it does not use the primitive's byte-wide write enable and builds one enable per RAM instead. The function is the same | WAIVED as benign. Open as an area question only: block RAM is the tightest resource (83 %), and `ram_decomp = power` on the row store may or may not need fewer RAMs: to try in a stand-alone synthesis before the second reconstruction stage |
| Place 46-14 design is highly congested | 1 | first seen on u200-k4fw80-a771d91, also on k4rg16 and k4rg32. `report_design_analysis -congestion` on k4rg16's routed checkpoint (2026-11-24): placer level 5 to 6, router initial level 5 to 7, all in the middle section of the card (rows 404 to 560): the memory interconnect (`sc_mem`, 20 to 34 % of the windows), the DDR4 controller's interface and the tile engines (`u_ts`, 68 % of the level-7 window), in windows whose block RAM and UltraRAM sites are 96 to 100 % used. The images with it met timing at 0.000 to 0.001 ns; ring 32 (+20,000 LUTs) missed | OPEN, not waived: it is the reason new logic (a second reconstruction stage, a wider write channel through `sc_mem`) needs a placement plan first. The build prints the warning; a level above 7 in the router's table is a stop |
| Synth 8-6057, 8-6013 UltraRAM without pipeline registers | 12 + 1 | performance advice on `mi_store` and `u_mvm` | to read against timing |
| Synth 8-11357 | 1 | `line_reg` with 15360 registers (the same `fb_fetch` RAM as 8-4767) | with 8-4767 |
| CLKC-30, CLKC-56 | 1 + 1 | the MMCM takes its input from a global buffer of the DDR4 controller | to read |

### Shell kinds

| kind | printed | reading | treatment |
|---|---:|---|---|
| TIMING-29 inconsistent multicycle pair | 1 | the clk -> clk2x hold exception lacked `-end` | FIXED 09af9e6; the exceptions are gone with the second clock (K60-284) |
| Vivado 12-1008, Project 1-498 | 2 + 1 | `sys.xdc` was read at synthesis, before the MMCM clocks exist | FIXED e062b8f (implementation only); to confirm on the next census |
| Runs 36-537 | 1 | hook script outside the project | FIXED e062b8f; to confirm |
| TIMING-9 unknown CDC logic | 1 | an asynchronous crossing behind a false path, without a recognised synchroniser | OPEN: to read, this is the kind that hides bugs |
| IP_Flow 19-5661 / 19-11770, BD 41-3281 / 41-2671, filemgmt 56-443 | 4, 4, 2, 2, 4 | block-design bookkeeping on our module references | to read: most can be fixed by declaring the interface parameters |
| Timing 38-436 | 1 | asks for `report_bus_skew` | add the report to the build and read it |
| Power 33-332, Vivado 12-7122, Vivado 12-1815 | 1, 1, 2 | power estimate note, no incremental reference, IOSTANDARD on GT pins | to read |

### Vendor kinds

1148 lines in 17 kinds (unconnected ports, trimmed registers, waiver bookkeeping of the IP's own constraint files,
PCIe core timing notes). To be read once each and waived by kind and owner.

## Simulator (Verilator 5.053, `--lint-only -Wall`, top `dec_host`, CHAIN=1; 2026-11-16)

With the three switched-off kinds enabled: 312 UNUSEDSIGNAL, 196 UNUSEDPARAM, 8 PINCONNECTEMPTY, nothing else.

- UNUSEDSIGNAL: 116 signals never used and 17 neither driven nor used (dead RTL: delete, each one read first; an
  error flag nobody reads is a finding, not noise), 142 with unused bits and 37 function variables (per site: narrow
  the signal, or a `lint_off` on that line with the reason). Most in `dec_top` (67), `recon_top` (51), `dec_host` (19).
- UNUSEDPARAM: 185 of 196 in the generated table package `cdf_map_pkg` (one file-level waiver); the other 11 read one by one.
- PINCONNECTEMPTY: 8 deliberately open output pins; written as explicit open connections with a comment, per site.
- A signal used in one build configuration and not in another (CHAIN 0 / 1, INTER, core stubs) is waived at its
  declaration with the configuration named. The lint runs for every configuration the nightly builds.

## Order of work

1. Complete census (message limit lifted) from the next image build.
2. The open findings that could be functional: REQP-1860/1861, TIMING-9, DPREG-7.
3. Simulator: dead signals out, per-site waivers, the three `-Wno` flags removed from `tb/runner.py`.
4. Synthesis leftovers that remain after 3.
5. Waiver file complete; `warn_census.py --gate` in `fpga/u200/build.sh`; lint of every configuration in the nightly.
6. The out-of-context gate synthesis, the Tiny Tapeout flow, the tooling.

## Log

### 2026-11-16, afternoon

- **Simulator lint per configuration** (`tools/lint_all.sh`): a default-parameter lint called error flags unused that
  the image configuration reads (`fsl_err`, `pj_err`), so the lint runs in four configurations. Before the cleanup:
  image CHAIN=1 294 UNUSEDSIGNAL, image CHAIN=0 244, intra-only small 301, defaults CHAIN=1 312; 75 signals unused in
  all four.
- **66 of those 75 removed** (f38b037): 24 submodule outputs became explicitly open pins. The other 9 are module input
  ports or are read by a testbench or the ILA probe list. After: 229 / 179 / 236 / 247. Full nightly on that commit:
  63 pass, 0 fail.
- **PINCONNECTEMPTY** flags `.port()`, which is the idiom that states an output is left open on purpose. It will be
  waived as a kind (switched off in `tb/runner.py` with this paragraph as the reason), not per site.
- **Second census, u200-fc6clte2s90p-e062b8f**: decoder 3455, shell 24, vendor 785. Gone as intended: Vivado 12-1008,
  Project 1-498, Runs 36-537, TIMING-29. `impl_1` printed everything (no cut-off); the synthesis runs of this build
  started before the init file existed and are still cut off (41 kinds). New in the shell list, both worth reading:
  Place 46-14 (the placer calls the design highly congested) and Route 35-468 (17 pins that are both setup- and
  hold-critical).
- **TIMING-9 read** (`report_cdc` on the routed design): one Critical, CDC-11, the XDMA's `user_reset_reg` fanning out
  to more than one synchroniser, one of them the decoder reset block's first stage (`rst_dec ... syncstages_ff_reg[0]`),
  behind a false path. It is the PCIe core's reset entering our reset block; 23 Warning rows not yet read.
- **Open finding, `dec_host.sv` auto-flush**: `if (row_final && !fq_full) fq_w <= fq_w + 1` drops a released row
  without a trace when eight flushes are outstanding. Whether that can occur is not known. Either show it cannot, or
  give it a sticky error bit in STATUS like the chain's FIFO overflow flags.
- **Open finding, `blk_syntax`**: the removed `a_ok` / `l_ok` (neighbour available AND written) were never read; the
  context logic uses availability alone. Probably equivalent inside a tile; to confirm against the MV store.

### 2026-11-18

- **Three lint configurations, not four** (`tools/lint_all.sh`): the `CHAIN` parameter and the frame-wide filter stages
  are gone, so there is one image configuration (`dec_host-image`), the intra-only small one and the defaults. Counts
  of the new `dec_top` / `dec_host` against the last four-configuration run are in `docs/warnings/lint/`; two notes
  are new and waived as benign: `dec_host` `start[5:2]` (the START bits of the removed stages: written by older host
  software, read by nothing) and unused fields of `dec_top`'s `cd_rd_info` (the chain takes only the skip flag from the
  second mode-info read).
- **2026-12-28, the reference caches (K60-281):** a third configuration, the image with `REF_CACHE=16`: the caches are off in the other two, and three
  signals only they use stood in the "unused in every configuration" list. It adds three warnings, benign: `d_rf_rready` and `d_rf2_rready` (the
  fetchers take every beat, the cache has no such input) and `ref_cache` `s_araddr[5:0]` (every read is of whole 64-byte lines).
- **2026-11-20, the intra-only build removed (`INTER`):** the lint runs in two configurations, the image and the
  defaults. The third (intra-only, small) had hidden six signals of modules it did not build from the "unused in
  every configuration" list. Four were registers written and never read and are removed with their feeders (`mc_filt`
  `p_xf0`, `v_two` / `q_two`, `v1_k` / `v0_k`; `ref_fetch` `q_y0`). Two stay in `dead-in-all.txt`, waived as benign:
  `frame_mem_uram` `rq_sel` (the select between UltraRAM columns: constant in both linted geometries, live in any
  memory more than one column deep; the module is gone since K60-265) and `ref_fetch` `m_axi_rlast` (an AXI read-channel input kept for the interface;
  the module counts its beats). `recon_top` lost the block FSM's `B_IBC_*` states, the intra-only build's own
  intra-block-copy path, unreachable once inter is always built.
- **2026-11-18: no signal unused in every configuration** (`docs/warnings/lint/dead-in-all.txt` is empty). With the
  chain in every build, eleven dead signals of its modules and their neighbours showed in all three lints: a register
  written and never read in `blk_ctx` (`t_aw`) and in `cdef_stream` (`filt`), an input of `recon_top` nothing used
  (`ev_blk`), and eight submodule outputs that are now explicitly open pins (`dec_top` `tx_inflight`, `fc_plane`
  `n_seg_up_b` / `su_last`, `fc_top` `p_busy`, `lr_stream` `h_v` / `ab_v1`, `tile_syntax` `resp_rng` / `c_busy`).

### 2026-12-26

`tile_syntax` alone for the U200 (`synth/vivado/run.sh`, TPE=2), before and after the motion stores of K60-252: a3b6b67 prints
2,108 warnings, 522b3b0 2,101, none critical. Read and waived as benign in `waivers.txt`:

- **Synth 8-6014, `perf_st_reg[..]` in `blk_syntax`** (256 lines on both sides): a counter of clocks per state, which only the testbench
  reads. Entry 12 looked new in the first comparison. It was not: Vivado stopped after 100 messages of the kind, and the old build
  had reached the limit just before it. `synth/vivado/synth.tcl` now lifts the limit, as the image build does.
- **Synth 8-3917, constant-0 ports of `blk_syntax__GCB<n>`** (4 lines before, 3 after): Vivado cuts `blk_syntax` into pieces and some
  wires between them are constant. Piece and port names change from build to build. The same kind is there before and after. Which
  signals `P[2:0]` and `O<n>` stand for was not traced.
- **Synth 8-7129, ports of `mv_mem`** (new with K60-252): `sb_r[3:0]` and `sb_c[3:0]`, because a superblock starts at a multiple of 16
  units, and bit 15 of the four vector components, because a legal vector is below 1 << 14 and the stores keep 15 bits. Simulation
  still uses the position bits, in the module's `$error`.

Gone with K60-252: the under-pipelined UltraRAM of `u_mvm` (Synth 8-6013), the `is_intrabc` registers nobody read, and the unused upper
bits of `mv_mem`'s read address. **Still cut off:** Synth 8-7129 stops at 100 in part of the run although the limit is lifted, so the
comparison of that one kind is not complete. The other kinds are.

#### Batch 31's image

`u250-b31-537943f` is the first image in which Vivado printed every warning (no message limit). On our code 4,256 of 8,846 had no waiver,
in AMD's 875 of 52,995. They were grouped by kind, module and signal, every group was read in the RTL of 537943f, and the
doubtful ones were followed in the synthesised netlist. **No mistake was found.** The waivers are in the last block of `waivers.txt`, by
module and signal, for the bits this image printed; another field, bit range or module stays open.

- **Synth 8-7129, ports without a load (3,531):** 15 modules. Most are `hdr`, `ihdr` and `ev_blk`, passed whole to modules that read a few
  fields. The waivers list the unread fields, so a field that is read and loses its load stays open. The rest are position bits
  above a ring's size or above a 4096-wide picture, ports that only luma uses, and sign copies.
- **Synth 8-6014, registers removed (436):** variables local to a clocked block, record fields that this reader does not need, the level
  engine of `itx2d` (`ITX_UNROLL = 1` never enters it), and duplicates that synthesis merged.
- **Synth 8-3936, registers trimmed (265):** upper bits nobody reads. Three groups did not fit that, because the RTL reads all lanes:
  `ob_a_pix` / `ob_a2_pix` (`recon_top`), `pix1` (`lr_sgr_f`) and `vwin[j][0]` (`mc_filt`). In the netlist the missing lanes are the
  input registers of the DSPs that multiply them, each with its own data (`mc_filt` followed in the luma lane; the chroma lane has the
  same number of cells). `lf_filt` `pix_s` is trimmed in the chroma instances only.
- **Synth 8-3917 (16):** constant bits of the indices that place 64 or 128 bits in `dec_host`'s assembly register. That `O1145[0]` is the low
  bit of a shift by 10 is assumed from the RTL, not traced.
- **Synth 8-6057 (8):** UltraRAM without pipeline registers. The routed image meets all constraints (WNS +0.029 ns).
- **Vendor:** 871 undriven nets inside `sys_xdma_0_core_top` (none reaches a pin we connect), three placement notes on the PCIe core's own
  clocks, one on a reset synchroniser inside the SmartConnect.

**Tied to 12-bit support, which is gone (K60-247).** Two waivers were removed because their cause is: `recon_top` `ob_a3_e` (declared as wide as
its sum now) and `itx_row` `in_vec` (its element is 18 bits of 20 now, so other bits would be named). `ipred` `dc_q3` / `dc_q5` are 25 bits, not 32.
The widths in the patterns for `ob_a_pix`, `sh` and `wq_reg` are recomputed for 10-bit samples. The first image of this RTL is batch 33's, below.

**Removed as unused in every configuration:** `itx2d` `count`, `recon_top` `pcj` and `lb_rf_pf`, `frame_mem_uram_pc` `m_h_ok`, `frame_mem_uram_w` `b_h_ok`.

**The lint's "image" is now the image we build.** `tools/lint_all.sh` had linted it with TE=2 and FBX=11 and without HW8, TPE, PK10, RCH2 and
ITX_UNROLL. It reads the parameters from the standing image's record in `bin/chip_synth.sh` (through `tools/chip_params.py`); they are those
of the `decoder:` line of batch 31's image. `dec_host-image` has 305 unused signals with them (152 before), of the same kinds. Two
signals are unused in both configurations, `rq_sel` and `m_axi_rlast`, both read before (2026-11-20). The eight that left the list
belong to the second read channel (RCH2 = 1).

**Two older waivers removed:** Synth 8-13161 and 8-5730 on `g_mi[1..2].u_mi` were about a second copy of `lf_info`. `mi_store` has one copy
now, so the same message would mean that a memory in use was lost.

### 2026-12-27

#### Batch 34's image

`u250-b34-7ef2451`: 213 warnings had no waiver, all in the decoder, in code this batch changed. Each group was read in the RTL of 7ef2451.
**No mistake was found**, 0 are open now; the waivers are the last block of `waivers.txt`.

- **`rec_fifo` `p_0_out_reg[16:0]` (68, four queues):** the output register of the record after the head (`n2_tx`). Its low 17 bits are `nnz`, `lossless`,
  `skip` and `txtype`; `recon_top` takes only `plane`, `x`, `y` and `txsz` from it (`c_tx`), the rest comes from the head's record.
- **`recon_top` port `n[1:0]` constant 0:** the argument of `itx_lv`, a transform's width or height. `mm_merge` has an argument of the same name; it is
  `wr_n`, 1 for a 4x4 block, and could not be constant.
- **`ipred` `p_4_out` .. `p_6_out`, 18 -> 17 bits:** products of filter-intra, a 10-bit sample times a 6-bit tap with sign.
- **`warp_strip` (112 matrix bits, `sw[6]`, `sh[6]`):** the module uses the matrix without its translation; sizes are 1 to 8.
- **`tile_fetch`:** four entries of `nxt` and one more table in flip-flops, as meant; `rresp[0]` tells EXOKAY from OKAY.
- **Variables local to a clocked block** (`warp_strip`, `mc_filt` `h_hand`, `recon_top` `ss_n`), a tag field (`lr_stream` `row`), ports only the
  simulation or the luma build reads (`cdf_gather` `rst`, `lr_sgr_f` `half`), a line number's top bit that the 8-bit buffer address
  does not depend on (`lr_stream` `in_y[8]`), and the loop filter's UltraRAM without pipeline registers, as in batch 32.

#### Batch 33's image

`u250-b33-30984c4` is the first image for 10-bit samples (K60-247) and without the unfiltered frame memory. 626 warnings had no waiver
(623 decoder, 1 shell, 2 vendor); 31 waivers matched nothing. Each group was read in the RTL of 30984c4, the doubtful trims also in the
synthesised netlist. **No mistake was found**, 0 are open now. The waivers are in the last block of `waivers.txt`, or changed in place where only a width moved.

- **Synth 8-7032 (32)**, `itx2d` `g_bank`, 34 bits now: `tools/ram_we_check.py` (the version that knows 34 bits) reads `32 banks, 0 wrong` on the
  synthesised netlist and on one written from the routed checkpoint.
- **Same signal, 10-bit widths:** `itx2d` `whi` / `wr_hi_r` (18 -> 16; the netlist has bits 15:0 of all 32), `ipred` `dc_q3` / `dc_q5`,
  `lf_filt` `pix_s`, `lr_stream` `wl[5]`, `lr_wiener_h` `px`. The last three trims are chroma's: the luma instances have all 140 bits.
- **`ipred` edge banks:** `bwaL_r[3]` has 6 of its 7 bits (an INFO, Synth 8-3333, no warning). That is right: word 64 of bank 3 is entry 259, left index 257.
  The port writes the left side up to index 255, and the upsampler writes even entries only.
- **`lr_wiener_h` / `lr_wiener_v` `pa`** -> 18 bits: luma needs 19 and 24. In the netlist luma has them, the upper bits on the A input of the DSP, the lower 18 on
  B. The messages are chroma's: `lr_wiener_h` has 17 bits there, `lr_wiener_v` has its upper bits in the A input register. **The message does not
  name the instance**, so these two waivers, `pix_s` and `wl[5]` cannot tell luma from chroma: count the bits in the netlist again when one of these files changes.
- **`sb_marker` `sb_r` / `blk_c`, `pic_flush` `rd_x`:** position bits nobody reads. The reason is on each line.
- **Gone from the RTL with K60-279 (batch 34), their waivers with them:** `dec_top` `row_cnt`, `tile_row_prev`, `tile_row_valid` (only in a build without a frame
  window now), the unread fields of `recon_top` `lt`, `sb_marker` `hdr`, `mi_store` `lrr_rec`'s constants, the upper half of `itx2d` `ld_vec_f`, the widths of
  `ipred` `rp_eA` / `rp_eL` and set 1's addresses, `recon_top` `dc_q_r` / `ac_q_r`.
- **`recon_top` `P[0..2]` and `O845[0..2]`:** the two products of `warp_strip` that are shifted left by three, `xc = (nc * m2) <<< 3` and `yr = (nr * m5) <<< 3`: three low
  bits 0. They are the only such products in `recon_top`, and Vivado prints the lines among `warp_setup`'s and `warp_strip`'s DSPs. By elimination, not traced in a netlist.
- **Route 35-328:** an estimate during routing (WNS -0.001). The routed report says met: WNS 0.016, WHS 0.003, WPWS 0.000.

**Removed or narrowed, cause gone:** `fb_fetch` (3), `mc_filt` `h3_r0`, `recon_top` `e_rx` / `e_ry`, `rf_wait` and `pci` / `p2ci` (all 7 bits are compared now), a second
`rf[3]` line; the REQP lines on `mf_band` (it has no `OREG_CE` any more), `w_x[11:10]`, old lists of names. The Synth 8-3917 line for names Vivado invents is
limited to `blk_syntax` and `recon_top`, the two modules that print them now; for `recon_top` see `P[0..2]` above.

**16 waivers match nothing and stay**, because what they describe is still in the RTL. Nine are ports of `mi_store`: Vivado prints 247 of them as INFO in this image,
as in batch 32's, and printed them as WARNING too in batch 31's. The others name constants between pieces that Vivado cuts differently in each build.

## The register copies (K60-277, 2026-12-28)

Lint of the image and of the defaults against batch 34's records, and of the merge against batch 35's: four signals and two empty pins more, all read, no fault. The logs in `lint/` are written again when the batch is merged.

- `dec_top` `reg_bus`: read only with `REG_COPIES=1`, the chip, which `tools/lint_all.sh` does not lint. So it is in `dead-in-all.txt`.
- `dec_top`'s taps leave `start` and `rst` open: the starts still come over wires, and `GO=0` keeps the flip-flops from being built.
- `dec_host` `reg_q[47]` is the bus's `rstn`: the registers there take `aresetn` itself.
- `reg_gm` `x[0]`: the lowest bit of `gm_params` is always 0 (AV1 specification 5.9.25).
- `tile_engines` `hdr`: it reads `sb128` alone, the engines have a header each (`hdr_c`).

With `REG_COPIES=1` (by hand) 20 more: the ports of `dec_top` that `dec_host` ties, and the fields a copy leaves out. `reg_read_prove` checks the same on the elaborated design.

## Batch 41's image (u250-b41-eb8df9c1, 2027-01-01)

226 warnings were open, all in the decoder. Read against the source; seven lines were added to `waivers.txt` and one was replaced.

| what | how many | why it is no fault |
|---|---:|---|
| memories of `fc_rstore` and one more `sram_1r1w` without byte enables (8-6841) | 194 | four lanes of 10 bits; a Xilinx byte has 8 or 9. Each lane becomes a RAM of its own with its own write enable |
| `lr_stream`, port `pic_rows` | 13 | no reader since block copies' frames are written out without the filters' shift (step E). The port can go: K60-328 |
| `ibc_here`, low bits of `src_x` and `mi_col` | 10 | only the superblock column counts |
| `rf_r_lo1_out`, bits 2 to 6 | 5 | `rf_r_lo` is 0 or 3 |
| `ssx_q`, `ssy_q` removed | 2 | chroma is always subsampled (`SUB` = 1) |
| `ge`, 4 bits to 3 | 1 | see below |
| `ipred__GB0` port `O644[8]` | 1 | not traced, like `O701[8]` below; `ipred`'s chip text is the same as in batch 40 |

**The write enables** were looked at, not assumed: `sram_1r1w` alone, 40 bits in 4 lanes, 256 and 1,024 words. Four RAMB18 each, lane n's data and `we[n]` on the n-th. The message comes there too.

**`ge`** has four bits and the source uses all four, so the message had no explanation. `ibc_here` alone (`FRAME_WIN` = 5, `HOLD` = 16) gives the same message. Its netlist from Vivado was compared with the RTL for
every input and every start, from the fourth clock on (the module looks two clocks back): equal, with three solvers (Yosys' own, Bitwuzla, Yices). With one bit of one LUT changed all three find the difference.

## Batch 40's image (u250-b40-55fb240b, 2026-12-31)

146 warnings were open, all in the decoder: 145 in `mc_filt`, whose horizontal pass for scaled runs is new (K60-300), one in `ipred`. Read against the source; nine lines were added to `waivers.txt`.

| what | how many | why it is no fault |
|---|---:|---|
| registers removed: `g_int`, `g_ph`, `g_lw`, `hg`, `ppos` | 131 | the table of positions and its counters, written and read with `HW8` = 0 only |
| `h0_q` removed | 1 | with `HW8` = 2 it is set and cleared together with `h0_v`: one register |
| `h1_o[0]` removed | 1 | lane 0 begins at sample 0 always |
| `h0_k` .. `h4_k`, 5 bits to 4 | 5 | bit 4 has no reader. `k` counts pairs of groups across: 0 .. 3 for the 32 columns a scaled run may have, 0 .. 7 for 64. Rows are in `h*_r`, 7 bits |
| `h0_g` without a driver (8-3848) | 1 | the group of a single-group read, `HW8` = 0 only. Its last reader stands under `h4_v && !h4_q`; with `HW8` = 2 every read sets both |
| `mc_filt__GBM1` port `P`, bits 0, 1, 5, 6, 7, 9 | 6 | strip buffer x 284 in the strip's address; 284 has bits 8, 4, 3 and 2 only. Batch 36's `O232` had the same six bits |
| `ipred__GB3` port `O701[8]` | 1 | see below |

`mc_filt` was also synthesised alone with both settings. With `HW8` = 2 the same messages come, all but the port `P`; in the netlist `h4_k` has bits 0 to 3, `h0_g` to `h4_g` no register. With `HW8` = 0 the two older
lines for `g_int` (7 bits to 5) and `g_lw` (RAM pipeline) still match, so they stay.

**Not traced:** the two border nets, which Vivado names itself. `P` goes by its pattern of bits. `O701[8]` fits the smooth weights (9 bits, at most 255) but nothing shows it is that net; `ipred.sv` is the one of
batch 39, whose image is bit-exact on the card without this message. Both waivers hold for these names only.

Four lines for code or nets that are gone were removed (`pdr_ls`, `h*_k` 5 bits to 3, `vwin` 64 bits to 16, `mc_filt__GBM0` `O232`).

## Batch 37's image (u250-b37-df569ef, 2026-12-29)

519 warnings were open in the decoder, none in the shell and AMD's IP. Each kind was read against the source; ten lines were added to `waivers.txt`, one of the old ones takes a new width.

| what | how many | why it is no fault |
|---|---:|---|
| `mc_filt`: product registers `vp`, `hp`, tap registers `qty[0]`, `vty[0]` trimmed or moved into DSP blocks | 386 | the multipliers take a tap only as wide as its place needs (K60-292); every tap is proven in its range from the tables (`tools/equiv_width.py`, `mc_filt_taps`) |
| `mi_store`: upper bits of rows and columns, `cd_slot` in the chroma stores | 108 | the store holds superblocks by place (K60-266): only the position inside one is used, and the CDEF index is luma's |
| `recon_top`: the block queue's shared field, 240 of 462 bits kept | 4 | the transform stage reads only the palettes from it, 3 x 8 colours of 10 bits |
| `lf_filt`: `bit_depth` bits 0, 2, 3 | 12 | 8 and 10 bits differ in bit 1 |
| `lf_info` in UltraRAM although small; `cdef_on` in the planes that do not read it | 9 | wanted on the card; no reader |

**Not identified:** how Vivado splits the products `vp` over its DSP registers, bit by bit. That rests on evidence: gate b37, 8 of 8 replays without a mismatch, and the bit-exact card runs.

## Batch 36's image (u250-b36-f325a4e, 2026-12-29)

Seven warnings were open, all Synth 8-3917 (a port driven by a constant). `blk_ctx` `t_w4[5]`: a transform's width in 4-sample units is at most 16, so
the top bit of the 6 is always 0; the waiver for `u_w4` now names `t_w4` too. `mc_filt__GBM0` `O232`, six bits: a net Vivado named at the border of its own
partition, **not identified**. It is waived on evidence and for this name only: gate b36, 8 of 8 replays without a mismatch, and 165 of 165 streams bit-exact on the card.
