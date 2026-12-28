# The decoder reads its tile bytes from DRAM (K60-121)

2026-12-27: design A is chosen, for batch 34. **Built** (steps 1 to 4 of section 5): `rtl/tile_fetch.sv` in `rtl/dec_host.sv`, the benches and the host
software. Not yet on a card. Until batch 33 the host's CPU pushed a tile's bytes, four at a time, through a register into a 4 KB FIFO a lane. In a chip nobody
should do that: the largest frame of our set holds 1.33 MB, 333,000 register writes in one frame time. ("Today" below is that state.)

## Short answer

- The host writes the tiles to DRAM and gives each lane an address and a length. One START a tile row, as today.
- The reads go through `m_axi`, the 64-bit port that loads the frame state. No new port, and nothing on the reference ports.
- 256 bytes a lane are enough, all in one small memory: 16 kbit instead of 279 kbit.
- The push registers go in the same change, with the host software and the benches.
- What it brings on the card: 1.0 % of the clocks over batch 31's set, up to half of a frame's on single frames, and counters
  that no longer depend on how busy the host computer is.

## What was measured

**Lateness on the card** (`P_late`, [pace-counters.md](pace-counters.md); measured, 90 MHz).

| run | clocks lost to late bytes | frames over 5.5 M clocks | without the lateness |
|---|---:|---:|---:|
| batch 31, test set, 9,980 frames | 1.00 % | 100 | 92 |
| batch 31, six 4K clips, 1,528 frames | 0.09 to 0.36 % a clip | 1 | 1 |
| batch 32, the same six clips | 0.27 to 9.71 % a clip | 16 | 2 |

The worst frames of the set lose 46 to 50 % (first frames of three `svt-ld` clips, 1.8 to 2.3 M clocks). In the last run 14 of
16 frames were over the limit only because bytes came late: the machine was at load 56 to 120 during that run.

