# openav1 decoder: datasheet (draft)

_Draft (K60-182). Figures of 2027-01-01, RTL commit eb8df9c1, unless a line names another version._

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

- 4:2:2 and 4:4:4, and superblocks of 128 in a build with `SB128=0`. Refused at the frame's start like 12 bits.
- A tile of 64 MB or more, or past the 40-bit address. Not read, ERR bit 10. The same for a tile outside the address window, if one is set (4 KB pages, can be
  locked until reset). The window is for tile bytes alone: nothing checks the other addresses the host gives, those of the references, the
  picture, the sideband and the CDFs. A read of tile bytes that fails sets ERR bit 11, a tile that needs more bytes than it has ERR bit 12.
- 12 bits. Refused at the frame's start with ERR bit 2; nothing is written. So is a header whose sizes contradict each other ("Host values with a limit").
- Film grain. The output is the picture before grain.
- Metadata and `render_size`. Skipped or ignored by the host software.
- Layers outside operating point 0; large-scale tile mode; more than 8 tile columns.

**Key frames made mostly of intra block copy** are no longer a slow case. A synthetic 4K desktop with every frame intra (30.3 Mbit/s) needs 268 MHz with 4 pictures of buffer,
5.38 M clocks for its slowest picture (from measured clocks, u250-b40-55fb240b, 2026-12-31; 819 MHz on 32dbc94, before the copies got a path of their own).

## Clock needed for 4K60

From measured clocks. "Buffer" is how many pictures the decoder may run ahead of the display. The figure is the lowest
clock at which no picture is late.

| content | buffer 0 | buffer 4 | buffer 8 |
|---|---:|---:|---:|
| worst of 154 test streams within 40 Mbit/s (TimeLapse, 14.6 Mbit/s; at buffer 8 MINECRAFT, 39.8 Mbit/s) | 673 MHz | **224 MHz** | 165 MHz |
| worst of all 165 (MINECRAFT, 65.9 Mbit/s; at buffer 8 the one above) | 702 MHz | **234 MHz** | 165 MHz |
| worst of 20 streams of slow presets and rare tools (ReadySetGo, libaom speed 1, 23.3 Mbit/s) | 787 MHz | **262 MHz** | 173 MHz |
| YouTube clip 4thTTlsnjFo, 10 bits | 363 MHz | 121 MHz | 114 MHz |
| YouTube clip taras-YGehldC-PA, 8 bits | 393 MHz | 131 MHz | 112 MHz |

- Each figure is the worst stream at that buffer. With 4 pictures no stream of the three groups is late at 330 MHz; without a buffer 63 of the 154 are, with one picture 14, with two 1 (it needs 336 MHz).
- Older figures and how they were corrected: [4k60-budget.md](4k60-budget.md).
- The test set is 165 streams of 60 frames, encoded for this project with libaom and SVT-AV1: 88 at 3840x2160,
  70 at 1920x1080 and 7 at 2048x858 (corrected 2026-12-29: "at 2160p" stood here). All are bit-exact.
  Each stream counts at its own frame rate; most are 60.
- **Super-resolution and a change of picture size** are met on the card, also when blocks are predicted from two references. Five clips with such blocks (denominators 9, 9, 12 and 16, and one that
  changes size) need 181 MHz at most with 4 pictures; their slowest frame takes 4.28 M clocks, where 5.5 M are allowed (`u250-b40-55fb240b`, 2026-12-31). The clip at denominator 12 went from 428 MHz to 154,
  its mean from 6.85 M to 2.41 M. Not run at 4K: denominators 10, 11, 13, 14 and 15. Clip by clip: [scaled-prediction.md](scaled-prediction.md) (K60-300).
- 4 pictures is a working assumption, not a rule of the standard.
- The clocks include the card's DRAM delay at 90 MHz. A faster chip waits more clocks for the same DRAM.
- A frame's time is counted whole: loads of its state, and from START to the last write answered (since batch 39; the rows of older versions elsewhere end at the last tile).
- Level 5.1 also allows 4096 x 2176 at 60, 7 % more samples than 3840 x 2160. Not measured.

