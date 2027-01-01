# Damaged and hostile streams (AV1-21)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

Every stream the decoder had been tested with before this was valid. This is what a damaged one does, read from the
code at a3b6b67 and, where it says **simulated**, run. "Read" means read only: nobody has made it happen.
Sections 1 to 5 describe a3b6b67 and quote its lines. What has been changed since is in section 6.

The bench is `tb/test_dec_host_bad.py`: the whole decoder behind its register map, one frame with damaged tile data, then
an undamaged frame that must be bit-exact. Every wait has a limit (a hang is a line in the log, not a stuck run), and
every byte the decoder writes or reads in DRAM is checked against the areas the host gave it for that frame.
`tools/fuzz_streams.sh` and `tools/gen_stream.py` do not cover any of this: they make valid streams and skip the rest.

## 1. The worst one: giving a frame up spoils the next one, silently (simulated)

A soft reset (CTRL bit 0) resets the decoder but not the two engines that write to DRAM. Both are reset by `aresetn` alone:
the picture flush (`rtl/dec_host.sv:578`) and the frame-state / CDF writer (`rtl/dec_host.sv:709`). `HostDecoder.reset`
(`tb/host_regs.py`) pulses the bit and goes on; nothing waits for the engines. As long as every frame is waited for to its
end they are idle at that point. When a frame is given up (a timeout, an error bit, a seek) they need not be.

Sequence that fails:

1. Frame A is given up while a row flush runs (DMA_STATUS reads 0x9: busy, more queued).
2. Soft reset, then frame B is set up and started as always. The flush of A's row is still running.
3. B's START_FRAME loads the flush cursors with B's plane addresses. A's row then reaches the end of a plane, and
   D_NEXT writes the cursor of that plane from its own address (`fl_addr[d_plane] <= d_row_addr + stride`).
4. B's rows of that plane go to A's buffer. A's row also counts as one of B's (`flush_done`): five for a frame of four rows.

Result: one whole plane of B is wrong, about as many bytes are written into A's old buffer while B runs, frame done comes
and no error bit is set. The host gave A's buffer up, so it may hold another picture by then.

| clip | build | good frame after it | stray writes |
|---|---|---|---|
| seed 1, 64x256 | Verilator 5.053 | plane 1: 4096 of 4096 samples wrong | 129 runs in A's buffer |
| seed 12, 192x256 | Verilator 5.055 | plane 1: 12281 of 12288 samples wrong | 192 runs in A's buffer |
| seed 1, 64x256, host waits for the engines after the reset | Verilator 5.053 | bit-exact | none |

To reproduce (the write channel of the memory model is slowed so that the flush of these small rows outlasts the set-up of
the next frame; a 4K row is 5,760 beats against about 6,000 for the CDF load, and several rows can be queued):

    source env.sh
    FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 TS_BUILD_TAG=bad \
      BAD_SEEDS=1 BAD_W=64 BAD_H=256 BAD_CASES=abortdma BAD_WSTALL=0.97 BAD_CLEAN=0 \
      python tb/runner.py dec_host test_dec_host_bad          # fails; without BAD_CLEAN=0 the bench waits, as the host now does

Without the slowed memory it has not been made to happen, and it has not been tried on a card. The state writer has the
same fault by reading; the failing runs did not show it separately.

## 2. The error bit for a bad coefficient is gone before the host looks (simulated)

