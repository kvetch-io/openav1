# openav1 decoder: datasheet (draft)

_Draft of 2026-12-25 (K60-182). RTL commit 32dbc94._

Each figure has one of these labels:

- **measured**: counted on the FPGA card while it decoded, pictures compared with dav1d.
- **from measured clocks**: computed from clocks counted on the card. No chip has run at this clock.
- **synthesis**: gates and timing from synthesis in Nangate45, an open 45 nm library, **before layout**. No wires and
  no clock tree.
- **arithmetic**: follows from picture size and format.
- **plan**: not built.

There is no figure here for any process but Nangate45. An older commit was also synthesised in other open libraries
([chip-figures.md](chip-figures.md)); those runs do not describe this decoder any more.

## What it decodes

| | |
|---|---|
| target | 3840 x 2160 at 60 pictures a second, level 5.1, main tier (40 Mbit/s) |
| profile | Main (profile 0): 4:2:0 and monochrome |
| bit depth | 8 and 10 |
| picture size | up to 4096 x 4096 in this configuration (`FBX = FBY = 12`). **Level 5.1 allows 8192 x 4352**: wider pictures are not covered |
| superblocks | 64 and 128 |
| tiles | up to 8 columns with `TPE = 2`, up to 4 with `TPE = 1` |
| tools | intra: all modes, filter-intra, palette, chroma from luma, intra block copy. Inter: compound, overlapped, inter-intra, warped, scaled references. All transforms, quantiser matrices. Deblocking, CDEF, super-resolution, loop restoration |
| input | tile bytes in DRAM, at any byte address: software writes an address and a length a tile column. Headers already parsed by software |
| largest tile | below 64 MB |
| output | pictures in DRAM, 8-bit or packed 10-bit |

Not supported:

- 4:2:2 and 4:4:4. The decoder flags them.
- A tile of 64 MB or more, or past the 40-bit address. Not read, ERR bit 10. The same for a tile outside the address window, if one is set (4 KB pages, can be
  locked until reset). The window is for tile bytes alone: nothing checks the other addresses the host gives, those of the references, the
  picture, the sideband and the CDFs. A read of tile bytes that fails sets ERR bit 11, a tile that needs more bytes than it has ERR bit 12.
- 12 bits. Refused at the frame's start with ERR bit 2; nothing is written.
- Film grain. The output is the picture before grain.
- Metadata and `render_size`. Skipped or ignored by the host software.
- Layers outside operating point 0; large-scale tile mode; more than 8 tile columns.

**Slow case:** key frames made mostly of intra block copy. A synthetic 4K desktop with every frame intra would need about
819 MHz with 4 pictures of buffer (from measured clocks, [4k60-budget.md](4k60-budget.md)).

## Clock needed for 4K60

> **Correction, 2026-12-28: the needs in this table, and "reached / needed" in the next section, are too good.** They spread hidden
> frames evenly over the shown ones. Counted where the frames are, this version (32dbc94) needs **272 MHz** with 4 pictures of buffer
> within 40 Mbit/s and 330 MHz over all test streams, so reached / needed is 1.50 and 1.23. The version of 2026-12-28 (7ef2451)
> needs **242 MHz** and 263 MHz, and reaches 437 MHz: 1.81 and 1.66. Without a buffer it needs 726 MHz within 40 Mbit/s, with 2 pictures 363 MHz.
> Table and rule: [4k60-budget.md](4k60-budget.md).

From measured clocks. "Buffer" is how many pictures the decoder may run ahead of the display. The figure is the lowest
clock at which no picture is late.

| content | buffer 0 | buffer 4 | buffer 8 |
|---|---:|---:|---:|
| worst test stream within 40 Mbit/s (MINECRAFT, screen content, 39.8 Mbit/s) | 261 MHz | **177 MHz** | 166 MHz |
| worst of all test streams (FoodMarket2, 40.5 Mbit/s) | 579 MHz | **204 MHz** | 168 MHz |
| YouTube clip 4thTTlsnjFo, 10 bits | 386 MHz | 128 MHz | 126 MHz |
| YouTube clip taras-YGehldC-PA, 8 bits | 285 MHz | 136 MHz | 134 MHz |

- The rows are chosen by the need with 4 pictures of buffer. With none, other streams need more: 788 MHz for TimeLapse
  at 41.6 Mbit/s, 705 MHz for FoodMarket2 at 12.6 Mbit/s.
- The test set is 165 streams of 60 frames, encoded for this project with libaom and SVT-AV1 at 2160p. All are bit-exact.
  Each stream counts at its own frame rate; most are 60.
- 4 pictures is a working assumption, not a rule of the standard.
- The clocks include the card's DRAM delay at 90 MHz. A faster chip waits more clocks for the same DRAM.
- The time to send a picture out after its last tile is not counted.
- Level 5.1 also allows 4096 x 2176 at 60, 7 % more samples than 3840 x 2160. Not measured.

