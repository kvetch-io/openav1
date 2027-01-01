# The tile engines' motion stores: how small they can be (K60-246)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

Design note, 2026-12-25, on commit 32dbc94. Steps 1 to 3 were built the same day (section 7), step 4 on 2026-12-26 (section 8). Two stores in each tile engine are looked at:

- `mv_mem`: the motion information of the frame being decoded, read by the prediction of motion vectors.
- `mf_band`: the motion field, that is the vectors of earlier frames projected onto this one.

**Result.** Both can shrink: 42.73 Mbit now, 3.72 Mbit after. The bound was read from the RTL and the specification, then
checked in simulation. **Recommendation: do it, `mv_mem` first.** `mv_mem` costs no clocks by construction. The narrow
motion field costs extra stages in the temporal path; section 5 has the measured clocks.

Words used here: a *unit* is 4x4 luma samples. Row -1 is the row of units just above the block or superblock. *Read* means
taken from the source or the specification. *Ran* means simulated or synthesised for this note.

## 1. Who reads the stores, and how far

### `mv_mem`

Only two modules read it, through one shared port: `rtl/mv_stack.sv` and `rtl/blk_syntax.sv`. The table gives the reach
from the block at (r, c), size bw4 x bh4 units. It is the same for superblocks of 64 and of 128.

| reader | where | rows above | columns left | other limits |
|---|---|---:|---:|---|
| contexts from the neighbours (interpolation filter, compound, skip mode, new-mv ...) | `blk_syntax` | 1 | 1 | the block's first column / first row |
| "is there an overlappable neighbour" | `blk_syntax` | 1 | 1 | spec 7.10.3 |
| warp samples: above, left, top-left, top-right | `blk_syntax` | 1 | 1 | one column right of the block; spec 7.10.4 |
| OBMC neighbours | `blk_syntax` | 1 | 1 | spec 7.11.3.9 |
| chroma of a sub-8x8 block | `blk_syntax` | 1 | 1 | always inside the superblock: it is the other part of the same 8x8 |
| row scan -1, column scan -1 | `mv_stack` | 1 | 1 | not beyond the block's right or lower end |
| top-right | `mv_stack` | 1 | - | column c + bw4, only if max(bw4, bh4) <= 16 |
| top-left | `mv_stack` | 1 | 1 | |
| row scans -3 and -5 | `mv_stack` | 3, 5 | - | odd columns only; never left of c |
| column scans -3 and -5 | `mv_stack` | - | 3, 5 | odd rows only; never below the superblock |
| extra search | `mv_stack` | 1 | 1 | |

**The rule behind -3 and -5** (spec 7.10.2.2 and 7.10.2.3). When the offset is more than one row, it is adjusted:

> deltaRow += MiRow & 1; deltaCol = 1 - (MiCol & 1)
> Note: These adjustments reduce the number of motion vectors that need to be kept in memory.

A superblock starts on an even row. So above a superblock exactly rows -1, -3 and -5 are read, and of -3 and -5 only the odd
columns. The columns to the left follow the same rule with rows and columns exchanged.

**Tile edges.** Every read is guarded by `is_inside` (spec 5.11.51): the candidate must lie in MiColStart .. MiColEnd - 1 and
MiRowStart .. MiRowEnd - 1. Nothing is read across a tile edge. A new tile needs nothing from the old one.

**Two tile columns in one engine (TPE=2).** The two tiles have disjoint columns and change over at the end of a superblock
row. The rows above are indexed by the frame's column, so they do not collide. The columns to the left are dead at that point,
because a tile's first superblock has no left neighbour. One set of stores serves both.

**Intra block copy** uses the same scans of `mv_stack` and nothing more.

**These do not read `mv_mem`:**

- Palette and segment-id neighbours. They have their own stores in `blk_ctx`.
- The motion saved for later frames. It is taken from the block records, not from `mv_mem`.

### `mf_band`

There is one reader, the temporal part of `mv_stack`. It reads positions of 8x8 samples for one reference at a time.
`check_sb_border` (spec 7.10.2.5) allows only `row >= 0 && row < 16 && col >= 0 && col < 16` inside the 64x64 area that holds the
block's corner. So a read never leaves that area. It may lie up to 2 units right of the block or below it.

