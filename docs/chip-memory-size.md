# How the on-chip memory gets smaller for a chip (K60-240)

_Study note, 2026-12-25, on commit dc81a54. "Now" and "today" mean that commit. Step 1 has been built since (K60-242)._

The chip configuration of the decoder (`bin/chip_synth.sh dec_host`: `FRAME_WIN=5 FRAME_WIN2=3 SB128=1 TE=4 TPE=1`,
pictures up to 4096 x 4096) has 274.3 Mbit of memory. (1 Mbit is 1,000,000 bits here.) Those options are the FPGA
card's. Several stores are sized by what an UltraRAM costs there, and some are sized for filter stages that no longer
exist.

## Findings

1. **Four groups hold 85 % of the bits: the per-4x4 filter store (77.1 Mbit), the reconstruction picture ring (70.8),
   the final-picture ring (42.5) and the four tile engines' motion stores (42.7).**
2. **204.9 Mbit can go without changing how the stages are scheduled, leaving 69.5.** 102.7 of it is small RTL work
   (steps 1 to 3 in the table), 80.2 is medium-sized work (steps 4 and 5), and 22.0 needs a yes on "10 bits only"
   (step 6).
3. **The largest single item is waste.** `mi_store` is built three times. Of its 77.1 Mbit, 21.5 are never read by
   anything, 7.9 are other planes' copies, and it covers 256 rows of which at most 68 are live.
4. **The final-picture ring must stay at three rows as long as it is flushed row by row.** Two rows would cost 8 %
   over 35 frames (model), and 91 % on a flat one (simulated).
5. **About 29 Mbit looks reachable** if the filter chain and the flush follow reconstruction by superblock columns
   and not by whole rows. The model says this also saves about 1 % of the clocks. It is a redesign of the chain's
   sequencing, and its figure is a guess until it is designed.
6. **The study found a bug in today's decoder.** The ring of loop-restoration records in `mi_store` holds 16 unit rows,
   and nothing stops the syntax stage from overwriting a record the filter has not read. A crafted 64 x 1088 frame
   decodes wrongly. `FRAME_WIN=3` would halve that ring, so the bug must be fixed first. See "A bug: restoration records
   overwritten".

## How each figure was obtained

- **Built sizes: measured.** `~/chip/decoder-nangate45-6009c0a/mems.tsv` on atium, the memory list of the last
  whole-decoder synthesis. It gives SRAM 274.337, ROM 1.274, ROM left as logic 8.021 and asynchronous arrays 0.130 Mbit.
  The 275.9 quoted elsewhere is the two-tiles-per-engine build.
- **Live ranges: read from the RTL**, with the condition that enforces each one.
- **Sizes after a change: computed** from the entry width and depth given in each section. No macro was generated.
- **Clocks: three sources.**
  - Card counters, `~/measure4k/recon_*_u200-b2690-17b163d.csv` and `..._u250-k8b2890-6009c0a.csv`: measured.
  - Whole-frame simulations that already existed, `logs/whatif-*.log` in the worktrees: measured.
  - `tools/store_model.py` (new), which replays those logs under another schedule: a model. Output in
    `~/runs/k240/store_model.txt`.
- **How far to trust the model.** Its replay of today's schedule lands within 0.02 % of the logged clocks on all 35
  frames. That proves the row schedule. It does not prove the column schedule, which exists nowhere yet: the model
  spreads a band's clocks evenly over its columns.

## Ranked table

Mbit. "Clocks" is the change in clocks a frame. No row changes the number of bytes moved to or from DRAM.

| # | change | now | after | saved | clocks | risk | work |
|---:|---|---:|---:|---:|---|---|---|
| 1 | `mi_store`: drop dead copies, keep only the plane's own data, 128 rows, narrower entries | 77.1 | 7.0 | **70.1** | none (same reads) | low | 1-2 days |
| 2 | `fb0`: three superblock rows instead of five | 70.8 | 42.5 | **28.3** | none for 128-pixel superblocks by construction; +0.01 % for 64 (model) | low, after the bug fix | under a day |
| 3 | small ones: chroma line stores at chroma width, one copy of the default CDFs, shorter `mi_map` and CDEF direction store | 10.3 | 6.0 | **4.3** | none | low | 1 day |
| 4 | motion stores of the tile engines: `mv_mem` as line buffers (20.9) and a narrow motion-field entry (16.8) | 42.7 | 5.0 | **37.7** | `mv_mem` none; motion field 2-3 a block with temporal candidates unless pipelined | medium | 2-4 days each |
| 5 | `fb0` removed: reconstruction reads the filter chain's row store | 42.5 | 0 | **42.5** | none, except on intra-block-copy frames | medium | 2-3 days |
| 6 | 10-bit samples in `fb2` and the row store (Main profile only) | 61.3 | 39.3 | **22.0** | none | low; needs a decision | under a day |
| 7 | chain and flush follow reconstruction by superblock columns: row store, `fb2` and `mi_store` shrink to a few superblocks | 46.3 | ~5.4 | **~40.9** | about -1 % (model) | high | redesign |

