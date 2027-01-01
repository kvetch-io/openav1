# Removing fb0: reconstruction reads the filter chain's row store (K60-245)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

_Design note, 2026-12-25, on commit 32dbc94, branch `k60-245-note`. The product's RTL is unchanged; the branch adds
simulation-only checks._

> **Built, 2026-12-27.** All five steps are done (section 5: "Steps 4 and 5 as built"). fb0 in the text before that is the decoder of 32dbc94.

fb0 is the on-chip picture memory that reconstruction writes and reads back. `fc_rstore`, the filter chain's row store,
receives the same writes. This note says who reads fb0, whether the row store can answer each of them, and how to get there.

## Recommendation

**Do it, in the five steps below, with block copy (`allow_intrabc`) as a step of its own.**

- **It saves 42.5 Mbit** if it follows the three-row step (K60-243), 70.8 Mbit against the decoder as built. The row store
  does not grow.
- **Every reader except block copy reads only the superblock row being reconstructed.** In every simulated frame the row
  store gave the same samples in the same clock, and the chain was never in the same quarter of it. No stall is needed.
- **Block copy is the riskiest reader.** It reads older rows and it meets the chain. It needs a rule for old rows (from
  DRAM), a hold at the start of a superblock row, and a one-clock pause of the chain when both want the same bank.
- **One thing is not known: the clock.** The read path ends in a wider selection than fb0's and there is no spare clock in
  it. Run the chip check on step 2 before going on.

## 1. Who reads and writes fb0

Taken from the ports: `u_fb` in `rtl/dec_top.sv` has two read ports, one host port and four write ports.

- Read port 1 is tied to zero.
- The host port is dead in the product: `dec_host` ties `h_buf` to 1 (fb2). Only the `dec_top` testbenches use it.
- Read port 0 is `recon_top`'s `fb_re`. It has five sources, and they never collide (a `$fatal` checks this).

There is one reconstruction stage. The tile engines' events are merged into one stream in raster order before it, so
**the load on these ports does not grow with the number of engines**, and tile edges add no reader.

### Readers