Sources: `~/ctc/all-u250-k8b29m90-32dbc94-merged/need.txt` on the build machine; `docs/checkpoints/chip.csv`, row 32dbc94.

## Clock reached and size

Synthesis, Nangate45, typical corner, before layout. Source: `docs/checkpoints/chip.csv`, row 32dbc94.

| | |
|---|---|
| clock | **407 MHz** (the inverse transform is the slowest) |
| reached / needed with 4 pictures of buffer | 2.30 within 40 Mbit/s, 2.00 over all test streams |
| logic | 7.734 million NAND2 equivalents |
| flip-flops | 386,601 |
| on-chip SRAM | 276.7 Mbit |
| ROM | 1.27 Mbit |

- **This synthesis has one tile column an engine (`TPE = 1`). The clocks above were counted with two.** The whole decoder
  has been synthesised both ways once, on a version one day older (from 17b163d): with `TPE = 2` it reached 391 MHz instead of 392,
  with 0.3 % more logic (7.885 against 7.862 million) and 1.6 Mbit more memory ([eight-columns.md](eight-columns.md)).
  A run of 32dbc94 with `TPE = 2` has not been made. `bin/chip_synth.sh decoder` uses `TPE = 2` since 2026-12-25, so later
  figures will be of the measured configuration.
- The area of the memories is in none of these figures.
- **After layout: not known.** Single blocks placed on an older commit took 0.95 to 1.09 times their period before layout
  ([chip-layout.md](chip-layout.md)). The two largest did not close, and the whole decoder has not been placed.
- Part of the picture memory runs at twice the clock. A chip version would remove that.

## On-chip memory: the plan

Today 276.7 Mbit (synthesis). The study is `docs/chip-memory-size.md`, which is not on the main branch yet. It counts
from 274.3 Mbit, the figure of a slightly older commit.

| after | Mbit | label |
|---|---:|---|
| trimming the filters' block store, a smaller picture ring, small stores | 171.7 | plan |
| and line buffers for the motion stores | 133.9 | plan |
| and no reconstruction picture ring | 91.5 | plan |
| and 10-bit samples instead of 12 (built, K60-247) | 69.5 | plan |
| and filters that follow by superblocks, not rows | about 29 | a guess; needs a redesign |

## DRAM traffic at 4K60

| | GB a second | label |
|---|---:|---|
| picture written, 8 bits | 0.75 | arithmetic, 3840 x 2160, one coded frame a shown picture |
| picture written, packed 10 bits | 0.94 | arithmetic, the same |
| reference reads, 4thTTlsnjFo (10 bits) | at least 3.39 | measured beats |
| reference reads, a-KVphGrfgQ (10 bits) | at least 3.15 | measured beats |
| reference reads, taras-YGehldC-PA (8 bits) | at least 2.26 | measured beats |
| reference reads, UEQSkaqrMZA (10 bits) | at least 1.99 | measured beats |
| reference reads, SwSsKM61Bi4 (8 bits) | at least 1.49 | measured beats |
| reference reads, G6aI1-vYHxM (8 bits) | at least 1.36 | measured beats |

- The reads are the counter `M_rf_beats`, 64 bytes a beat, summed over the clip, divided by the pictures shown, times 60.
  Source: `~/measure4k/recon_<clip>_u250-k8b29m90-32dbc94.csv` on the build machine.
- **They are lower bounds.** Luma and chroma read on two channels, and the counter counts a clock with a beat on both only once.
- The hungriest frame of 4thTTlsnjFo read at least 95 MB, which is 5.7 GB a second if every frame did.
- Tile bytes: 0.005 GB a second at 40 Mbit/s (arithmetic).
- Loading motion vectors, segment maps and CDFs adds about 0.08 GB a second on 4thTTlsnjFo (measured). Saving them was not counted.
- The test set's streams were not evaluated for traffic.

## On the FPGA card

Measured, Alveo U250 at 90 MHz, image u250-k8b29m90-32dbc94, 3840 x 2160. Speed without the comparison, two passes. The
pictures were compared in a separate pass, all identical to dav1d's.

| clip | bits | pictures | pictures a second |
|---|---:|---:|---|
| UEQSkaqrMZA | 10 | 240 | 49.8 / 49.8 |
| G6aI1-vYHxM | 8 | 240 | 49.6 / 49.6 |
| a-KVphGrfgQ | 10 | 240 | 49.5 / 49.6 |
| SwSsKM61Bi4 | 8 | 240 | 48.1 / 48.3 |
| 4thTTlsnjFo | 10 | 240 | 40.7 / 39.2 |
| taras-YGehldC-PA | 8 | 250 | 38.2 / 38.3 |

This includes the host software and PCIe. It is not real time for 60 fps video. Source:
`~/measure4k/clips4k_u250-k8b29m90-32dbc94.txt` on the build machine.

## Open

- A synthesis of the configuration that was measured (`TPE = 2`), at the same commit.
- Layout of the whole decoder; memory macros with a real area.
- Power: nothing is known.
- Another process: needs a library for it.