The segment-map band beside it is read only inside the block's own area. It is 0.79 Mbit and stays as it is.

## 2. The smallest sufficient stores

### For `mv_mem`, in each engine

| store | shape | entry | bits |
|---|---|---:|---:|
| local: the superblock and the one to its left | 32 rows x 64 columns | 84 | 172,032 |
| row -1, two copies used in turn by superblock rows | 2 x 1024 | 84 | 172,032 |
| rows -3 and -5, odd columns | 2 x 512 | 75 | 76,800 |
| how many rows are written, for each column of the superblock | 32 x 6 | - | 192 flip-flops |

**Why row -1 needs two copies.** The top-left read looks at row -1, column c - 1. If the block is at the left edge of its
superblock, the left superblock has already written its own last row at that column. A single line would answer with the new
row. This was tried: with one copy the check fails (section 4). Rows -3 and -5 are never read left of c, so one copy is enough.

**Why the local store holds the left superblock.** Five columns would do, but they have the same overwriting problem. With 64
columns the address is simply the low bits of row and column.

**Why the "written" bits go.** Inside the tile, all rows above and columns to the left are written. The question is open only for
the top-right reads inside the current superblock. A column is decoded from top to bottom, so one row count for each column
answers it. The 128 kbit of bitmaps in each engine are replaced by 192 flip-flops.

**Fields.** The entry has 89 bits today.

- 15 bits are enough for a vector component, not 16: conformance asks `Abs(Mv) < 1 << 14` (`is_mv_valid`, spec 6.10.25).
- `is_intrabc` is never read.
- The far rows need 75 bits: the inter flag, two references, two vectors, the global-mv flag and the block size.
- The near entries also need the new-mv, skip-mode, compound and interpolation fields: 84 bits.

### For the motion field

An entry holds seven projected vectors: 231 bits used, 288 built. All seven come from one saved vector and one distance. So
keep those two and project when a block reads:

| field | bits | range |
|---|---:|---|
| vector, 2 components | 2 x 13 | `REFMVS_LIMIT = (1 << 12) - 1`; larger ones are not saved (spec 7.19) |
| reference distance | 5 | 1 .. 31, `MAX_FRAME_DISTANCE`; 0 means no vector |
| **together** | **31** | |

The shape stays 32 x 512 positions. The seven distances from this frame to its references are frame constants. They already exist
as registers.

## 3. Bits before and after

Standing 4K configuration when this was written (`bin/batch.sh standing` has two tile columns an engine since 2026-12-27): FBX = FBY = 12, 4 engines, one tile column an engine. That gives 64 rows x
1024 columns for `mv_mem` and 32 x 512 positions for `mf_band`.

| | one engine, now | one engine, after | four engines, now | four engines, after |
|---|---:|---:|---:|---:|
| `mv_mem` entries | 5,832,704 | 420,864 | 23.33 Mbit | 1.68 Mbit |
| `mv_mem` bitmaps | 131,072 | 0 (flip-flops) | 0.52 Mbit | 0 |
| `mf_band` | 4,718,592 | 507,904 | 18.87 Mbit | 2.03 Mbit |
| **total** | **10,682,368** | **928,768** | **42.73 Mbit** | **3.72 Mbit** |

The first estimate was 5.0 Mbit. The difference: the far rows keep half the columns and need no second copy, and the entries are
narrower.

**Two further steps, not recommended first:**

- A separate store for the left columns, and one copy of row -1 with a register for the corner. `mv_mem` then needs 1.03 Mbit
  instead of 1.68. It adds special cases for the last 0.65 Mbit.
- One motion-field band for all engines. The projection engine writes the same data to all four today. One shared band and a
  store of 64 entries in each engine need 0.52 Mbit instead of 2.03. It needs a loader and an arbiter.

## 4. Checked in simulation

This section is the proof made before the RTL existed (dd7fff2). The check then kept the proposed stores beside the old `mv_mem`. Since
the change it is the other way round (section 7). The plusargs of that time are gone.

`tb/mv_win_check.sv` keeps the proposed `mv_mem` stores beside the real one. It is simulation only, and `MVW=1` in `tb/runner.py` switches
it on. It stops the run with `$fatal` when a used read

