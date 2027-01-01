# Checkpoints

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](../chip-corners.md)).

## The chip line (`chip.csv`, since 2026-12-07)

The goal is 4K60 on the delivered chip RTL, 45 nm first; the card is the test bench (Jonah, 2026-12-04). The
scoreboard is therefore two clocks and a size, one row a commit in `chip.csv`, written by one command:

```
python3 tools/chip_scoreboard.py --image u200-<tag>-<sha> --append docs/checkpoints/chip.csv
```

> **Recomputed, 2026-12-28 (K60-286).** The need, worst-frame, mean-frame and margin columns of all rows were written anew from
> the kept counters. Until then the needs came from a rule that spread hidden frames evenly over the shown ones, and were too low:
> batch 34's row read 120 and 119 MHz at k = 4 and a margin of 3.649, and reads 128, 146 and 2.998 now. The frames' clocks changed
> too: `T_tile_busy` less `P_late`, without the host's gap between frames (images before u250-b33 have no `P_late`, their late
> bytes are still in). Figures quoted elsewhere from the old rows stay as they were written.

It reads what main Claw's card run and one whole-decoder chip run left behind, and checks each before it uses it:

- **need**: the chip clock each of the two hard clips (`4thTTlsnjFo`, `taras-YGehldC-PA`) needs so that no picture is
  late with k = 0, 2, 4, 8 pictures of head start (`tools/head_start.py`, at 60 pictures a second), from the card's per-frame clock counters
  (`~/measure4k/recon_<clip>_<image>.csv`, the counter pass of `bin/clips4k.sh`). The clip's shown pictures and its
  bit-exactness come from `~/measure4k/clips4k_<image>.txt` (the checked pass must read `identical N other 0`, N of N
  output); the counters must have one row per coded frame. Worst and mean frame in M clocks beside it.
- **reach**: the clock the whole decoder reaches before layout in Nangate45 (`bin/chip_synth.sh decoder`, run
  `~/chip/decoder-nangate45-<sha>`; it must be the decoder target at the image's commit, not an `--async-macros`
  bound): the worst block of path group `clk` and the three after it (`tools/chip_ends.py`), and how many endpoints
  miss 400 MHz. `clk2x_worst_ns` is empty in rows after K60-284 (2026-12-28): the decoder has one clock. In older rows it is the worst path of the double-pumped frame memory's clock (timed at half the
  period, its own group): the worst ones start in `clk` (at 7654384 the worst listed in `sta_paths.txt` start at a
  `u_dec/u_rc` flip-flop clocked by clk) and carry a two-cycle exception on the FPGA, so 2.583 ns there means a `clk` period of 2.583 ns (387 MHz) for those crossings; a path inside `clk2x` needs twice the margin. The
  double clock went with K60-265 / K60-284.
  Rows up to 33712dc read `u_dec/u_rc` too slow (389 MHz there): its worst path started at the frame memory's read
  select, a clk2x register that loads at the clk-aligned edge only, and was given half a period. From WF-84
  to K60-284 (`synth/chip/fm_edge_flops.py`, gone with the clock) such paths had the whole one; no `reach_mhz` so far was set by them.
- **size**: NAND2-equivalents of logic, flip-flops, SRAM and ROM macro bits (`tools/chip_figures.py`'s total).
- **clock_gates**: `yes` where the chip run clocks its flip-flops through gates, which the flow does since batch 35 (K60-283,
  [chip-power.md](../chip-power.md)). A gate replaces a multiplexer a bit: the decoder of batch 34 has 6.500 M NAND2 equivalents without
  them, with batch 35's enables and gates 6.054. **Compare sizes only between rows of one kind.**
- **Known gap of the rows up to 717674e** (K60-288): memories whose word may be read in the clock it is written are timed and sized without the bypass
  (59 macros in 717674e, estimated at up to 0.13 M NAND2; earlier rows not counted). The netlist also failed
  against the RTL for a second reason: Yosys' `arith_tree`, in the version the flow is pinned to, got 8 of the 2,220 sums it makes wrong (counted
  exactly on f325a4e; all in the row address of chroma from luma's alpha). The step is removed; it brought next to nothing, and the 8 sums no measurable
  difference in size or clock. From f325a4e on
  a row needs a netlist that ran beside the RTL without a difference (`tools/chip_lockstep.py`).
- **margin_k4**: reach / the larger need at k = 4. Above 1 the RTL before layout is fast enough for both clips with
  four pictures of buffer; the target Claw proposed to Jonah (not confirmed by him) is 30 % to spare after layout.
- **tpe**: the tile columns an engine takes in turn in the *chip run*. All rows up to 32dbc94 are 1. The
  card images were 1 as well, except the one of 32dbc94, which is 2: that row's need was counted with two and its reach
  and size were made with one. `bin/chip_synth.sh decoder` has `TPE=2` since 2026-12-25.
- **rule_bits, rule_sram_um2, rule_nand2** (last columns): since batch 38 an array with fewer than 4 stored bits for each data pin is flip-flops and not SRAM (`--min-bits-per-pin`,
  K60-297). That moves size from the memories into the logic, so it stands apart: the bits moved, the SRAM area saved (shape model) and the logic added (estimate, within 3 % of three blocks
  synthesised both ways). It is inside nand2_eq_m, flip_flops and sram_mbit: to compare with an older row, take rule_nand2 off nand2_eq_m. Empty: a run without the rule.

The two figures come from different places on purpose: the need is clocks per frame, which the card measures at any
clock, and the reach is the chip netlist's. What the need ignores (DRAM latency in chip clocks, the host's byte
push) is listed in docs/chip-figures.md. `written_pt` is when the row was written, not when the card ran.