| after steps | Mbit left | at an assumed 0.6 um2 a bit |
|---|---:|---:|
| today | 274.3 | 165 mm2 |
| 1 to 3 | 171.7 | 103 mm2 |
| 1 to 4 | 133.9 | 80 mm2 |
| 1 to 5 | 91.5 | 55 mm2 |
| 1 to 6 | 69.5 | 42 mm2 |
| 1 to 7 | ~29 | ~17 mm2 |

- The 0.6 um2 a bit is the guess of docs/chip-layout.md, not a macro. Small and multi-port macros cost more a bit.
- The work estimates are guesses.
- Step 5 makes step 2 redundant. Step 2 is still worth doing first, because it is small.

## The stores

### 1. `mi_store`: block information for the filters, 77.1 Mbit

- **Holds:** for each 4x4 position of the picture, the block's size, skip flag, segment, filter deltas, reference and
  mode type (41 bits), plus the transform size for each plane (5 bits). Also the loop-restoration unit records.
- **Built:** three identical stores, one for each plane's filter (`u_mi`, `g_mi[1]`, `g_mi[2]` in `rtl/dec_top.sv`).
  Each has 256 rows x 1024 columns, two copies of the 41-bit entry and the transform sizes of all three planes.
- **Why this size:** the ring depth is `$clog2(FRAME_WIN * 32)`, written when `FRAME_WIN` was the only limit on how far
  reconstruction could run ahead. The hold on the row store (`hold_rs`) came later and is tighter.
- **Live:** at most 68 rows for either superblock size, in every stream:
  - Only reconstruction writes the block information, and it takes a superblock row's blocks only after that row's start.
    `hold_rs` keeps row R from starting until the chain has finished band R - 2 (128-pixel superblocks) or R - 4 (64).
    Blocks taken ahead of their turn come from the same superblock row (`srow_q` in `rtl/rec_fifo.sv`).
  - The chain reads its band's rows and, for CDEF's skip flags, four rows above them (`p_first` in
    `rtl/cdef_stream.sv`).
  - So 32 + 32 + 4 rows for 128-pixel superblocks, 4 x 16 + 4 for 64-pixel ones. A ring's depth is a power of two: 64 is
    too small, 128 is enough. How far syntax runs ahead does not matter, because syntax writes none of this.
