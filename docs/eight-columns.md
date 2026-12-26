# Eight tile columns: eight engines, or four that take two tiles each (K60-179)

> **2026-12-25.** The two items under "Not done yet" are done: the netlist replay with `TPE = 2` gave 0 mismatches in all eight recordings (`pf_gateb27tpe2c.txt`), and eight-column streams decode bit-exact on the card ([4k60-budget.md](4k60-budget.md)).

Status 2026-12-24: design (b) was chosen and is built, in simulation. Four engines take two tiles each
(`tile_syntax`, `tile_engines`, `dec_top`, `dec_host` with `TPE = 2`), the host pairs the columns by coded size, and the
first 8-column 2160p frames are bit-exact through `dec_host` (section 13). An image is built with `build.sh --tpe 2`.
Not done yet: the gate-level replay with `TPE = 2` (recorded, running; its first try found a fault of the bench, BUG-72) and a run on the card.
Sections 1 to 9 are the pricing of 2026-12-18, before anything was built; where the build proved them wrong they say so.

## 1. The question

24 of the 31 YouTube 2160p AV1 streams sampled on 2026-12-01 are cut into 8 tile columns by 4 tile rows with 128x128
superblocks; two more are 8 columns by 1 row. The decoder has four tile engines and refuses a tile row with more
columns than engines (`tb/host_regs.py`: `"{len(tiles)} tile columns on a {te}-engine build"`). Level 5.1, the 4K60
level, allows no more than 8 columns (`third_party/spec/av1-spec.txt`, Annex A: `5.1 ... MaxTiles 64, MaxTileCols 8`),
so eight is the whole requirement for a 4K60 chip.

Two ways to get there:

- **(a) eight engines**, one a tile column, as the four are today;
- **(b) four engines, two tiles each**: an engine decodes one superblock row of its first tile, then the same row
  of its second tile, and so on down the tile row.

## 2. Short answer

| | (a) eight engines | (b) four engines, two tiles each |
|---|---|---|
| logic | +1.94 M NAND2 equivalents (10.69 -> 12.64 M, +18.2 %), +102,906 flip-flops (synthesised) | about the same as today: a second entropy state and the switch (not synthesised; section 6) |
| memory | +51.75 Mbit of SRAM (273.9 -> 325.7 Mbit, +18.9 %) (synthesised) | +1.5 Mbit (a second working CDF set an engine), or +4.8 Mbit with the row store doubled |
| clocks per frame | the busiest column's work is the floor: 16 to 33 % of a frame's symbols on the five clips | the busiest pair's work is the floor: 27 to 36 % when the host pairs heavy tiles with light ones, 31 to 48 % with neighbours paired |
| what has to be built | TE = 8 is not a parameter change today: the host register map has room for four engines (section 5) | tile state kept per tile in the engine, column-ranged clears, the host's pairing; a redesign of the engine's control, no new datapath |

Recommendation (section 8): build (b), with the pairs chosen by the host from the tile sizes. Measured on today's
four-column clips, the four engines together do 1.9 engines' worth of work on the heaviest frame and wait the rest of
the time, so the engines we have are half idle; eight of them would be three quarters idle for 18 % more chip.

## 3. What the streams ask of the engines (the syntax model, no RTL)

`tools/ent_census.py` over the first 16 frames of five 8-column excerpts and of the two 4-column clips the budget
is measured on (atium `~/k179/census/ent_*.csv`, every run `rc=0`; reports `report.txt`, `pairing.txt`). A symbol
here is an arithmetic-coded symbol or a literal bit.

A tile row moves at the pace of its busiest engine, since reconstruction takes the columns of a superblock row in
order. So the engines' floor for a frame is the busiest engine's symbols, summed over the frame's tile rows. As a
share of the frame's symbols (mean over the 16 frames weighted by symbols / the largest frame):

| clip | tiles | symbols a frame: mean / largest | 8 engines | 4 engines, neighbours paired | 4 engines, paired by tile bytes |
|---|---|---:|---:|---:|---:|
| 7ZhdXgRfxHI (nature, 25 fps) | 8x4 | 824,128 / 5,934,162 | 17.2 % / 15.7 % | 30.7 % / 29.7 % | 27.6 % / 26.6 % |
| A2NO7BWFt8M (motorcycle POV) | 8x4 | 584,774 / 1,526,738 | 27.1 % / 28.3 % | 47.9 % / 51.9 % | 29.8 % / 30.5 % |
| LXb3EKWsInQ (Costa Rica, 10 bit) | 8x4 | 593,083 / 3,410,675 | 33.4 % / 31.8 % | 48.3 % / 44.8 % | 36.2 % / 35.5 % |
| P7yRYiBiV3g (music video) | 8x4 | 627,746 / 2,190,937 | 17.8 % / 16.3 % | 33.1 % / 30.6 % | 27.1 % / 27.1 % |
| Im7PaprUhqE (football) | 8x1 | 492,317 / 1,880,936 | 17.4 % / 16.1 % | 33.3 % / 30.2 % | 26.8 % / 26.9 % |
| 4thTTlsnjFo, as built | 4x1 | 620,481 / 4,035,556 | | 31.3 % / 28.1 % (four engines, one column each) | |
| taras-YGehldC-PA, as built | 4x1 | 579,936 / 1,312,418 | | 40.0 % / 34.8 % (four engines, one column each) | |

"Paired by tile bytes": per tile row the eight tiles sorted by their coded size, which the host reads from the tile
group before any decoding, the heaviest with the lightest. The lower bound for four engines is 25 %.

Read:

- The 8-column excerpts carry about as many symbols a frame as the 4-column clips (0.49 to 0.82 M against 0.58 and
  0.62 M; largest frame 1.5 to 5.9 M against 1.3 and 4.0 M).
- Columns are unequal: on two of the five clips one column of eight holds 27 to 33 % of the frame, so eight engines
  do not halve the busiest engine's load there. In that clip's tile rows one engine is the long pole whatever
  the count.
- Four engines with the pairs chosen by size carry a busiest-engine load of 27 to 36 %, no more than the busiest
  engine carries today on the two 4-column clips (31 and 40 %). With neighbours paired it is 31 to 48 %.

## 4. What an engine does today (whole frames, the RTL, with the K60-202 stores)