Sources: `need.txt` in `~/ctc/all-u250-b41-eb8df9c1`, `cov-..`, `sr-..` and `uvg-..` on the build machine (`tools/head_start.py`); `docs/checkpoints/chip.csv`, row eb8df9c1.

## Clock reached and size

Synthesis, Nangate45, typical corner, before layout, with the reference cache of 16 KB a port (`REF_CACHE=16`, [ref-cache.md](ref-cache.md)). Source: `docs/checkpoints/chip.csv`, row eb8df9c1 (2027-01-01).

| | |
|---|---|
| clock | **433 MHz** without wires, **403 MHz** with estimated wire lengths (the direction search of CDEF is the slowest). **Typical corner only** (1.10 V, 25 C, average silicon): a chip is signed off at the slow corner, where it is much slower; whether 330 MHz holds there is estimated from published chips, not shown ([chip-corners.md](chip-corners.md)). Batch 40 had 440 and 411 with the same RTL in that block: only the order of its cells differs, and the mean of eight orders is the same, 2.369 ns ([chip-repeat.md](chip-repeat.md)) |
| after layout | **of the chip: not known.** Seven blocks are laid out to finished metal and meet 330 MHz at the typical corner with extracted wires (2027-01-01, [chip-layout-itx.md](chip-layout-itx.md)), register to register: `itx2d` 342 MHz, `ipred` 379, `cdef_dir` 400, `blk_syntax` 430, `msac` 506, `sr_stream` 592, `mc_filt` 413; repaired for 330 MHz only, so not their limits. **Hold is met inside the blocks without an allowance for variation across the chip; with a published one only `msac` and `cdef_dir`, laid out with it, meet it; the other five and the tile engine miss it, and `itx2d` needs 3.20 ns of 3.03** ([chip-corners.md](chip-corners.md)); new layouts are made with it. Hold between blocks is shown at the top, not yet done. Wires between blocks are not covered; one corner, Nangate45, times at the pins assumed. The wire-length model behind these 403 MHz is up to 24 % too fast on these blocks; the capacitances used for estimates after placement were 1.22 times too small |
| planned | 330 MHz. Shown at the typical corner only ([chip-corners.md](chip-corners.md)) |
| logic | 5.159 million NAND2 equivalents. No test logic is in it (scan, memory test: K60-305) |
| flip-flops | 265,223 |
| on-chip SRAM | 28.0 Mbit (39.8 in the version before: the store in front of the filters holds 16 superblocks in place of 256 lines, K60-266) |
| ROM | 1.27 Mbit |

- 5.159 M NAND2 is the netlist as mapped, before any repair for load. It contains 118,424 buffers of the mapping. About 0.066 M of it (estimate) are flip-flops in place of five small memories.
- **The clock figures are of the repaired netlist, which is larger: 5.660 M NAND2.** The repair adds 216,629 more buffers and larger gates, together
  0.501 M NAND2; none of that is in the 5.159 M. A layout replaces both kinds of buffers with its own.
- The netlist as it stands once the memories are cut out, with arithmetic still as words, ran beside the RTL for 2,728,271 clocks, 46 frames of seven streams (two with scaled references, one with scaled 128 x 128 blocks of two references), without a difference
  (`tools/chip_lockstep.py`). **The later stages, mapping to gates and repair for load, are not covered by that**; their proof is in work (K60-293).
  A structural comparison of the netlist before and after the repair finds all 568 modules equal.
- The area of the memories is in none of these figures.
- **After layout: not known.** Single blocks are being placed and routed; the whole decoder has not been.
- On 2026-12-25 (32dbc94) it was 7.734 M NAND2 and 276.7 Mbit; the steps are rows of
  `docs/checkpoints/chip.csv`, the memories in [chip-memory-size.md](chip-memory-size.md).

## DRAM traffic at 4K60

| | GB a second | label |
|---|---:|---|
| picture written, 8 bits | 0.75 | arithmetic, 3840 x 2160, one coded frame a shown picture |
| picture written, packed 10 bits | 0.94 | arithmetic, the same |
| reference reads, 4thTTlsnjFo (10 bits) | at least 3.41 | measured beats |
| reference reads, a-KVphGrfgQ (10 bits) | at least 3.26 | measured beats |
| reference reads, taras-YGehldC-PA (8 bits) | at least 2.26 | measured beats |
| reference reads, UEQSkaqrMZA (10 bits) | at least 2.03 | measured beats |
| reference reads, SwSsKM61Bi4 (8 bits) | at least 1.53 | measured beats |
| reference reads, G6aI1-vYHxM (8 bits) | at least 1.40 | measured beats |