| reader | state | samples | a clock | where |
|---|---|---|---:|---|
| Intra edges (also CfL's DC and the intra half of inter-intra) | `R_EDGE` | row above, up to w + h; left column, up to h + w; corner. All planes | 4 above, 1 left | the line above and the column left of the block |
| CfL luma | `R_CFL_L` | the luma under the chroma block, up to 32 x 32 | 16 | the same block |
| Residual add | `R_ADD` | the block's own prediction, all planes | 16 | the same block |
| OBMC and inter-intra blend | `ob_rd_v` | the block's own first prediction, all planes | 4 | the same block |
| Intra block copy | `fb_fetch` (until K60-255) | (w + 7) x (h + 7) around the source, all planes | 4 | same row at least 256 samples left, or any row above in the tile |

Every read is answered two clocks after its request. A write of clock t is seen by a read of clock t + 1.

### Things on the ticket's list that do not read fb0

- **Palette** only writes, one sample a clock.
- **Compound masks and wedge** blend from their own buffers. The wedge form of inter-intra uses the blend read above.
- **OBMC's neighbour predictions** come from reference pictures in DRAM, not from the neighbours' samples.
- **The picture window** (`FRAME_WIN`) is not a reader. It is the rule that a row's slot may be reused.
- **The line above a superblock row** already comes from `edge_line`. fb0 is read too, and its answer is dropped.
- **The chain** reads `fc_rstore`; **the flush** and later pictures use fb2 and DRAM.

### Writers

All go to fb0, `fc_rstore` and `edge_line` alike, in the same clock.

| writer | samples a clock |
|---|---:|
| Motion compensation | 4 or 8, or up to 16 in wide runs |
| Chroma lane | 4 or 8, chroma, beside the others |
| Intra prediction, CfL, residual add | up to 16 |
| OBMC, inter-intra and mask blends | 4 |
| Palette | 1 |

### A read nobody had listed

`fb_fetch` always fills the whole patch of the eight-tap filter: three lines above the source and four below, and the same
to the sides. A block copy needs none of that margin in luma, and one line or column of it at most in chroma. So it reads
**lines that are not reconstructed yet**, even in the row below the current one. Today this is harmless, because the
filter ignores them. With a row store in banks, those reads would touch the bank the chain is filtering.
The loader must skip the margin, as `ref_fetch` already does (`mc_trim`).

## 2. What each reader would read instead

| reader | source | still there, unfiltered? |
|---|---|---|
| Line above, at the top of a superblock row | `edge_line`, as today | yes, by design |
| All other edges, CfL, add, blend | `fc_rstore`, the current row's bank | yes: the chain never writes there |
| Block copy, rows still in the store | `fc_rstore`; the chain may be reading the same bank | yes |
| Block copy, older rows | DRAM through `ref_fetch`, as today for rows that left the window | yes, once flushed. Filters are off in these frames, so the flushed picture is the reconstruction |

**Deblocking cannot spoil a sample.** The chain reads the row store and writes only its own buffers and fb2.

**What the store keeps.** 256 luma lines: two superblock rows of 128 or four of 64. `hold_rs` already stops
reconstruction before it overwrites a row the chain still needs. (Since K60-266 it keeps the last 16 superblocks of 128 or 64 of 64, and the
hold goes by superblock: [column-chain.md](column-chain.md), section 12.)

**The port.**

- Each plane has one write and one read port today. The read port is the chain's: one 4x4 block a clock.
- Reconstruction needs a second read. Splitting each plane into **four banks of 64 luma lines** gives it one without a
  second read port on any memory. Reconstruction works in one row and the chain in earlier ones, so their banks differ.
- The layout fits. A line's 16 aligned samples sit at one address of the four column phases, which is what CfL and the add ask for.
- The timing fits too. The store registers its writes for one clock. If the read request is registered as well, the answer
  comes two clocks after the request, and write-then-read order is the same as fb0's. **No bypass is needed.**

**Why not a small superblock store.** It would need a left column, a line store and its own copy of the current block,
about 0.25 Mbit for a 128 x 128 superblock at 10 bits. Block copy would still need the row store's port. It adds a memory
and removes no work. It becomes interesting if the read path is too slow (section 6).

**Why `edge_line` stays.** It costs 0.2 Mbit. The line above a row lies in a bank the chain may be reading, and the
simulations show those meetings (table in section 4).

## 3. Bits

The standing 4K configuration: `FBX=12 FBY=12 FRAME_WIN=5 FRAME_WIN2=3 SB128=1 TE=4`, 4:2:0. Mbit = 1,000,000 bits. The
first column is the synthesis memory list of 6009c0a (`mems.tsv`); the others are computed from the parameters.

| store | as built | after K60-243 (3 rows) | after K60-245 | and 10-bit words (K60-247) |
|---|---:|---:|---:|---:|
| fb0 | 70.78 | 42.47 | **0** | 0 |
| `fc_rstore` | 18.87 | 18.87 | 18.87 | 15.73 |
| `edge_line` | 0.20 | 0.20 | 0.20 | 0.16 |
| total | 89.85 | 61.54 | **19.07** | 15.89 |

- fb0, a row: 128 lines x 4096 x 1.5 / 4 = 196,608 words of 72 bits = 14.16 Mbit. Only 48 of the 72 bits are used.
- If 10-bit words came first, fb0 would be 23.6 Mbit at three rows, and this ticket would save that instead.
- `fc_rstore`: 256 lines x 4096 x 1.5 samples x 12 bits (10 since K60-247). Banking splits it (luma: 16 memories a bank of 4096 x 48) and adds
  no bits. More, smaller macros cost more area a bit; that was not estimated.
- On the card fb0 is 240 UltraRAMs.
- fb0 also runs at twice the decoder's clock to get its ports. The banked row store does not. fb2 still does.

## 4. Clocks

Measured with the simulation-only checks of this branch, through `dec_host` with the standing options and four tile engines.
Every read of fb0 was also answered from the row store's own arrays, with the timing of section 2, and compared.

**Frames without block copy: no stall appears.**

- No sample differed, in any frame. No read fell outside the current superblock row, except those `edge_line` answers.
- The chain was in the same bank as reconstruction in **0 clocks**, again except for the `edge_line` reads.
- No write arrived in a block the chain had already read.
- So nothing in the schedule changes, and the clocks should be equal. Step 4 has to show that.

| frame | superblock | clocks | reads: edge / CfL / add / blend | `edge_line` reads that met the chain |
|---|---:|---:|---|---:|
| `inter_obmc_8bit` f0 (intra) | 64 | 322,168 | 26,087 / 0 / 11,800 / 0 | 57 of 1,780 |
| `inter_obmc_8bit` f1 (inter) | 64 | 32,055 | 19 / 0 / 2,332 / 664 | 0 |
| `inter_ii_8bit` f4 (inter) | 64 | 25,555 | 64 / 0 / 456 / 192 | 5 of 22 |
| `te4_tall_8bit` f0 (four tiles, intra) | 64 | 486,193 | 72,334 / 22,592 / 49,780 / 0 | 223 of 4,612 |
| `te4_tall_8bit` f1 (four tiles, inter) | 64 | 390,914 | 833 / 80 / 9,620 / 0 | 0 of 66 |
| `inter_wedge_8bit` f1 (inter) | 128 | 101,883 | 2,627 / 32 / 2,324 / 2,160 | 7 of 47 |
| `s128` (two tiles, intra) | 128 | 540,744 | 31,863 / 176 / 2,104 / 0 | 40 of 1,767 |

Also clean: Argon test7588_6663 and test8854 (all frames), `screen_8bit` f0 (palette). Two runs were cut short and count only for
their finished frames: `inter_obmc_8bit` (four frames; my run gave the test too few picture buffers) and `inter_ii_8bit` (five; I stopped it).

**Block-copy frames: two costs, and one gain.** `+ibc_rs` applies step 3's rule: rows still in the row store from the chip,
older ones from DRAM, and no superblock row starts before the row 2 (or 4) above is flushed. The pictures stay identical.

| frame | superblock | clocks today | with the rule | held for the flush | block-copy reads that met the chain |
|---|---:|---:|---:|---:|---:|
| `b64` 512 x 768 | 64 | 413,461 | 366,896 | 0 | 313 |
| `b128` 512 x 768 | 128 | 553,761 | 434,265 | 108,185 | 366 |
| `b128_t4` 1024 x 1024, four tiles | 128 | 1,520,229 | 1,218,012 | 309,733 | 129 |
| Argon test2602 f0, 348 x 423, allowed but no block uses it | 128 | 202,395 | 221,025 | 25,665 | 0 |

- **The hold is real at 128-pixel superblocks**: about a quarter of the clocks of these frames, and 9.2 % on a frame that
  allows block copy and never uses it. At 64 pixels it never acted here.
- **The frames that copy blocks still got faster.** The likely reason is that `fb_fetch` is slow: four samples a clock, and a third of its reads are the unused
  margin. With the rule, far fewer reads go through it. The row store can answer 16 samples a clock, so the loader can be widened in step 3.
- **The chain's pause is small**: at most one clock for each meeting in the last column.
- These streams were made for this test (repeated textures, almost only block copies). They exercise the reader; they do not
  represent screen content. The DRAM was the testbench's default model, not the card's, and the hold depends on it.

**The checks were tested too.** `+sh_fault=1` reads the store one clock early: it stops on a wrong left-edge sample in
`inter_obmc_8bit`. `b64` does *not* notice that fault, so block-copy streams alone are not enough. `+sh_fault=2` also checks rows
the store no longer has: it stops on overwritten samples in `b128`.

## 5. Steps

Each step leaves a decoder that passes everything. fb0 stays alive as the reference until step 4.

| step | change | proof |
|---|---|---|
| 1 | Merge the simulation-only shadow of this branch (run one nightly with it first: only the runs of section 4 have seen it) | It runs in every `dec_top` and `dec_host` suite. A read by an unlisted reader is fatal |
| 2 | Real second read port on `fc_rstore`, four banks a plane. Its data goes nowhere but the comparison. **Chip check here** | Shadow comparison. New `$fatal`: chain and reconstruction in one bank, outside block-copy frames |
| 3 | Block copy: skip the patch margin; old rows from DRAM by the store's depth (2 or 4 rows), with the hold; pause the chain (`lf_feed`'s `issue`) on a bank conflict | Still shadow-compared, because fb0 still has the rows. Pictures against the model |
| 4 | Reconstruction takes the row store's data. fb0 becomes a simulation-only memory, still compared | All suites. Clocks of frames without block copy must be **equal**, not close |
| 5 | Delete fb0 from synthesis, with `frame_mem_uram_w`, `frame_mem_uram_pc`, the window hold and its counter (`H_fb0_window`). `FRAME_WIN` becomes a yes/no | Nightly, netlist replay (gate), the new memory list |