When the chip run is missing, the command stops and prints the `ramq` line that makes it (about 3.5 h and 80 GB
for the whole decoder, one at a time). Rows before 2026-12-07 do not exist; the two first rows were written from
the runs of 9a5a3ff and 7654384 that were on atium.

## The FPGA lines (until 2026-12-07)

The rest of this note and the C / K tables are the card's fps at its own clock, the scoreboard until the goal was
restated in chip terms. They stay as the history of the bench.


A checkpoint is a card image that decodes the reference clip faster than the one before it. Each row of
`checkpoints.csv` records one:

- **clip**: `in_to_tree-aom.ivf`, 1080p, 548 coded frames, 500 shown, single tile (libaom). Always the same clip.
- **fps_unchecked**: the whole clip through the card, end to end with the host, nothing compared. This is the headline
  number from C10 on.
- **fps_checked**: the same run with every output picture compared against dav1d's (`--ref`). `identical` is the proof
  that goes with the speed. Rows before C10 only have this kind.
- **image / commit / clock_mhz**: the bitstream (`u200-<tag>-<commit>`), the RTL commit and the decoder clock.
- **lut_pct .. dsp_pct**: share of the xcu200's LUTs, registers, block RAM, UltraRAM and DSP blocks used by the whole
  design (decoder + PCIe/DDR4 shell), from the routed build's utilization report. Empty where the build is gone.
- **layout**: the placement picture of the routed build, coloured by decoder block. C01 to C09 were drawn on
  2026-11-19 from the builds that were still on the build machine (C01 and C02 got their image, commit and usage
  figures then too, from the journal's record of which image each measurement ran on).

**The 4K line** (`checkpoints_4k.csv`, rows K01 on, since 2026-11-22). The goal is 4K at 60 frames a second, and the
1080p clip cannot show progress there: the 4K images run at 80 MHz and read lower on it than the last 1080p
checkpoint. So the YouTube 2160p clip (`G6aI1-vYHxM`, 248 coded frames, 240 shown, four tile columns) has a table of
its own with the same columns, measured the same way (unchecked for the speed, a checked pass for `identical`), and a
second line in the chart on the same axis. A row is added when a kept image beats the last one on that clip. When the
4K line has caught up with the 1080p one, the chart goes back to one number. Each K row has its layout
picture too (`K<nn>-layout.png`; K01 to K04 were drawn on 2026-11-24 from the routed checkpoints of their images, K03
from the checkpoint after its post-route repair).

**Five 4K clips** (`clips_4k.csv`, since 2026-11-29). `G6aI1-vYHxM` turned out to be the lightest of the nine YouTube
2160p samples taken on 2026-11-13: its median frame is 181 bytes, so its fps is the cost of a 4K frame with nothing in
it. The K rows above stay as measured, but they are that clip's line and not "the 4K speed". From K11 on every kept
image is measured on the five samples the card can take (four tile columns, 64-pixel superblocks) with
`bin/clips4k.sh`, one row a clip: unchecked fps (the lower of two passes), a checked pass against dav1d with film
grain off, and the stream's mean and median frame size. **`4thTTlsnjFo` (10-bit, 55 kB a frame) is the headline**: it
is the only one at a streaming bitrate. `tools/host/perf_classes.py` prints the card's per-frame counters by frame
size class; read that table for a clip before using it to rank a design change. On K11: frames under 5 kB cost
2.1 M clocks (8-bit) or 3.6 M (10-bit) whatever they hold; frames over 20 kB are 84 % of `4thTTlsnjFo`'s time and
there the one reconstruction stage is at work on transforms in 58 to 80 % of the clocks.

**The realistic clip's line** (since 2026-12-01). On K14 the first 4K line reached the 1080p one: 40.0 against 40.3 fps, on
the lightest clip. The lines stay as they are and the chart gets a third, in green, for `4thTTlsnjFo` from
`clips_4k.csv`: 11.5 fps when first measured on 2026-11-29, 14.9 on K14. That is the number to move now; each time
a line catches up, the next harder one is added beside it.

**The music video's line** (2026-12-01). The first five 4K clips are the opening seconds of whatever a search
returned: a trailer compilation's intro, two test videos' title screens, two video-game captures. Jonah watched them
and asked for camera footage of real content. Of fourteen candidates he chose `taras-YGehldC-PA` (250 frames from 0:32
of a music video, 8-bit, 60 fps, 51 kB a frame): the hardest of those the card's tile layout takes, 14.1 fps on K15.
It is the violet line and the sixth clip of `bin/clips4k.sh`. The other candidates and how they were cut are in
`clips_4k.csv`'s history only as far as they were measured; most 4K streams sampled that day (24 of 31) have eight
tile columns, which a four-engine image does not take.

`fps.png` plots the unchecked speed from C10 on and the checked speed before it (the dagger on C10 marks the change of
measurement). It is drawn from the table: `python3 tools/checkpoints/chart.py docs/checkpoints` (SVG, and a PNG when a
headless Chromium is found). The `label` column places the few annotations: `dx;dy;anchor;text` with `|` between lines.

To add one: measure with `pf_card2.sh` (checked pass, then unchecked), read the five utilization rows, dump the
placement (`tools/checkpoints/dump_place.tcl` on the routed checkpoint, about five minutes) and render it
(`tools/checkpoints/render_place.py`), append the row, redraw the chart.