- The reads are the counter `M_rf_beats`, 64 bytes a beat, summed over the clip, divided by the pictures shown, times 60.
  Source: `~/measure4k/recon_<clip>_u250-b41-eb8df9c1.csv` on the build machine.
- **They are lower bounds.** Luma and chroma read on two channels, and the counter counts a clock with a beat on both only once.
- The hungriest frame of 4thTTlsnjFo read at least 95 MB, which is 5.7 GB a second if every frame did.
- Tile bytes: 0.005 GB a second at 40 Mbit/s (arithmetic).
- Loading motion vectors, segment maps and CDFs adds about 0.08 GB a second on 4thTTlsnjFo (measured). Saving them was not counted.
- The test set's streams were not evaluated for traffic.

## On the FPGA card

Measured, Alveo U250 at 90 MHz, image u250-b41-eb8df9c1, 3840 x 2160. Speed without the comparison, two passes. The
pictures were compared in a separate pass, all identical to dav1d's.

| clip | bits | pictures | pictures a second |
|---|---:|---:|---|
| UEQSkaqrMZA | 10 | 240 | 53.6 / 53.6 |
| G6aI1-vYHxM | 8 | 240 | 54.5 / 54.5 |
| a-KVphGrfgQ | 10 | 240 | 53.6 / 53.7 |
| SwSsKM61Bi4 | 8 | 240 | 53.8 / 54.1 |
| 4thTTlsnjFo | 10 | 240 | 48.0 / 48.0 |
| taras-YGehldC-PA | 8 | 250 | 49.0 / 49.0 |

This includes the host software and PCIe; the host was busy with other work, and the clocks a picture are those of the version before. It is not real time for 60 fps video. Source:
`~/measure4k/clips4k_u250-b41-eb8df9c1.txt` on the build machine.

## Reset

One reset input, `aresetn`, active low and **synchronous**: it acts at a rising edge of `clk` and at no other moment. CTRL bit 0 is a reset by
register (the soft reset): the same for the decoder, but not for the engines that write to DRAM, nor for the bus.

`aresetn` must come from a register of `clk` near the block: it has the set-up time of one clock and goes to all of `dec_host`. Inside, `dec_top` takes its reset from
registers of its own, one for each tile engine and one for the rest (`rst_e` in `rtl/dec_host.sv`, K60-304). So `aresetn` arrives there one clock later, when it falls and
when it rises: `dec_top` is in reset for as many clocks as `aresetn` was low. CTRL bit 0 arrives in the same clocks as before.

| Rule | |
|---|---|
| At power-up | hold `aresetn` low for **at least 16 clocks** with `clk` running. Measured on the mapped netlist with every register, memory and input unknown: what the reset can clear is clear after 11 clocks (it runs through pipelines; netlist of eb990c1c, with the reset registers of K60-304) |
| Before the first edge | **every output is undefined**, the AXI valids too, from power-on until the first rising edge with `aresetn` low. The bus must ignore the decoder until then. After that one edge every `valid` and `ready` is known, and stays so when the reset ends with the bus idle (300 clocks simulated) |
| `aresetn` later, in the middle of a frame | at least 16 clocks as well. The bus must be quiet or be reset with the decoder: `aresetn` also clears the count of reads still owed, so an old answer would be taken for a new one. An address can still be on offer until the first clock edge with `aresetn` low; the bus must not take it then (a memory that does answers one burst nobody owes) |
| CTRL bit 0, at any time | the bus needs nothing: an address on offer stays until it is taken, a write burst on the channel gets its beats, answers to old reads are thrown away, and no new address goes out on a port before its last old answer (`rtl/axi_rd_guard.sv`, `docs/damaged-streams.md`) |
| How long CTRL bit 0 | **16 clocks**, for example **8 reads**: write CTRL bit 0 = 1 and wait for its answer, read any decoder register 8 times, each read only after the answer to the one before, write bit 0 = 0. The host guarantees the length; the decoder does not check it. One read holds the reset for at least 3 clocks on the fastest bus the register port allows, so 8 make at least 26, with the clocks the first write needs to get through (simulated). A clock crossing on the way or a slower bus only makes it longer (`tb/test_dec_host_reset.py`) |
| While the decoder's clock is stopped (the chip, between frames) | nothing more: a reset starts it in its own clock, so all 16 edges arrive (`docs/chip-idle.md`) |
| The host after CTRL bit 0 | before it sets up the next frame it waits for the picture flush (DMA_STATUS bit 3 = 0) and the frame-state writer (FS_STATUS bit 0 = 0); before it writes the tile buffer again, for STATUS bit 5 = 0. `HostDecoder.reset` (`tb/host_regs.py`) does all three, and the 8 reads |