**Step 2 as built, and its first clock figure (K60-254, 2026-12-25).** `fc_rstore` has four banks a plane and the read
port; the data goes to `dec_top`'s comparison only. For the clock, a throw-away branch (`k60-254-path`) has a top with
the whole of recon_top at the decoder's parameters, the store and `edge_line` (`rc_rs_top`). Nangate45, before layout, no
timing repair, the worse of two cell numberings. Beside it the same end points in the whole decoder of 32dbc94, where
the data comes from fb0:

| path, from the store's memory or select register | row store, as built (4ce5f99) | first version (d880894) | fb0 today |
|---|---:|---:|---:|
| -> blend result `ob_b_pix` | **1.974 ns** (1.926 / 1.974) | 2.270 ns | 2.122 ns |
| -> ipred's edge register `edge_data4_q` | 1.213 ns | 1.488 ns | 1.388 ns |
| -> the add's and CfL's registers | 0.635 ns | 0.827 ns | 0.698 ns |

1.974 ns is the worst path out of the store to anything; into the store the worst is 1.485 ns. In the first version one
select register drove every lane, and its buffers took about 0.55 ns. Now the selects are one-hot and registered with
the request, a copy a sample lane (768 flip-flops of 12 loads for the group of 4, 192 of 48 loads for the run of 16), and
the path starts in the memory. The copies are not logically identical (some inverted, some gated), because yosys merges identical
registers even with `keep`.

The slowest path of the whole decoder today is 2.454 ns, inside `itx2d`; the same path reads 2.307 ns in `rc_rs_top`, so a
figure of this top may grow by some 6 % in the decoder: 1.974 becomes about 2.10 ns. `recon_top` alone at 32dbc94 needs
2.295 ns, with the store around it 2.257 / 2.267 (2.307 in the first version). Not in these figures: wires, and a memory's size
(every macro answers in 0.305 ns, whatever its depth). The synthesis of the whole decoder is still to come.