- **Ports needed:** one write, one read a plane, and one more 1-bit read in luma (CDEF's skip flag).

| step | Mbit after | why it is safe |
|---|---:|---|
| today | 77.06 | |
| drop the second copy in the chroma stores, other planes' transform sizes and records | 47.18 | nothing reads them (`rd2_info` is left open) |
| second luma copy keeps only the skip flag | 36.70 | CDEF reads only `.skip` |
| chroma stores keep a quarter of the positions | 18.61 | 4:2:0 deblocking reads only odd rows and columns |
| 128 rows, restoration records left at 16 rows | 9.43 | 68 are live |
| only the plane's own filter deltas (27 bits luma, 20 chroma) | 6.22 | the other deltas are not used by that plane |
| restoration records for the whole picture height (64 unit rows) | 7.00 | fixes the bug described below |

- FPGA synthesis already removes the first 21.5 Mbit. The chip flow keeps the hierarchy, so it does not.
- **Built (K60-242), measured with `tools/chip_check.py` against 59082b0:** the SRAM of the three stores goes from 79.38 to
  6.75 Mbit. (79.38 and not 77.06, because BUG-76's fix had made the record ring deeper.) At Nangate45 the luma store's
  clock goes from 1.095 to 1.105 ns and its logic from 46 to 24 thousand NAND2 equivalents; each chroma store from 1.095
  to 1.161 ns and from 46 to 2 thousand.
- **The filter chain that reads them keeps its clock:** `fc_top` needs 2.263 ns after the step and 2.260 before, 2,351 and
  2,353 thousand NAND2 equivalents (`chip_check.py --modules fc_top`, 9aa5a93 against 4aa4490: SAME).
- **No clocks:** 4K frame UEQSkaqrMZA:3 takes 1,635,125 clocks before and after, picture identical.
- **The depth is checked in every simulation** (`rtl/dec_top.sv`, "[mi_store]"): a write over a live row, or a read whose place has been written again, stops the run.
  With 64 rows it fires on 1024 x 768 flat frames of both superblock sizes; with 128 the deepest use seen is 68 rows.
- **4096 x 2304 and eight tile columns:** the store is already 4096 wide, and tile columns do not change it.

### 2 and 5. `fb0`: the picture reconstruction writes and reads, 70.8 Mbit

- **Holds:** five rows of 128 lines x 4096 samples, 4:2:0, in 72-bit words of four samples.
- **Why this size:** docs/picture-memory.md gives "3 + CDEF + LR". It was sized for the frame-wide filter stages, which
  read this ring. They are gone; the chain now reads its own row store. **Reconstruction is the only user left.**
- **Live:** the row in progress. The line above it comes from `edge_line`. Intra block copy (`ibc_fetch` since K60-255) also reads
  older rows that are not yet in DRAM.
- **Never the limit on the card:** the window held reconstruction for at most 28 clocks a frame in every clip measured.
- **Three rows (step 2).**
  - With 128-pixel superblocks the window's condition becomes the one `hold_rs` already imposes, so nothing waits longer.
  - With 64-pixel superblocks a slot is still 128 lines and half of it is unused, so three slots let reconstruction run
    two rows ahead of the chain instead of four. The model puts that at +0.01 % over all frames and +0.22 % on the worst.
  - Simulated, 4K frame UEQSkaqrMZA:3 (64-pixel superblocks, flat): 1,635,125 clocks with five rows and with three, picture
    identical in both. This frame is limited by the filter chain, so it hides a tighter window.
  - Simulated, 4K frame k230_n42:5 (128-pixel superblocks, heavy): 3,054,759 clocks with three rows
    (`logs/whatif-k240-w33-k230_n42-f5.log`), picture identical. The run with five rows (3,054,763,
    `whatif-k230-base-n42.log`) was built from another branch, so four clocks between them say nothing.
- **None (step 5).** `fc_rstore` receives every write `fb0` receives. Reconstruction touches only its own superblock
  row, and the chain only finished rows, so banking the store by row slot gives each its own port. Intra-block-copy
  frames would have to wait until the row two above is in DRAM. Their cost was not measured.

### The final-picture ring `fb2`, 42.5 Mbit

- **Holds:** three rows of 128 lines after filtering, until the flush has written them to DRAM.
- **Live:** band r writes the end of row r - 1 and most of row r, while row r - 2 is being flushed. That is three rows.
- **Two rows:** the chain would wait for each flush. Model, 35 frames: +8.05 % clocks over all of them, +90 % on the
  worst (a flat 64-pixel-superblock frame). **Not recommended.**
- That model is confirmed on one frame. UEQSkaqrMZA:3 simulated with two rows takes 3,122,368 clocks against 1,635,125
  (+91.0 %; the model says +90.9 %), picture identical.
- **10 bits (step 6):** four samples in 40 bits instead of 72 gives 23.6 Mbit.
- **Leaving in strips:** see step 7.

### The chain's row store `fc_rstore`, 18.9 Mbit

- **Holds:** 256 luma lines x 4096 before filtering, 12 bits a sample: two rows of 128 or four of 64.
- **It does bind.** On the card it held reconstruction for up to 32 % of the tile time on flat clips. Those frames are
  limited by the filter chain, so a deeper store would not help them.
- **10 bits (step 6)** gives 15.7 Mbit. No saving by rows: 128-pixel superblocks need both.

### 4. The tile engines' motion stores, 42.7 Mbit

**`mv_mem`, 23.9 Mbit (with its bitmaps).**

- **Holds:** 64 rows x 1024 columns x 89 bits in each of four engines: the motion data the MV prediction reads.
- **Why this size:** one tile may be 4096 wide, so any engine can meet a full-width tile. The store keeps two whole
  superblock rows.
- **Live:** the current superblock, five columns to its left, and rows -1, -3 and -5 of the row above (`rtl/mv_stack.sv`).
- **Smaller form:** a 32 x 64 local store (0.18 Mbit) and three line buffers of 1024 (0.27, or 0.55 if they must be
  doubled for the top-left read). That is 0.5 to 0.75 Mbit an engine, about 2.9 in all.
- **Risk:** the read schedule of `mv_stack` is tight, and the top-left read needs care. The bits are computed, the
  schedule is not worked out.

**The motion-field band, 18.9 Mbit.** This store was not in the task's list.

- **Holds:** 32 x 512 positions of 8x8 in each engine, with seven projected vectors, 288 bits built and 231 used.
- **Smaller form:** keep the saved vector and its reference distance (about 32 bits) and project when a block reads it.
  It is the same formula, so the result is the same. It takes two multipliers an engine and gives 2.1 Mbit.
- **Cost:** 2 to 3 clocks for each block with temporal candidates, unless pipelined. Computed, not simulated.

### 3. Small ones

| store | now | after | how |
|---|---:|---:|---|
| line stores of the chroma filters (`lr_bstore`, `cy_mem`, `ctx_mem` twice) | 7.30 | 4.87 | chroma of 4:2:0 is half as wide; the row store already has such a parameter |
| default CDF tables, four copies | 1.48 | 0.37 | one table, copied to the engines at the tile start; engines that start together must share it |
| `recon_top.mi_map` | 1.05 | 0.52 | 64 rows instead of 128 |
| CDEF direction store in `fc_top` (`dmem1`, `dmem2`) | 0.46 | 0.23 | 32 block rows instead of 64 |

These may stay as they are:

- The coefficient queues (2.03 Mbit) and the event and block-record stores (2.22 Mbit). K60-201 and K60-202 made them deep
  on purpose, to let the engines run ahead.
- The segment-map stores (1.18) and the inter filter buffers (1.55).

### 7. Following by columns

Today the chain starts a band when the whole superblock row is reconstructed. Samples and block information therefore
wait for a full picture width. The chain walks a band column by column, so it could follow a few superblocks behind.

Model, 35 frames, change in clocks against today, by depth of the store in superblocks:

| depth | 2 | 4 | 8 | 16 | 32 | 64 |
|---|---:|---:|---:|---:|---:|---:|
| all frames | +0.25 % | -1.01 % | -1.14 % | -1.24 % | -1.29 % | -1.29 % |
| worst frame | +6.34 % | +0.32 % | -0.02 % | -0.34 % | -0.34 % | -0.34 % |

- Eight superblocks of 128 are 2.0 Mbit at 10 bits, against 15.7 for two rows.
- With the flush also leaving in strips of 512 samples: -1.10 % over all frames, +1.19 % on the worst. If strips make the
  flush 10 % slower: -0.43 % and +11.1 %. **So the DRAM efficiency of short bursts decides this step.** It was not measured.
- The ~29 Mbit total assumes 2 Mbit each for the two sample stores and 1.4 for `mi_store`. Those are guesses.

## A bug: restoration records overwritten (fixed: BUG-76, 59082b0)

What follows is dc81a54. The records now have a place for every unit row of the tallest picture.

`mi_store` also keeps the loop-restoration records, in a ring of `2^(ML2R - 4)` unit rows: 16 today. They are written when
the **syntax** stage reads them, not when reconstruction reaches them. The holds above stop reconstruction, not syntax.
When syntax is 16 unit rows ahead of the filter, a record is overwritten before it is read.

Measured on this commit through `dec_host` with the card's rings, without any artificial slowdown:

| crafted intra frame, 64-pixel units, whole 64 x 64 blocks without coefficients | unit rows | ring | result |
|---|---:|---:|---|
| 64 x 1024 | 16 | 16 | identical |
| 64 x 1088 | 17 | 16 | **195 samples differ**, all in superblock row 0 |
| 64 x 2160 | 34 | 16 | **195 samples differ**, all in superblock row 0 |
| 64 x 2160, built with `FRAME_WIN=9` | 34 | 32 | identical |

- dav1d agrees with the reference model at the first differing samples (129; the decoder gives 0).
- Logs: `~/runs/k240/lrwrap-big-*.log`. Generator: `~/runs/k240/lrgen.py`.
- **What it can hit:** 64-pixel units in pictures taller than 1024 lines, 128-pixel units above 2048 lines. 256-pixel units
  cover 4096 lines and are safe. The lead must also build up, which takes large blocks with few coefficients. Whether any
  real clip does this was not checked. No 4K-wide frame was tried.
- **Fix:** keep records for the whole picture height (64 unit rows, 1.03 Mbit if each store keeps only its own plane), or
  hold the syntax stage. The first is simpler, and it is what the table assumes.
- With `FRAME_WIN=3` and no fix the ring would be 8 unit rows, and 256-pixel units would wrap at 2048 lines.

## Limits of this study

- Level 5.1 allows pictures 8192 wide (spec Annex A). The decoder is built for 4096, and so is every figure here.
- The 10-bit step gives up 12-bit streams, which are the Professional profile. The goal is Main, but the RTL supports 12 today.
- 4:4:4 and 4:2:2 would need the full-size chroma stores back. They should stay a parameter.
- No gate counts were taken. Steps 4 and 5 add some logic.

## Recommendation

1. Fix the record ring, and add the 64 x 1088 stream to the suites.
2. Do step 1 with it: the most bits, no schedule change, and every read stays where it is. Then steps 2 and 3, in one
   batch of suites.
3. Then step 5 before step 4: it saves more and removes a store altogether.
4. Decide on 10 bits (step 6) before anyone generates macros.
5. Measure short DRAM bursts before designing step 7.