**What stays random after the reset.** Data registers and memories have no reset. In the netlist of 0fa8791, 263,512 of 300,256 flip-flops, and all
on-chip memories, keep their power-up values until the decoder first writes them. Each must be written before it is read. That is tested, not proven:
suites `dec_host_poweron_8` and `_10` decode from random registers and memories, with the RTL's own checks on from the end of the reset,
and `dec_host_warm` resets the decoder in the middle of a frame and decodes again from the start (`dec_host_warm_mf`: in the middle of the
motion-field projection, which runs before the frame starts; `_pf` and `_sr`: with the in-loop filters, super-resolution, a palette, three tile engines and
the second reference port at work). They found BUG-103: `p_valid` in
`rtl/recon_top.sv`, "a run of samples is on its way through the residual add", had no reset, and could spoil the first picture after a reset.

## Register map

One AXI4-Lite port, 32-bit words, addresses of 12 bits. Every access is answered with OKAY. A word that is not listed reads 0 and a write to it does nothing.
Base addresses are 40 bits: the low word at the address given, bits 39:32 in the word behind it. The fields bit by bit are in the header of `rtl/dec_host.sv`,
names and layouts for a driver in `tb/host_regs.py`. "Parts": in the chip's build these registers live in the decoder's parts and read 0 (CFG bit 23).