- is outside the window, or on an even column of rows -3 / -5, or on an even row of columns -3 / -5;
- gets a different "written" answer from the small stores;
- gets a different entry from the small stores, field by field.

It also stops when a vector needs more than 15 bits, or when a motion-field read leaves the 64x64 area.

### What ran

| run | tiles | blocks | motion-field reads | reads of units not written yet |
|---|---:|---:|---:|---:|
| `tile_syntax_plain` | 18 | 176 | 0 | 0 |
| `tile_syntax_screen` | 36 | 325 | 0 | 0 |
| `tile_syntax_inter` | 82 | 21,928 | 27,074 | 5,120 |
| `mf_tall128` frames 1-2 (superblock 128) | 4 | 3,547 | 13,073 | 1,560 |
| `tile_pair` (TPE=2) | 79 | 7,688 | 916 | 1,302 |
| `tile_pair_scrub` (TPE=2) | 27 | 4,024 | 916 | 674 |
| `tile_pair_rowend` (TPE=2) | 2 | 1,809 | 6,083 | 641 |
| Argon `test10190` frame 1, one tile 2328 x 3840, superblock 128 | 1 | 1,511 | 0 | 243 |
| Argon, superblock 128, wide and tall | 9 | 59,618 | 0 | 24,890 |
| Argon, superblock 128, tall tiles | 20 | 28,032 | 5,150 | 9,519 |
| Argon `test10572` frame 6, tiles 4096 wide, superblock 128 | 12 | 9,242 | 134,480 | 3,172 |
| Argon, superblock 128, wide tiles | 41 | 19,661 | 5,507 | 7,479 |
| NocturneDance 4K, frame 5, superblock 128 | 1 | 12,523 | 110,180 | 7,624 |
| `mv_stack` alone, 200 seeds | - | 5,854 | 21,007 | 2,374 |

There were no violations in these runs.

221 reads gave a different answer that nobody used. The stack starts a scan early, before it is known whether the block is inter. In
that clock today's `mv_mem` path can itself return the previous block's data. If the block is intra, the answer is dropped. The check
counts these reads, and stops only if the stack then runs.

### Largest reach seen

The reach is counted from the superblock's edge. Superblocks of 64 and of 128 gave the same numbers, except where the table says so.

| reader | reads | rows above | columns left | columns to the right |
|---|---:|---:|---:|---:|
| contexts, above | 160,985 | 1 | 0 | 0 |
| contexts, left | 165,008 | 0 | 1 | 0 |
| overlappable, above | 3,340 | 1 | 0 | 0 |
| overlappable, left | 3,422 | 0 | 1 | 0 |
| warp, above | 1,830 | 1 | 0 | 0 |
| warp, left | 1,564 | 0 | 1 (superblock 64: 0) | 0 |
| warp, top-left | 12,209 | 1 | 1 (superblock 64: 0) | 0 |
| warp, top-right | 13,214 | 1 | 0 | 1 (superblock 64: 0) |
| chroma of sub-8x8 | 9,729 | 0 | 0 | 0 |
| OBMC, above | 1,554 | 1 | 0 | 0 |
| OBMC, left | 1,773 | 0 | 1 | 0 |
| row scan -1 | 166,666 | 1 | 0 | 0 |
| column scan -1 | 189,032 | 0 | 1 | 0 |
| top-right | 175,200 | 1 | 0 | 1 |
| top-left | 161,883 | 1 | 1 | 0 |
| row scan -3 | 155,728 | 3 | 0 | 0 |
| column scan -3 | 168,941 | 0 | 3 | 0 |
| row scan -5 | 104,634 | 5 | 0 | 0 |
| column scan -5 | 98,616 | 0 | 5 | 0 |
| extra search, above | 48,219 | 1 | 0 | 0 |
| extra search, left | 41,656 | 0 | 1 | 0 |

The widest tile that ran was 4096 samples (`test10572`), the tallest 4352 (`test10133` and others). Motion-field
reads lay at most 2 units right of the block and 2 below it, and never left its 64x64 area.

### The check fires

