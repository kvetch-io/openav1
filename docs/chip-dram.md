# Our 4K frames with the memory a chip has (K60-272, 2026-12-27)

How much slower does a 4K frame get when memory looks as it does from a 330 MHz chip, and which part of the decoder waits? A frame has
5.5 M clocks at 330 MHz and 60 frames a second. Simulation only; no RTL was changed. RTL: batch-32 at 2f35c57, product options (`HW8=2 TPE=2 TE=4
RCH2=1 PK10=1 REF_RING=16 SB128=1`, FB 12). Every run named here gave pictures identical to the model's.

## Result

**The product needs LPDDR5 for the decoder alone.** It fits all six frames measured. A shared LPDDR4X does not fit two of them as the decoder is built:
4thTTlsnjFo 18 and 19 take 6.06 M and 6.84 M clocks. With an ideal 16 KB cache in front of each reference fetcher both fit it as well (4.84 M and 4.34 M), so the cache is
worth designing if the product is to share its memory.

| frame | today's bench memory | LPDDR5, decoder alone | LPDDR4X, shared with others |
|---|---:|---:|---:|
| **sustained rate the result hangs on (modelled)** | no limit, 32 clocks | 19.4 GB/s = 59 bytes a clock | 8.7 GB/s = 26 bytes a clock left for us, 15.5 taken by others |
| UEQSkaqrMZA 1, inter | 1,595,854 | 1,596,976 (+0.1 %) | 2,040,941 (+28 %) |
| UEQSkaqrMZA 27, inter | 1,608,314 | 1,609,424 (+0.1 %) | 2,016,616 (+25 %) |
| UEQSkaqrMZA 32, key frame | 2,034,490 | 2,034,490 | 2,034,490 |
| 4thTTlsnjFo 41, inter | 1,715,840 | 2,348,550 (+37 %) | 4,651,096 (+171 %) |
| 4thTTlsnjFo 18, inter, 435 KB | 3,943,295 | 4,327,573 (+10 %) | **6,055,116 (+54 %)** |
| 4thTTlsnjFo 19, inter, the frame after it | 2,795,680 (card profile) | 3,795,533 (+36 %) | **6,840,325 (+145 %)** |

Clocks of the frame by rows (the `[rate] ... frame:` line), measured in simulation. 4thTTlsnjFo 41 on an LPDDR4X of our own (13.5 GB/s = 41 bytes a clock):
3,106,862 (+81 %).

- On LPDDR5 for the decoder alone every measured frame fits 5.5 M clocks, the longest at 4.33 M.
- On the shared LPDDR4X **4thTTlsnjFo 18 and 19 do not fit**, 10 % and 24 % over, one after the other. Six frames were measured, picked for their load:
  they say nothing about the share of frames over the limit. Whether picture buffering would hide these two was not looked at.
- Bytes a clock are the limit, not the latency. The way to an idle DRAM is 36 clocks (LPDDR, own) and 58 (shared), modelled, against the 32 of
  today's bench. Under load it grows to 46-61 and 96-175 clocks because the requests queue.

## Which part waits

Only the reference fetch. `B_MC_FETCH`, clocks in which motion compensation waits for its patch:

| frame | today | LPDDR5 | shared |
|---|---:|---:|---:|
| UEQSkaqrMZA 27 | 6,120 | 23,090 | 563,346 |
| 4thTTlsnjFo 41 | 575,282 | 1,113,406 | 2,769,236 |
| 4thTTlsnjFo 18 | 339,074 | 663,774 | 1,748,972 |

- Picture flush: no beat held back in any run (`beats held back 0`), 15.8 MB a frame. After the last row the flush takes 80,800 clocks more, on every memory.
- Motion and segment state: `H_frame_state` is 0 in every run; about 1 MB read and 1.1 MB written a frame.
- CDF load and save lie outside the frame's clocks: 12,100-13,100 clocks to load the state before a frame and 19,800-27,400 for a save, over all memories
  (small clip, read by polling, so coarse).
- Block copy (`ibc_b64`, small): 168,123 clocks today, 168,163 LPDDR5, 175,935 shared (+4.6 %). No 4K frame with block copy was run; `ibc_b128` was not run.

## How many reads in flight

| frame, memory | 16 rows a fetcher (`REF_RING=16`, as built) | 32 rows |
|---|---:|---:|
| 4thTTlsnjFo 41, LPDDR5 | 2,348,550 | 2,051,462 (-13 %) |
| 4thTTlsnjFo 41, shared | 4,651,096 | 4,198,978 (-10 %) |
| UEQSkaqrMZA 27, LPDDR5 | 1,609,424 | 1,609,517 |
| UEQSkaqrMZA 27, shared | 2,016,616 | 1,922,965 (-5 %) |