By itself `fc_rstore` goes from 0.693 to 0.745 ns (the write enables' decode, now with the bank) and from 34 to 80 kNAND2-eq
of logic, 508 to 1,493 flip-flops (chip check of 4ce5f99 against 32dbc94).

Macro area at the assumption of docs/chip-layout.md (0.6 um2 a bit, 1,000 um2 a macro), bits unchanged at 18.87 Mbit:

| | macros before / after | mm2 before / after |
|---|---:|---:|
| one macro a sample lane, as the RTL is written | 192 / 768 | 11.52 / 12.09 |
| four lanes in one 48-bit macro with lane write enables | 48 / 192 | 11.37 / 11.52 |

**Step 3 as built (K60-255, 2026-12-26).** `ibc_fetch` replaces `fb_fetch`. fb0 still answers, and every read is compared.

- The loader reads 16 aligned samples a clock, no margin, a row while the row before is written. Reading any four
  neighbouring groups (point 2 below) is not built: a row that starts off a multiple of 16 can take one read more.
- `ibc_here` alone knows how deep the store is: it gives the first line still on the chip. Until K60-266 step E from the superblock size and the
  block's row, since then by superblocks, from the source's column too (docs/column-chain.md section 11).
- Rows older than that come from DRAM through `ref_fetch`, on the path inter blocks use, so a copy's planes can follow each
  other without waiting. A copy with rows from both takes the DRAM part first.
- **Only the copy that reads an old row waits for it** (`rows_out` in `recon_top`), not the whole superblock row as in
  section 4's rule.
- The loader gets its bank and the chain asks again the next clock (`bk_hold`, for every read of reconstruction since K60-257, docs/column-chain.md section 7).

Measured in simulation, card-like memory (`TS_AXI_LAT=32 TS_AXI_RATE=1.16`), pictures identical, no sample differs:

| frame | clocks before | with step 3 | in `B_MC_FETCH`, before / after | waiting for an old row to reach DRAM |
|---|---:|---:|---:|---:|
| `ibc_b64` | 406,363 | **170,004** | 285,581 / 30,813 | 640 |
| `ibc_b128` | 553,571 | **278,570** | 419,234 / 119,009 | 94,297 |

With the whole superblock row held, `ibc_b128` took 292,623 clocks, 108,188 of them held. The wait that is left is a third
of that frame.

**What the comparison catches** (planted faults, `+sh_fault=n`): 1 the store read a clock early; 3 `edge_line`'s reads left in when
the chain has their bank (fires in `inter_obmc_8bit`, not in `ibc_b128`, where they never meet); 4 the store taken for one
superblock row deeper than it is; 5 the chain not waiting for the loader. All four stop the simulation. Fault 4 first went
unnoticed: reads of rows the store has lost were only counted, and the picture came out right from fb0. Such a read is
fatal now in every build with a frame window. Fault 2 has nothing left to find in such builds, since the loader asks for no lost row.

**Next open point: waiting for old rows.** What the 94,297 clocks of `ibc_b128` are made of (243 requests waited; one reason
a clock, counted in simulation, `[ibcwait]` in `dec_host`; since K60-266 step E it knows three reasons only: the chain before the band, in the band, done with it):

| the copy waits because | clocks | share |
|---|---:|---:|
| the chain is still working on the band that holds its lines | 12,910 | 14 % |
| its lines are in fb2, but the superblock row is not released to the flush yet | 24,784 | 26 % |
| the row is released, the flush has not begun | 16 | 0 % |
| the flush runs and has not sent its last line yet | 15,908 | 17 % |
| its last line is sent, the flush goes on with the rest of the row | 40,428 | 43 % |
| the last clocks of the wait | 251 | 0 % |

So 69 % (the second and fifth lines) comes from the size of the pieces: the picture is released and counted by whole superblock
rows, while a copy needs only the lines down to its own last one. That is an upper bound for what smaller pieces could save: a line sent is not yet a line
in DRAM (up to 8 bursts are on their way), and copies would then meet other waits. "In fb2" is taken as 24 luma lines or more
before the end of the row. In `ibc_b64` the wait is 640 clocks, 494 of them on the fifth line.

**Real content has it too.** Frame 0 of `try-allintra4-ibc1.ivf` (3840 x 2160 desktop, 128 x 128 superblocks, 23,331 copies), the
standing 4K configuration, pictures identical, no sample differs:

| | clocks, card-like memory | clocks, slow memory (`TS_AXI_LAT=200 TS_AXI_RATE=0.5`) |
|---|---:|---:|
| before K60-255, five rows of fb0 | 15,853,479 | 18,523,254 |
| before K60-255, three rows of fb0 | 14,110,902 | 19,475,162 |
| **with step 3** | **8,529,835** | **11,793,482** |
| of these, a copy waits for an old row | 2,748,771 (32 %) | 2,674,210 (23 %) |
| of these, a copy waits for the block before it | 2,120,079 (25 %) | 4,352,506 (37 %) |

The split of the wait for old rows, card-like memory:

| the copy waits because | clocks | share |
|---|---:|---:|
| the chain is still working on the band that holds its lines | 776,587 | 28 % |
| its lines are in fb2, but the superblock row is not released to the flush yet | 523,148 | 19 % |
| the flush runs and has not sent its last line yet | 651,621 | 24 % |
| its last line is sent, the flush goes on with the rest of the row | 757,719 | 28 % |
| flush not begun, and the last clocks of the wait | 39,696 | 1 % |

The size of the pieces is 47 % of it here, 1.28 M clocks or 15 % of the frame, again an upper bound. Nothing is built for it.

**The gap between copies.** A copy waits until every block before it is finished. One reason a clock, the first ten of the
frame's 17 superblock rows, 16,978 copies, card-like memory (simulation-only counters on d70171f):

| the copy waits for | clocks | share | a copy |
|---|---:|---:|---:|
| transform blocks of the blocks before it | 842,981 | 57 % | 50 |
| their filter run and write-out | 393,148 | 27 % | 23 |
| their DRAM fetch (no row yet 71,766, rows coming 150,898) | 222,664 | 15 % | 13 |
| hand-over, loader | 20,267 | 1 % | 1 |
| together | 1,479,060 | | 87 |

That is 28 % of the 5.33 M clocks of these rows. A copy's own part is 40 clocks more, without its wait for old rows.

*What the run queue would save.* Copies would be issued as inter blocks are: the next one's set-up, fetch and filter run while the
one before is still in its filter or transform. The transform work itself stays, and the filter's words wait while the transform
stage writes (`mc_o_hold`). If everything else overlapped perfectly, a copy would cost its slowest stage, some 50 clocks for the
transform instead of 127. **That bounds the saving at about 1.3 M clocks in these ten rows, 25 %; it is a bound, not an estimate.** Part of it would
come back as waiting for old rows (1,535,453 clocks here already): a faster reconstruction reaches those copies earlier, while
the chain and the flush do not get faster. How much was not measured; the column schedule changes that part.

*What it would touch*, all in `recon_top` unless named:

1. `B_MC_INIT`: a block copy no longer waits for `prev_done`, the transform stage and `tx_pending_other`. It still has to when a block
   in flight is larger than 64 x 64: a source is at least five 64 x 64 blocks back (`ibc_valid`), so three smaller blocks never
   hold it, but the second or third 128 x 128 block back can.
2. The read port. The loader, the edges, the residual add and the blends share one, and today they never meet because the copy
   waits. The loader would have to give way, clock by clock.
3. `mc_ibad`, which greys the patch of a refused copy, is one flag for the block in hand. It would go with each patch.
4. Intra blocks keep waiting for everything before them, as today.
5. The proof exists: a source read before it is written is fatal in the comparison with fb0, by its tag. A planted fault for rule 1
   and a stream with 128 x 128 blocks before copies would be new. The arbiter sits before the row store's registered request; its
   effect on the clock is to be checked.

**Is it 16 samples a clock?** One read a clock, yes, but the blocks are mostly 8 wide, so a read brings 7.7 samples (2,417,072 in
314,092 reads). The block machine waits only 93,527 clocks for the loader.

**Does the start of a fetch dominate?** Not inside a copy any more: for `ref_fetch` to take a request it waits 136,644 clocks over
39,606 requests, 3.5 each, because the planes follow each other. But a copy still waits until the block before it is finished:
2,120,079 clocks, 91 a copy. The latency of that block's last fetch is in there, with its filter run and everything else it
still has to do; the counters do not separate them. Copies through the run queue (above) would work on this part.

### Step 3's block copy path: many small copies (K60-258)

Measured on the card, 2026-12-25 (main Claw): a 4K all-intra desktop clip with block copy takes 15.48 M clocks a frame,
against 6.93 M for the same pictures coded without it. 11.23 M of them are spent in `B_MC_FETCH`, on about 23,300 copies
a frame, 82 % of them 8 wide: **about 480 clocks a copy**, all planes. Step 3 replaces that loader, so it has to be
designed for this case.

**Where the 480 go** (read in `fb_fetch` and `recon_top`). A row of the patch costs 4 + groups read + words written,
one after the other, and a patch has h + 7 rows of w + 7 samples whatever the vector. The three planes go one by one.

**The design**

1. *No margin.* A whole-sample vector needs the block's own w x h samples (`mc_filt` has `trim` for it, used by inter
   blocks today). In subsampled chroma an odd luma vector gives half samples: then (w + 1) x (h + 1).