A Golomb prefix longer than the limit sets `nonconformant` in `coef_rd.sv:513`, and the next transform block clears it
(`coef_rd.sv:441`). It goes to STATUS bit 2 without being held (`tile_syntax.sv:432`, whose comment says "say so, do not
decode on"; neither happens). In a generated 64x64 stream with 32 zero length bits the bit was high for 44 clocks and
the host read 0 at tile done and at frame done. `BAD_GOLOMB=3 BAD_W=64 BAD_H=64` shows it.

- The limit is 32 where the specification allows a length of 20; lengths 21 to 32 are not flagged at all (read).
- The other half is in the host: `HostDecoder.run_tile` polls for tile done with bit 2 clear, so an error that *is* held
  ends in a 30 s timeout, and the line that names the error cannot be reached (read).

So today the decoder conceals: it finishes the frame and says nothing. No case in section 4 reported an error to the host.

## 3. A forbidden block-copy vector shows the picture decoded before (simulated)

Nothing checks an intra block copy vector (`blk_syntax.sv`, S_MVEND: prediction plus difference). A vector that points at
samples of the current picture not decoded yet reads what the frame memory still holds: the picture before, whoever sent it.
The addresses stay inside the memory. The same damaged frame of test4596 (63x33, random tile bytes) was decoded after a good
frame and after another damaged one:

| tile bytes | block copies in it (Python model) | the two pictures |
|---|---|---|
| random:1, 2, 3 | none with a forbidden vector | the same |
| random:9 | one 32x32, in the last block row | 40 samples differ |
| random:23 | one 64x64, at (0, 0) | 2,016 of 2,079 luma samples differ |

Both were run with Verilator 5.053 only.

So a stream made for it could carry the last picture of another stream into its own output. For copies from rows already
sent to DRAM the same holds for the frame buffer (read, not run). To see it:

    BAD_IVF=$PWD/streams/argon/profile0_core/streams/test4596.obu BAD_CASES=leak:9,leak:23   (build as in section 1)

## 4. Simulated cases

A frame is damaged, the decoder is soft-reset, the undamaged clip is played and compared with the first pass (which is
compared with the model for the generated clips). "Ended" means frame done within the limit.
The damaged pictures differ from the good ones, so the damage was real, except for the bytes behind the
tile's end, which change nothing, as they should not.

| clip | damage | damaged frame | good frames after it |
|---|---|---|---|
| seed 3, 128x128, one tile, 8-bit | random bytes, 3 single bit flips, 4,000 bytes too many | 5 of 5 ended | 5 of 5 bit-exact |
| seed 12, 128x128, 2x2 tiles | random bytes twice, all 0x00, all 0xFF, wrong tile sizes | 5 of 5 ended | 5 of 5 bit-exact |
| seed 6, 128x128, 2x2 tiles, segmentation | no bytes and half the bytes of the largest tile, random bytes twice, wrong tile sizes | 5 of 5 ended | 5 of 5 bit-exact |
| test4596 (Argon), 63x33, 10-bit, block copy allowed | 3 bit flips, random bytes twice, no bytes | 6 of 6 ended | 6 of 6 bit-exact |
| test4498 (Argon), 128x177, 10-bit, 2x3 tiles, block copy allowed | random bytes, bit flip, wrong tile sizes | 3 of 3 ended | 3 of 3 bit-exact |
| mf_small, 192x128, frame 1 of 3 (inter) damaged | random bytes, all 0xFF, bit flip, no bytes | 4 of 4 ended, and so did the frame after it, predicted from it | 12 of 12 bit-exact (3 a case) |
| inter_masks, 256x192, 10-bit, inter frame damaged | random bytes twice, bit flip | 3 of 3 ended | 9 of 9 bit-exact (3 a case) |
| seed 2, seed 6 | half a tile and no end of stream | **hang** (tile done never comes) | 2 of 2 bit-exact |
| seed 2, seed 6, test4498 | last tile row missing | **hang** (frame done never comes) | 3 of 3 bit-exact |
| seed 3, 64x128 | given up after 2,500 clocks, no flush running | - | 1 of 1 bit-exact |
| seed 1, seed 12 | given up while a row is flushed | - | **0 of 2**, section 1 |

(The first kind is gone since K60-121: the decoder knows each tile's length.) The host could end it without a reset: seed 2, 64x128, half a tile, no end of stream; 60,000 clocks later
the bench sent it to both lanes, and tile, frame and flush ended by themselves (frame done after 95,488 clocks).

In all of them: no stray write and no stray read outside section 1, no AXI protocol error, no error bit seen by the host.
Pattern: a good frame after a bad one is right if the bad one ended, or if nothing was being written when it was given up.

## 5. What a damaged stream controls, and what happens

### (a) Hangs

| cause | what happens | how known |
|---|---|---|
| tile data ends early | the length says where (K60-121), then `msac` feeds zeros; the tile ends after its last superblock. More than 14 bits of them: ERR bit 12 (K60-282) | simulated |
| any bits at all in the tile data | the walk over superblocks and partitions follows the picture size, not the bits; every loop below it is bounded | simulated on the cases above; loops read |
| tile data longer than the tile needs | not read, or read and thrown away at the next tile start | simulated |
| a size field too large | cannot hang any more: the decoder reads the length it was given, from DRAM. Until batch 33 a host that pushed the bytes could leave it waiting for ever | |
| a read of tile bytes that fails on the bus | the tile ends at the last whole word before it, tile and frame end, ERR bit 11 | simulated, `dec_host_bad_bytes` |
| a tile the decoder does not read: 64 MB or more, past the 40-bit address, a register of its lane not written since the last start | the tile gets no bytes, zeros are decoded, the frame ends, ERR bit 10 | simulated, the same suite |
| a tile, or a tile group, missing | `row_dec` waits for `n_tile_cols` tiles a row (`dec_top.sv:591`): frame done never comes; soft reset recovers | simulated |
| more tile columns than lanes, a format the build has not | `win_unsup` is held (`dec_top.sv:567`), the frame may never end | read |

### (b) Addresses

Tile data: no address outside the host's areas was found, by reading or in any run, apart from section 1. Headers the host
should have refused are another matter: the reference of another format, below.

| value | what bounds it |
|---|---|
| motion vectors, any size, scaled or warped | column and row are clamped to the reference picture before the address is made: `ref_fetch.sv:413-415`, on chip `fb_fetch.sv:112-121` |
| intra block copy vectors | the same clamps. The vector itself is not checked: section 3 |
| reference index | three bits, eight slots, always 1 to 7 from the syntax |
| palette sizes and indices | 2 to 8 by the symbol; map addresses are cut to 64x64 |
| segment id | three bits; may exceed LastActiveSegId, which the specification forbids; it then names a segment without features |
| loop-restoration units | clamped to the units of the picture (`lr_syntax.sv`, `g_re` / `g_ce`) |
| motion-field projection | position compared with the field's width, distances with 1 to 31 (`mf_project.sv:254`) |
| picture, stride, area sizes | only from host registers. The hardware believes them, so the host's parser is the only guard |

The parser (`tb/obu_parser.py`) checks almost nothing. What it lets through that matters (read):

- a reference more than 2x larger or 16x smaller. Up to 2x a 32-wide strip needs 65 reference columns; the request is
  7 bits wide and the line buffer takes 76, so beyond about 2.2x on-chip indices wrap;
- a reference of another bit depth or number of planes: read as if it had the current format, so 8-bit rows are read as
  16-bit ones and past the end of the picture's planes (outside the picture, near it);
- tiles missing, repeated or out of range; a frame header without tiles, after which the lists of headers and frames are
  one out of step and every later frame is decoded with the wrong header.

1,600 single bit flips in four small files through the parser and the host's own checks: 1,064 pass, 350 are refused with
a message (344 empty reference slot, 6 outside the build), 169 end in a Python exception, 17 are accepted although the
frame cannot be right (13 header lists out of step, 2 tiles missing, 2 reference scale). The whole file is parsed first,
so one exception loses all of it. Any HostError ends the program (`tools/host/decode.py:253`).

### (c) State that survives

- Contexts, CDFs and the symbol decoder start afresh with each tile; the decoder's frame state with the soft reset.
- The DRAM writers do not: section 1.
- Reads in flight at a soft reset are answered after it; the fetch engines take any beat as theirs (`m_axi_rready = 1`,
  `fs_load.sv`, `ref_fetch.sv`). It needs a memory slower than the hundreds of clocks the host's register writes take (read).
- A damaged frame's CDFs, segment ids and vectors are saved and used by later frames that refer to it. Harmless to the
  decoder (any values end, by the bounds above), wrong pictures until the next key frame, as in any decoder.
- A frame given up leaves its slot's areas half written. The host must not enter it in the slot table.

### (d) Tables

No table read outside its range was found. The indices that come from the bits are symbols of a bounded alphabet or are
cut to the table's width. The RTL's `$fatal` checks (about 150) stayed silent in every damaged run.

## 6. What was done about it

### The host waits for both writers (section 1)

`HostDecoder.reset` polls DMA_STATUS bit 3 and then FS_STATUS bit 0 to zero after the soft reset, before anything else: two
reads a frame. Each poll has the limit `poll_timeout`; a writer that never ends (a dead write channel) is a HostError that
says so, not an endless wait. Tests: `tools/host/test_reset.py` (a register file whose writers end after 0 to n reads, or
never) and the nightly's `dec_host_bad_abort` (section 1's failing run, now passing).

### The parser refuses what the decoder cannot survive (section 5 b)

`tb/obu_parser.py` raises a `StreamError` that names the rule. New checks:

- a reference slot must hold a picture, of this sequence's bit depth, planes and subsampling (6.8.2);
- a reference at most 2x larger and 16x smaller in each direction (6.8.6); the frame within the sequence's size (6.8.4);
- tile counts, `context_update_tile_id`, tile groups in order and complete, tile sizes inside the OBU, OBUs inside the
  temporal unit; the forbidden bit, leb128 beyond 32 bits, a reserved profile.

`Decoder(recover=True)`, which `tools/host/decode.py` uses, goes on after one: the unit's frame is lost and listed with its
reason, the slots it would have refreshed hold nothing, and a later frame that needs one of them is lost by name in turn.
`decode.py` prints each loss and ends with status 1. Without `recover` the first error is raised, as the tests want it.

A valid stream gives what it gave. The old parser and the new one, over 2,809 files (28,948 frames, 493,799 tiles): the same
headers, tile bytes and frame lists, with `recover` and without. The old host and the new one, over the 934 files of
profile 0, against a register file in software: the same register writes and the same bytes to memory. 784 of them ran to
their end (8,456 frames in all); the other 150 stop where the image's limits refuse them, with both hosts alike.

`tools/host/test_parser.py`: 3,600 single bit flips in small clips, 592 refused, 872 frames lost, no other exception, and the
undamaged clip behind each damaged one parsed as if alone. (Before: 169 Python exceptions in 1,600 flips.)

Two limits. If the header itself is lost, nobody knows which slots it would have refreshed, and they keep what they had, as
dav1d does it. In an Annex B file a wrong length loses the rest of the file: there is no mark to find the next unit by.

### A frame that never ends is lost, not the stream (section 5 a)

Every wait of `HostDecoder` has the limit `poll_timeout` (`decode.py --poll-timeout`, 30 s by default). With
`HostDecoder.recover`, which `decode.py` sets, a frame that runs into it is given up: soft reset, the two waits above, its
slots emptied, the next frame. If the reset does not end either, the program stops: that decoder needs a hardware reset.
`tools/host/test_recover.py`: a fault in each frame of a clip, of each kind, and 400 bit flips in headers.

**A watchdog in hardware** is there since 2026-12-31 (WATCHDOG, `0x8C8`; [datasheet.md](datasheet.md), "Interrupt, idle, lock"), off after `aresetn`. It raises an interrupt when
work is there and no part of it ends for the time set: a missing tile, a memory that does not answer. It resets nothing. The driver gives the frame up as described above
([datasheet.md](datasheet.md), "A frame that does not end"). `HostDecoder` does not use it: it polls, and has its own time limit.

### A soft reset ends the DRAM writers (section 1)

CTRL bit 0 now reaches the picture flush and the sideband / CDF writer in `dec_host`. What has been promised is kept: a burst
whose address is on the channel gets all its beats and its answer. The rest is dropped: rows in the queue, the lines and
bursts still to come. The flush's remaining beats carry no byte enables, so they write nothing; only a beat already
offered goes out as it stands. DMA_STATUS bit 3 and FS_STATUS bit 0 stay up until the last answer and fall within 20 clocks of
it. No row and no save is reported done, and an answer with an error in that time is nobody's error.

The picture's plane registers may be written at once after the reset: since K60-263 (`rtl/pic_flush.sv`) a beat carries its own
strobes and addresses. Until then the beat on the channel took its strobes from those registers, and a host had to wait for
DMA_STATUS bit 3 first. `HostDecoder.reset` still waits for both bits, for two reasons: it also serves images built from the
older RTL, and the sideband / CDF writer (FS_STATUS bit 0) has not changed. The buffer given up must not be reused before
bit 3 is 0.

Tests: `tb/test_dec_host_quit.py` starts each writer alone and resets it at every clock of its work (or every nth), against a fast
memory, one with a slow write channel and one with late answers, one case in three twice. It checks the handshake rules, that
no new address appears, when the busy bits fall, and that the next job writes each of its bytes once and nothing else.
In section 1's run with a host that does not wait (`BAD_CLEAN=0`) the good frame is bit-exact; the 64 bytes that were
on the channel at the reset still land in the buffer given up.

### Reads across a soft reset (section 5 c)

`rtl/axi_rd_guard.sv` stands at each of the three read ports. An address on offer at the reset stays until it is taken; the
answers still owed are thrown away; the next address of the engines goes out only when nothing is owed. Outside a reset it is
wires. The host has nothing to wait for: a load or a frame started at once waits by itself.

Tests: `tb/test_axi_rd_guard.py` (4,000 resets, some while the one before still drains) and `load_after_load` in
`dec_host_quit` (loads given up with bursts in flight, then one whose every row must be its own). `dec_host`'s check that an
AXI offer stands until it is taken has no exception for a soft reset any more, on all seven channels. The `dec_host_warm` suites watch each read port in the whole
decoder at every soft reset until its guard lets go (K60-303): the offer stays as it is, no other address goes out, the engines get no beat, every old burst is answered.
`dec_host_warm_mf` resets with an address on offer and not taken on each of the three; the longest stood 388 clocks before the memory took it.

**The tiles' bytes come through one of these ports (K60-121).** STATUS bit 5, "tile reads owed", is up while the memory still answers reads of them. The host
may write their buffer again when the tile row is done and the bit is 0; after a soft reset it waits for the bit alone (`HostDecoder.reset`). After a reset it
also stands for a load given up in flight, which uses the same port. Tests: every `dec_host` bench overwrites the buffer with junk as soon as it may and stops if
the memory model still owes a read of it (`tb/dec_host_tb.py`, `TileBuffer`); `dec_host_bad_owed` resets while bytes are owed and uses the buffer again.

Until batch 33 the host pushed the bytes into FIFOs, and ERR bit 10 stood for an overflow or a push by a part of a word. Neither exists any more.

### Errors are held, with their cause (section 2)

ERR (0x1E8) holds one bit a cause. START's frame bit clears it one register later, for good: a cause counts when it rises, so
nothing of the frame before comes back. The sources of bits 3 and 4 are cleared with it, so that the same error in the next
frame rises again without a soft reset between them; FS_STATUS bit 8 (a failed reference read) falls at the start with them.

Two kinds of error can come before the start of the frame they belong to, and stand through it. Bits 5 and 6: a frame's loads
run before its start, which leaves these bits as the loads left them, without a clock at 0. Bit 10: a tile register written by a part
of a word while no frame runs is up at once, stays through the next start, and goes with the one after.

Tests in `dec_host_quit`: `err_after_start` reads ERR at each clock after START, `err_twice` repeats bits 3 and 10 in two frames
without a reset. `dec_host_rdberr`: failed reference reads (with the right data) in four frames of a stream, no reset after them.

| bit | cause | | bit | cause |
|---|---|---|---|---|
| 0 | a Golomb length past the limit | | 6 | a motion-projection read failed |
| 1 | a forbidden intra block copy vector | | 7 | a picture row's write failed |
| 2 | a tile outside the build's limits; a tile start while no frame runs; a bit depth other than 8 and 10 | | 8 | a sideband write failed |
| 3 | an inter feature reconstruction does not have | | 9 | a CDF save failed |
| 4 | a reference read failed | | 10 | a tile register written while a tile row ran, or by a part of a word; a tile that is not read (section 5 a) |
| 5 | a frame-state load failed | | 11 | a read of tile bytes failed |
| 13 | a frame was started before the one before it had left (K60-280, [picture-flush.md](picture-flush.md)) | | 12 | a tile needed more bytes than it has (more than 14 bits of padding, K60-282) |

Test: `dec_host_svberr`, a coded clip whose first frame's CDF save is answered with an error: bit 9 is up at that frame's end,
0 right after the next start and at the next frame's end. With the causes taken as levels it is up at all four readings.

**A bit depth the decoder has not (K60-247).** Samples have 8 or 10 bits. With another depth in the header registers, START's bits for a tile, a frame and a CDF
save start nothing: no byte is written, ERR bit 2 is up one register after START, and STATUS shows tile and frame done with it, so a host that waits for either
does not wait for ever. A refused save ends as a failed one (FS_STATUS bits 6 and 7, ERR bit 9). DMA_STATUS keeps the rows of the frame before, whose flush may still
run and is not disturbed. The next START with 8 or 10 bits works as always, with or without a soft reset between. The software host does not come that far: it loses the frame with
"12-bit video is not supported" before it writes a register. Tests: `dec_host_bad_12bit` (a stream of 10, 12, 8, 12 and 8 bits, played by a host that starts the 12-bit frames
all the same, with and without a soft reset behind them), `host_recover_unit`.
Since 2026-12-30 a picture size that contradicts itself is refused in the same way ([picture-flush.md](picture-flush.md), "The picture's size comes from the header", K60-266).

**A tile start while no frame runs (K60-298).** It starts nothing: no byte is written, ERR bit 2 is up, and STATUS shows tile and frame done, as above. Until batch 38 the
tile ran to its end, and its blocks' motion vectors and segment ids went to the sideband with the row count of the frame before, so behind
the areas the host had given: 128 bytes in the suite's picture of 128x64. "Runs" means from START bit 1 until the frame's last row has left the filters, and both bits may be set in one write.
A tile row started once too often inside a frame writes nothing outside the areas, before the change or after it (the first row five times, the last row once more): the
frame is wrong or never ends, and the host's time limit and a soft reset end it. Test: `dec_host_gate_tile`, which compares every write with the areas; it fails on the RTL before.

STATUS bit 2 is the OR of bits 0 to 6 and 11 to 13. `HostDecoder` reads ERR when a frame's rows are written; any bit loses that frame, by
name. The sideband may still be writing then: its error is taken from FS_STATUS bit 1 when it is idle, as before. It no longer waits for "done and no error", which could only end in the time limit. An image from before has 0 there.

The Golomb limit is the specification's. 6.10.34: "If length is equal to 20, it is a requirement of bitstream conformance that
golomb_length_bit is equal to 1." At a twentieth zero the length ends, bit 0 is set and the level is 15. dav1d
(`recon_tmpl.c`, `read_golomb`) reads up to 32 zeros and as many bits after the one, reports nothing, and keeps the low 20
bits. So a stream with lengths of 21 to 32 gives another picture here than there, and here an error with it. No valid
stream has one. Test: `dec_host_bad` with `BAD_GOLOMB`: length 20 decodes as the model does, 21 and 34 are errors.

### A forbidden block copy vector copies nothing (section 3)

`rtl/ibc_valid.sv` is `is_mv_valid` of 6.10.25 for a block copy: the source inside the tile, at least four 64x64 blocks behind,
and behind the wavefront. It sits beside the vector in `blk_syntax`. A vector that breaks the rule sets ERR bit 1; the block
record carries the vector 0, 0, itself always forbidden, as the sign. Reconstruction then copies the block's own place (rows
that are always on the chip, so nothing can wait) and every sample on the way into the patch is replaced by mid-grey.
`fb_fetch` and the row stores are not involved. The vectors stored for later blocks stay as they were read.