| change | stream | first stop |
|---|---|---|
| 4 rows above instead of 5 | parser, inter list | row scan -5 at (27, 1) for the block at (32, 0), superblock 128 |
| 4 rows above | `mv_stack` alone | row scan -5 at (11, 1) for the block at (16, 0), superblock 64 |
| 4 columns left instead of 5 | parser, inter list | column scan -5 at (1, 11) for the block at (0, 16), superblock 64 |
| 4 columns left | `mv_stack` alone | column scan -5 at (33, 27) for the block at (32, 32), superblock 128 |
| one copy of row -1 | parser, inter list | top-left at (31, 31) for the block at (32, 32), superblock 128: wrong entry |
| one copy of row -1 | `mv_stack` alone | top-left at (15, 15) for the block at (16, 16), superblock 64: wrong entry |

### The narrow motion-field entry

`tb/mf_field_tb.sv` runs the real `mf_project` and `mf_band` on random vectors, distances (also outside 1 .. 31) and frame sizes. Every
position is read for every reference and formed again from the 31-bit entry. Result: 40 frames, 482,356 reads, 296,240 with a
vector, largest distance 31, **no difference**. With one distance falsified (29 stored as 28) it stops.

The same comparison inside the whole decoder on real streams is a permanent check now; section 8 has its runs.

## 5. Steps to the RTL

Each step can be merged alone.

| step | what | how it is verified | clocks |
|---|---|---|---|
| 1 | the check into the nightly (`MVW=1` on the inter and pair suites) | it is green today | none, simulation only |
| 2 | the small stores behind `mv_mem`'s ports; same two-clock answer | `MVW=1` against the old `mv_mem`, kept as the reference in the testbench; suites with identical clocks | 0 by construction: one write a clock and one read address a clock, as now |
| 3 | row counts instead of the bitmaps | the same check (it already compares both) | 0 on the read side |
| 4 | the narrow motion-field entry, projected on read | `mf_field_tb`, then the suites | below |
| 5 | delete the old stores, `mf_project`'s seven-way output and the parameters nobody uses | census, lint | none |

Step 2 is a store change behind an unchanged interface. The clock count must therefore be *equal*, not just close.

**Step 4, measured.** Copies of the RTL got 1, 2 or 3 extra stages in the temporal path, without the multipliers. The table shows
clocks. "Early" means the motion-field reads also start that many clocks earlier.

| extra stages | `mv_stack` alone, clocks a call | early | tile engine, one 4K frame | early |
|---:|---:|---:|---:|---:|
| 0 (today) | 23.5 | - | 1,867,608 | - |
| 1 | 24.1 | 24.1 | 1,877,267 (+0.5 %) | 1,876,636 (+0.5 %) |
| 2 | 24.7 | 24.6 | 1,888,120 (+1.1 %) | 1,887,373 (+1.1 %) |
| 3 | 25.2 | 25.2 | 1,898,980 (+1.7 %) | not run |

The 4K frame is decoded frame 5 of NocturneDance (libaom, one tile, 12,523 blocks). It is the parser and tile engine alone, not the
whole decoder. Starting early gains almost nothing, so it is not worth the extra logic.

**How many stages.** The projector was synthesised alone (Nangate45, before layout, 1 projection a clock):

| extra stages | target | worst path | size |
|---:|---:|---:|---:|
| 1 | 2 ns | 2.56 ns | 6.7 kgates |
| 2 | 2 ns | 1.99 ns | 7.6 kgates |
| 2 | 1 ns | 1.86 ns | 7.7 kgates |
| 3 | 1 ns | 1.19 ns | 7.7 kgates |

The project's bar is 3.03 ns before layout (`docs/chip-clock.md`). One stage is under it with 0.47 ns to spare, two stages with 1.04 ns.
**Take two.** `mf_project` is 72.4 kgates today and would lose the seven-way part, 14 of its multipliers for vectors. How many gates
that saves was not measured. Four projectors add about 30.

## 6. What could make it a bad idea

- **The last block's fill.** A block is written one unit a clock. The fill can still run when the next superblock starts. The
  row counts must then be set at once with the block, or carry a tag for the superblock. The check models the counts as set at
  once. The RTL needs its own test for this.
- **The answer comes from four memories instead of one.** The choice must sit before the second output register. The path was not
  synthesised. `chip_check` on `tile_syntax` belongs to step 2.