The fetchers have 13 to 15 of their 16 reads out on average whenever they ask, so they are at their limit. In the DRAM model alone (packed rows from both fetchers,
bytes a clock at 16 / 32 / 64 in flight): LPDDR5 63.6 / 69.3 / 71.2, LPDDR4X 42.7 / 45.3 / 46.4, shared 27.0 / 28.6 / 32.1. **32 rows a fetcher are enough**; 48 gave another 2 %
on the small clip (shared 36,071 to 35,261). With a latency of 360 ns and no rate limit it would be different: 33.5 / 67.0 / 116 bytes a clock.

## What to change, in this order

Item 1 is built since: [ref-cache.md](ref-cache.md). Nothing else here is. "What-if" means a run of today's RTL with the bench's memory changed.

1. **A cache of about 16 KB in front of each reference fetcher.** A what-if (`cache=16`: 256 lines of 64 bytes a read port, fully associative, least
   recently used goes first, hit in 4 clocks):

   | frame | LPDDR5 | with cache | shared | with cache |
   |---|---:|---:|---:|---:|
   | 4thTTlsnjFo 18 | 4,327,573 | 4,005,078 (-7 %) | 6,055,116 | 4,838,023 (-20 %), fits |
   | 4thTTlsnjFo 19 | 3,795,533 | not run | 6,840,325 | 4,339,704 (-37 %), fits; 32 KB: 3,916,149 (-43 %) |
   | 4thTTlsnjFo 41 | 2,348,550 | 1,842,198 (-22 %) | 4,651,096 | 3,189,581 (-31 %) |


   What this ideal cache leaves out:
   - *Sets:* it is fully associative with perfect least-recently-used order; a real one has a few ways and will miss more.
   - *Hit latency:* a hit costs 4 clocks at any load; tag look-up, order and the way to the line buffers are not modelled.
   - *Ports:* it takes a whole burst's look-ups in one clock and any number of hits and refills together; a real one needs a tag and a data access for each beat.
   - *Refill conflicts:* a refill takes no data cycle from a hit, and any number of lines may be on their way.
   - *Write-backs:* there are none, because the decoder never writes through it; but the flush overwrites a picture buffer that is used again, so a real one
     must be emptied at the start of a frame. The what-if drops a line when it is written, at no cost.

   Size: 16 KB a port are 0.131 Mbit of data, 0.262 for both ports, and about 0.02 of tags (512 lines of some 35 bits, computed): **0.28 Mbit in all**, 0.16 % of the 179.4 Mbit of SRAM at the last checkpoint (537943f). 32 KB a port: 0.56 Mbit.
   Measured in these runs: 0.48 (18), 0.40 (19) and 0.50 (41) of the beats still go to the DRAM; 0.29 with 32 KB on 19.
   Room for a real cache: on frame 19 the ideal one answers 60 % of the beats; by a straight line between the two runs, about 32 % would do for 5.5 M (computed).
   Computed (`tools/ref_reuse.py` over the syntax model): the beats still asked for with 16 KB a lane are 0.47 (UEQ 27), 0.48 (4thTT 18), 0.40 (19), 0.52 (41) of all; 8 KB leave 0.60 to 0.91, 32 KB 0.29 to 0.47.
   The count is of every row and column of the filter's margin and is 7 % (41) to 25 % (UEQ 27) above the beats the RTL reads.
2. **`REF_RING = 32`**: the table above, 5 to 13 % on frames that wait, nothing on the others. It exists as a parameter; its cost in gates was not looked at. With the cache as well: not measured.
3. **Pictures in tiles of 12 x 4 samples a 64-byte word.** Computed only: 0.55 to 0.68 of today's beats without a cache, 0.27 to 0.49 with 16 KB. It changes the flush, the block copy and the host's read-back, so
   only if 1 and 2 do not do.

**And the bitstream must fetch itself.** See the last section: a chip whose CPU pushes tile bytes into registers can stall the decoder on its largest frames.

## The memories, and what is assumed

`TS_DRAM=<profile>` (tb/dram_model.py, off by default) puts one DRAM behind all ports: queues, open rows, activate and refresh rules, read/write turnaround, 64-byte accesses.
One nightly suite runs with it, `dec_host_rcache_dram` (`shared`, the reference caches on, a 17x108 stream of 10 frames): it must show lines from the caches and from the memory, refreshes, and the memory's latency.

| | LPDDR5 (`lp5`) | LPDDR4X (`lp4x`) | shared LPDDR4X (`shared`) |
|---|---|---|---|
| peak | 25.6 GB/s (6400, x32) | 17.1 GB/s (4266, x32) | the same |
| sustained for us, modelled | 19.4 GB/s, 76 % | 13.5 GB/s, 79 % | 8.7 GB/s; others 5.1; together 81 % |
| idle latency, modelled | 110 ns, 36 clocks | 110 ns, 36 clocks | 175 ns, 58 clocks |