| Address | Name | Access | |
|---|---|---|---|
| `0x000` | ID | R | `0xA71D0001` |
| `0x004` | CFG | R | the build: engines, columns, picture size as powers of two, options |
| `0x008` | CTRL | RW | bit 0 soft reset; [21:16] tile columns; [26:24] lane of the CDF read-back |
| `0x00C` | START | W | bit 0 tile row, 1 frame, 6 load, 7 CDF save. **Bit 6 needs the frame's header first**: with a header the decoder refuses (none written since `aresetn`, 12 bits, a format or a size) nothing is loaded, ERR bit 2 is set, and load done (FS_STATUS bit 3, IRQ bit 3) comes all the same: read ERR behind it. Beside a load, a projection or a tile row that runs it is refused too, with ERR bit 2; then load done is the running one's |
| `0x010` | STATUS | R | tile and frame busy and done, error, reads owed |
| `0x014`, `0x018` | PERF_SYN, PERF_REC | R, **lockable** | clocks lost in the syntax engines and in reconstruction |
| `0x02C` | DEF_ADDR | W | sends DEF_DATA as a CDF row; bit 31: reads the row back (**lockable**) |
| `0x038` | TILE_ENG | RW, parts | lanes of the tile row |
| `0x040` .. `0x05C` | DEF_DATA | RW, reads **lockable** | a CDF row |
| `0x060` .. `0x06C` or `0x300` .. `0x31C` | columns | RW, parts | a lane's first and last column (one or two columns an engine) |
| `0x080`, `0x0C0`, `0x100`, `0x140`, `0x200` .. `0x2FC` | HDR, RH, LH, CH, IH | RW, parts | the frame header |
| `0x180` | DMA_CFG | RW | sample format, planes, flush on |
| `0x188`, `0x18C` | DMA_STATUS, DMA_BEATS | R | the picture's writes |
| `0x190` + 0x10 p | planes | RW | base, stride (+8) of plane p |
| `0x1C0` .. `0x1D8` | FS_CFG, FS_MV, FS_SEG | RW | where the motion vectors and segment ids go |
| `0x1DC` | FS_STATUS | R | state writes, loads and save |
| `0x1E0`, `0x1E4` | PERF_SEL, PERF_VAL | RW; R, **lockable** | one of the counters |
| `0x1E8` | ERR | R | the frame's errors, a bit a cause |
| `0x340` | LANE_ORDER | RW, parts | lanes from left to right |
| `0x400` + 0x40 s | reference table | W | base, stride, size and scale of slot s |
| `0x600`, `0x604` | REF_SLOT, REF_CFG | RW, parts | slots of the seven references, their format |
| `0x700` .. `0x720` | LD_CFG, LD_SEG, LD_CDF, SV_CDF, SV_ENG | RW | frame-state loads and the CDF save |
| `0x724` .. `0x72C`, `0x740` + 0x20 s | MF_NSRC, MF_DST, sources | RW; sources W | motion-field projection |
| `0x800` + 0x10 l | tiles | W | address and length of lane l's tile |
| `0x880` .. `0x888` | TILE_WIN | RW, has a lock | the window the tile bytes must lie in |
| `0x8C0` | IRQ_STATUS | R, write 1 to clear | next section |
| `0x8C4` | IRQ_MASK | RW | |
| `0x8C8` | WATCHDOG | RW | [15:0] units of 65,536 clocks, 0 = off |
| `0x8CC` | READ_LOCK | RW | bit 0 locks until `aresetn`; bit 1 R: the lockable registers can be read now |
| `0x8D0` | VERSION | R | {major, minor}, now 1.0. A driver refuses a major number it does not know. 0: a build before 2026-12-31 |
| `0x8D4` | FEAT_SIZE | R | {largest height, largest width} |
| `0x8D8` | FEAT | R | [3:0] engines, [7:4] columns an engine, [8] 8 bits, [9] 10 bits, [10] 12 bits, [11] 4:2:2 or 4:4:4, [12] 4:2:0, [13] monochrome, [14] film grain applied, [15] output scaling, [16] packed 10-bit references, [20] superblocks of 128, [31:24] KB of cache a reference port |

## Interrupt, idle, lock

Three pins beside the buses (`rtl/host_ctl.sv`; 718 um2 or 900 NAND2 on Nangate45, 67 flip-flops). They and their registers run on the clock that never stops. A soft reset changes none of the registers; `aresetn` clears them.

**`irq`** is a level from a register: up while a bit stands in IRQ_STATUS that is 1 in IRQ_MASK. After `aresetn` the mask is 0.

