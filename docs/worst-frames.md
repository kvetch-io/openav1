# The frames over 5.5 M clocks, and what would shorten them (K60-286)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

2026-12-28, batch 34 (`u250-b34-7ef2451`), the 165 clips of `docs/chip-scoreboard.md`. 5.5 M clocks a frame is 60 pictures a second at
330 MHz. "In level": the clip's rate is within 40 Mbit/s (level 5.1, main tier). Card clocks, engine profiles and value counts below are
measured; every gain is modelled until its "measured" line is filled in.

## Decided (2026-12-28)

1. The engine lever is built for batch 36: a base symbol right behind a range symbol, then literal bits at one a clock (below).
2. One-clock base symbols: no. The timing piece closes at 2.61 ns, which would eat the margin for layout.
3. The store of 32,768 x 16 bits: K60-287, simulated (below); not in batch 36 (2026-12-29).

## Head start

With pictures finished before the display starts (`tools/head_start.py` says exactly what that means), 154 clips in level at 330 MHz:

| clips late with a head start of | 0 | 1 | 2 | 3 | clock needed at 2 |
|---|---|---|---|---|---|
| batch 34 | 70 | 16 | 1 | 0 | 363 MHz |
| with the engine lever (model, x0.88 .. x0.82) | 65 .. 61 | 12 .. 9 | 0 | 0 | 328 .. 311 MHz |

The one late clip at 2 is TimeLapse-aom-ra-1t. All 165 clips at 2: 6 late, with the lever 4 .. 2.

## The 31 frames

Clean = `T_tile_busy` - `P_late`; engines = `P_engines` (docs/pace-counters.md); 23 are in level.

- 17 are set by the engines (one tile, one engine), 11 by reconstruction, 3 by both (PierSeaSide-hi 0 and 1, EuroTruck-rt 0: the
  coefficient store fills while the raster order waits for another tile).
- 7 are not first frames: in level FoodMarket2-svt 33, TimeLapse-svt 17, FoodMarket2-aom-ra-1t 1 and 31, TimeLapse-aom-ra-1t 1, all set by
  the engine; out of level PierSeaSide-hi 1 and FoodMarket2-hi 1.

## The engine: below two clocks a symbol

Profiles of six of these frames (`tb/test_tile_syntax.py` with `TS_PROF`, `tools/ent_profile.py`): coefficients are 83 to 93 % of the
engine's clocks, 84 % of the symbols are at the floor of two clocks. Steps, each on top of the ones before, engine clocks in M:

| frame | today | base behind range | + literals 1 a clock | + base behind base 1 a clock |
|---|---|---|---|---|
| TimeLapse-svt 0 | 9.81 | 9.39 | 8.30 | 6.45 |
| TimeLapse-svt 17 | 6.21 | 6.10 | 5.46 | 4.26 |
| DOTA2-svt-scm 0 | 7.36 | 7.04 | 6.21 | 5.25 |
| FoodMarket2-svt 33 | 6.42 | 6.07 | 5.23 | 3.99 |
| FoodMarket2-aom-ra-1t 31 | 5.72 | 5.57 | 5.05 | 4.23 |
| BoxingPractice-svt 0 | 6.79 | 6.56 | 5.90 | 4.64 |

- The first two steps bring eight in-level frames under 5.5 M: the five that are not first frames, DOTA2-aom-ra-1t 0, Life-aom-screen 0 and
  its -noibc twin. DOTA2-svt-p8 0 is on the edge. (Frames without a profile are estimated with the factors of the six.)
- TimeLapse-svt 0 and TimeLapse-aom-ra-1t 0 stay over with all three: they need the head start.
- What changed since option E of `docs/entropy-floor.md` was turned down on 2026-12-06: the engines run side by side, so one engine sets
  the frame, and the sign pass has its stack.

Timing pieces (Nangate45, Yosys + OpenROAD repair, target 1.0 ns, before layout; not verified functionally, not in the tree):

| piece | ns | um2 |
|---|---|---|
| literal bits one a clock, beside an ordinary symbol's result | 1.00 (met) | 1,855 |
| base symbols and literals one a clock, two banks of the base rows | 2.61 | 7,018 and two 256 x 54 memories |
| `sym_path`, for comparison | 1.88 | |
| `msac`, for comparison | 1.51 | |

The one-clock base piece: the next base row has only two candidates (the contexts differ by at most one), so an even and an odd bank give
both a clock early and the symbol picks. What takes the time is multiply, compare, subtract and renormalise in one clock.