- **More small memories.** 42.7 Mbit in few large macros become 3.7 Mbit in more small ones, and small macros need more area
  a bit. The macro area was not computed.
- **The seven distances must be stable while blocks read them.** Today only the projection engine uses them. The host must not write them
  for the next frame while engines still decode this one. Today the host resets the decoder before each frame. If frames are ever overlapped,
  the distances must be kept with the frame.
- **Tiles wider than 4096.** The standard forbids them (`MAX_TILE_WIDTH`). Today's stores have the same limit.
- **What the check does not show.** It covers the streams that ran. The argument for all streams is the rule in section 1.

**Recommendation.** Build steps 1 to 3 first. They remove 22.2 Mbit, over half of the total, for no clocks. Then build step 4 with two stages.
It removes 16.8 Mbit for 1.1 % more tile-engine
clocks on the one frame measured. Leave the shared band and the separate left store until the larger
stores of `docs/chip-memory-size.md` are done.

## 7. What was built (steps 1 to 3, K60-251 and K60-252)

`rtl/mv_mem.sv` now holds three memories, each with one write and one registered read:

| memory | words x bits | holds |
|---|---:|---|
| `m_sb` | 2048 x 84 | the superblock and the one to its left |
| `m_l1` | 2048 x 84 | row -1, two copies |
| `m_lf` | 1024 x 75 | rows -3 and -5, odd columns, in one memory: the fill never writes both in one clock |

- **Row counts.** `dep` is 32 x 6 flip-flops. It takes the whole block one clock after `we` and is cleared at every superblock's start. No
  tag is needed: a superblock starts only after its predecessor's last block was handed over. An `$error` in the module watches this.
- **Where a read lies** is decided behind the address registers, from the superblock's position. Nothing was added in front of the
  memories but the choice of address bits.
- **Parameters.** `ML2R` is gone from `mv_mem`, `tile_syntax` and `tile_engines`. `ML2C` stays: it is the length of the line stores.
- **`is_intrabc`** left `mv_ent_t`.
- **The pause at a superblock row's start is gone**, in a commit of its own. The old module emptied 16 or 32 rows of its bitmap there and
  the fill stood still. The first commit kept those clocks, so that it could be judged on equal clocks.

### The check today

`MVW=1` runs the old store beside the new one (`tb/mv_mem_full.sv`, module `mv_ref_check` in `tb/mv_win_check.sv`). It stops when a used read
gets another entry or another "written" answer, when `busy` is not the fill's length, or when a used read takes a word in the clock it is
written. The nightly has it on the inter, pair and `mv_stack` suites. `tb/test_mv_mem.py` is new: it compares `mv_mem` with a map of the frame.
Its directed walks end a superblock with its largest block and split the next one into the smallest, also over the end of a
superblock row and over a change of tile.

### What ran

The first commit, with the pause still in, all against 32dbc94's RTL. "Equal" means every "OK ... cycles" line of the log is the same, not only the sum.

| run | own clocks | against 32dbc94 | answers compared | not written | while a fill ran |
|---|---:|---|---:|---:|---:|
| `tile_syntax_plain` | 45,459 | equal | - | - | - |
| `tile_syntax_screen` | 308,399 | equal | 284 | 0 | 231 |
| `tile_syntax_inter` | 1,901,475 | equal | 108,572 | 5,120 | 18,527 |
| `tile_syntax_inter`, registers and memories random at the start (`TS_XINIT=7`) | 1,901,475 | equal | 108,572 | 5,120 | 18,527 |
| `mf_tall128` frames 1-2 | 613,728 | equal | 32,431 | 1,560 | 4,729 |
| `tile_pair` (TPE=2) | 1,681,438 | equal | 38,277 | 1,302 | 16,909 |
| `tile_pair_scrub` (TPE=2) | 3,614,618 | sum equal | 20,794 | 674 | 7,980 |
| `tile_pair_rowend` (TPE=2) | 328,326 | equal | 15,852 | 641 | 2,075 |
| Argon, superblock 128, tall tiles | 3,574,428 | equal | 236,737 | 9,519 | 17,518 |
| Argon, superblock 128, wide tiles | 4,896,047 | equal | 158,549 | 7,479 | 29,169 |
| Argon `test10572` frame 6, 4096 wide | 4,573,691 | equal | 82,975 | 3,172 | 31,738 |
| NocturneDance 4K frame 5, tile engine alone | 1,867,608 | equal | 128,555 | 7,624 | 53,425 |
| `mv_stack` alone, 200 seeds | 23.5 a call | equal | 55,180 | 2,374 | 466 |

