# The reference cache (K60-281, 2026-12-28)

`rtl/ref_cache.sv`: a read-only cache of 64-byte lines in front of each of the two reference fetchers' read ports, for a chip that shares its
LPDDR4X ([chip-dram.md](chip-dram.md)). `REF_CACHE = 16` in `dec_host` builds it with 16 KB a port, 4 ways, 64 sets, tree pseudo LRU; it
needs `RCH2 = 1`. **`REF_CACHE = 0` is the default** and leaves the netlist as it was.

## Result

Measured before the second index and the last merges with batch 34 (the index is the same at these strides). Clocks of a frame (the `[rate] ... frame:` line), simulated, product options, every picture identical to the model's. The limit is 5.5 M (330 MHz, 60 frames).

| frame | today's bench memory, no cache | shared LPDDR4X, no cache | shared, `REF_RING=32`, no cache | shared, this cache |
|---|---:|---:|---:|---:|
| 4thTTlsnjFo 18 | 3,494,320 | 6,055,116 (batch 32) | not run | **4,648,277** |
| 4thTTlsnjFo 19 | 2,747,381 | 6,765,537 | 5,980,183 | **4,452,078** |
| 4thTTlsnjFo 41 | 1,671,430 | 4,651,096 (batch 32) | not run | 3,162,086 (ideal cache in the bench, not this RTL) |
| UEQSkaqrMZA 27 | 1,584,409; with this cache 1,584,442 | 2,016,616 (batch 32) | 1,922,965 (batch 32) | not run |

- Beats that still go to the DRAM, 16 KB a port: 0.48 (18), 0.40 (19), 0.49 (UEQ 27), 0.50 (41). 18 and 19 counted in the RTL, the others by
  `tools/cache_replay.cpp` over the recorded requests. 8 KB: 0.61, 0.58, 0.62, 0.69. 32 KB: 0.42, 0.31, 0.49, 0.40. A fully associative one of 16 KB is within 0.01.
- Cost a port (Nangate45, block alone): 25.0 k NAND2, 2,272 flip-flops, 138,240 bits of SRAM (512 x 256 single-port data, 112 x 64 tags 1R1W), 1.152 ns needed.
- `REF_RING = 32` as well: frame 19 on the shared memory took 3,669,365 clocks, with this organisation as a what-if in the bench's memory (a hit costs 4
  clocks), not with this RTL. The nearest figure at ring 16 is the RTL's 4,452,078, so about 0.8 M less, part of it the what-if's. The ring costs
  8.2 k NAND2, 807 flip-flops and 32,768 bits a fetcher. Not decided; not needed for the limit on these frames.

## The set index: two forms, picked by the stride

A block's rows are read one below the other, so the distance between rows decides which sets they fall in. Share of the beats that go to the DRAM,
replayed over the requests of 4thTT 18, 19, 41 and UEQ 27 (mean over the four and the strides; in brackets the worst single frame):

| rows apart by | `fold = 0` | `fold = 1` |
|---|---:|---:|
| the host's strides, 64 modulo 256, 3904 to 8256 | **0.472** (0.545) | not used there |
| odd multiples of 512 bytes | 0.719 (0.816) | **0.498** (0.579) |
| odd multiples of 1 KB | 0.883 (0.982) | **0.488** (0.558) |
| odd multiples of 2 KB | 0.941 (0.991) | **0.480** (0.523) |
| multiples of 4 KB | 0.986 (0.993) | **0.476** (0.540) |

- `fold = 0`: line ^ line >> 14 ^ >> 20 ^ >> 26. `fold = 1`: line ^ line >> 5 ^ >> 12 ^ >> 18 ^ >> 24 (low 6 bits, for 64 sets).
- **No single fold did both.** The best of more than 7,000 XOR matrices tried by random search (on 19 and UEQ 27) loses 0.058 at one of the host's strides, a plain `^ line >> 6` about
  0.10 at the recorded layout. One with an adder looked perfect at the recorded layout and lost up to 0.22 at a stride of 5696.
- So the picture's own stride picks the form (`dec_host` `rc_fold`: a multiple of 512 bytes, luma for one cache, chroma for the other), and the host's
  strides keep the index they had, to the bit. The cache takes it over at the frame start: were it to change while lines are valid, two lines with one tag could share a set.
- The tag is the line without its low 6 bits; with the set it names the line in either form, because the set is the low bits XORed with bits above them.
- The references are taken to have the picture's strides. Where they do not, hits are lost, never data.

## Stale data, and what shows it

Memory under a line changes only between frames, so every frame start (`go_frame`) and every reset forget all lines. A failed beat forgets all lines
too, and nothing hits until the next frame. Nothing is fetched that was not asked for: block copy reads rows as soon as their flush was answered.

`tb/ref_cache_shadow.sv` is bound to every cache in simulation: each hit is compared with memory as it is delivered, and after a failed beat no hit may
be OKAY. `tools/ref_cache_faults.sh <dir>` writes twelve broken versions; `TS_NETLIST=ref_cache=<file>` runs a bench with one. The unit bench catches all twelve. In the decoder:

| fault | caught by |
|---|---|
| nothing forgotten at a frame start (`noclear`; `neither`: nor at a reset) | test5439 with `TS_NO_RST=1`; `neither` with resets as well |
| one way not forgotten | way 0 (`oneway0`): test5439. The last way (`oneway`): **unit bench only**; seven more small streams did not show it |
| nothing forgotten at a reset (`noreset`) | **unit bench only**: in the decoder the frame start behind the reset forgets the lines |
| a line valid before its beat is in (`early`) | inter2a, test5439 |
| a failed line stays valid (`keepbad`) | `dec_host_rcache_rdberr`, by the shadow's rule: the bench's failed beats carry the right data |
| the index changes in mid-frame (`foldlive`), or the tag and set do not name the line (`foldlow`) | unit bench |

inter2a + obmc alone do **not** show a missing clear: they passed with `noclear`, `oneway` and `neither`, because no buffer is rewritten while one of its
lines is still cached. Whoever changes the suite's streams should run `noclear` again.

`tools/fault_run.py ref_cache` (400 faults): with 60 epochs 377 are caught and 8 of the 23 others are proven harmless. The other 15, by reading: a way or set
number changed alike on write and read, registers changed while nobody reads them, a queue that stops one entry sooner or later. One is none of these: a
write to one set also marks a way of one other set valid (fault 62), which shows only if that way is still empty and its old tag fits.

## Not done

- Not in a whole-decoder synthesis, not on a card.