| Bit | Cause |
|---|---|
| 0 | a tile row is decoded, or its START was refused (not when it was refused because a tile row runs: then that row's end is the cause) |
| 1 | the frame is through the filters, or its START was refused |
| 2 | all of the frame is in DRAM (picture, motion vectors, segment ids): the next frame may start |
| 3 | the load is done, or refused for its header |
| 4 | the CDF save is over, or was refused |
| 5 | ERR got a cause, also one that already stood |
| 6 | watchdog |
| 7 | `idle` has risen |

IRQ_STATUS collects with the mask at 0 as well. A cause that comes in the clock of its clear stays. For the driver:

1. Read IRQ_STATUS, write the same value back, **then** read STATUS, ERR and the rest. In the other order an event between the two is lost.
2. The write is answered before it has arrived. Any read behind it waits for it; only then has `irq` fallen.

**Watchdog.** It counts the clocks in which work is there and no part of it ends. A part is a tile row, a row or strip out of the filters or in DRAM, a load or a save. At the limit bit 6 comes, and
again after each such time. It only reports: the host gives the frame up with the soft reset. The time in which the host leaves an open frame without its next tile row
counts too. One unit is 0.2 ms at 330 MHz; the limit must be longer than the slowest row and than the memory can be blocked.

**`idle`** comes from a register: nothing runs, no address, data or answer is under way on any port, and no register access is waiting. A soft reset that still waits for the memory's
answers keeps it down. **It may be trusted only while the host has no register access under way and starts none**: it falls one clock after an access has arrived.
Then `clk` may be stopped, or the power taken away. After power-down everything is lost, and `aresetn` comes first. `idle` is 0 during `aresetn`.

**`dbg_read_en`** opens the registers through which data of the stream, or counts made from it, can be read. At 0 they read 0, so a pin that is forgotten is the safe side. READ_LOCK bit 0
closes them as well, until `aresetn`. The pin must stand still while the decoder works. What leaves the block otherwise:

| Way out | With the pin at 0 |
|---|---|
| DEF_DATA after a read-back (DEF_ADDR bit 31): the adapted CDF rows | closed: no row is read, DEF_DATA reads 0 |
| PERF_SYN, PERF_REC, PERF_VAL (state, motion compensation and pace counters): clocks that depend on the content | closed |
| STATUS, ERR, DMA_STATUS, FS_STATUS, IRQ_STATUS, `irq`, `idle`: how long a frame takes and whether the stream is damaged | **open**, the driver needs them |
| DMA_BEATS: depends on the picture's size and format alone | open |
| header, addresses, sizes: what the host wrote itself | open |
| the bus: picture, motion vectors, segment ids, CDF rows (START bit 7), **to any address the host names** | **open**: the memory's protection must cover all ports, the writes above all (AV1-33) |
| scan chains and memory test of the chip (K60-305) | not in the RTL; the chip must close them after the factory |

On the FPGA card the pin is tied to 1, and `irq` and `idle` are not connected.

Suites: `host_ctl_unit` (against a model, clears in the clock of a cause), `dec_host_irq` (a host that reads a status register again only after an interrupt; refused starts and a tile without a frame, watchdog, lock,
VERSION and FEAT), `dec_host_irq_pin` (the pin at 0). With a planted fault each: `host_ctl_unit_lost`, `dec_host_irq_lost`, `dec_host_irq_refused`, `dec_host_irq_noframe`, `dec_host_lock_lost`, `dec_host_idle_lost`.
`idle` is compared with the ports and the parts' busy signals in every clock of every `dec_host` simulation.

## Host values with a limit

The registers are described in the header of `rtl/dec_host.sv`. Three values of the host's pick an entry of a memory or of a register array that has fewer entries
than the value's bits can name. Past the end of an array RTL, FPGA and chip may each do something else, so the decoder limits these values where it takes them
(since 2026-12-30, K60-303). None of them sets an ERR bit, none can hang the decoder.

| Register | Allowed | Another value |
|---|---|---|
| `0x02C` DEF_ADDR [10:0], the row of the CDF tables | 0 .. 1500 | the write does nothing: with bit 31 clear no row is written, with bit 31 set DEF_DATA keeps what it holds |
| `0x724` MF_NSRC [2:0], sources of the motion-field projection | 0 .. 5 | 6 and 7 count as 5, and read back as 5. A source whose ROWB is 0 is skipped |
| `0x180` DMA_CFG [5:4], planes of the picture less one | 0 (one plane), 2 (three) | bit 4 is not kept and reads 0: 1 counts as 0, 3 as 2 |

Suite `dec_host_bad_values` writes such values and compares the pictures of that frame and of the frames after it.
**The picture's size** comes from the frame header alone (since 2026-12-30, K60-266). A header that contradicts itself is refused at the start with ERR bit 2,
like 12 bits: nothing is written, STATUS shows tile and frame done, and the next good frame starts as always. Refused are a width or height of 0 or above 4096, `mi_rows` that
is not the `frame_height`'s, and `mi_cols` that is not the `upscaled_width`'s in a frame without super-resolution.
`0x19C`, `0x1AC` and `0x1BC` (SIZE until then) are reserved: a write does nothing, a read gives 0.
With super-resolution `mi_cols` and `superres_denom` are not compared with the width. Wrong ones write nothing outside the picture, but the frame may never end: only the soft reset ends it then.

**Bases and strides lose their low bits** (since 2026-12-30, BUG-107). The register keeps the value without them, and a read gives it without them.
(The reference table and the projection's sources always read 0.) The host must round before it writes: a base that needed those bits now points below the area.

| Registers | Multiple of | Low bits that read 0 |
|---|---|---|
| bases and strides of the picture `0x190` .. `0x1B8` and of the references `0x400` .. `0x5E8` | 64 bytes | 6 |
| bases and row sizes of the state areas: `0x1C4`, `0x1CC`, `0x1D0`, `0x1D8` (written), `0x704`, `0x70C`, `0x710` (read), `0x718` (CDF save), `0x740` + 0x20 s and `0x748` + 0x20 s (projection) | 8 bytes | 3 |

Until then such a base could end the decoder's work for good: a CDF save that met a 4 KB page's end there asked for 256 beats and sent 32, and no soft reset ended that.
Suites `dec_host_align`, `dec_host_align_cp`; `dec_host_align_lost` takes one mask out and must fail.

**Starts beside running work are refused** (since 2026-12-31): START bit 0 while a tile row runs, and START bit 6 while a load, a projection or a tile row runs. ERR bit 2 is set;
what runs is not disturbed and reports its own done. START bit 6 with a header that is refused at the frame's start (12 bits, a format or a size) is refused too, and its load is
"done" at once. Suite `dec_host_starts`.

**What must stand still.** These registers are read while the decoder works, and nothing checks a write to them:

| Registers | From | Until |
|---|---|---|
| the headers, the reference table, bases and strides of the references and the picture, DMA_CFG (sample format, number of planes) | START bit 1 | all of the frame is in DRAM (IRQ bit 2) |
| the registers of the load (`0x700` and up) and of the projection (`0x720` and up) | START bit 6 | the frame's last tile row is decoded. Load done says only that the CDF rows are in: the segment map and the motion field follow band by band |
| tile columns, the lanes in use, LANE_ORDER, TILE_ENG | START bit 0 | that tile row is done |

**Two values that must be as given here.** DMA_CFG bit 8 must be 1 in a build with a ring of rows (`FRAME_WIN` above 0, so in every build for a card or a chip). With
super-resolution `mi_cols`, `superres_denom` and `frame_width` must fit each other (specification 5.9.8): the decoder does not compare them, see "The picture's size" above.

**Base addresses and strides are not checked otherwise.** The decoder writes where they say. Keeping it to its own memory is the integrator's address window (AV1-33).

The limits protect the arrays, not the picture: a value inside the range that is wrong for the frame gives a wrong picture. The other rules
for the host are in [picture-flush.md](picture-flush.md) and in the header of `rtl/dec_host.sv`.

## A frame that does not end

The decoder ends no frame by itself; its watchdog only reports ("Interrupt, idle, lock"). It waits for ever when a tile never comes, when the memory does not answer, or when host values contradict each other in a way it does not refuse. So:

- **The driver sets a time limit for every frame**, from START to the last row written (STATUS bit 4, then DMA_STATUS bit 3 = 0). At 60 pictures a second a frame has 16.7 ms;
  a limit of a few times that is safe unless the memory can be blocked for longer.
- **When it runs out the driver gives CTRL bit 0**, as long as "Reset" above says, and waits for the three idle bits named there. The frame is lost, and so is every frame that
  refers to it. If the idle bits do not come either, the memory does not answer, and only `aresetn` helps.
- The next frame is right. Simulated: 127 frames with wrong sizes, of which 64 stood still and 63 ended wrong (the decoder before 2026-12-30, which took the size from the host as well):
  after CTRL bit 0 the next good frame was bit-exact in all 127. Suites `dec_host_bad*` and `dec_host_warm*` do the same with damaged streams and resets at many moments.

A driver sees damage to the stream sooner than by the limit: ERR is read when the frame has ended ([damaged-streams.md](damaged-streams.md)).

## State between frames: the host's part

The decoder does not carry coded state from one frame to the next by itself. It reads and writes the state where the host tells it, and cannot see a wrong choice: the picture is wrong and
no ERR bit is set. The host keeps for each of the eight reference slots where the picture, the motion vectors, the segment map and the CDF rows of that slot's frame are, and its
header fields. `HostDecoder.decode_frames_inter` (`tb/host_regs.py`) does all of this; the numbers in brackets are sections of the AV1 specification.

- **Segment map to load (7.20, 7.21).** The primary slot's, only if this frame uses segmentation and that slot's frame had the same `mi_rows` and `mi_cols`. Otherwise an inter frame loads
  zeros (the zero-map mode).
- **Segment map to hand on.** A frame with `segmentation_update_map` = 0 passes the area it loaded on to the slots it refreshes. **If the primary slot's frame had another size,
  the map is all zeros**: the decoder has written them to this frame's own area, and that is the one to hand on (BUG-109: our own test bench had this wrong).
- **CDF rows.** Load the primary slot's; without a primary slot the defaults, by `base_q_idx`. A frame with `disable_frame_end_update_cdf` saves none: its slots get the rows it started with, the
  defaults of its own `base_q_idx` included. Otherwise they are saved from the lane of `context_update_tile_id`, after that tile's row.
- **Motion-field sources (7.9).** The host picks them by order hint. A slot whose frame had another `mi_rows` or `mi_cols`, or was a key or intra-only frame, is no source.
- **Header before the load.** The frame's header registers are written before START bit 6: the loader and the projection take the size from them, and without a valid header the load is refused.
  A soft reset (CTRL bit 0) keeps the header registers, `aresetn` clears them.
- **Buffers.** Because areas are handed on, a slot can name a map or CDF rows inside another frame's buffer. A buffer is free only when no slot names its picture **or** any of its areas.
- **Reference sizes.** A slot's width is the upscaled one, and the scale factors are that width and the slot's height over this frame's `FrameWidth` (the coded one, before super-resolution) and `FrameHeight` (7.11.3.3).
- **A key frame shown again** (`show_existing_frame`) puts its picture, its areas and its header fields into all eight slots (7.21).
- **From the header parser:** loop filter deltas, segmentation features and global motion of the primary slot, or their defaults, are filled in by the host; the decoder has only this frame's values.

## What the memory must do

- **A write that has its answer is seen by every read after it, on every port.** The picture goes out on one port and comes back as a reference on two others, and the decoder takes the
  write's answer (`BVALID`) for "it is there". An interconnect or a cache that answers writes early must keep this for all five channels.
- **Read answers come in the order of the addresses** on each port. There are no ID signals. `RLAST` is up at each burst's last beat and nowhere else, and no beat comes that was not asked for.
- **Write addresses and write data may be taken in any order.** The decoder offers a burst's data without waiting for its address to be taken, and never makes a `VALID` wait for a `READY`
  (since 2026-12-31; before, a memory that waited for the data first stopped the decoder). Suites `dec_host_aw_wait`, `dec_host_aw_first`.

## Secure and non-secure accesses

All five AXI address channels of `dec_host` (`m_axi` read and write, `m_rf_axi` read and write, `m_rf2_axi` read) carry the same constant on `ARPROT` / `AWPROT`,
the parameter `AXI_PROT`, by default `3'b010`: bit 0 = 0 unprivileged, **bit 1 = 1 non-secure**, bit 2 = 0 data. Until 2026-12-28 it was `3'b000`, a secure access:
behind a firewall that goes by this bit (TrustZone) the decoder would have passed for a trusted master. No module inside `dec_host` has the signal.

What the surroundings do with it, by reading:

- **Card.** Nothing looks at it. The SmartConnect in front of the memory hands it on and is generated with `C_SEG_SECURE_READ_ARRAY` and
  `C_SEG_SECURE_WRITE_ARRAY` 0, so it refuses no access for it. `rf_ddr_bridge` hands on `AWPROT` of the SmartConnect's writes, gives its own `3'b000` with the
  picture flush's writes and reads no `ARPROT`. The DDR4 controller has the inputs `awprot` and `arprot` and uses neither.
- **Memory twin** (`tools/memtwin`): ties it to 0 or leaves it open.
- **Simulation** (`tb/axi_mem.py`): compares it with `3'b010` on every burst of every port of `dec_host`; another value is an AXI error, and the suite fails.
- **Chip.** There is no integration of the decoder into a system yet, so nothing there reads it. Where one has a firewall, the decoder's memory must be open to
  non-secure masters, or `AXI_PROT` is set to `3'b000` for a decoder that works on secure memory only. The bit says how the decoder presents itself. It
  protects nothing by itself: the host still chooses every address, and registers can be read back ([bitstream-reader.md](bitstream-reader.md), section 3).

## Open

- Layout of the whole decoder; memory macros with a real area.
- Power: nothing is known.
- Another process: needs a library for it.