`tile_pair_scrub` now also overwrites `m_sb` and the row counts with random bits at every change of tile.

In a copy of the RTL every read outside the tile was answered with random bits. The inter and pair suites passed with the same clocks. So
nobody takes such an answer.

**Without the pause**, against the first commit: the records are the same, 322 tiles in all, none slower.

| run | tiles faster / all | clocks saved | of |
|---|---:|---:|---:|
| plain, screen | 5 / 54 | 48 | 432,903 |
| inter | 7 / 82 | 224 | 1,974,279 |
| pair, scrub, rowend (TPE=2) | 9 / 108 | 223 | 5,836,896 |
| `mf_tall128` | 2 / 4 | 41 | 596,638 |
| Argon tall, wide, 4096 wide | 42 / 73 | 2,602 | 12,919,766 |
| NocturneDance 4K frame 5, tile engine alone | 1 / 1 | 194 | 1,822,455 |

**Made wrong on purpose**, in copies of the RTL (the parser column was run again without the pause: the same stops):

| fault | `mv_mem` alone (`test_mv_mem`) | parser with `MVW=1` |
|---|---|---|
| row -5 not stored | fails | inter: row scan -5 at (27, 1) |
| one copy of row -1 | fails | inter: top-left at (31, 31) |
| the counts follow the fill instead of taking the block at once | fails | inter, pair and rowend: a top-right read is "written" too early |
| the counts are not cleared at a superblock's start | fails | inter: top-right at (1, 8) |

**The check costs almost no time.** Processor seconds with / without: inter 375 / 381, pair 347 / 345, scrub 968 / 909, rowend 67 / 64.

**Lint** (`tools/lint_all.sh`, and `dec_host` in the standing 4K configuration with TPE=1 and TPE=2): the same number of warnings of every kind in
all four.

**Macro area**, with the assumed 0.6 um2 a bit plus 1,000 um2 a macro of docs/chip-layout.md (a guess, no memory compiler), four engines:

| | macros | bits | area |
|---|---:|---:|---:|
| before | 12 | 23,855,104 | 14.33 mm2 |
| after | 12 | 1,683,456 | 1.02 mm2 |

Small macros cost more a bit. The new ones would have to cost 14 times as much a bit before the change lost area.

### The whole decoder

NocturneDance 4K frame 5, `dec_host`, four engines of two tiles, clocks to the frame's last tile; the pictures are right:

| RTL | clocks |
|---|---:|
| 32dbc94 | 3,170,235 |
| with the small stores (73e16d7) | 3,170,235 |
| batch 30 (a3b6b67) | 3,170,235 |
| small stores on batch 30, without the pause (522b3b0) | 3,170,214 |

Vivado (`tile_syntax` alone, TPE=2, U200) builds the three memories from 12 RAMB36 and 1 RAMB18; 32 UltraRAMs are gone. Chip check of 522b3b0
against batch 30, both without the decoder's parameters: `mv_mem` 0.817 -> 0.731 ns, `tile_syntax` 2.171 -> 2.174 ns.

## 8. What was built (step 4, K60-253)

- **The entry** (`mf_ent_t`, 31 bits): the saved vector, 13 + 13 bits, and its reference distance, 5 bits. Distance 0 means no vector.
- **`mf_project`** writes one entry a position and no longer projects toward the seven references.
- **`mf_band`** projects when it is read, in three clocks: the entry and the clipped distance of the asked reference; K = distance *
  Div_Mult; the products. Rounding and clipping follow the products' register.
- **`mv_stack`** takes the answer straight into the candidate register. It used to catch it in a register first, which was there for the
  path out of the UltraRAM. So the answer path is one clock longer than before, not two.
- **`mf_dst_dist`**, the seven distances, must stand still until the frame's last tile is done. `tile_syntax` stops the simulation if not.
- **`dont_touch` on the registers behind the memory.** Without it Vivado moves the memory's read register into the multipliers and builds the
  memory from LUTRAM (Synth 8-6849).

