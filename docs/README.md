# The documents, and which of them are current

Checked 2026-12-25 on commit 32dbc94. **Current**: describes the RTL as it is, or is kept up to date. **Record**: a
report of work that is in the RTL; the design holds, its figures are those of its date. **History**: overtaken; read it
only for the reasons. Records and history were sorted by their status lines, and by a check that the files, blocks and
parameters they name still exist. Their measurements were not repeated.

Start with [code-tour.md](code-tour.md), [datasheet.md](datasheet.md) and [4k60-budget.md](4k60-budget.md).

## Overview

| document | what it is | state |
|---|---|---|
| [code-tour.md](code-tour.md) | from a stream's bytes to the picture, one paragraph a block | current |
| [datasheet.md](datasheet.md) | what the decoder supports, needs and measures | current, draft |
| [4k60-budget.md](4k60-budget.md) | the clock 4K60 needs against the clock reached, and what sets it | current; parts of older date say so |
| [tool-coverage.md](tool-coverage.md) | which AV1 tools have been decoded in simulation and on the card, by which streams; the Argon check for each batch | current; batch 36 |
| [decoder-model.md](decoder-model.md) | what AV1's level 5.1 and its decoder model ask, and our clocks held against them | current; batch 36's counters |
| [checkpoints/](checkpoints/README.md) | figures of every milestone: `chip.csv` for the chip, the others for the card | `chip.csv` current; the card tables and the chart end 2026-12-03 |
| [FUTURE.md](FUTURE.md) | deferred work and why | partly history: the product features are open, the timing items are done, the silicon sizing is a guess from an old FPGA image |
| [history-2026-10.md](history-2026-10.md) | the README's progress log and status table of September and October | history |

## How blocks work