2. *16 samples a clock from the store*, and any four neighbouring groups, not only the aligned run: the four column
   phases are separate memories, so the phases left of the start take the next address. That is one increment on the
   registered request. An 8-wide row is then always one read. Its effect on the clock is to be measured.
3. *Overlap.* A row is read while the row before is written to the patch, up to 32 samples a clock (`HW8`'s write port).
4. *Small copies start fast.* Chroma's reads follow luma's without waiting for the luma patch to finish. `mc_filt` has
   two patch buffers, so two patches can be under way.
5. *The chain waits on a bank conflict* (`lf_feed`'s `issue`); reconstruction's reads go first.

**Clocks to fetch one copy, luma and both 4:2:0 chroma planes. MODEL figures, nothing here is simulated.** The mean over
all start columns; whole-sample chroma (half-sample chroma adds 2, 2 and 22 clocks).

| luma size | today's loader | row store, aligned runs only | row store, any four groups | DRAM, one plane at a time | DRAM, three planes in flight |
|---|---:|---:|---:|---:|---:|
| 8 x 8 | 428 | 36 | **31** | 137 | 67 |
| 16 x 16 | 768 | 69 | **59** | 169 | 104 |
| 64 x 64 | 4,824 | 519 | **495** | 434 | 355 |

- Today: (h + 7) rows of 4 + groups + words clocks. Checked against the card below.
- Row store: rows x reads a row, plus 5 clocks a plane to start and drain.
- DRAM: 37 clocks from a fetch's request to its first row, then 2 clocks a further row, 3 for rows 64 wide; with more than 16
  rows no faster than 16 rows a latency. The wait until an old row is flushed (`hold_ibc`) is not in it.
  **Checked in simulation** (K60-243, 2026-12-26; today's decoder, one plane at a time, the card-like memory
  `TS_AXI_LAT=32 TS_AXI_RATE=1.16`):

  | stream | plane fetches | rows each | request + latency | other rows | together | model |
  |---|---:|---:|---:|---:|---:|---:|
  | test10202 | 2,337 | 12.9 | 1 + 36 | 21.1 | 58.1 | 60.7 |
  | test10198_2305 | 42 | 16.5 | 1 + 35 | 30.0 | 66.2 | 68.0 |

  The latency is a setting of that memory model, taken from the memory twin (30.6 to 41.3 clocks a read,
  `bin/whatif_frame.sh`), not a result. Until this check the table used 48, the U200's figure of 2026-11-02, from before its
  DDR bridge. A chip's is not known.
- Not in any column: the filter run after the fetch, the other states of the block machine, and waits for the port or bank.

**Several DRAM copies in flight: the engine can, the block machine does not.** `ref_fetch` accepts a request as soon as its
address side is idle and has up to 16 rows on the way; every further 8 x 8 copy would add
some 37 clocks (its 16 rows), not 67. But
`recon_top` hands block copies over one at a time and waits in `B_MC_FETCH` for each plane. `B_MC_INIT` also waits
until the block before is finished. Inter blocks go through a run queue instead; block copies should too. AV1 allows it: a source
lies at least 256 luma samples behind the current superblock (docs/intrabc-window.md) or in an earlier superblock row, so
the last few blocks are never a source, unless one of them is larger than 64 x 64 (below). What limits it then are the two patch buffers and the 16 rows.

**A whole frame** (`tools/ibc_fetch_model.py`; frame 0 of `~/ctc/ivf-desk/try-allintra4-ibc1.ivf`, 3840 x 2160, 128 x 128
superblocks; the copies are counted by the syntax model, `tools/mc_census.py`, the clocks are the MODEL above with each
copy's own position). The store holds two superblock rows here. Of 23,331 copies **13,191 (57 %) reach older rows**, nearly
all of them (12,971) with every row.

| | from the store | from DRAM | together, M clocks |
|---|---:|---:|---:|
| today's loader (five rows of fb0), model | | | 11.07 |
| ... measured on the card | | | 11.2 |
| row store; DRAM one plane at a time, as today | 0.42 | 1.92 | **2.33** |
| row store; a copy's three planes in flight | 0.42 | 1.00 | **1.42** |
| row store; copies queued one behind the other | 0.42 | 0.61 | **1.02** |

The first line is within 2 % of the card's figure. Of the others only the DRAM time of one plane fetch is checked (above). **DRAM is now the larger part, so
three planes in flight belong in step 3. Copies through the run queue can be a later step**: they save another 0.4 M here.
With a latency of 48, 64 and 100 clocks the three row store lines are 2.77 / 1.60 / 1.20, 3.42 / 1.86 / 1.46 and
4.87 / 2.45 / 2.04 M: the queue saves 0.4 M at each, three planes in flight 0.9 M at 37 and 2.4 M at 100.
What could still change that order is the wait for an old row's flush (`hold_ibc`), which is in no line and which this clip will meet often.
It can be measured in simulation with step 3.

**Yes, steps 2 to 4 can be proven by a shadow comparison**: both stores alive, `$fatal` on the first sample that differs.

**The check that outlives fb0.** On this branch every sample in the row store carries a tag in simulation: the frame and
the line it was written for. A read of a sample with the wrong tag is fatal. It catches a sample that was overwritten and
one that is not yet written, without a second store. It does not catch a prediction read where the sum was due (same
tag); the comparison with fb0 does, and later the pictures.

**The tests that depend on fb0.** `TS_STAGE=recon` is the default of `tb/test_dec_top.py` and compares the *unfiltered*
picture, read from fb0 through the host port. Most `dec_top` suites and `dec_inter` use it. So a simulation-only
whole-picture memory has to stay in the harness (`FRAME_URAM=0`), or those suites lose their target. The harness also has
no flush to DRAM, so there block copy must keep reading old rows from that memory. **This means block copy's DRAM path is
proven only by the `dec_host` suites**, and they need the streams below.

**Suites that exercise each reader** (`tools/nightly.sh`)

| reader | suites |
|---|---|
| Edges, CfL, add, palette | `dec_top_small`, `dec_top_large`, `dec_host_gen`, `dec_host_gen_tall`, `dec_host_palslots`, `argon_features` |
| OBMC, inter-intra, wedge | `dec_host_inter`, `dec_inter` |
| Superblock 128, several engines | `dec_host_te4`, `dec_host_lanes`, `dec_host_band`, `dec_host_census15` |
| Block copy | `dec_host_inter_argon` (test47: pictures 52 wide, 180 high). **Too small.** Add `tb/vectors/ibc_b64.ivf` and `ibc_b128.ivf` of this study (512 x 768) and the tall Argon frames K60-243 runs |

### Steps 4 and 5 as built (K60-256)

**Reconstruction reads the row store only, and fb0 is not in the decoder any more.**

- **What is left of fb0** is a simulation-only `frame_mem` in `dec_top`. Every answer of the row store is compared with it, sample by
  sample; a difference stops the run. The `dec_top` benches read the unfiltered picture from it.
- **It answers nothing.** A block copy from a row the store has lost comes from DRAM. In any build, asking the store for such a row stops
  the run. The `dec_top` benches have no DRAM, so a stream with such copies runs through `dec_host`: Argon test8304 was the only one, and
  is now in `dec_host_ibc`.
- **`FRAME_WIN = 0` does not synthesise** any more; every other value builds the same decoder. A real yes/no switch would touch some
  60 lines of `tools/nightly.sh` and the gate, and is left for later.
- **The window's hold is gone.** For 64-line superblock rows it was `hold_rs` one clock later, for 128-line rows it was weaker. Block copies wait
  for their DRAM rows themselves (step 3). Counter 55 (`H_fb0_window`) keeps its index and reads 0 (since K60-266 it counts the hold by superblock, `H_superblocks`).
- **Removed:** `frame_mem_uram_w`, `frame_mem_uram_pc`, their two unit suites, `frame_mem_uram`'s plane classes. fb2 still needed `clk2x` (until K60-265; the clock went with K60-284).

**Clocks** (measured, `dec_host` as the chip but for `FBX=10 FBY=10 TPE=1`, card-like memory). Before is 7922405; step 4 is 200e226; step 5 is a80e6cc.

| stream | frames | before → after step 4, 5 and the blend split |
|---|---:|---|
| `ibc_b64`, `ibc_b128` (block copy) | 2 | 168,123 and 271,422: the same |
| OBMC, wedge, inter-intra, 10-bit masks | 12 | the same in every frame |
| warp, 128-line segments, Argon test8854 | 10 | the same in every frame |
| `te4_tall` (four tile engines) | 2 | the same in every frame |

All 26 pictures are identical. The window's hold had cost 7 clocks in one frame of `te4_tall`; without it the other holds take them.

One 4K frame with block copy (frame 0 of `try-allintra4-ibc1.ivf`, 23,331 copies, on 9da089f): picture identical, **8,503,030 clocks**, against
8,529,835 with step 3 alone. The 26,805 clocks are all in the copies' wait for a row to reach DRAM. The window's hold was 0 in the older run, so they come
from other changes between the two commits (probably the flush; not traced).

**FPGA** (measured, 4K, U250 part; before: the decoder's synthesis in image b32, ca21e6b; after: out of context, a80e6cc)

| | before | after |
|---|---:|---:|
| UltraRAM | 450 | 210 |
| block RAM tiles | 1,399.5 | 1,399.5 |

The store is block RAM (256 RAMB36 and 768 RAMB18). Its timing is met after synthesis; it has not been placed.

**Memory and gates of the whole decoder** (Nangate45 synthesis, 4K; before is ca21e6b, batch 32's image; after is 75362db)

| SRAM, Mbit | before | after | |
|---|---:|---:|---|
| fb0 | 70.78 | 0 | this ticket |
| fb2, the filtered picture's window | 42.47 | 42.47 | |
| `fc_rstore` | 18.87 | 18.87 | |
| tile engines | 11.00 | 11.00 | |
| the rest | 17.18 | 17.18 | |
| **total** | **160.30** | **89.52** | |

Logic went from 7.429 to 7.059 M NAND2 and from 369,545 to 333,153 flip-flops. fb0's own logic was about 364 kNAND2 and
36,384 flip-flops (its eight memories synthesised alone). The slowest path of the decoder needs 2.368 ns, 2.301 before. It is in the inverse transform,
whose RTL is the same; probably the mapping.

### The crossing from the row store to reconstruction (K60-256)

The store is far from reconstruction on the chip. [chip-floorplan.md](chip-floorplan.md) gives this crossing 0.94 ns.

**Measured** (Nangate45, block synthesis of `rc_rs_top`, no wires, two cell numberings, a80e6cc's RTL)

| from the store's memories to | endpoints | needs, memory delay by size |
|---|---:|---:|
| the OBMC and inter-intra blend | 48 | 1.99 / 2.06 ns |
| the intra edges (`ipred`'s input registers, last above sample) | 72 | 1.27 / 1.27 ns |
| block copy loader | 192 | 0.75 / 0.75 ns |
| CfL, residual add | 384 | 0.69 / 0.69 ns |

- With every memory at 0.305 ns the blend needs 1.89 / 1.95 ns (1.974 for the store of K60-254).
- The clock after the blend, which writes the result, had 0.28 ns of logic to the store and 0.48 to `edge_line`.

**Assumed** (the floorplan): 5.0 mm of wire at 0.14 ns/mm with 20 % detour = 0.84 ns, and 0.10 ns for skew. 4.1 of the 5.0 mm lie inside the
store's own array. The whole decoder was expected to need about 0.13 ns more than the block. Together 3.13 ns, over the 3.03 of 330 MHz.

**Built: the blend's last addition moved into the write clock** (75362db). Sum and carry are registered instead of the result.

- *Clocks:* none. The result is written in the same clock.
- *Hold:* the write is never stalled (`ob_wr_v` is up for one clock). The two registers load under the old register's condition, and
  simulation compares them with that register in every clock.
- *The arithmetic alone* (small tops, measured): 1.35 ns in the read clock before; 0.63 ns there and 0.76 ns in the write clock now. 8,676 and
  8,657 NAND2, 272 and 400 flip-flops.
- Registering the product instead leaves 1.14 ns in the read clock and costs 780 NAND2.

**Measured with the split** (the same block synthesis, memory delay by size, no wires, two cell numberings)

| | before | after |
|---|---:|---:|
| store's memories to the blend | 1.99 / 2.06 ns | 1.23 / 1.23 ns |
| with 0.94 ns for the crossing and the 0.13 ns above (computed) | 3.13 ns | 2.30 ns |
| `recon_top` alone, needed (`chip_check`) | 2.25 / 2.30 ns | 2.29 / 2.29 ns |
| `recon_top`, kNAND2 / flip-flops | 2,409 / 97,443 | 2,408 / 97,523 |

The intra edges now need the most of all readers, 1.27 ns, or 2.34 ns with the same two additions.

**In the whole decoder** (75362db, these paths timed alone, no wires): the store's memories to reconstruction need 1.24 ns with memory delay by size (1.13 with
every memory the same), against 1.23 (1.13) in the block. So the 0.13 ns added above for the whole decoder does not appear, and with the crossing it is
2.18 ns. The writes from reconstruction reach the store after 1.34 ns.

**Pictures and clocks of the split** (75362db against a80e6cc): 42 frames of eight streams, the same in every frame. Groups of four samples
blended in the seven that have such blends:

| | OBMC above | OBMC left | inter-intra DC | V | H | smooth | wedge |
|---|---:|---:|---:|---:|---:|---:|---:|
| 8 bit | 608 | 752 | 24 | 336 | 504 | 168 | 1,416 |
| 10 bit | 7,264 | 10,376 | 456 | 528 | 816 | 192 | 2,136 |

**Planted fault** (`+sh_fault=9`, the carry dropped): the comparison in `recon_top` stops the run at the first blend. With that comparison off, the
picture comparison catches it in the OBMC, the inter-intra and the 10-bit masks stream.

**What it was compared with**

| option | clocks | effect | |
|---|---|---|---|
| a register for every reader | one a transform block: 0.7 to 2.0 % of seven small frames (blocks counted, one clock each assumed) | crossing alone in a clock | not needed: the others already register the answer |
| the address a clock earlier | none for the add at best | the address would cross and reach the memory in one clock, about 3 ns (estimate) | moves the problem; edges would be read before the last block's samples are written |
| the store beside reconstruction | none | at most 0.15 ns (0.9 mm outside the array) | not enough by itself |

The store's port is unchanged: the answer still comes two clocks after the request. A column read (K60-274) can be added to it as before.

## 6. What could make it a bad idea

- **The read path's timing.** fb0 answers from an output register in the middle of the clock. The row store answers from a
  memory's output through a selection of 48 (4 banks, 4 lines, 3 planes) into the blend's multiplier and the edge
  preparation. Not measured. Ways out: a small store for the current superblock, or a third read clock, which would cost
  clocks in the add, the edges and the blend.
- **Block copy at 128-pixel superblocks.** Reconstruction waits at each row start until the row two above is in DRAM
  (section 4). A third row in the store would move the wait to
  three rows above. It costs 9.4 Mbit (7.9 at 10 bits), and its effect was not measured. I would not buy it now.
- **The later redesign by superblock columns** (step 7 of docs/chip-memory-size.md). There the chain works a few
  superblocks behind reconstruction *in the same row*, so banks by row no longer separate them. The banks would then have to
  go by columns. That is a change to one address function, but the proof of "never in one bank" must be redone.
- **The FPGA.** The card gets back 240 UltraRAMs, but the row store's block RAMs are cut into four, and chroma's small
  banks round up. Not built.

## What was read and what was measured

- **Read from the RTL:** the reader and writer lists, the hold conditions, the bandwidths, the ordering argument of section 2.
- **Computed:** all sizes except the "as built" column.
- **Measured in simulation:** section 4, on small frames through `dec_host` with the standing options at `FBX=10 FBY=10
  REF_RING=8`. No 4K frame was run. The whole-picture harness (`dec_top`, four generated
  frames, one of them 4:4:4) builds with the checks and passes; block copy was not run in it. Logs: atium `~/runs/k245/`.
- **Not measured:** the clock, the area of banked macros, a real screen-content clip with block copy.