### Clocks

Whole 4K frames, `dec_host`, four engines of two tiles, clocks to the end of the slowest tile, before (522b3b0) and after:

| frame | before | two clocks longer | one clock longer (built) |
|---|---:|---:|---:|
| NocturneDance, frame 5 (one tile) | 3,170,214 | 3,187,978 (+0.56 %) | 3,178,607 (+0.26 %) |
| FoodMarket2 low-delay, frame 6 | 1,546,561 | not run | 1,546,561 (0; the other tile row +536) |
| FoodMarket2 low-delay, frame 5 (the field is empty) | 1,493,987 | 1,494,505 (+0.03 %) | not run |
| TimeLapse, frame 5 | 1,418,721 | 1,418,796 (+0.005 %) | not run |

The limit was 0.5 % on any frame. In the parser suites the records are the same; the tile engine alone needs, summed over a suite:

| suite | before | built | |
|---|---:|---:|---:|
| plain | 71,560 | 71,560 | 0 |
| inter | 1,974,091 | 1,979,078 | +0.25 % |
| pair (TPE=2) | 1,816,991 | 1,817,217 | +0.01 % |
| rowend (TPE=2) | 326,453 | 328,145 | +0.52 % |
| scrub (TPE=2) | 3,693,241 | 3,693,268 | 0.00 % (27 clocks) |
| `mf_tall128` | 596,605 | 599,467 | +0.48 % |
| Argon, tall tiles | 3,549,414 | 3,550,717 | +0.04 % |
| NocturneDance 4K frame 5 | 1,822,261 | 1,831,921 | +0.53 % |

### The check

`MVW=1` forms the specification's seven projections when a position is written and compares every answer with them (`mf_ref_check` in
`tb/mv_win_check.sv`); a difference stops the run. The nightly has it on the parser suites, `mv_stack_unit`, `mf_field_unit`, `dec_host_band` and
`dec_host_band_tpe2`. No answer differed:

| run | answers | with a vector | largest distance |
|---|---:|---:|---:|
| `mf_field_unit`, random | 482,356 | 296,240 | 31 |
| `mf_tall` frames 1-3, superblock 64, TE=2 / TPE=2 | 8,774 each | 5,423 each | 6 |
| `mf_tall128` frames 1-3, superblock 128, TE=2 / TPE=2 | 19,392 each | 12,081 each | 6 |
| small and Argon frames, frame edges | 2,975 | 2,113 | 4 |
| NocturneDance 4K frame 5 | 110,180 | 52,845 | 6 |
| TimeLapse 4K frame 5 (two clocks longer) | 136,223 | 127,299 | 8 |
| FoodMarket2 4K low-delay frame 6 | 209,913 | 184,944 | 5 |

Made wrong on purpose, all caught. `mf_field_unit`: distance capped, clip missing, answer a clock early, row index too short, wrong rounding.
`mv_stack_unit`: answer taken a clock early, zero context announced early, search ended early, `lower_prec` missing.

### Memory, gates, clock

- **Memory**, the bands of four engines at 4096 wide: 18.87 -> 2.03 Mbit. TPE does not change it.
- **Chip check** against K60-252, Nangate45, the decoder's parameters, the worse of two numberings:

| module | needed ns | kNAND2 |
|---|---:|---:|
| `mf_band` | 0.719 -> 1.496 | 4.0 -> 8.0 |
| `mv_stack` | 1.769 -> 1.755 | 63.0 -> 63.0 |
| `tile_syntax` | 2.182 -> 2.145 | 441 -> 443 |

  `mf_project`, at its defaults: 73 -> 21 kNAND2.
- **Multiplications in the whole decoder:** 24 before, all in `mf_project`; 15 now, three there and three in each of the four bands.
- **Vivado**, `tile_syntax` alone, TPE=2, default band depth (eight times the decoder's): UltraRAM 128 -> 32, LUTs 36,149 -> 34,329, DSP 28 -> 35 (all
  seven in `mf_band`), worst slack 4.864 -> 4.349 ns of 12, on the path from the CDF memory to the arithmetic decoder.