| document | what it is | state |
|---|---|---|
| [filter-chain.md](filter-chain.md) | the in-loop filters as one stream, stage by stage | current in its first section; the rest is the proposal and build log |
| [filter-chain-gates.md](filter-chain-gates.md) | where the filters' gates are, and what was taken out | record |
| [sgr-rate.md](sgr-rate.md) | self-guided restoration at rate: what it costs today, three engines, the one to build | design |
| [frame-state.md](frame-state.md) | how CDFs, motion vectors and segment maps stay on the card | record; its section 7 is the present state |
| [motion-field-band.md](motion-field-band.md) | the motion field as a band | record |
| [segment-map-band.md](segment-map-band.md) | the segment map as a band | record |
| [bitstream-reader.md](bitstream-reader.md) | the tile bytes' reader: what is built, an address window and a check for truncated tiles | design, not built |
| [packed-ref.md](packed-ref.md) | packed 10-bit pictures in DRAM | current |
| [block-record.md](block-record.md) | the fields of the block record | record |
| [eight-columns.md](eight-columns.md) | four engines for eight tile columns | record; sections 1 to 9 are the pricing before it was built |
| [engines-side-by-side.md](engines-side-by-side.md) | the deep store that lets an engine run ahead (`ev_store`) | record of the sizing; built since |
| [recon-two-paths.md](recon-two-paths.md) | prediction and residual side by side | record |
| [prediction-lookahead.md](prediction-lookahead.md) | several blocks in flight (`NBQ`) | record |
| [intrabc-window.md](intrabc-window.md) | intra block copy with only part of the picture on the chip | record of the design; built since |
| [itx-level-engine.md](itx-level-engine.md) | the small inverse transform (`itx_lvl.sv`) | record; the card and chip builds use `itx_unr.sv` |
| [itx-fast.md](itx-fast.md) | the way to the unrolled transform (`itx_unr.sv`) | record |
| [intra-throughput.md](intra-throughput.md) | faster intra prediction, edges and chroma from luma | record |
| [reference-prefetch.md](reference-prefetch.md) | the reference fetch, from one read at a time to many | record; its first sections describe the old fetch |
| [specification, section 8.2](https://aomediacodec.github.io/av1-spec/#parsing-process-for-symbol-decoder) | the arithmetic decoder, in the published AV1 specification | external |

## Where the clocks go

| document | what it is | state |
|---|---|---|
| [pace-counters.md](pace-counters.md) | the counters that say which side sets a frame's clocks | current |
| [tile-bytes.md](tile-bytes.md) | the decoder reads its tile bytes from DRAM itself: design, buffer size, what the push registers need to go | design, not built |
| [tile-engine-loop.md](tile-engine-loop.md) | the tile engine's idle clocks, two rounds | record, newest of the syntax notes |
| [block-syntax-clocks.md](block-syntax-clocks.md) | the block state machine's clocks | record; continued in tile-engine-loop.md |
| [mv-stack-clocks.md](mv-stack-clocks.md) | what a motion vector candidate list costs | record; continued in tile-engine-loop.md |
| [worst-frames.md](worst-frames.md) | the frames over 5.5 M clocks, their levers, and the engine lever being built | 2026-12-28, batch 34; gains modelled unless marked measured |
| [scaled-prediction.md](scaled-prediction.md) | prediction from a picture of another size, or with super-resolution: why it was slow, the change and what it gives | built 2026-12-30 (K60-300) |
| [entropy-floor.md](entropy-floor.md) | what bounds the syntax side | record of 2026-12-06; the bounds are still used, the clocks are old |
| [mc-floor.md](mc-floor.md) | what bounds inter prediction | record of 2026-12-05, one section newer |
| [batch8-ranking.md](batch8-ranking.md) | what limited two clips on 2026-12-04 | history; superseded by 4k60-budget.md |
| [key-frames.md](key-frames.md) | why first frames are slow in reconstruction, and what each remedy saves | priced 2026-12-26, nothing built |
| [recon-whatif.md](recon-whatif.md) | which reconstruction design saves most, modelled | history; the designs were built or dropped |

## The RTL as a chip

| document | what it is | state |
|---|---|---|
| [gate-census.md](gate-census.md) | where the 6 M gates go by function, and a ranked list of cuts (K60-292) | cuts 1, 2, 5, 6 built |
| [chip-figures.md](chip-figures.md) | the first synthesis (143 MHz, 21.9 million gates), and the method | figures are history; the method is current |
| [chip-dram.md](chip-dram.md) | 4K frames with the memory a 330 MHz chip has: which DRAM it needs, what waits, a cache what-if | record |
| [ref-cache.md](ref-cache.md) | the cache in front of the reference fetchers: figures, and the proof against stale data | current; `REF_CACHE = 0` is the default |
| [chip-clock.md](chip-clock.md) | the three longest paths, shortened | record |
| [chip-repeat.md](chip-repeat.md) | why unchanged RTL gives the same gates, how the order of each module's cells is chosen, what checks it (K60-309) | current |
| [chip-collisions.md](chip-collisions.md) | memories read and written at one address in one clock: which are, whether the decoder minds, how it stays so (K60-311) | 55fb240b |
| [chip-power.md](chip-power.md) | register clock power from real activity: missing enables, clock gates in the chip flow | five blocks at af587c9, gates at 32efb70 |
| [chip-idle.md](chip-idle.md) | when each block has nothing to do, what it burns then, and which gates on whole blocks are worth building | study at 97021eb; the first gate (`dec_top` between frames) is built, K60-289 |
| [chip-top.md](chip-top.md) | the top an integrator connects, `rtl/openav1_ip.sv`: reset, quiet outputs, AXI identifiers, address windows, test and isolation pins; what a driver must check in a header | built, simulated; not synthesised with the decoder |
| [chip-state-codes.md](chip-state-codes.md) | state registers that synthesis makes one-hot: which, their reset, the two that keep the RTL's codes, what stays an assumption | batches 36 and 37, flow since ac61852 |
| [chip-wires.md](chip-wires.md) | CDF rows and block records over fewer wires | current |
| [chip-memories.md](chip-memories.md) | arrays that were flip-flops, turned into memories | record |
| [chip-test.md](chip-test.md) | how each made chip is checked: scan, self-test of the memories, what it costs, what the block layouts need (K60-305) | trial on finished blocks; costs at 55fb240b |
| [chip-memories-notes.tsv](chip-memories-notes.tsv) | input of `tools/chip_memories.py` | data |
| [chip-layout.md](chip-layout.md) | single blocks placed | record of 9a5a3ff; the only layout figures there are |
| [chip-corners.md](chip-corners.md) | is 330 MHz plausible at the slow corner of 28, 22 and 16 nm: the design in FO4, published clocks, blocks sized for slow corners in five open libraries; Nangate45 at its corners, hold at the fast one | batch 40 (55fb240b); the layouts are older |
| [chip-layout-itx.md](chip-layout-itx.md) | blocks laid out to finished metal at 330 MHz: `itx2d`, `ipred`, `sr_stream`, `cdef_dir`, `msac`, `blk_syntax`, `mc_filt` (K60-297) | figures with extracted wires, what is assumed, what it asks of floorplan and RTL |

## Memory and the FPGA cards

| document | what it is | state |
|---|---|---|
| [u250-arrival.md](u250-arrival.md) | the Alveo U250: checks for a new card, and what it is | current; written before it came |
| [u200-bringup.md](u200-bringup.md) | the U200 before it arrived | history; superseded by `bin/README.md` and the scripts in `fpga/u200/` |
| [kv260-bringup.md](kv260-bringup.md) | the first board, Kria KV260 | history; its build flow is gone |
| [picture-memory.md](picture-memory.md) | design of the picture windows | history; the window idea is in use, its filter buffers are gone |
| [frame-memory.md](frame-memory.md) | the on-chip picture memory for the FPGA | `pic_ring.sv` at the top, the rest is history |
| [footprint.md](footprint.md) | FPGA resources a block, 2026-12-01 | history |

## Tests and results

| document | what it is | state |
|---|---|---|
| [mutation-survey.md](mutation-survey.md) | do the tests notice a wrong decoder? | record of 2026-12-22 |
| [fault-runs.md](fault-runs.md) | does a block's bench notice a wrong block? `tools/fault_run.py`, run before merging a changed block | the tool, and the results of 2026-12-27 |
| [warnings/](warnings/README.md) | the rule for tool warnings, and the waivers | current; not checked here |
| [vis-trace.md](vis-trace.md) | the trace format behind the decode films | current |
| [results/argon-rtl-2026-09-27.md](results/argon-rtl-2026-09-27.md) | first Argon streams through the RTL, intra only | history |
| [results/oracle-argon-2026-09-27.md](results/oracle-argon-2026-09-27.md) | dav1d against the Argon checksums | record; why dav1d is the judge |

## Removed

Six old notes were deleted on 2026-12-25. `git show 32dbc94:docs/<name>` prints one.

| document | what it was | read instead |
|---|---|---|
| `inter-syntax.md` | inter block syntax, first stage (October) | [code-tour.md](code-tour.md) |
| `throughput-budget.md` | the first budget (October) | [4k60-budget.md](4k60-budget.md) |
| `tx-census.md` | transform and intra block counts of the 4K clips | [itx-fast.md](itx-fast.md); `tools/tx_census.py` makes it |
| `itx-fast-tables.md` | raw tables for itx-fast.md | `tools/itx_breakdown.py` prints them |
| `near-critical.md` | near-critical paths of the U200 images | [4k60-budget.md](4k60-budget.md) for the chip's clock |
| `streamline-census.md` | what in the repository served the chip goal on 2026-12-07 | this page |
