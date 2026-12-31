# The bitstream reader: what is there, what is missing (K60-282)

2026-12-27, design, step 1. No RTL written. Read at 9bb0dd3 (`k60-121-b34`, batch 34's reader, its suites still running) and 93c2dad (`batch-34`).

## Short answer

- **The reader exists.** K60-121 built it: `rtl/tile_fetch.sv`, wired into `dec_host` in 203cced. The host gives each lane an address and a length, the
  decoder fetches the bytes over `m_axi`. The design is [tile-bytes.md](tile-bytes.md) on that branch; this note does not repeat it.
- **Two things asked for here are missing:** an address window that the stream's software cannot get past (section 3), and an error when a tile needs more
  bytes than it has (section 4). Today such a tile decodes to a wrong picture and no error bit is set.
- **The host should keep parsing the tile sizes**, not the decoder (section 2). A tile table in DRAM is not needed yet.
- A DRM path needs more than a window on this reader: section 3 says what.
- Proposed: finish and merge K60-121 as it is, then the two additions as one small change on top.

## 1. What exists

| asked for | state | where (9bb0dd3) |
|---|---|---|
| read the bytes from DRAM, a few bursts ahead for each lane | built: 256 bytes a lane, 64-byte bursts | `rtl/tile_fetch.sv` |
| fed by | registers 0x800 + 0x10 *l*: address, address high, length; START bit 0 | `rtl/dec_host.sv:646-652` |
| port | `m_axi`, 64 bits, shared with the state loader and the motion projection, taking turns; **not** the reference ports | `dec_host.sv:251-261`, `rtl/rf_axi_mux.sv` |
| never outside the range given | built; reads the 8-byte beats that hold the range, so up to 7 bytes beside it, which no engine sees. A checker bound into every simulation stops at any other read | `tb/tile_range_chk.sv` |
| size 0 | the lane ends at once, zeros are decoded, **no error** | `tile_fetch.sv`, `a_none` |
| range past 40 bits, 64 MB or more, register missing | refused, nothing read, ERR bit 10 | `a_bad` |
| AXI error | that lane ends, ERR bit 11, STATUS bit 2 | `err_rd` |
| abort in mid-read | `axi_rd_guard` throws the late beats away; STATUS bit 5 says when the buffer is free | `dec_host.sv:260`, `:796` |
| truncated tile | zeros after the last byte, tile and frame end, **no error** | `rtl/msac.sv:195` |
| several tile groups, `tile_start_and_end_present_flag`, 1 to 4 size bytes | the host's parser, with bounds checks; a tile group that promises more than it holds is refused there | `tb/obu_parser.py:1286-1316` |
| window for a secure path | **missing** | |
| tile table in DRAM | not built (design C of tile-bytes.md) | |
| old push path behind a switch | gone, decided 2026-12-27 for K60-121. CFG bit 31 tells the images apart; an old image needs the host of its own commit | |

## 2. Who finds the tiles

**The host.** Reasons:

- It has parsed the frame header anyway, which says where the tile data begins and how many bytes a size field has. What is left is one field a tile: 8 columns and
  64 tiles at most at level 5.1 (specification, annex A).
- It must know all sizes of a tile row before the start: two columns share an engine, paired by size (`lanes_of`, `LANE_ORDER`).
- A parser in the decoder would add OBU headers, leb128, tile group headers and a chain of dependent reads, all driven by the stream. That is the part one
  wants least in hardware when reads must stay inside a buffer.
- Encryption does not change this. The AV1 binding for ISO files protects only the `decode_tile` bytes; "all other parts" of tile group and frame OBUs
  shall be unprotected (AV1-ISOBMFF, section 4.1). So the size fields are in the clear; that they are not named there is my reading.

**A table in DRAM** (the host writes all rows' addresses and lengths once a frame) only wins the pause between tile rows. Of the 27 clips in `~/measure4k`
(counted) 20 have one tile row, 6 have two, one has four. 4thTTlsnjFo has one row of four tiles in all its frames. **Not now.** What decides it: the pause measured on
the card without counter reads between rows, which tile-bytes.md lists as open.

## 3. The address window

**What it is for.** `tile_fetch` keeps to the range the host wrote. If the host software takes a wrong size from a stream, the range itself is wrong. The window
is a second limit, set once by software that never looks at a stream.

| address | register | |
|---|---|---|
| 0x880 | `TILE_WIN_LO` | first page, address bits 39:12 |
| 0x884 | `TILE_WIN_HI` | last page, inclusive, address bits 39:12 |
| 0x888 | `TILE_WIN_CTL` | bit 0: on; bit 1: lock, the three registers take no write until `aresetn` |

- Off after reset. The present host and the card work unchanged. 0x880 to 0x888 are free today.
- With it on, a lane whose first or last byte lies outside gets no read at all, no bytes, and ERR bit 10: the case "a tile the decoder does not read".
- Whole pages, so the up to 7 bytes beside the range cannot leave the window either.
- The check goes where `a_bad` is made: the lanes pass there one at a time after a start, so one pair of 28-bit comparators serves all eight.
- A soft reset does not clear the window; `aresetn` does. A write while a row runs is refused like the lane registers'.
- CFG has no free bit but bit 2, which the push path left. Taking it for "has a window" is possible: old images with the push path show 1 there, but their bit 31 is 0.

**This is not a secure path yet.** The host also writes these addresses, and the window covers none of them: the eight references, the picture's planes, the
sideband, the CDF and segment areas, the motion field sources. Software that is not trusted could let the decoder read a protected stream and write the picture to
open memory. For DRM:

1. The chip's memory firewall must bind **all** our ports, writes above all. That is outside the decoder, and it makes the window here a second lock.
2. `ARPROT` and `AWPROT` say non-secure on every port since AV1-32 (`dec_host`'s parameter `AXI_PROT`; [datasheet.md](datasheet.md), "Secure and
   non-secure accesses"). A decoder that is to work on protected memory at times needs an input or a locked register for bit 1 in place of the parameter.
3. Read-back of adapted CDF rows through registers (0x02C bit 31) and the performance counters say something about the content; since 2026-12-31 the pin `dbg_read_en` and READ_LOCK close them ([datasheet.md](datasheet.md), "Interrupt, idle, lock").

I would make 3 a ticket of its own.

## 4. A tile that needs more bytes than it has

The arithmetic decoder may use up to 14 bits of padding behind the tile's last byte. More means a damaged stream: "SymbolMaxBits is greater than or equal to -14"
whenever a tile ends (specification, exit process for the symbol decoder). `msac` feeds the padding and does not count it.

Measured in the syntax model (`tools/tile_past_end.py`):

- 48 streams as they are (8 of ours, 40 small Argon ones), 1,195 tiles: the least value is -14, reached often, and never below. So the check would not refuse a valid stream there.
- 145 of these tiles with 1 to 16 bytes or half of them cut off at the end: 686 of the cuts changed what is decoded, and **682 of those end below -14**. The other 4 are Argon tiles.
  305 more cuts took only bytes nobody needs; they are not flagged, rightly. 11 cuts are flagged though the symbols came out the same.
- 129 tiles with eight bytes changed in the middle: 50 are flagged.

So a check catches truncation, the case this reader is asked to report. It is no check of the content: changed bytes in the middle are often not seen.

**Proposal.** `msac` counts the padding bits it consumes, 4 bits and a "more than 14" flag, with a copy for the waiting tile (TPE = 2). The flag, once up, is **ERR bit 12**, and
goes into STATUS bit 2. The picture ends as today. The count uses the shift amount one clock late from a register, so the renormalisation path does not get longer. It also covers a length of 0 and a wrong length from the host.

## 5. Bytes, latency, buffer

Nothing here changes tile-bytes.md's choice of 256 bytes a lane.

| | bytes a clock | how known |
|---|---:|---|
| one engine, mean over a whole 4K frame, highest of the set | 0.068 | simulated, engine alone (tile-bytes.md) |
| one engine, most in 128 clocks | 0.14 (18 bytes) | the same |
| 4thTT frame 18, all four lanes: 435,481 bytes in 3.94 M clocks | 0.11 | computed from a simulation |
| its largest tile, 142,072 bytes | 0.036 | the same |
| what the CPU delivered on that frame | 0.0985 | measured on the card (chip-dram.md) |
| what the 64-bit port moves | 8 | |

- **Latency** (modelled, chip-dram.md): idle 36 clocks on LPDDR5, 58 on shared LPDDR4X; 46 to 175 on average under load. 256 bytes lose nothing up to 480 clocks and almost
  nothing at 2,000 (replay of traces, tile-bytes.md).
- **Port:** in frame 18 the state loader and the projection read 1,035,776 bytes over `m_axi`, 3.3 % of its beats (simulated); the tile bytes add 1.4 % (computed).

**Both feeds behind the chip's DRAM.** The two trees below are the commits just before and with the reader, each with K60-272's DRAM model picked onto it.

| run | feed | LPDDR5 | shared LPDDR4X |
|---|---|---:|---:|
| `inter_obmc_8bit` 1, 384x256, frame clocks | push | 25,527 | 35,233 |
| | reader | 25,527 | 36,039 |
| the same, clocks lost to late bytes (`P_late`) | push | 6 | 6 |
| | reader | 48 | 71 |

- All four pictures are identical to the model's (simulated). The reader's late clocks are its first byte: one trip to the memory a tile row.
- The 806 clocks between the two on shared LPDDR4X are not lateness (65 clocks). I take them for the random traffic of the other users falling differently; not shown.
- **4thTT frame 18 is running**, reader on three memories, push on shared LPDDR4X: atium `~/runs/k282/f18-run.log`, `f18-base.log`. K60-272's push figures to compare with:
  3,943,295 (today's bench) / 4,327,573 (LPDDR5) / 6,055,116 (shared), at batch 32's RTL.

## 6. Cost

| | NAND2 | flip-flops | how known |
|---|---:|---:|---|
| `tile_fetch`, 8 lanes | 19,600 | 1,488 | synthesised alone (tile-bytes.md) |
| `dec_host` with it, against the push FIFOs | +17,000 | +1,371 | synthesised in a shell (tile-bytes.md) |
| memory | 280,604 -> 18,460 bits | | the same |
| window | about 700 | 58 | **estimated** |
| padding count, four engines | about 700 | about 50 | **estimated** |

Critical path: `tile_fetch` 1.37 ns alone, limit 2.30 for the decoder. The window's comparison would follow the 41-bit addition behind `a_bad`; if it shows, one more
state in `S_ARM` costs 8 clocks a tile row. Both additions go through `chip_check` before a merge.

## 7. Tests

K60-121 has the reader's own bench (random memory timing, bus errors, resets, 372 of 398 planted faults caught, 22 shown harmless by the solver and 4 by reading), damaged frames in the decoder
(`dec_host_bad_bytes`, `dec_host_bad_owed`) and slow memory (`dec_host_byteslow`). To add:

1. **Window, unit:** ranges that touch each edge from both sides, by one byte; on and off; lock, also through a soft reset; writes in mid-row. The range checker gets the window as a second bound, computed on its own.
2. **Window, planted faults:** `>` for `>=` at each edge, first byte unchecked, last byte unchecked, lock ignored, window cleared by the soft reset.
3. **Padding, unit:** `msac` against the model's `max_bits`, with exactly 14 and 15 bits of padding, and across a change of tile (TPE = 2).
4. **Padding, decoder:** the damaged-stream suite with 1 byte, 2 bytes and half a tile cut: ERR bit 12 up, and the good frame after it exact. **No suite of valid streams, Argon included, may ever show it.**
5. Frame 18 as in section 5, and all `dec_host` suites.

## Decisions wanted

1. Window and padding count as one change on top of K60-121: yes or no?
2. The read-back switch as a ticket of its own? (Built with AV1-32, 2026-12-31.)
3. The table in DRAM: wait for the measured pause between tile rows?
