# The picture flush (rtl/pic_flush.sv, K60-263)

A released superblock row of the finished picture is read from `fb2` and written to DRAM. Until 2026-12-26 one state machine in
`dec_host` did this and lost 7 clocks at every line: the next line's first read waited for this line's last beat. Now four parts
work at once, with queues between them.

| part | does | held |
|---|---|---|
| walker | one entry a line: plane, line, pairs of groups; address and beats | 2 lines for the reader, 4 for the sender |
| reader | two 4-sample groups a clock, the next line right behind this one | 4 pairs |
| packer | 64-byte beats: 64 8-bit samples, 32 16-bit, 51 packed 10-bit | 1 beat, and up to 7 samples |
| sender | bursts of up to 64 beats inside a 4 KB page | 4 beats, 16 bursts unanswered |

What is written, and where, is the same as before.

## Clocks (block bench, simulation)

| 3840 x 64, 4:2:0 | before | now |
|---|---:|---:|
| 8 bit | 46,982 | 46,080 |
| packed 10-bit | 46,984 | 46,080 |

46,080 is the samples divided by eight. "Before" was measured in the whole decoder.

Whole 4K frames, before (2ac5016) and after (f9e234a), simulated with the card's options; every picture identical:

| frame | before | after | |
|---|---:|---:|---:|
| UEQSkaqrMZA 27 | 1,626,043 | 1,607,936 | -18,107 (-1.11 %) |
| 4thTTlsnjFo 41 | 1,795,377 | 1,792,452 | -2,925 (-0.16 %) |

- **The gain is what `fb2` held the chain for:** 18,084 and 4,482 clocks before, 0 in both after. The second frame waits more for decoded rows (220,444 clocks), so little of it is on
  the critical path.
- **The tail,** from the frame's end to the last answer of the memory, is not in these figures: 82,339 clocks before, 80,709 after, in both frames.
- `fb2` is read once a clock at most and never in two banks at once; in no clock is one of its memories read and written (counted on the first frame).

## How much has to be held

Clocks lost a line, width 3840, 8 bit / 16 bit / packed. "Stop" means that the memory takes neither address nor data.

| memory | 1 beat | 2 | **4** | 8 | 16 |
|---|---:|---:|---:|---:|---:|
| answers after 3, 60, 200 or 400 clocks | 0 / 0 / 0.02 | 0 | 0 | 0 | 0 |
| takes a beat every other clock | 0 / 1.9 / 0 | 0.1 / 0.2 / 0 | 0.1 / 0.1 / 0 | 0 | 0 |
| a stop of 32 clocks every 700 (a refresh) | 7.5 / 13.1 / 10.0 | 2.8 / 10.7 / 6.5 | 0.05 / 6.5 / 0.5 | 0 / 0.05 / 0.07 | 0 |
| takes an address after 10 clocks on average | 11.4 / 21.9 / 13.6 | 3.9 / 15.1 / 7.4 | 0.5 / 6.1 / 2.1 | 0 / 1.0 / 0.2 | 0 |
| a stop of 100 clocks every 1,000 | 32 / 37 / 34 | 29 / 35 / 31 | 22 / 31 / 26 | 15 / 25 / 16 | 0.1 / 15 / 0 |

- **Late answers need no beats, only bursts in flight.** With 16 nothing is lost at 400 clocks, also at width 512. With 8, width 512 loses
  11 to 18 clocks a line at 400, and at most 0.1 at 200.
- **Beats are held only for the times the memory takes nothing.** The engine makes a beat in 6.4 to 8 clocks (4 for 16-bit samples), so
  4 beats bridge about 26 to 32.
- **Chosen: 4 beats, 2 kbit** (`BUFN`), 16 bursts (`OUTA = 4`). All queues together hold about 3.5 kbit.
- **Four pairs between reader and packer** (`PFA = 2`): 2 halve the speed, 8 gain nothing. A read latency of 4 needs 8.

**What this leaves to the memory controller.** A burst's address goes out with its first beat, and the rest follow at the engine's pace. Writes in
groups, which save read/write turnarounds, are then the controller's job, from its own write queue. The other way is `GROUP = 64` with
`BUFN = 64` (32 kbit): an address goes out when its whole burst is held. It is tested in the block bench and also loses nothing.