Tests: `tb/test_ibc_valid.py` against the text of the specification (60,000 vectors, most of them near a limit); the runs of
section 3 now give the same picture twice. Valid copies stay bit-exact with ERR 0: `dec_host_ibc`, whose streams must each bring
copies (`TS_NEED_IBC`). Until 2026-12-26 this rested on a suite of eight Argon streams that had not one block copy.

`dec_host_bad_copymix` has refused and allowed copies in one frame (`ibc_b64`, the second half of the tile random). The simulation's
comparison with the row store (`[nofb0]`, dec_top) leaves the refused ones out, whose samples nobody uses, and compared 1,704
samples of the allowed ones there; a fault planted in that comparison, only for frames with a refused copy, stops the run. With the
grey patch switched off `dec_host_bad_copy` fails: the picture then depends on the frame before (2026-12-27: leak:109 all 2,079
luma samples, leak:23 2,008, leak:9 24). Damage 1, in the suite until then, has no forbidden vector. If `ibc_valid` let the vectors
through, the comparison would not see it: in this small picture they all point outside it, to memory never written (damage 4 to 30
tried). The `[nofb0]` assertions in dec_top and the missing ERR bit fail the suite then.

### On the chip

Block-level synthesis (tools/chip_check.py, Nangate45, the worse of two numberings; before any timing repair), before and after:

| module | needed ns | kNAND2 |
|---|---|---|
| blk_syntax | 2.253 -> 2.187 | 177 -> 180 |
| tile_syntax | 2.171 -> 2.147 | 469 -> 473 |
| coef_rd | 1.776 -> 1.855 | 110 -> 110 |
| recon_top | 2.693 -> 2.693 | 2,732 -> 2,728 |
| ibc_valid | new: 1.052 | in blk_syntax |
| axi_rd_guard | new: 0.61 (slack 0.39 at 1 ns) | 0.7, three of them |

coef_rd's longest path, before and after, ends in the coefficient level reads (r_mag3), not in the Golomb counter; it stays far
below recon_top's. dec_host, dec_top and tile_engines are too large for this check: their paths, the guard's
multiplexers in front of the bus among them, wait for the next whole-decoder run.

## 7. Not checked

- No card run, no netlist run.
- The reference scale and format cases of section 5 b are read, not simulated on the RTL.
- Reads in flight at a reset: simulated for the CDF load and for the guard alone, not for a reference fetch in the decoder.
- `sr_stream`, `warp_setup`, `itx2d` and the filter chain were not read for this; damaged runs went through most of them.
- 128x128 superblocks, two tiles an engine (TPE 2), packed 10-bit references and super-resolution with damaged data.
- Damaged headers through the RTL: only tile data was damaged there.
- Verilator 5.032 (Debian's package) simulates this decoder wrongly and says nothing: a valid 64x256 clip comes out with 1,148
  wrong samples. Nothing here rests on it. The smallest case: the first block of `python tb/runner.py ipred` (8x4, 10-bit,
  D135 with delta -3) has 20 of 32 samples wrong; right with `-fno-reorder`, with `-O0`, and with 5.053. `tb/runner.py`
  refuses a Verilator before 5.053, the oldest one seen right on the whole decoder; those between were not tried.