Whole 4K frames of 4thTTlsnjFo in the card's form on main `baeee60` (`bin/whatif_frame.sh --card ... TS_PERF_SYN=1`,
against u200-bec90-baeee60's counters), each engine's clocks from `syntax.csv` summed over the frame
(`~/k179/engine_frame.py`; the partition of `tools/syn_engines.py`). Logs in atium `~/openav1-wt-k179/logs`.

| frame | symbols | clocks to the last tile done | engine | work | waiting for reconstruction | palette hold | done | work clocks a symbol |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 0 (key frame) | 3,464,028 | 9,561,191 | 0 | 26.4 % | 62.1 % | 8.7 % | 2.9 % | 3.39 |
| | | | 1 | 22.0 % | 63.2 % | 5.3 % | 9.6 % | 3.19 |
| | | | 2 | 28.3 % | 52.7 % | 14.6 % | 4.4 % | 2.98 |
| | | | 3 | 33.4 % | 50.5 % | 12.0 % | 4.2 % | 2.77 |
| | | | all four | 1.10 engines' worth | | | | |
| 1 (the clip's largest) | 4,035,556 | 6,550,468 | 0 | 48.0 % | 43.3 % | 0 | 8.7 % | 3.27 |
| | | | 1 | 43.6 % | 47.0 % | 0 | 9.5 % | 3.19 |
| | | | 2 | 49.1 % | 35.3 % | 9.4 % | 6.3 % | 3.08 |
| | | | 3 | 51.8 % | 41.6 % | 0 | 6.6 % | 2.99 |
| | | | all four | 1.93 engines' worth | | | | |
| 2 | 1,129,289 | 3,392,869 | 0 | 42.5 % | 40.0 % | 0 | 17.6 % | 6.00 |
| | | | 1 | 45.1 % | 38.1 % | 0 | 16.8 % | 6.21 |
| | | | 2 | 46.0 % | 38.0 % | 0 | 16.0 % | 5.92 |
| | | | 3 | 55.9 % | 15.2 % | 0 | 28.9 % | 5.00 |
| | | | all four | 1.89 engines' worth | | | | |

Each run ended `TESTS=1 PASS=1 FAIL=0` (picture identical to the model) and `ramq ... rc=0`; the clocks are the
`perf N clocks to the last tile done` lines (`engine_frames.txt` has the table as printed).

"Palette hold" is an engine stopped at a palette block until reconstruction has taken it (the open point of
docs/engines-side-by-side.md); this clip's key frame and one column of frame 1 have such blocks. "Waiting" is the
engine holding a finished transform block because its store, or reconstruction, has no room:
reconstruction is the limit in those clocks. "Done" is the engine idle with its tile finished while reconstruction
works through what is stored.

Read:

- On the clip's three heaviest frames the four engines together do 1.10, 1.93 and 1.89 engines' worth of work.
  None works more than 56 % of a frame, and each waits for reconstruction 15 to 63 % of it. The engines are not
  the limit of these frames; the card's budget says the same for the whole clips (`~/logs/chip-budget-bec90-baeee60.txt`, the row `syn gone ... 0.2 %` under "share of the clip's clocks" for
  both clips: reconstruction waiting for syntax is 0.2 % of each clip's clocks).
- An engine spends 2.8 to 3.4 work clocks a symbol on the two heavy frames and 5.0 to 6.2 on the lighter
  one, where block syntax (the wait for the MV stack) is a larger part of an engine's work.
- The card gives the busiest engine these many clocks a symbol (frame clocks on u200-bec90-baeee60 over the busiest
  column's symbols, `~/k179/census/card_vs_symbols.txt`): 8.35 on frame 0, 5.80 on frame 1, 8.97 on frame 2, 13 to 20
  on the first 16 frames of taras-YGehldC-PA, 27 and more on the light frames of 4thTTlsnjFo. An engine that had to
  do two such columns would need its clocks a symbol twice: 6.0 to 6.5 on frame 1, against the 5.80 the frame has.
  So on a frame like frame 1, pairing its two heaviest columns on one engine would make that engine the limit, by a
  few per cent; pairing a heavy with a light one would not (frame 1's columns are 23.8, 22.2, 25.9 and 28.1 % of
  the symbols; two engines with a heavy and a light column each carry about 50 % each, 3.2 clocks x 2.0 M symbols =
  6.5 M clocks, the frame's own length: no room to spare on two engines, half the frame to spare on four).

## 5. (a) Eight engines

**Gates and bits, measured.** The whole decoder synthesised for Nangate45 with `-G TE=8` on main `baeee60`
(`~/chip/decoder-nangate45-baeee60-te8`, `config.txt`: `params ... PK10=1 TE=8`), beside the standing four-engine run
(`~/chip/decoder-nangate45-13cd8b1`), `tools/chip_figures.py`:

    TE=4  total: logic 8533847 um2 = 10.694 M NAND2-eq, 531935 flip-flops, SRAM macros 273921424 bits (33438 kB)
    TE=8  total: logic 10084288 um2 = 12.637 M NAND2-eq, 634841 flip-flops, SRAM macros 325673600 bits (39755 kB)
    TE=4  u_ts | tile_engines | 1923.5 kNAND2 | 102797 FF | 51612912 SRAM bits
    TE=8  u_ts | tile_engines | 3850.7 kNAND2 | 205458 FF | 103225824 SRAM bits

So eight engines cost +1.943 M NAND2 equivalents (+18.2 %), +102,906 flip-flops and +51,752,176 SRAM bits (+18.9 %);
`tile_engines` doubles to 30.5 % of the decoder's logic. Both are the synthesised netlist before buffering.
The clock before layout does not move: the slowest path is again inside one engine (`g_e[7].u_ts/u_lr`),
`tile_engines` 368 MHz against 370 with four, `recon_top` 382 (the run was made without setup repair, as the
standing one; `repair_design: wns_ns -2.072` against `-2.221`).

One engine as built (chip run `~/chip/decoder-nangate45-13cd8b1`, `tools/chip_figures.py --depth 5` and
`mems.tsv`; main differs from 13cd8b1 by one counter register):

| | |
|---|---:|
| logic, `tile_syntax` | 452.5 to 453.1 thousand NAND2 equivalents, 23,814 flip-flops |
| memory inside `tile_syntax` | 12,325,052 bits |
| its store and event window outside it (`ev_store`, `rec_fifo`) | 578,176 bits |
| `tile_engines` beyond its four engines (stores' logic, windows, the arbitration) | 112.5 thousand NAND2 equivalents for four |

The 12.3 Mbit of one engine: motion information of the frame being decoded 5,832,704 (`mv_mem`, 89 bits x 65,536
4x4 units) and its two line memories 131,072; the motion-field band 4,718,592; the working and the default CDF sets
369,246 each; the coefficient store 507,904; the segment-map band 196,608; the neighbour contexts about 161,000; the
palette map 24,576. Most of it (10.9 Mbit) is in memories addressed by the position in the FRAME, sized for a tile
4,096 samples wide, because one engine must be able to take a whole 4K picture as a single tile (what software
encoders write by default). Eight engines carry eight such sets although eight tile columns together cover the
picture once.

**It is not a parameter change.** `TE=8` builds in simulation, and three whole-frame runs of it on the 8-column
excerpts all ended without a result (`~/openav1-wt-k179/logs/whatif-k179-te8-*.log`): two with
`AssertionError: ... frame 0 tile row 0: a tile FIFO dropped a push (overflow or a split write)`,
`TESTS=1 PASS=0 FAIL=1`, the third stopped by me after its byte positions had not moved for 50 minutes. The cause is in
the host register map (`rtl/dec_host.sv`, header): `0x060 + 4e` holds engine e's columns and `0x070 + 4e` its byte
FIFO status, so engine 4's column register is engine 0's status register. The engine select in `CTRL[25:24]` and
the host's mask `3 << 24` are two bits as well. None of the figures those runs printed is used here.

**What it would also need:** eight byte FIFOs and feeds in the host shell, reconstruction's turn-taking over eight
queues (in the RTL already, and it did not slow the clock above), and a place on the card: the U200 image is at 86.67 % of its UltraRAM
with four engines, so eight is a U250 build (K60-159).

## 6. (b) Four engines, two tiles each

Tiles are independent for entropy decoding, intra prediction and MV prediction, and an engine's large memories are
addressed by frame position. Two tiles of the same tile row cover different columns, so they can live in ONE
engine's memories side by side. What then has to exist once per tile, and where the switch is cheapest:

**Switch at the end of a superblock row of the tile.** At that point the left contexts are cleared anyway
(`blk_ctx`: `clear_left`, "superblock row start: coefficient contexts left := 0"), the partition stack is empty and
no block is in flight. What is still live per tile:

| state | size | as built | for two tiles |
|---|---:|---|---|
| working CDF set | 369,246 bits (1,501 rows x 246) | one in `cdf_store` beside the frame's defaults | a second working set, selected by a tile bit on the address: +369,246 bits an engine. No copy at a switch |
| arithmetic decoder | 70 bits (`msac`: rng 16, val 16, win 32, wcnt 6) | registers | a second copy, swapped at the switch |
| position in the tile's bytes | the byte FIFO of the engine in `dec_host` (2^10 words) | one an engine | one a tile: +4 FIFOs of 1,024 words, or the host refills one FIFO per row (it knows where a row ends only by decoding, so a second FIFO it is) |
| tile geometry, tile-done flag, the tile's row counter | tens of bits | registers | twice |
| above contexts, segment strip, MV and motion-field memories | 10.9 Mbit | frame-addressed | shared as they are |
| the row store (K60-202: events, block records, non-zero coefficients) | 1,063,936 bits | one first-in first-out store an engine | shared: see below |

(Corrected 2026-12-23: the table lacks CurrentQIndex with DeltaLF, 36 bits, and the loop-restoration references, 174
bits; the arithmetic decoder's state is 71 bits with its end-of-bytes flag; and `mv_mem`'s clear, next paragraph, needs no column
range. Section 10.1 is the list as built.)

Two clears are not column-ranged today and would wipe the other tile's state: `mv_mem` clears the written bits of
whole rows when a tile starts a superblock row, and `blk_ctx`'s tile-start clear of the level contexts is a valid
bit per word for the whole width. Both tiles of a pair start together, so the second is harmless; the first has to
take the tile's column range.

**The store needs no second copy.** Reconstruction takes the columns of a superblock row in order. If an engine
always decodes its lower column first, its events arrive in the store in exactly the order reconstruction will
want them (row r of the lower column, row r of the higher, row r+1 of the lower, ...), whichever two columns the
host gave it. That is what makes the pairing free to choose.

**Does a row of two tiles fit the store as built** (4,096 events, 512 block records, 16,384 non-zero coefficients)?
`tools/row_census.py` on the same 16 frames (`~/k179/census/rows_report.txt`; with 128x128 superblocks a row of an
8-column tile is the area of a 64-line row of a 4-column one):

| clip | one tile: largest row (events / block records / non-zero) | rows past the store | two neighbouring tiles: largest | rows past the store |
|---|---|---:|---|---:|
| 7ZhdXgRfxHI | 1,270 / 260 / 16,791 | 0.18 % | 2,486 / 518 / 32,242 | 5.24 % |
| A2NO7BWFt8M | 1,738 / 382 / 10,404 | 0 | 2,331 / 541 / 19,681 | 0.46 % |
| LXb3EKWsInQ | 1,492 / 370 / 18,696 | 0.37 % | 2,525 / 591 / 28,283 | 3.31 % |
| P7yRYiBiV3g | 1,636 / 367 / 9,351 | 0 | 3,242 / 721 / 17,709 | 1.10 % |
| Im7PaprUhqE (sb64) | 1,871 / 227 / 8,240 | 0 | 3,214 / 442 / 14,937 | 0 |

A row that does not fit makes its engine wait as it does today (slower on that row, never wrong). Doubling the
block-record and coefficient memories (1,024 and 32,768 entries, +834,560 bits an engine) holds every row of two
neighbours seen in these frames (the largest: 32,242 coefficients).

**Price.** Memory: +369,246 bits an engine for the CDF set, +1.48 Mbit for four (0.5 % of the decoder's 273.9
Mbit); with the store doubled +4.8 Mbit (1.8 %). Logic: a second `msac` state, the tile bit on the CDF address, the
column-ranged clear, four more byte FIFOs with their feed, and the switch in `tile_syntax`'s control. Not
synthesised then (section 12 has it now: +0.6 %); none of it is a datapath, and the engine's 453 thousand NAND2 equivalents are the yardstick it should
be a few per cent of. Clocks: a switch is the end of a row that the engine reaches anyway plus the swap of 70 bits;
with 8x4 tiles of 128-line rows an engine switches about 34 times a frame (17 superblock rows, two tiles). The cost that matters is the busiest
engine's load of section 3.

**Chip clock.** The engine's slowest path is in `u_lr` (370 MHz), and the
path into `cdf_store`'s read address is among the engine's long ones (docs/entropy-floor.md). A tile bit on that address is a wire, not a mux
level, when the two sets are one memory twice as deep. To be
checked per module before any merge, as every change is.

## 7. Not known

- **The clocks of an 8-column frame on either design.** No run of an 8-column frame exists: the TE=8 what-ifs
  failed at the register map (section 5), and (b) is not built. Section 3 gives the engines' floor from symbol
  counts, section 4 the clocks a symbol costs on 4-column frames; reconstruction's own time on these streams is not
  measured. The four 8x4 excerpts have neither CDEF nor loop restoration (their census lines on the Pi, e.g.
  `LXb3EKWsInQ_33.ivf: ... tiles 8x4 sb128 | loop filter 234/604 | cdef allowed 0/604 ... | restoration 0/604`),
  which the 4-column clips have, so reconstruction should have less to do on them; not measured.
- **Pace inside a tile row.** Section 3 sums per tile row. An engine runs at most one superblock row ahead, so a
  pair that is balanced over the tile row can still be lopsided row by row; the census per superblock row exists
  (`rows_*.jsonl`) but counts records and coefficients, not symbols.
- **Sixteen frames a clip**, all from the start of an excerpt (one key frame each). The largest frames are those
  key frames.
- The switch logic in gates, and its effect on the engine's clock: known since 2026-12-23, section 12.
- **Either design after layout.** All clocks here are before layout; 51.75 Mbit more of macros is also more area to
  route around.
- **Whether TE=8 decodes correctly once the register map has room.** Nothing here shows it does.
- **Six of 31 sampled streams are 8 columns of 64x64 superblocks or other layouts**; one such clip is in the census
  (Im7PaprUhqE).
- **Fewer than four engines.** The measured work (1.9 engines' worth on the heaviest frame) says three, or two with
  nothing to spare, might carry today's clips. Not priced: every 4-column stream would then need pairing too, and
  taras-YGehldC-PA has 37 and 35 % of its symbols in two neighbouring columns.

## 8. Recommendation

Build (b), pairs chosen by the host from the tile sizes.

- It is the cheap one by an order: about 1.5 to 4.8 Mbit and a control change, against +1.94 M NAND2 equivalents and +51.75 Mbit.
- It asks nothing of reconstruction's turn-taking, the frame memory, the filters or the card's size: four queues
  stay four.
- Measured, the engines have the room: the four do 1.9 engines' worth on the heaviest frame we have, and with the
  pairs chosen by size the busiest engine's share on the 8-column clips (27 to 36 %) is what it is today on the
  4-column clips (31 to 40 %).
- Where it loses to eight engines: a frame as dense as 4thTTlsnjFo frame 1 (1.63 clocks a symbol on the card) cut
  into eight even columns would be bound by an engine pair before it is bound by reconstruction, by the ratio of the
  two floors of section 3 at most (26.6 against 15.7 % on the densest key frame seen). Those are single frames at
  scene starts; the clock the clips need with a few pictures of head start is set by runs of ordinary frames, where
  the card gives an engine 13 clocks a symbol and more and it uses 3 to 6.
- The first step is a measurement, not the build: the engine's control with the tile bit in simulation on
  `tile_syntax` alone (`tb/test_tile_syntax.py` compares every block record and transform block with the model), two tiles of one 8-column tile
  row through one engine, clocks against the same two tiles one after the other.

If eight engines were wanted after all, the frame-addressed memories should first become one set per picture
instead of one per engine: that is where 10.9 of an engine's 12.9 Mbit are.

## 9. Where the evidence is

- atium `~/k179/`: `streams/` (five excerpts from the Pi's `~/projects/openav1-4k60/candidates-2026-12-01/`),
  `census/` (`ent_*.csv`, `rows_*.jsonl`, `report.txt`, `pairing.txt`, `rows_report.txt`, `card_vs_symbols.txt`), the
  scripts beside them (`census.sh`, `rows.sh`, `census_report.py`, `pairing.py`, `rows_report.py`, `engine_frame.py`,
  `mems_engine.py`, `card_vs_symbols.py`, `te8.sh`, `chip_te8.sh`).
- atium `~/openav1-wt-k179/logs/`: `whatif-k179-f0/f1/f2.log` with `-syntax.csv`, `-recon.csv`, `-perf.csv`;
  `whatif-k179-te8-*.log` (failed, kept for the failure).
- Chip figures: `~/chip/decoder-nangate45-13cd8b1` (four engines), `~/chip/decoder-nangate45-baeee60-te8` (eight).

## 10. Built: one engine, two tiles (2026-12-23)

`tile_syntax` with `TPE = 2` takes a second tile (`two`, `col_start_b` / `col_end_b`, a byte lane of its own) and changes
tile at the end of every superblock row: row r of the lower tile, row r of the higher, row r + 1 of the lower.
`TPE = 1` is the default and what `tile_engines` instantiates.

### 10.1 What an engine holds, and what a switch does with it

From the RTL of 066a8eb: every flip-flop and memory of the hierarchy as yosys elaborates it (atium
`~/k179/regs-tpe2/list.txt`), at the module's default sizes unless it says "in the decoder".

**Kept per tile: a second copy**

| state | module | bits | how |
|---|---|---:|---|
| working CDFs | `cdf_store` `mem` | 369,246 | one memory twice as deep, the tile the low bit of the address |
| SymbolRange, SymbolValue, bit window, bits in it, end of bytes | `msac` | 71 | second registers, exchanged by `tile_swap` |
| CurrentQIndex, DeltaLF | `blk_syntax` `cur_qidx`, `dlf` | 36 | the same |
| RefLrWiener, RefSgrXqd | `lr_syntax` `ref_w`, `ref_x` | 174 | the same |
| the tile's columns | `tile_syntax` `cs_q`, `ce_q` | 26 | one register pair, loaded from the ports of the current tile |
| position in the tile's bytes | outside the engine: a byte FIFO a tile | | section 13 |

Which tile, and where in it: `tile`, `two_q`, `sb_r`, `sb_c`. The row is common to both.

**Shared: addressed by the position in the frame, so two tiles never use the same entry**

| state | module | bits |
|---|---|---:|
| motion information of the frame | `mv_mem` `mem` | 5,832,704 in the decoder |
| its "written" bits, two copies | `mv_mem` `u_wl`, `u_wm` | 131,072 in the decoder |
| motion-field band, segment-map band (read only for the engine) | `mf_band`, `seg_band` | 4,718,592 and 196,608 in the decoder |
| above contexts: records, coefficient levels and their valid bits | `blk_ctx` `above_rec`, `a_lvl`, `al_ok` | 24,576, 24,576 and 192 |
| segment ids of this superblock row, and the last line of the one before | `blk_ctx` `seg_strip`, `seg_prev` | 98,304 and 3,072 |

Three writes cover the whole width. They are harmless because the two tiles go down the frame in step:

- `mv_mem`'s clear of the written bits is done once, at the lower tile's row. The rows it clears hold nothing either tile
  still reads. The second tile must not clear: it would wipe the row the first has just written (`mvmclr` in 11.2).
- `blk_ctx`'s clear of `al_ok` at the start: both tiles start there.
- `blk_ctx`'s copy of the strip's last line to `seg_prev` at a row end: in the other tile's columns it writes what is
  there already.

**Shared: queues in record order.** The coefficient queue (`coef_rd` `u_cq`, 507,904, and its pointers) and the four
colour-map slots (`pal_syntax` `cmap`, 98,304, and the slot counter `mslot`, which must not be reset when the second tile starts).
Outside the engine: `ev_store`, `rec_fifo` and the slot counters of `tile_engines`.

**The frame's:** the default CDFs (369,246), the headers, the scan ROM.

**Finished with the superblock row, nothing to do:** the left contexts, the palette colour caches, the partition stack,
`read_deltas` and `cdef_flags` (set at every superblock), the level map and stack of `coef_rd`, all of `mv_stack`,
`sym_seq`, and every pipeline register.

### 10.2 How the list is checked for completeness

`tb/tile_state.py` holds the list. With `TS_SCRUB` the bench stops the engine at every switch until it is still, checks that
the control registers are at rest, and overwrites every register NOT listed as kept with random bits (about 500 registers,
36,103 bits); the records must still be the model's. The registers are read from the RTL source, so one added later is
scrubbed until somebody lists it. Not covered: the read pipelines of the two band memories, and `coef_rd`'s stack
memory (`u_stk`, which the simulator does not expose).

Checked again on 6f72da8 (batch 27, with K60-211 and K60-221 in these modules): the scrub bench finds 517 registers
(36,306 bits), 87 checked at rest, and passes on its three streams.

## 11. Proof

`tb/test_tile_syntax.py` on `tile_syntax` alone with `TPE=2`. Every record and coefficient of a pair is compared with the
model's of the two tiles decoded alone, and both CDF sets are read back after it. With `TS_TWIN` each tile then goes alone through the
same engine, and every bit of its records, its coefficients and its symbols is compared with the pair's. Two fields are
left out where they mean nothing: a `cdef_idx` that is not valid, and palette colours past the palette's size.
Logs: atium `~/openav1-wt-k179b/logs/par/<run>.log`.

### 11.1 Two tiles in turn are the two tiles alone

All `TESTS=1 PASS=1 FAIL=0`. "Neighbours": tiles 0+1, 2+3; "ends": first with last.

| run | stream | pairs | symbols compared | clocks, pair | clocks, each alone, summed | switches |
|---|---|---:|---:|---:|---:|---:|
| `pair-8col` | Argon test10299 f4, test10570 f1, neighbours | 28 | 143,824 | 973,614 | 976,796 | 180 |
| `pair-8colE` | test10299 f4, test10291 f4, ends | 40 | 167,081 | 1,389,184 | 1,392,836 | 320 |
| `pair-ibc` | test2043 f0-1, test4984 f0 (palette, intra block copy) | 10 | 383,862 | 1,039,259 | 1,039,381 | 78 |
| `Bpair-lrdlf` | test1350 f0-1, test10111 f3 (loop restoration, delta q / lf, palette) | 6 | 143,033 | 461,754 | 461,932 | 52 |
| `Bpair-sb128` | test10444 f0 (128x128, palette), ends | 5 | 91,839 | 492,705 | 492,797 | 33 |
| `Breal-A2` | A2NO7BWFt8M f4 (8x4 tiles, 2160p), ends | 16 | 308,770 | 2,211,888 | 2,211,705 | 120 |
| `Breal-Im7` | Im7PaprUhqE f3 (8x1), neighbours | 4 | 186,387 | 1,452,716 | 1,453,649 | 268 |
| `Breal-LXb` | LXb3EKWsInQ f5 (8x4, 10 bit), neighbours | 16 | 133,931 | 1,459,438 | 1,457,230 | 120 |
| `Breal-A2key` | A2NO7BWFt8M f0 (key frame), neighbours | 16 | records only | 4,641,335 | 4,641,556 | 120 |
| all | | 141 | 1,558,727 | 14,121,893 | 14,127,882 | 1,291 |

Unequal tiles are in there: test10299 f4 has columns of 80, 64, 64, 224, 208, 128, 16 and 160 units of 4 samples in rows of 48, 32, 32, 16 and 42;
test10444 f0 has columns of 32, 32 and 8 in rows of 64, 128, 96, 288 and 6.

With the scrub: `scrub-lrdlf`, `scrub-8col`, `scrub-ibc`, `Bscrub-real2` (LXb3EKWsInQ f5), all PASS. With the bytes starved, so that the bit window
is not full at a switch: one byte every 61 clocks (`g60-good`, `g60-scrub`, `g60-ibc`) and every 301 clocks
(`g300-good`, `g300-good2`), all PASS. (At 301 clocks the bench's 100,000-clock watchdog first called a large block a hang; it now
grows with the starvation.)

The table is of 066a8eb. On the RTL as committed last (the same function, section 12) `c-pair`, `c-real` (LXb3EKWsInQ f5), `c-scrub` and
`c-gap` were run again, and on 066a8eb over `next` with K60-219's `lr_syntax` `mg-pair` and `mg-scrub`: all PASS.

**With one tile no clock changed.** 128 tiles (generated, screen content, inter streams) on 33712dc, on the new RTL with
`TPE = 1` and with `TPE = 2` and no second tile: the per-tile lines with the clocks are the same text in all three (3,543,948
clocks, `{base,one,two}-{plain,screen,inter}.log`).

### 11.2 The tests can fail

Each change was made in a copy; every one FAILED, at the state it breaks:

| change | first mismatch |
|---|---|
| `range`: SymbolRange not restored | restoration unit 1 of the first pair |
| `eosk`: end-of-bytes flag of the other tile kept | transform size, frame 0 tile 4+5 |
| `gapb`: a byte may be taken in the clock of the swap (`g60-mut`; needs the starved feed: it passed with a full one and at one byte every 13 clocks) | transform size |
| `cdf`: both tiles in one CDF set | transform type |
| `cdfcopy`: the second set not filled at the start | transform size |
| `lrref`, `lrsave`: restoration references not restored / not saved | `xqd` / Wiener coefficients |
| `qidx`, `dlf`: CurrentQIndex / DeltaLF not restored | `qidx` / `dlf` of a block record |
| `mvmclr`: the second tile clears the written bits too | motion vector |
| `left`: left contexts not cleared at a switch | coefficients |
| `palslot`: slot counter reset at the second tile | colour map |
| the kept list short of `ref_x`, `dlf`, `seg_prev`, `cq_wp`, `win` (scrubbed) | the same kinds |

One change passed and is no fault: restoring the end-of-bytes flag as 0 (`eos`). The byte lane holds `in_eos` as a level, so
the flag is set again a clock later.

## 12. Cost

Nangate45, before layout, `tile_syntax` as its own top at its default sizes (larger than the decoder's; good for before / after),
`tools/chip_figures.py`:

| | 33712dc | `TPE = 1` (066a8eb) | `TPE = 2` |
|---|---:|---:|---:|
| thousand NAND2 equivalents | 475 | 474.2 | 477.1 |
| flip-flops | 23,947 | 23,946 | 24,261 |
| SRAM bits | 87,634,108 | 87,634,108 | 88,003,354 |
| clock needed, ns | 2.332 (429 MHz) | 2.358 (424 MHz) | 2.380 (420 MHz) |

- **Two tiles cost** +2.9 thousand NAND2 equivalents (+0.6 %), +315 flip-flops and +369,246 SRAM bits an engine. Four
  engines: 12 thousand NAND2 equivalents, 1.48 Mbit, and outside the engine four byte FIFOs.
- **A switch costs no clocks** (table in 11.1: -0.04 % over 141 pairs, -284 to +610 a pair). The start of a tile row costs
  1,501 clocks more than with one tile, once: the default CDFs are copied into two sets.
- **The clock** is the open point: next table.
- The memory model gives every macro the same access time whatever its depth, so a CDF memory of 3,002 rows instead of 1,501
  shows no cost in these figures. A real macro of twice the depth is slower. Not measured.

**The clock on top of K60-219** (`next` 98b6ca1, where `u_lr` is no longer the longest path; scratch trees, not a merge).
ns needed by `tile_syntax`; "commuted" is the same RTL with the operands of one OR in `msac` exchanged, a change without meaning,
to see how far the flow wanders by itself. Figures in `logs/chipv.txt` and `~/chip/k179-ts-*`, `~/chip/k179-v`:

| RTL | tiles | as is | commuted |
|---|---|---:|---:|
| `next` | 1 | 2.259 (443 MHz) | 2.211 |
| `next` with 066a8eb | 1 | 2.400 (417) | 2.475 |
| the switch signals constant with `TPE = 1` | 1 | 2.323 (430) | 2.281 |
| **as committed**: the second tile's branches gone with `TPE = 1` | 1 | 2.314 (432) | 2.301 |
| `next` with 066a8eb | 2 | 2.498 (400) | |
| the switch signals constant with `TPE = 1` | 2 | 2.271 (440) | |

- With one tile the RTL as committed has, before mapping, the same number of every kind of cell as `next` (`~/k179/pre-nx`,
  `~/k179/pre-mg-gen`). 066a8eb had four small cells more.
- The two rows with two tiles are the same function and are 0.23 ns apart. So a difference of that size in this table is the flow, not the design,
  and `tools/chip_check.py`'s 1 % limit cannot judge this module from one run (since K60-221 it is 4 % on the worse of two).
- Every tree with this work came out slower than both runs of `next`, though. A small real cost with one tile is not excluded.
- The longest path always ends in the decoded symbol (`c_sym`), a register the switch does not write.
- All are above the 370 MHz the decoder is held to. The whole decoder was not synthesised; that is the figure to read before a merge.

## 13. The integration: steps 1 to 7 done, card and gate replay are left

Index everything outside the engine by **lane**: lane 2e + t is tile t of engine e, eight lanes for TE = 4 and TPE = 2.
Byte FIFOs and columns belong to lanes. The host chooses which column goes to which lane (that is the pairing), under one rule: lane
2e has the lower column of its pair. The hardware needs one thing more, the order of the lanes from left to right.

| step | files | what | size |
|---|---|---|---|
| 1, done 2026-12-24 | `tile_engines.sv` | `TPE` parameter; lane-wide ports for bytes, columns and CDF read-back; `two`, `col_*_b`, `rb_tile` to each engine | small, wiring |
| 2, done 2026-12-24 | `tile_engines.sv` | the arbiter walks lanes in column order, not engines: `cur` is a position in the order table. It moves on when the head is a superblock start of a later row (today's rule) OR one outside the lane's columns, since the next column may be in the same queue. `rc_col_start` / `rc_col_end` from the lane. An engine's last column of the last row ends with `exhausted`; its lower column there ends only by the new rule | the real change |
| 3, done 2026-12-24 | `rec_fifo.sv` | the look-ahead passes one superblock start of the same row (`sc_r`, `nb_sb`). With two tiles that can be the other tile's first superblock: it must stop at a change of tile | small, easy to miss |
| 4, done 2026-12-24 | a TE = 2, TPE = 2 bench of `dec_top` on 4 columns | every pairing; palette blocks in both tiles of a pair (slot counters across a switch); loop restoration. With TPE = 1 the clocks must equal today's | bench |
| 5, done 2026-12-24 | `dec_host.sv` | eight byte FIFOs with `eos` each; lane select in CTRL[26:24] (the header reserves [27:24]); lane columns and FIFO status at new addresses, eight words each, because 0x060 + 4e runs into 0x070 at the fifth (no register is decoded at 0x300 to 0x3FC today); one register for the order; `SV_ENG` and the read-back select a lane; TPE in CFG's free bits | medium, registers |
| 6, done 2026-12-24 | `dec_top.sv` | port widths; `win_unsup` refuses more than TE x TPE columns instead of TE | small |
| 7, done 2026-12-24 | `tb/host_regs.py`, `tb/dec_host_tb.py` | up to TE columns: as today, on lanes 2e. More: sorted by coded size, heaviest with lightest, lower column to lane 2e; the push loop over lanes; the context tile's lane for the CDF save | medium |
| 8, in part | suites, chip check, card | `dec_host` with TE = 2, TPE = 2 on 4 columns, then TE = 4, TPE = 2 on the 8-column excerpts (`~/k179/streams`); the whole-decoder synthesis; the image's block RAM for four more CDF sets and FIFOs is not checked | runs |

### Steps 1 to 4 and 6 as built (2026-12-24)

**The arbiter's rule** (`tile_engines.sv`). `lane_order` lists the lanes from left to right; 0 means as numbered, which is
what `TPE = 1` and an unconnected port give. Reconstruction leaves a lane when the head of its engine's queue is

- a superblock start of a later row, or
- (`TPE = 2` only) a superblock start of the same row at or beyond the lane's end column, or
- gone for good (the engine is done and its queue empty),

and goes to the next lane in the table that is in use and whose engine still has something. It waits, as before, until the
superblock in hand is finished.

**The look-ahead** (`rec_fifo.sv`) passes a superblock start only if it is of the same row AND the same tile.

**The order needs its own check.** A build that ignored the table and walked the lanes as numbered gave right pictures:
tiles do not see each other before the filters, and those wait for the whole row. So the simulation stops on a superblock
out of raster order, on one outside the lane's columns, on a block taken early from outside them, and on a table that is
not left to right or complete.

**The wait for the next head is next to nothing.** 3,393 hand-offs in 579 tile rows (37,245,722 clocks) waited 1,210 clocks
in total; 18 rows waited at all, the longest wait was 114 clocks (test98, frame 0). These are small pictures (up to 1000
pixels wide); at 2160p there was no wait at all in the tile rows measured (steps 5 and 7 below).
Reason, from the code: an engine puts the start of a superblock into the queue before it decodes it. Why a few rows still
wait was not traced. In every wait the next lane had an event ready, so a mark would save them, all of 0.003 %.
The end-of-row mark was not built.

**The bench** (`tb/test_dec_pairs.py`) decodes each tile row once for each pairing and compares the picture and each lane's
CDFs with the model. It fails, on the pictures alone, without the new-column rule and without the look-ahead's stop.
Suites: `dec_top_pairs_screen`, `_inter`, `_tall`, `_limit`.

**With `TPE = 1`** the simulated time of every log line equals that of 17b163d on all fourteen
runs compared: ten of `dec_top` and `dec_host` with one, two and four engines on the existing benches, four of the new
bench with one column a lane.

### Steps 5 and 7 as built (2026-12-24)

**Registers with `TPE = 2`** (`rtl/dec_host.sv`'s header has the full list). With `TPE = 1` the map, CFG and the clocks are as before.

| register | with `TPE = 2` |
|---|---|
| CFG[31:28] | `TPE` - 1 |
| CTRL[26:24] | the lane that bytes, end of stream and the CDF read-back go to |
| 0x038 TILE_ENG | a bit a lane |
| 0x300 + 4l | lane l's columns, as 0x060 with one tile an engine (0x060 and 0x070 read 0) |
| 0x320 + 4l | lane l's byte FIFO, as 0x070 |
| 0x340 LANE_ORDER | the lanes from left to right, a nibble a place; 0: as numbered |
| 0x720 SV_ENG | a lane |

Columns, order and mask must stand still from the clock before the start until the tile row is done. The simulation stops
on a write to them in between.

**Pairing** (`lanes_of` in `tb/host_regs.py`). Up to `TE` columns: column c on lane `TPE` * c, one tile an
engine, as before. More: sorted by coded size, the heaviest with the lightest, and the lower column of a pair on lane 2e.
`tools/host/test_lanes.py` checks it on 12,000 random rows of 1 to 8 columns against the best of all pairings, and the
register traffic of 440 tile rows. `tools/host/hostlib.c` pushes into the lane CTRL selects and has no loop over lanes: no change.

**The first 8-column 2160p frame**: A2NO7BWFt8M frame 0 (key frame, 212,202 tile bytes, 8 x 4 tiles, 8 bit), `dec_host`
with `TE = 4`, `TPE = 2` and the chip's options: identical. It has neither CDEF nor loop restoration, and the memory model was
gentle (latency 32, no stalls).

| tile row | superblock rows | clocks from start to done |
|---|---:|---:|
| 0 | 5 | 1,224,898 |
| 1 | 5 | 1,117,314 |
| 2 | 5 | 691,660 |
| 3 | 2 | 233,453 |

First start to last done: 3,294,245 clocks. 132 hand-offs between lanes waited 0 clocks.

The first 8-column inter frame, frame 4 of the same clip (34,451 tile bytes, 6,039 inter blocks), is identical too: 811,496,
795,666, 739,493 and 212,935 clocks, 2,586,665 from first start to last done, again no wait at a hand-off.

**The model is slow at 2160p**: 3.5 minutes for this frame, and a run that asks for frame n has the model decode every
frame before it. Two earlier runs asked for frames 4 and 5 of a 500-frame file and were stopped before their first tile row.

**Planted faults.** Order register ignored, order written during a row, columns written during a row: the simulation stops.
The CDF save from a wrong lane passed two one-frame pictures and fails on te4_tall frame 0 (saved CDFs differ). End of
stream given to every lane at once passed three pictures with the 1024-word byte FIFOs, because the host keeps them
filled; with two-word FIFOs (`FIFO_LW=1`) the tile row stands still. The nightly suites `dec_host_lanes_gen` (two-word
FIFOs) and `dec_host_lanes` (te4_tall) are the two that see these; `host_lanes_unit` is the pairing.

**Chip synthesis** (nangate45, before placement, against 17b163d):

| module | needed ns | k NAND2-eq | flip-flops |
|---|---:|---:|---:|
| `rec_fifo` 17b163d / now | 1.368 / 1.427 | 16 / 16 | 1,110 / 1,111 |
| `tile_engines` TE = 4, 17b163d | 2.207 | 2,002 | 102,725 |
| `tile_engines` TE = 4, `TPE = 1` | 2.165 | 2,003 | 102,739 |
| `tile_engines` TE = 4, `TPE = 2` | 2.140 | 2,018 | 104,125 |

The worst path stays inside the engines. The arbiter's own logic, with the walk through the lane table, needs 1.314 ns at 17b163d,
1.386 with `TPE = 1` and 1.561 with `TPE = 2`. `TPE = 2` adds 1.48 Mbit of memory.

The whole decoder (`bin/chip_synth.sh decoder --no-repair-timing`; path group clk, `tools/chip_ends.py`, as the scoreboard reads it):

| | 17b163d | `TPE = 1` | `TPE = 2` |
|---|---:|---:|---:|
| worst path, ns (MHz) | 2.553 (392) | 2.553 (392) | 2.560 (391) |
| where it ends | `u_rc` `u_ws` (warp setup) | the same path | `u_lr` `u_ab1` (loop restoration) |
| `u_ts` own logic (arbiter, lane table), ns | 1.799 | 1.791 | 1.705 |
| `dec_host` own logic, ns | 1.423 | 1.505 | 1.423 |
| NAND2-equivalents, M | 7.858 | 7.862 | 7.885 |
| flip-flops | 381,146 | 381,160 | 382,795 |
| memory macros, Mbit | 274.30 | 274.30 | 275.91 |

Neither of the two worst paths is in logic this work touched; the 0.007 ns between them says nothing about `TPE`.
`sta_summary.txt` gives -1.736 ns for 17b163d. That is a path of the double clock against half the period (it needs 2.236 ns); adding
the full period to it, 2.736 ns, is wrong.

### Step 8: image, memories, gate (2026-12-24)

**Image.** `fpga/u200/build.sh --tpe 2` (default 1), for both cards. `TPE` is named in the configuration line and the `decoder:` line
only when it is 2. With the default, the command and all inputs of `build.tcl` equal those of 17b163d but for one new variable,
`U200_TPE=1`; the block design differs by the new parameter of `dec_host_v`, at 1. `--bd-only` passes for the U200 at 1 and 2 and the
U250 at 2. The host needs nothing more: `identify()` reads `TPE` from CFG and `window_ok` then takes eight columns.

**Memories** (Vivado out of context, xcu200, `TE = 4`, the image's options):

| | `TPE = 1` | `TPE = 2` | more |
|---|---:|---:|---:|
| `tile_engines` block RAM tiles | 312 | 366 | 54 (13.5 an engine, the second CDF set) |
| `dec_host` byte FIFOs, block RAM tiles | 4 | 8 | 4 |
| URAM | 192 | 192 | 0 |
| LUTs, both together | 188,933 | 203,069 | 14,136 |
| LUTs as memory | 18,296 | 18,296 | 0 |

Added to the routed images of 17b163d:

| card | block RAM | URAM | LUTs |
|---|---|---|---|
| U200 | 1605.5 -> 1663.5 of 2160 (74.3 -> 77.0 %) | 86.7 %, unchanged | 53.5 -> 54.7 % |
| U250 | 1605.5 -> 1663.5 of 2688 (59.7 -> 61.9 %) | 65.0 %, unchanged | 36.6 -> 37.4 % |

It fits both. The U200 is the tighter one: its three dies hold 69, 74 and 80 % of their block RAM today. Timing is not predicted by this.

**Gate-level replay.** `PFOPTS="--tpe 2"` makes `bin/gate.sh` build the decoder with one engine of two columns, and adds two Argon
streams with rows of two columns (test8776_5417_882, 8 and 10 bit; test2514, 10 bit). It stops if no recording starts a row on lane 1.
The rerun b27tpe2b (de361b0: 6f72da8 with the bench's fix) has all
eight recordings, 13 tile rows with a second lane and the once-failing frame 6 among them; the netlist replay is still
to come (`~/measure1080/pf_gateb27tpe2c.txt`, the same commit, synth and recordings with the older Verilator suite: the new one cannot build the netlist): nothing has been replayed with `TPE = 2` yet.

**What the first full gate found (BUG-72): a fault of the bench.** Gate b27tpe2 on 6f72da8 stopped in the recording of test8776: frame 6
differed from the model in 18,709 samples. It is not the pairing: `TE = 2, TPE = 1` on main (17b163d) gives the same samples.
Frame 5 is a super-res picture (91 -> 181) and frame 6 reads it. `test_dec_host_inter` upscaled it a second time before the model used
it as a reference; the RTL reads its own flushed picture, which is right. With the bench mended, the model's 18 shown frames are all in
dav1d's output; before, 7 were not. No suite and no gate stream had an inter frame that reads a flushed super-res picture;
`dec_host_superres_ref` and `dec_host_superres_ref8` do.

**A tile row that stands still** now fails with its name: the bench's two watchdogs give the lanes and the bytes pushed, and
`dec_host_lanes_gen` sets them to 64,000 clocks without a freed FIFO word (`TS_IDLE_MAX`) and 256,000 clocks after the last byte (`TS_DONE_MAX`). The planted
end-of-stream fault fails in two minutes. (The default, 6.4 M clocks, would also have named it, after hours.)

**Card run.** `bin/ctc_card.sh --card u250`: the 16 streams of the AOM test set that a four-column image refuses.

Still to measure: 8-column frames on the card; whether the row store must be doubled (section 6: 0.2 to 5 % of the
rows of two neighbours do not fit); pairing by size against neighbours.