**How fast an engine takes bytes** (simulated: `tile_syntax` alone, bytes always there, reconstruction never in its way, so this is
the engine's own pace and more than it does in the decoder). `BYTE_PROBE=1` and `tools/tile_bytes.py`; the most bytes in any window:

| window, clocks | EuroTruckSimulator2-aom-rt-ld 0 | MINECRAFT-svt-scm 1 | PierSeaSide-aom-hi-sb64 0, a part | natural_lossless_8bit 0 |
|---:|---:|---:|---:|---:|
| 16 | 5 | 5 | 5 | 5 |
| 128 | 17 | 18 | 15 | 13 |
| 1,024 | 106 | 112 | 76 | 77 |
| 16,384 | 1,230 | 1,348 | 1,018 | 1,140 |
| mean, bytes a clock | 0.068 | 0.065 | 0.048 | 0.066 |

- EuroTruckSimulator2 0: the whole 4K key frame, 750,395 bytes in 8 tiles; the highest mean rate of the set's frames over 50 KB.
- MINECRAFT 1: a whole 4K inter frame, 342,034 bytes, but only 471 of its 8,678 blocks are inter: many bytes mean many coefficients.
- 4thTTlsnjFo 1: a whole 4K frame with 15,678 inter blocks of 22,077, 485,210 bytes in four tiles, 0.052 bytes a clock on average, at most 17 in 128 clocks
  and 1,072 in 16,384. With 256 bytes a lane nothing is lost to the memory at 1,000 or 2,000 clocks.
- PierSeaSide 0: the set's largest frame, 1.33 MB; stopped after 48,000 bytes, in the second tile. The lossless one is small, and whole.
- On the card no frame over 50 KB has a mean above 0.068 bytes a clock of engine work. The 5 bytes in 16 clocks are the window's fill at a tile's start.

**Buffer against latency** (modelled: a replay of these traces; 64-byte bursts, asked for when the buffer has room; a late byte moves
everything behind it). Clocks lost after the first byte, worst of the four traces:

| latency, clocks | 128 bytes | 192 bytes | 256 bytes | 512 bytes |
|---:|---:|---:|---:|---:|
| 480 and less | 0 | 0 | 0 | 0 |
| 1,000 | 4.6 % | 0 | 0 | 0 |
| 2,000 | 55 % | 5.8 % | 0.02 % | 0 |

The replay counts whole lines from the tile's first byte. The hardware's lines start where the memory's do, and it asks when 8 words are
free, so it has between 25 and 32 words asked for, not always 32.

1,000 clocks are 3 µs at 330 MHz. K60-272's slow case is 360 ns, about 120 clocks. The loader can be ahead in the queue with
8 bursts of 16 beats, 128 clocks more. So 256 bytes leave a reserve of about eight, and still cover an engine twice as fast.
At the start of a tile row each lane waits one latency for its first byte.

**Room on the ports.** At 0.07 bytes a clock four engines take 0.28; the 64-bit port moves 8. The loader and the projection use at
most 200,404 beats a frame, 16 % of the clocks in the worst frame of the set (measured). The largest frame's bytes are 167,000 beats in
14 M clocks, 1.2 % (arithmetic). At 40 Mbit/s the DRAM sees 0.005 GB a second more, against 1.4 to 3.4 for the references.

## Three designs

| | A: registers, on `m_axi` | B: registers, a port of its own | C: a list in DRAM, on `m_axi` |
|---|---|---|---|
| host, a tile row | address and length a lane, START | the same | nothing: one list and one START a frame |
| ports of the chip | 3 read, as today | 4 read | 3 read |
| card's block design | unchanged | one more master on `sc_mem`, address map, timing | unchanged |
| latency | up to 128 clocks behind the loader | none of that | as A |
| new error cases | few | few | the list itself: read errors, bad entries, a row count that does not fit |
| beyond the bytes | - | - | the pause between tile rows, and the CDF save after the context tile's row, move into hardware |

**Recommended: A.** B buys latency that 256 bytes already cover. The 512-bit reference port was ruled out: answers come in the order of the
requests, so a tile byte would wait behind the reference rows under way (16 today), and each of its bursts would take a turn from the one reader that
latency does slow down (K60-272).

C is the better interface if the pause between tile rows matters. That is not known. On the card 60,000 / 138,000 / 284,000 clocks (medians)
lie outside the tile rows with 1 / 2 / 4 of them, but those runs read all counters after every row, and the reading is in the
figure. To be measured without the counters first. A does not stand in the way: C would fill A's registers.

## 1. What the host writes

For lane *l*, at 0x800 + 0x10 *l* (free today):

| offset | register | |
|---|---|---|
| +0 | `TILE_LO` | address, any byte |
| +4 | `TILE_HI` | bits 39:32 |
| +8 | `TILE_LEN` | bytes; 0 is a tile without bytes |

- The host puts the whole temporal unit into DRAM and points into it. Nothing is copied or aligned.
- Order: bytes in DRAM, registers, START.
- **The registers are the counters.** `tile_fetch` holds them and counts in them, so there is no second copy. They are write only (a read gives 0), START
  uses them up, and every row needs all three words of each of its lanes again. A lane without them gets no bytes.
- **A write while a row runs is refused** and sets ERR bit 10; nothing of the running row changes. That is a comparison of the state and one gate a
  write, so no assertion instead.
- One tile a lane and START. Eight columns are eight lanes, paired by size as today (`lanes_of`, `LANE_ORDER`). Four tile rows are four
  STARTs; the registers of a row are written after the row before is done.
- `eos` goes: the length says where a tile ends.
- A write by a part of a word is not taken and sets ERR bit 10 too.
- CFG bit 31 tells an image that reads the bytes itself. CFG bit 2, an end of stream a lane, is 0 now.
- The buffer is free when the tile row is done **and** STATUS bit 5, "tile reads owed", is 0. After a soft reset too: the reads in
  flight are answered later. `HostDecoder` waits once a frame, in the soft reset before it.

## 2. The port

- `rtl/rf_axi_mux.sv`, the mux the reference ports had, between `dec_top`'s reads and the guard (`axi_rd_guard`) of `m_axi`. The two sides take
  turns, and it has a register stage towards the guard. A tile burst is 8 beats at most, one 64-byte line.
- It cannot lock up: the loader takes every beat, and projection and tile bytes ask only for what they have room for.
- The one-owner rule between loader and projection inside `dec_top` stays as it is.

## 3. The buffer

- One memory of 256 x 64 bits, one write and one read port, 32 words a lane, and an 8-byte output word a lane (`BUFW` words a lane is a parameter). Four engines read
  at most four bytes a clock together, one word every two clocks.
- 16,384 bits instead of 8 x 1,024 x 34 = 278,528. That is 0.1 % of the decoder's 276.7 Mbit: welcome, no reason by itself.

## 4. Damaged streams

| case | what happens |
|---|---|
| tile needs more bytes than its length | zeros, the tile ends (as today) |
| tile needs fewer | the rest is not asked for; what is under way is thrown away at the next START |
| length past the host's buffer | the hardware cannot know. The parser checks sizes against the OBU, as today. The hardware reads the given range and nothing else |
| what "the given range" is | the 8-byte beats that hold it: up to 7 bytes beside it on either side, never in another 4 KB page |
| length of 64 MB or more, a range past the 40-bit address or outside the window below, or a register of the lane not written since the last START | refused: no read, the tile gets no bytes, ERR bit 10 |
| a register written while a row runs | not taken, ERR bit 10; the row goes on unharmed |
| read error on the bus | the lane's stream ends with the last whole word before it, so tile and frame end; **new** ERR bit 11, also in STATUS bit 2. It counts for bytes read ahead too, which the tile might not have needed |
| soft reset, abort | `axi_rd_guard` throws away what is owed; "tile reads owed" stays 1 until then |
| reads owed when the row is done | they are counted then, and that many bursts are thrown away, across the next START too |

- ERR bit 10 is "FIFO overflow or partial write" today. Neither can happen any more, so the bit gets the new meaning. All other causes stay.
- One hang of [damaged-streams.md](damaged-streams.md) disappears: bytes missing and no end of stream. A missing tile still hangs until the soft reset.
- `tb/test_dec_host_bad.py` watches every byte read. `tb/tile_range_chk.sv` is bound into every build and
  stops the simulation at a read outside a lane's own beats.

**The address window (K60-282).** The host software takes a tile's size from the stream; if it takes a wrong one, the range it writes is wrong. The window is a second limit,
set once by software that never looks at a stream: 0x880 the first and 0x884 the last 4 KB page (address bits 39:12), 0x888 bit 0 on, bit 1 locked. A tile with a byte outside is
refused like the others in the table. Locked, the three registers take no write until `aresetn`; a soft reset does not clear them. A write that is not taken sets ERR bit 10.
Off after `aresetn`; `HostDecoder` does not use it. CFG bit 2 (with bit 31) says that it is there. It covers tile bytes alone: the references, the picture, the
sideband and the CDF areas have addresses from the host too, which this does not check.

**Too few bytes (K60-282).** A tile may take 14 bits of padding behind its last byte (specification 8.2.4). `msac` counts them, and the 15th sets **ERR bit 12**, also in STATUS
bit 2. The picture goes on as before, with zeros. So a cut tile, a length that is too short, a refused tile and one ended by a read error all show it, if they need
the bytes. Changed bytes in the middle often do not: it is no check of the content.

## 5. The push registers

They are gone: `DATA1`, `DATA4`, `eos`, the FIFO counts, the lane select for pushes. The select stays for reading CDFs back.

Order, one branch, one merge:

1. `rtl/tile_fetch.sv` (registers' values in, bytes out) with a bench of its own: random addresses, lengths, latencies, errors, resets.
2. One function in `tb/host_regs.py` that gives the register writes of a tile row. The benches put the bytes into their memory and call it.
3. `dec_host`: the new module instead of the FIFOs, the mux, the ERR bits, a bit in CFG. All `dec_host` suites; same pictures.
4. Host software: one `pwrite` of the frame's tiles through the DMA channel, behind the default CDF rows at the top of the region, then the registers. `hl_push` is deleted.
5. `TS_PUSH_GAP` goes. `TS_TILE_LAT=n` makes the memory slow for the tile bytes alone, `n:b` for the last b bytes of each tile (`TS_AXI_HOLD` would slow the loader too); it must still move `P_late`.
6. Netlist replay, then an image.

**The price:** new host software does not drive old images. It reads the CFG bit and says so; an old image needs the host of its own commit.

K60-249 (pushing from C) is then not needed.

## 6. Clocks and gates

- **Card:** at most the lateness above: 1.0 % of the set's clocks, 8 of its 100 frames over 5.5 M. What stays is one latency a tile row, and the DMA of
  the bytes if it is not done while the frame before decodes. How long that DMA takes was not measured.
- **Chip:** no clocks against today's figures; the simulations feed the bytes in time already. It removes work the chip's CPU could not do.
- **Gates** of `tile_fetch`, eight lanes, registers included (synthesised alone, Nangate45, before buffers are inserted): 19,600 NAND2, 1,488 flip-flops.
- **Where they are** (an earlier version of the block, 20,850 NAND2 with the buffers): address and length counters 25 %, the lanes' output words 20 %, gates shared
  by several parts 25 %, small state and control 16 %, pointers 7 %, byte select 4 %, the queue of lanes 4 %.
- **Output words of 32 bits** instead of 64 (measured, not taken): 17,500 NAND2, 1,225 flip-flops. The two clocks between two words then come twice as often, and
  the upper half of a word keeps its place in the buffer longer. `tools/tile_bytes.py rtl`, clocks lost in three whole 4K frames
  (EuroTruck 0, MINECRAFT 1, 4thTTlsnjFo 1: 11.1, 5.3 and 9.3 million clocks):

  | latency | 64 bits | 32 bits |
  |---:|---:|---:|
  | 1,000 | 201 / 262 / 758 | 392 / 499 / 1,507 |
  | 2,000 | 201 / 470 / 758 | 392 / 988 / 1,507 |

- **The chip's clock:** `tile_fetch` alone needs 1.37 ns (the same run), against 2.30 for the decoder.
- **In `dec_host`** (measured with a shell of flip-flops in place of `dec_top`, worse of two numberings, before and after): 202.0 -> 218.8 kNAND2 (+17),
  19,854 -> 21,225 flip-flops, memories 280,604 -> 18,460 bits. The worst path is the picture flush's as before, 1.42 and 1.40 ns. The multiplexer and the
  guard on `m_axi` need 0.59 ns from a register; `fs_load`, whose address comes first, needs 1.21 alone. The whole decoder has not been synthesised with it.

## Open

- The pause between tile rows without counter reads (decides on C).
- The time of the DMA write, on the card.
- `chip_check` of the mux in front of the guard, with step 3.