## What the host must keep to

The RTL checks only the last line. The driver keeps them (`tb/host_regs.py`); the fault runs of `pic_flush` rely on them.

| register | limit | kept by |
|---|---|---|
| `DMA_CFG` [5:4], planes less one | 0 (4:0:0) or 2; bit 4 is not kept, so 1 counts as 0 and 3 as 2 ([datasheet.md](datasheet.md), Host values with a limit) | `dma_regs` writes `NumPlanes - 1`; `obu_parser.py` has 1 or 3 planes |
| STRIDE, a plane | a multiple of 64, below 2 MB (2^21) | `dma_layout`; `window_ok` refuses pictures wider than `1 << FBX`. At 4096 samples it is at most 8,256 bytes, at any 16-bit width 131,136 |
| SIZE, height | `FrameHeight`, or `4 MiRows` for a frame with block copies (chroma half of it, rounded up); it belongs to the `mi_rows` in the header words | `plane_size` |
| all of them | only with `DMA_STATUS` bit 3 clear, or after a soft reset | `HostDecoder.reset` and the wait after each frame |
| START.frame | only with `STATUS` bit 3, `DMA_STATUS` bit 3 and `FS_STATUS` bit 0 clear | the same; `dec_host` refuses it otherwise (next section) |

With these no superblock row without a line of its own is ever released: the last one begins at most at line `4 MiRows - 8`, and
`FrameHeight` is at least one more. (Computed for every height from 1 to 4096, both superblock sizes, luma and chroma: 802,816 rows, none empty.)
A row before the first frame start cannot be: rows are released only while `seq_active` is up, and the same pulse that
sets it loads the flush's cursors.

## A frame started too early (K60-280)

`dec_top`'s row counts, the flush's cursors and the sideband's are one set, for one frame. A START.frame reloads them. Until 2026-12-28 it did
so under rows still queued, and the host saw nothing: those rows went to the top of the next picture.

Now START.frame does nothing while the frame before is still in the decoder. **What the host sees:** ERR bit 13 and STATUS bit 2. The frame
before goes on undisturbed, and its own ERR bits stand. Tile starts are refused too, until a START.frame is taken or a soft reset; STATUS
shows tile and frame done meanwhile, so nobody waits for them for ever. A CDF save is not refused. **What the host does:** wait until the three bits are 0, and give START.frame
again. Loads done and registers written in between stay good.

STATUS bit 3 tells the truth about the frame before in that time; bits 1 and 4 do not. A frame whose own tiles are not all in
when the early start comes cannot end any more (its next tile start is refused): that takes a soft reset, as for any frame given up.

**Why it is refused and not held until the flush is idle.** Holding START makes only START safe. A host that is that early has already
written the next frame's registers, which the rows in hand still use (stride, size, format), and has started its loads. The tile
start and its bytes would have to be held as well, and a memory that never answers would show as a start that never happens. To queue a
frame needs a second set of the registers, not a wait.

**What an early host can still break without an error:**

| what | why |
|---|---|
| STRIDE, SIZE, `DMA_CFG` or the header's superblock size written while rows are queued | the flush reads them at every line. Only the bases are taken at START. The same values do no harm |
| the filter and frame headers written while STATUS bit 3 is up | the filters read them |
| `FS_CFG`, the sideband's row bytes and `mi_rows` written while `FS_STATUS` bit 0 is up | the sideband writer reads them at every row |
| START.load while `FS_STATUS` bit 0 is up | it may read motion vectors, segment ids or CDF rows that are not in DRAM yet, or, with STATUS bit 3 up, replace the ones in use |
| a soft reset while rows are queued | gives them up, as it is meant to |

**Reads of tile bytes still owed** (STATUS bit 5, K60-121) do not hold a START back, and need not: `tile_fetch` counts what the memory owes
when a tile row ends and throws that many bursts away, whatever has started since. The bit says when the host may write the tiles' buffer again.
The next frame's loads stand behind those reads on the same port, so a host that waits for its loads never meets the case.

**The host software** (`HostDecoder`) waits for the flush and the sideband before it resets and starts, so it does not see bit 13. If it did, STATUS bit 2 would
end the frame with a `HostError` that names it, as for the other bits: no second try.