## The coefficient store: 32,768 words of 16 bits (K60-287)

A word is {position 10, 0, sign, magnitude - 1 (4)} for magnitudes 1 .. 16, or {position 10, 1, value[20:16]} followed by value[15:0]. The room
check reserves two words a coefficient, so it cannot lock up; a tile full of large values still holds 16,384 coefficients, as today.
Magnitudes above 16, counted over all tiles: 1.61 % (PierSeaSide-hi 0), 1.33 % (PierSeaSide-hi 1), 1.30 % (EuroTruck-rt 0); highest row 3.5 %.
Cost: + 65 kbit in all, + 0.8 kNAND2 an engine, about + 0.44 mm2 by the memory shape model (two banks an engine); the piece: 1.17 ns.
Modelled: EuroTruck-rt 0 6.42 -> 5.21 M, PierSeaSide-hi 0 12.85 -> 9.4 .. 9.8 M, PierSeaSide-hi 1 8.60 -> 7.54 M.
Measured in simulation (2026-12-29, batch 34's image with `CQ_DEPTH=32768`, 31-bit words, so without the second words of large values): PierSeaSide-hi 0
9,406,471 clocks, card 12,852,872 (-26.8 %; modelled 9.44 M). Reconstruction idles 1.61 M instead of 4.93 M; the engines' own clocks are the same (7,181,325).
The same simulation with today's 16,384 words takes 12,852,872, the card's figure to the clock (37 of 37 counters within 15 %).
In the frame's second tile row the store is still full on all four engines (32,161 or more held of 32,768), and the 512 block records on three.
That simulation held 31-bit words: the 16-bit format, with its escape for larger values, is modelled and synthesised as a piece, not simulated.
Not in batch 36: PierSeaSide is out of level and still far over 5.5 M with the store; EuroTruck-rt 0 is a first frame, which the head start covers.
Reconstruction's own steps do little here, for it waits for the engines (replay of this frame's trace with today's store and its idle clocks as measured;
12.82 M against 12.85 M measured): w -0.1 %, with n -0.4 %, with b -0.8 %, with f -1.8 %, with t -1.4 %, with t and T -6.3 %. With the larger store: not replayed.
The rows from f on are slightly too good: this replay cut the edge filter's phase to a third, measured it halves (corrected in fdb9bde, not rerun here).

## The frames that reconstruction sets

Under 5.5 M by the steps of K60-274 / K60-285, in their order (replays of traces; w measured at -0.9 %, f a little weaker than replayed):
w Tango-hi; n NocturneDance-rt, FoodMarket2-hi 1; f TimeLapse-rt, BoxingPractice-hi, NocturneDance-hi; t FoodMarket2-hi 0; T Neon1224-hi; filter-intra
FoodMarket2-rt, Crosswalk-hi. (Since measured by K60-274: w + n + b gives BoxingPractice-hi -3.4 % for -3.3 % replayed, but FoodMarket2-rt -10.6 % for
-12.7 %; its later steps here are too good by as much.) TimeLapse-hi stays over (its engines alone take 6.00 M).

## The engine lever, built and measured (2026-12-29, branch k60-286-engine on a5fbbf9)

`tile_syntax` alone on the six tiles, every block record equal to the model's; own clocks. The base with batch 35's RTL is the profile of batch 34 to
the clock (FoodMarket2-aom-ra-1t 31: 5,716,057). `+range_slow +lit_slow` gives the base's clocks on this RTL.

| tile | before | step 1 alone | both steps | measured | model |
|---|---:|---:|---:|---:|---:|
| TimeLapse-svt 0 | 9,805,002 | 9,367,932 (x0.955) | 8,327,435 | x0.849 | x0.846 |
| TimeLapse-svt 17 | 6,205,891 | 6,061,566 (x0.977) | 5,465,986 | x0.881 | x0.879 |
| DOTA2-svt-scm 0 | 7,363,946 | 7,010,031 (x0.952) | 6,245,978 | x0.848 | x0.844 |
| FoodMarket2-svt 33 | 6,423,737 | 6,055,334 (x0.943) | 5,227,810 | x0.814 | x0.815 |
| FoodMarket2-aom-ra-1t 31 | 5,716,057 | 5,549,419 (x0.971) | 5,082,367 | x0.889 | x0.883 |
| BoxingPractice-svt 0 | 6,793,256 | 6,535,966 (x0.962) | 5,920,116 | x0.872 | x0.868 |

