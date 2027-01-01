# The block record `blk_rec_t`: where its bits go, and a union of the exclusive fields (design note, K60-146)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

Status: **built** (5e4978b, 2026-12-02, "syn_pkg: the block record's four exclusive field groups in one 408-bit
shared space, 1,454 -> 638 bits"). `$bits(blk_rec_t)` is **638** at `MIW` = 13: the palette colours, the chroma unit
motion, the OBMC neighbours and the warp sums are the views of one packed union `rec_sh_t` (`blk_rec_t.sh`,
`syn_pkg.sv`). Read on 2026-12-17 in the chip flow's memory lists: the event window's `blk_q` is 32 x 638
(`rec_fifo`), the deep store's block memory 512 x 638 = 326,656 bits an engine (`ev_store` `u_br`, K60-202).

The rest of this note is the design note as written on 2026-12-01 (Ossipago run 18, worker A), before the union:
its counts, its 1,454 and its line numbers (branch `sf-swA`, base `5237f04`) describe the record as it was then
and are the reasoning for the change, not the present state.

## What the record is and what it costs

One record per block, written by the syntax engine (`blk_syntax`) when the block's syntax is complete, carried through
the engine's event queue (`rec_fifo`) and the engine arbiter (`tile_engines`) to reconstruction (`recon_top`) and to the
frame-state writer (`frame_state_w`). Before the union `$bits(blk_rec_t)` was 1,454 at `MIW` = 13 (`syn_pkg.sv:146-208`
of that base); it is 638 now.

Copies of it on the standing image `u200-k4bx80-3a22c6e` (TE 4), as read on 2026-12-01:

| copy | where | storage | count (as read) | source |
|---|---|---|---|---|
| `blk_rec` (output register) | `blk_syntax.sv:814`, `:1586-1601`, per engine | flip-flops | 1,453 FF and 951 LUT cells named `blk_rec` in engine 0 | routed `cells.tsv` of the image (`~/fork/footprint/k4bx80/`), grouped by name stem (`~/fork/swarm/A/lutstem.py`, `e0stems.txt`) |
| `blk_q` (queue) | `rec_fifo.sv:63`, per engine | LUT RAM, 32 deep | synthesis: `32 x 1454 \| RAM32M16 x 208` per engine; routed: 964 LUT RAM per `u_q` | `sys_host_0_synth_1/runme.log:9500` (Distributed RAM Final Mapping Report); `docs/footprint.md` census rows `g_e[*].u_q` |
| `b` (block FSM's block) | `recon_top.sv:199` | flip-flops | 1,111 FF named `b` | `cells.tsv`, stems of `u_rc` |
| `bq[0..1]` (by block parity) | `recon_top.sv:204` | flip-flops | 742 FF named `bq` (two copies; fewer than 2 x 1,454, so Vivado kept only the fields read through `bq` / `bt`; not broken down by field) | same |
| `e_blk_rec`, `h_blk`, `h_nb_blk` (TE-way choices) | `tile_engines.sv:116`, `:128`, `:135`, `:281`, `:286`, `:311` | LUTs | in `tile_engines` own logic (1,812 LUT in the census; not separable by name: the record mux nets are absorbed into the registers they feed) | `docs/footprint.md` |

`docs/footprint.md` (ranked reductions, item 2) gives 1,808 LUTs for `blk_q`; re-read on 2026-12-01 the image's
synthesis report gives 208 RAM32M16 (8 LUT sites each: 1,664) a queue and the routed census 964 LUT RAM a queue (the
head port's unused bits trimmed: only `frame_state_w` reads `ev_blk`). The source of 1,808 was not found.

## The fields

Bit positions are of the packed struct, MSB first (`syn_pkg.sv:146-208`, the order of `BLK_FIELDS` in
`tb/test_tile_syntax.py:34-43`):

| field | bits | position | set for |
|---|---|---|---|
| `r`, `c` | 13 + 13 | [1453:1428] | every block |
| `bsize`, `skip`, `seg`, `lossless`, `has_chroma` | 5, 1, 3, 1, 1 | [1427:1417] | every block |
| `ymode`, `uvmode` | 5, 4 | [1416:1408] | every block |
| `angle_y`, `angle_uv`, `cfl_u`, `cfl_v`, `use_fi`, `fi_mode` | 3, 3, 6, 6, 1, 3 | [1407:1386] | intra blocks |
| `txsz`, `qidx`, `delta_lf` | 5, 8, 28 | [1385:1345] | every block |
| `cdef_valid`, `cdef_idx`, `cdef_units` | 1, 3, 4 | [1344:1337] | first block of a 64x64 with CDEF read |
| `pal_y`, `pal_uv` | 4, 4 | [1336:1329] | palette sizes (0: none) |
| **`col_y`, `col_u`, `col_v`** | **96 x 3 = 288** | [1328:1041] | **palette blocks only** |
| `is_inter`, `intrabc`, `mv_row`, `mv_col` | 1, 1, 18, 18 | [1040:1003] | inter / block copy |
| `skip_mode`, `ref0`, `ref1`, `mv1_row`, `mv1_col` | 1, 4, 4, 18, 18 | [1002:958] | inter |
| `motion_mode`, `compound_type`, `interintra`, `interintra_mode`, `wedge_interintra`, `wedge_index`, `wedge_sign`, `mask_type`, `comp_group_idx`, `compound_idx`, `interp0`, `interp1` | 2, 3, 1, 2, 1, 4, 1, 1, 1, 1, 2, 2 | [957:937] | inter |
| `cmv_intra` | 1 | [936] | chroma of a sub-8x8 luma block |
| **`cmv`** | **304** (4 units x 76) | [935:632] | **inter, not block copy, 4 wide with ssx or 4 high with ssy, not someUseIntra** |
| **`obmc`** | **408** (8 entries x 51) | [631:224] | **`motion_mode` == OBMC** |
| **`ls`** | **224** (7 x 32) | [223:0] | **`motion_mode` == LOCALWARP** |

## Which fields exclude each other (by the spec)

- Palette colours (`col_y/u/v`): a palette is read only for an intra block that is not block copy (5.11.46
  palette_mode_info is reached from intra_frame_mode_info / intra_block_mode_info only, and not with use_intrabc).
- `cmv`: an inter block that is not block copy (`blk_syntax.sv` to_rbc, the condition into S_CMV:
  `is_inter_b && !use_ibc && hc && ((bw4 == 1 && ssx) || (bh4 == 1 && ssy))`), so a block 4 samples wide or high.
- `obmc` and `ls`: `motion_mode` OBMC and LOCALWARP; read_motion_mode (5.11.27) allows either only when
  Min(Block_Width, Block_Height) >= 8, so never together with `cmv`; one `motion_mode` value, so never together.
- So at most one of the four is non-zero in any record. One shared space of max(288, 304, 408, 224) = 408 bits instead
  of 1,224 makes the record 1,454 - 1,224 + 408 = 638 bits; the selector is already in the record (`pal_y | pal_uv`,
  the `cmv` condition from `bsize` / `is_inter` / `intrabc` / `cmv_intra`, `motion_mode`).

Smaller exclusions exist (intra-only `angle_*`, `cfl_*`, `use_fi`, `fi_mode`: 22 bits; the inter-only mode bits:
about 70) but are not worth a second selector.

## Every writer and reader, and what each would change

Writers:

- `blk_syntax.sv:1586-1601` (S_RBC): writes every field; `:1592-1594` zero `cmv` / `obmc` / `ls` when not in use
  (`syn_pkg.sv:193-206`: "zero otherwise"). A union writes one of the four (or zero) into the shared space by the same
  conditions. The zeroing muxes become one 4-way choice of 408 bits.
- `blk_syntax.sv:814`: `blk_rec <= '0` at reset (unchanged).

Carriers (no field knowledge; only `BW = $bits(blk_rec_t)` changes):

- `rec_fifo.sv:62-63`, `:88`, `:132`, `:136`: the queue is 32 x BW of LUT RAM with two read ports (`ev_blk` at the head,
  `nb_blk` at the look-ahead). 638 instead of 1,454 bits.
- `tile_engines.sv:116`, `:128`, `:135`, `:281`, `:286`, `:311`: the TE-way choices of `ev_blk` / `nb_blk` / `blk_rec`.
- `dec_top.sv:294-295`, `:520`: wires.

Readers that would change:

- `recon_top.sv:884` (B_MC_UNIT): `u = b.cmv[76 * k +: 76]`, used only when `mc_cmv` (`:857`: plane > 0, the 4-wide /
  4-high condition, `!b.cmv_intra && !b.intrabc`). Reads the union at the same offsets.
- `recon_top.sv:1117` (B_MC_OB): `e = b.obmc[51 * (...) +: 51]`; B_MC_OB is entered only from `:1099` with
  `b.motion_mode == 2'd1 && !b.intrabc` (and `:1093`, inside an OBMC pass). Reads the union; `e[0]` (valid) keeps its
  meaning since only an OBMC record reaches it.
- `recon_top.sv:1192-1193`: `warp_setup` takes `b.ls` on every block; `ws_mode` (`:826`) is 0 (LOCALWARP) only for
  `wl == 0 && b.motion_mode == 2'd2`. To check before building: that `warp_setup` in its other mode never looks at the
  `ls_*` inputs (with a union they carry palette / cmv / obmc bits of other blocks instead of zeros).
- `recon_top.sv:1467`: `pal_cols` from `bt.col_y/u/v`, used at `:1856` for palette pixels (`is_pal`, `:1460`). Note
  these are read through `bt` = `bq[tx_par]` (`:213`), the transform side's copy: with a union, `bq[0..1]` must keep the
  shared space (today Vivado keeps only the palette colours there), so the `bq` copies grow from 288 to 408 bits of
  that space (which of today's 742 `bq` flip-flops are palette colours was not read) while `b` shrinks by 816.
- `frame_state_w.sv:96`, `:99-110`, `:127-129` (via `ev_blk`): reads `r`, `c`, `bsize`, `seg`, `is_inter`, `intrabc`,
  `ref0/1`, `mv*`: none of the four fields; unaffected beyond the struct.

Test benches and models that pack or unpack the record (every one changes with the layout):

- `tb/test_tile_syntax.py:34-43` (`BLK_FIELDS`, shared as `TT.BLK_FIELDS`), `:51-87` (`pack_cmv`, `pack_ls`,
  `pack_obmc`), `:531`, `:570`, `:577-604` (the record compare: model values packed field by field, absent fields as 0),
  `:639-640`.
- `tb/test_dec_top.py:177`, `:191`; `tb/test_dec_inter.py:75`, `:163`; `tb/test_dec_host_inter.py:162` (ILA struct
  map for the twin: `u_dec/ev_blk`).
- `tb/tile_model.py:652`, `:676` (the model's record: `cmv`, `obmc`, `ls`), `:1340`, `:2354`, `:2390` (their producers):
  the model can stay field-wise if the bench packs the union.
- The gate-level replay compares records only through these benches' recordings (no separate packer found by grep of
  `tb/`, `tools/`, `bin/` for `BLK_FIELDS` / `blk_rec`).

## Measured now / to measure

Measured (above): per engine 1,453 FF + 951 LUT cells in `blk_rec`, 32 x 1,454 LUT RAM in `blk_q` (208 RAM32M16
synthesised, 964 LUT RAM routed); in recon_top `b` 1,111 FF and `bq` 742 FF. Not measured: what the union saves. The
before / after belongs to the change itself: OOC of `blk_syntax`, `rec_fifo` (DEPTH 32) and `recon_top` at the card's
parameters, and the suites `tile_syntax_plain`, `tile_syntax_screen`, `tile_syntax_inter`, `dec_host_inter`
(`inter_obmc_8bit.ivf`), `dec_inter_argon`, `dec_host_inter_argon` and one TE > 1 suite (`dec_host_census15`), with
the benches above moved to the new layout in the same commit.

## 1,024 records in less memory than 512 took (K60-291, 2026-12-29)

A record is cut in three. Nothing is derived or shortened: only nine bits nobody reads from the record go (`lossless`, `txsz`, `skip_mode`, `comp_group_idx`, `compound_idx`), and the fields only
intra blocks have (34 bits) lie over those only inter blocks and block copy have (100 bits).

| part | bits | where | what |
|---|---:|---|---|
| event payload | 54 | the event memory, whose word a block's event left empty | `qidx`, `delta_lf`, `c`, `bsize` |
| main word | 136 | 1,024 x 136 | `r`, `skip`, `seg`, `has_chroma`, `is_inter`, `intrabc`, `ymode`, `cdef_*`; the overlay; `xn`, the number of extension words |
| extension | 0 to 4 words of 120 | 1,024 x 120 | the shared space `sh` |

262,144 bits an engine, against 326,656 (512 x 638): **20 % less, 0.26 Mbit over four engines, for twice the plain records.** The event memory needs nothing: a 4:2:0 block has at least four events, so
4,096 events are at most 1,024 records.

| block | words | cut |
|---|---:|---|
| intra, block copy, plain inter | 0 | |
| palette: luma only / with chroma | 1 / 2 | from bit 0, 120 bits a word; `col_y` moves to the lowest place |
| local warp | 2 | the same |
| chroma of a block 4 wide or high: 1 / 2 / 4 units | 1 / 2 / 3 | the same |
| OBMC, 8 / 16 / 32 / 64 wide or high | 1 / 2 / 3 / 4 | neighbour k above and neighbour k to the left are a pair of 102 bits, a pair a word (from bit 120 k: the space is 462 bits for it, 408 before) |

### How often (the syntax model, `tools/rec_census.py`, first 8 frames of eight 4K clips)

Over the eight frames 0 to 7 % of the records need the extension in seven clips; `MINECRAFT` (screen) is the exception with 22 %, 0.45 words a record (chroma units and palettes). Single frames have more: the first inter frame has 15 and 16 % local
warp in two encodes of `NocturneDance`, 39 % in `FoodMarket2-aom-hi-sb64` (0.78 words a record, but only 4,202 records). No frame had OBMC. "Fewest records in a full store"
is 1,024 nearly everywhere and **555 at worst**, more than today's 512. The bounds by construction, for a store full of nothing else:

| blocks | words a record | records in a full store |
|---|---:|---:|
| 4x4, inter, 4:2:0 | 3 for the one in four that carries chroma (four units), 0 for the others: 0.75 | 1,024 (the main memory; the words would do for 1,360) |
| 4x8, 8x4, 4x16, 16x4 | 2 for one in two | about 1,020 |
| OBMC, 8 wide or high | 1 | about 1,020 |
| local warp; palettes with chroma; OBMC at 16 | 2 | 511 |
| OBMC at 32 / 64 | 3 / 4 | 341 / 256 |

So below today's 512 only by one record for warp and palettes, whose blocks have 64 pixels at least, and for OBMC blocks of 1,024 pixels and more.

### Rules

1. **Room.** A transform record is taken only with room for one more main word **and four more extension words**. An engine pushes at most one record between two transform records, so a record, once begun, always finds room for all of
   it. The engine stands at the transform record, exactly where a full store stops it today.
2. **A record is complete before anything behind it.** The first transform record behind a record waits until the record's last word is in. So no distance between records has to be assumed, and the record's register stands still
   for the words by the rule that is there already (it stands while a transform record waits).
3. **No deadlock.** Whatever is in the store is complete: a record by rule 2, and the transform records of all blocks before the one the engine stands in. Reconstruction can work off everything ahead of the waiting transform record,
   and that frees words. A store that has given everything away has room for four words, so the wait ends. **Proved** for the store itself (`tb/formal/ev_store_drain.py`, k-induction, any stream that keeps the contract, tile starts at any time, three small shapes): no push into a full memory, and a waiting transform record is taken after at most
   `EVQ_DEPTH + XRQ_DEPTH + 4` clocks in which the reader takes. That the reader takes is not in the proof: `rec_fifo` does while its window has room, and reconstruction works off what is complete.
4. **Out.** The words go straight into the window's entry (`rec_fifo`), one a clock, the last one in the clock the event itself is handed over: up to three clocks more than today for a record with four words, none for one with 0 or 1.
5. **A pair that is not there** is not written, so the window's entry has old bits in its place: `xn` stands in the entry and clears the pair's two valid bits at the output.
6. **Flush** (a tile starts, reset) clears both memories, the words still to come and the count of words handed over.

**On the card** `P_ext<e>` (PERF_SEL 120 + e, docs/pace-counters.md) counts the clocks engine e waited for the extension memory and for nothing else.

### Cases, faults and suites

| case | fault | caught by |
|---|---|---|
| extension full, main memory not | `xroom`: rule 1 counts one word instead of four | `ev_store_unit`, `dec_host_rec_ext` (extension of 8 words) |
| transform record right behind the record | `xdue`: rule 2 left out | `ev_store_unit` |
| length wrong for one kind | `xnobmc`, `xncmv`, `xnpal`, `xnwarp`: one word too few | `dec_host_rec_ext` |
| words of the next record taken for this one's | `xkhold`: the count of words handed over is not cleared | `ev_store_unit` |
| absent pair | `xmask`: rule 5 left out | `dec_host_rec_ext` |
| flush in the middle of a record | `xflush`: words still to come survive | `ev_store_unit` |
| the window's place for the fourth word is never written | `xplace` | `dec_host_rec_ext` |
| overlay read by the wrong kind | `kind`: block copy unpacked as intra | `dec_host_rec_ext` (its stream with block copy) |

`dec_host_rec_ext` fails unless every kind was sent and the extension was full with a transform record waiting.

### Measured (2026-12-29)

Frame 0 of two clips, simulated in the card's form, clocks of the tile engines (`T_tile_busy`), without K60-266's F1:

| frame 0 of | 512 records (197ee32) | 1,024 records (06e49e6) | |
|---|---:|---:|---:|
| `FoodMarket2-aom-rt-ld` | 5,881,627 | 5,719,099 | **-2.8 %** |
| `NocturneDance-aom-rt-ld` | 4,723,995 | 4,665,855 | **-1.2 %** |

The card (image b36, 512 records) counted the same 5,881,627 clocks for the first (5,881,489 in lists that leave out its `P_late`, 138). **The -4.0 % and -1.8 % given for these two frames earlier in K60-291 were measured on an old base** (3665b24, before
K60-286's faster engines) and no longer hold; that the faster engines are the reason for the smaller gain is likely, not tested. `FoodMarket2` stays above 5.5 M clocks.

No gain on frame 0 of `Crosswalk-aom-hi-sb64` (5,700,049 clocks) and of `Neon1224-aom-hi-sb64` (5,506,476): simulated with 1,024 records (d8ef43d), each takes exactly the clocks the card counted with 512.
Nor on the other three frames over 5.5 M clocks that were tried (512 records on the card, 1,024 simulated, `P_late` included): `TimeLapse-aom-hi-sb64` frame 0
7,170,664 and 7,170,664, `PierSeaSide-aom-hi-sb64` frame 0 10,783,773 and 10,783,773, frame 1 7,459,456 and 7,459,536. No engine waited for the extension memory in any of them.

Timing and size, Nangate45 by `tools/chip_check.py`, the worse of the numberings; before / after:

| part | commits | needed ns | kNAND2 |
|---|---|---:|---:|
| `recon_top` | 8fab5b5 / 766513d | 2.173 / 2.173 | 2115 / 2118 |
| `tile_syntax` | the same | 2.202 / 2.178 | 408 / 406 |
| `blk_syntax` | the same | 2.180 / 2.203 | 162 / 162 |
| `rec_fifo` | the same | 1.519 / 1.580 | 15 / 15 |
| `ev_store` | 197ee32 / d8ef43d | 0.826 / 0.967 | 1 / 2 |
| `pace_cnt` | the same | 0.856 / 0.791 | 6 / 7 |

`tile_engines` alone (two engines, memories with areas by their shape) is 120,700 um2 smaller, about 60,000 an engine; its slowest path, in `msac`, stays (2.446 / 2.447 ns in that run). The slowest path of `ev_store` starts at the
main memory's output: the record's number of words decides whether the next entry may go.

### Next to other work

- **K60-266** does not touch the engines' memories ("tile engines ... not touched"). Its F1 holds superblocks back; the engine waits in this store then.
- **K60-264 / K60-277:** 319 wires in two clocks become 190 in one and 120 in up to four more. The CDF read-back keeps the lower 64.