Tests (`tb/test_dec_host_early.py`): `dec_host_early_rows`, `_side`, `_first`, `_last`, `_quit` and `_owed` start frames of a clip early at eleven
places, from right behind the frame's own START on, and compare every picture with an undisturbed pass. `dec_host_early_clock` gives START at each
clock around the end of a picture row, a sideband row and a CDF save, and between two sideband rows.

## The read port of fb2

| | |
|---|---|
| a clock | 2 groups of 4 samples: those at `rd_x` and `rd_x + 4`, `rd_x` a multiple of 8, one plane, one line |
| banks | one group each from the even and the odd groups, always; so one read port a bank at `clk` is enough |
| latency | `RLAT` clocks from the read taken to its samples, fixed; 2 today, 4 tested |
| stall | `rd_rdy = 0`: the read stands still until taken. Only a soft reset withdraws it. `dec_host` ties it to 1 |
| load | 46,080 reads in a row of 3840 x 64, with no gaps between lines any more |

## On the chip

Synthesis with Nangate 45 (d71d6a4, packed 10-bit build, two numberings, the worse one): the slowest path needs **1.41 ns**. `recon_top`
needs 2.31 with the decoder's parameters (537943f) and is not changed here. The module is 35,000 NAND2 equivalents, 2,497 of its cells are flip-flops. No memory of its own.

## Rules kept

- **Soft reset:** as in AV1-21 (`rtl/pic_flush.sv`, head). New: the beat on the channel carries its strobes, so the plane registers may change
  as soon as the reset is given.
- **A row is done** when the last burst's answer is in. The next row starts without waiting for it; two rows at most are open (seven strips).
- **An error answer** sets `dma_err` until the next frame start. The row is still written and counted.

## Strips (`STRIP`, K60-266)

With `STRIP` = N the picture leaves in strips of N luma columns, from left to right, each with all its planes. 0 is the walk by whole rows, for builds that keep whole pictures. Why: the ring behind the
filters is then 11 slots of 128 columns (docs/column-chain.md, section 10), and a strip leaves while its band is still being filtered.

- **A strip is part of a band of the filter chain**, not of a superblock row: the lines from 19 (chroma 15) above the row to 19 (15) above its end; the first band from line 0, the last to the picture's end.
- The flush names slot and line of the ring with every read, and says how many slots it has read for the last time (`free`). In a last band higher than a slot 128 columns have two slots and a strip is half as wide.
- Up to seven strips are open at a time, their answers owed.

- **No beat is cut.** In every plane a strip ends behind its last beat that lies whole in the strip's samples; the last strip takes what is left. 8- and 16-bit beats end with
  the strip. A packed beat holds 51 samples: at 512 columns a strip has 10 luma and 5 chroma beats a line, and 2 samples more stay behind at every edge (16 at the last edge of a
  4096-wide picture). At 256 it has 5 luma beats and 2 or 3 chroma beats, and up to 50 samples stay.
- So **every byte is written once**, and a strip reads nothing right of its edge.
- A packed strip begins inside a pair. The packer drops the samples of that pair which the strip before has written: the shifter that puts a pair behind the samples held starts
  seven samples lower, and one 2:1 choice sets its amount. No second shifter.
- A strip costs 6 clocks in the walker, hidden by its queues, and at most one pair a line in the reader.
- `done` still counts superblock rows of the **picture**: row r is in DRAM when the last strip of band r + 1 is answered, the last row with its own band. So the first band brings no `done`, the last one two. `busy`, `pending`, `done` and the soft reset mean what they meant.

## Tests

- `tb/test_pic_flush.py`: every byte of random pictures, six memories, refused reads, error answers, soft resets at any clock.
  Suites `pic_flush_unit` and `pic_flush_8bit`. With `PF_STRIP`: every width of a last strip in every format, every edge up to 4096, and every read in its order.
- `bin/strip_faults.sh`: six planted faults (`+pf_fault=1..4`, `+cd_fault=4` and `5`), each found by its check.
- `dec_host_quit`: a reset at every clock, now on this module's parts. `dec_host_picberr`: a picture write answered with an error, seen in ERR bit 7.
- `dec_host_flushslow` and `dec_host_flushslow_pk10`: DRAM that is slow to take writes, and `fb2` refusing reads; the suite fails if either did not really happen.