**The whole frame** (`dec_host` in the configuration of the card image u250-b34-7ef2451, this RTL merged onto batch 35, 717674e): TimeLapse-svt 17 decodes
bit-exact in 5,450,994 clocks (tile busy; 5,458,171 with the clocks around the tile), card with batch 34 6,188,741 (6,268,025): x0.881. That is 0.9 % (0.8 %)
under 5.5 M. The engine's own clocks are 5,447,215 of them, 99.9 %: nothing but the engine sets this frame.

The first bit behind an ordinary symbol still waits for that symbol's second stage: a run of n bits takes n + 1 clocks, not n (`sign` 1.12 clocks a symbol).

| block (Nangate45, clock gates, worse of the numberings, before layout) | a5fbbf9 | with both steps | kNAND2 |
|---|---:|---:|---:|
| msac | 1.691 ns | 1.744 ns | 28.0 -> 28.0 |
| coef_rd | 1.732 ns | 1.849 ns | 109.0 -> 109.0 |
| sym_path | 2.116 ns | 2.149 ns | 36.0 -> 36.0 |
| tile_syntax (the engine) | 2.144 ns | 2.242 ns | 411.0 -> 412.0 |

The engine's 2.242 ns is a path inside `blk_syntax`, whose RTL did not change (the other numbering: 2.160 ns); the slowest path into `msac` is 2.13 ns, from
the CDF row, as before. The first form asked for a bit over `req_kind`: that late decision then ran through the range multiply and the compare chain, 2.318 ns.
A bit has a wire of its own since (`req_lit`).

Planted faults: 26, all caught (`coef_top`, and `msac`'s fuzz bench for the count of padding). Two variants are not faults: the control side with `LIT = 1`
decodes the same and only lengthens a path, and the adapted row may be overwritten behind a bit, for it has been read by then.

## The engine lever: the cases

**Step 1, a base symbol behind the last range symbol.** The clock the last range symbol of coefficient c arrives writes c's level into the
level map and onto the stack, and asks for the base symbol of c - 1. What c - 1 needs was read in the first clock of c's base symbol: its
position (q0) and its neighbours' sums (r_*), with c's own level left out and marked (r_hit).

1. Last range symbol below 3, and the fourth one (level 12 .. 15); a range symbol of 3 before the fourth goes on.
2. c is a neighbour of c - 1 (right or below) or not. Its level counts 3 in the base context whatever the range symbols say, and in full in
   the range context of c - 1.
3. c - 1 is a range coefficient again, or ends with its base symbol; c is 0 (the sign pass follows).
4. c is the block's last coefficient (coeff_base_eob, whose symbol is one less than the level).
5. The row asked for is the row the last base symbol adapted (written long ago), never the range row in write-back (another table).
6. One coefficient, two coefficients, 4x4 to 64x64, the three scan classes and IDTX.
7. Stream bytes late, padding, end of the tile: `msac` holds the request; the sums must hold as long as it waits.
8. A reset in any state; the adaptation off; 8 and 10 bit (no difference here: levels, not values).

**Step 2, literal bits at one a clock.** Signs, eob bits and Golomb bits: a literal has half the range, so `msac` finds it, renormalises and
takes its bits in the clock of the request, and the next literal is asked for in the clock the bit arrives.

1. Literal behind an adaptive symbol (waits for its second stage), behind a literal, first of a pass (`msac` idle); adaptive behind a literal:
   the row of the symbol before the literal may still be in write-back and be the row asked for.
2. The bit 0 or 1; a renormalisation by 0, 1 or 2 bits; the smallest and the largest range.
3. Bytes late: a literal may only be taken with its bits there or the tile's end known. Literals to the last bit of the tile and into the
   padding: the count to 15 (`past_end`) must see every bit, now one symbol a clock.
4. The sign pass takes an entry of the stack a clock: the stack's read must follow without a gap and stand still when no sign arrives;
   blocks of 1, 2, 3 and 1,024 entries; a Golomb part between two signs, at the first and at the last entry.
5. Golomb: length 1 (no data bits), 2 (one), 20, and the refused 21st; the value 2^20 that wraps to 0.
6. eob bits: none, one, nine.
7. The other requester (`blk_syntax`, `lr_syntax`): its literals go the same way through `msac`, at two clocks as before.
8. A reset or the start of another tile between two literals; two tiles an engine (`swap`).
9. The adaptation off; 10 bit (longer Golomb parts).