- From data sheets: LPDDR4X timing (Micron 200-ball x16/x32 LPDDR4/4X: tRCD 18, tRP 18, tRAS 42, tRRD 7.5, tFAW 30, tRFCab 280 ns, 8 banks of 2 KB); LPDDR5 banks and refresh (Micron 315-ball LPDDR5X), the rest
  of LPDDR5's timing from gem5's `LPDDR5_6400_1x16_BG_BL32`.
- **Assumed:** 60 ns for the way to the DRAM and back in a chip of our own (105 ns and up to 20 ns of jitter when shared); other traffic of 5.1 GB/s in random 256-byte bursts, two reads a write; a controller that looks at 32
  requests; addresses changing channel every 256 bytes.
- For comparison, measured by others at the CPU: about 150 ns on a TI AM62P (LPDDR4-3200 x32, SPRADG0A), 153 to 175 ns on LPDDR5X laptops (Chips and Cheese). No source was found for the sustained rate a video decoder gets.
  Intel's Agilex 5 memory guide gives about 90 % for sequential and 38 to over 60 % for random traffic, so 76 to 81 % is on the good side.
- How far the assumption moves the rate (modelled, bytes a clock): LPDDR4X 41, with a controller that takes requests in order 22, looking at 8 requests 40; LPDDR5 59, in order 27; shared 26, with others at 2.5 GB/s 33 and at 8.5 GB/s 17.
  **A simple in-order controller costs more than the step from LPDDR5 to LPDDR4X.**
- Not modelled: refresh by bank, the longer spacing inside a bank group of LPDDR5, command bus conflicts, low-power exits.

## Is the bench right?

The `card` profile (the FPGA's DDR4 and shell at 90 MHz) against the U250, image u250-k8b29m90-32dbc94, sum of the `B_` counters:

| 4thTTlsnjFo frame | bench | card | |
|---|---:|---:|---:|
| 10 | 1,768,034 | 1,802,465 | -1.9 % |
| 19 | 2,751,518 | 2,738,875 | +0.5 % |
| 41 | 1,616,157 | 1,660,225 | -2.7 % |

The profile was fitted on the memory twin, not on these frames. In the twin, packed 64-wide rows give 1.389 beats a clock (profile 1.371), 16-wide 1.275 (1.219), unpacked rows 1.234 (1.262), packed rows with the flush 1.256 (1.205). Fetch waits (`B_MC_FETCH`)
come out 7 to 10 % too long on 10 and 19. A first fit charged every change of row; it gave packed rows 0.98 and frame 41 +24 %. The controller is slow when it comes back to the same bank group (28.5 ns).

This checks the bench, the ports and the card's DDR4. **The LPDDR timing itself has been checked against no hardware.**

`TS_DRAM_FORK="41=shared lp5"` decodes a clip once in the model and runs a simulation a memory at the frames named.

## Late tile bytes: frame 18 on the card

The card took 4,870,186 clocks (`B_` sum) for frame 18, the bench 3,899,077. The gap is the host.

- There is no bitstream DMA: the host's CPU writes tile bytes four at a time into a register, 4 KB of buffer a lane (`hl_push`, tools/host/hostlib.c). It pushed frame 18 at 8,862 bytes a ms, 0.0985 a clock; the frame needs 435,481 bytes in 3.89 M
  clocks, 0.112.
- Images with the counter for it say so (`P_late`, docs/pace-counters.md). Tile clocks less the late ones: 3,943,799 (k8b3090), 3,865,782 (b31), 3,924,027 (b32); the bench 3,891,887. Late were 1,128,606, 148,282 and 754,486: it differs from run to run.
- The bench at that rate (`TS_PUSH_RATE=0.0985`, gone with the byte FIFO in batch 34): `B_` sum 4,803,286, 1.4 % under the card; nothing offered to reconstruction for 951,274 clocks (card 1,105,121).
  At 0.123, the rate the b31 run had: 4,072,341 tile clocks, 131,671 of them late (card 4,014,064 and 148,282).
- Idle clocks and coded size over the clip: no relation in the 246 frames under 200 KB (about 112,000 whatever the size); in the 64 over 60 KB they follow bytes (R2 0.59) better than blocks (0.28). Size alone does not say it: 0 and 35 are as large as 18 and
  wait far less, because they take the decoder longer.

For the chip: 435 KB over 5.5 M clocks are 0.08 bytes a clock, nothing for a DRAM. What must not happen is a CPU in between. A reader that fetches the tile data from DRAM by itself, a few bursts ahead for each lane, removes the wait; not built, not measured.

## Where the runs are

atium `~/runs/k272`: `f/<run>/<frame>-<memory>/` (log, counters), `push/`, `twinlogs/`, `reuse4.log`, `reuseU.log`, `predictions.txt` (written before the first 4K runs). Predicted and measured, against today's memory: UEQ 27 shared +27 % / +25 %; UEQ 32 +1 % / 0; 4thTT 41 LPDDR5 +20 % / +37 %, shared
+118 % / +171 %; 4thTT 18 LPDDR5 +2 % / +10 %, shared +12 % / +54 %. The fetch-bound frames were underestimated.
