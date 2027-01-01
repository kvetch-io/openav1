# Frame registers in every block (K60-236, requests 5 and 6)

Clocks and delays of the chip's logic are Nangate45's at its typical corner unless a line says otherwise ([chip-corners.md](chip-corners.md)).

**Built (K60-277): the bus in every build, and with `REG_COPIES=1`, the chip, a copy in each part of the decoder.** The card's build (`REG_COPIES=0`, the default) keeps the wires.
Sections "Step 1" and "Steps 2 to 4" say what there is; the rest is the design as it was written before. RTL is read at a3b6b67, wires are counted in the netlist of 32dbc94 (four engines, one tile each).
Why: docs/chip-floorplan.md, sections 4 and 6. As wired today `dec_host` drives 1,974 signals to each tile engine and 3,864 to
reconstruction, nearly all of them registers written before a frame, and the top does not route.

**The idea.** The host's register *write* is sent to all blocks, not the register's value. Each block keeps the words it uses.
`dec_host` itself takes its own registers and starts from the end of the same pipe, so everything a write does happens
two clocks later than today, everywhere in the same clock. The order of any two writes stays as it is.

## Step 1: what is built, and what today's wires do to the top (K60-277, 2026-12-28)

**The order at the source** (`rtl/reg_bus_src.sv`). A write is taken at clock t, is on the bus at t + 1, is done everywhere at t + 2, and the registers have it at t + 3.

- A START is taken only when nothing is on the way. Then every part has had all its registers for two clocks when the start arrives.
- Whether a frame may start (sample depth, size and format, the frame before has not left: K60-280; a tile or a load beside work that still runs: 2026-12-31) is decided there, before the bus. A refused start has its bit 0 on the bus: no part sees it. STATUS and ERR get the bits as written.
  The answer falls three clocks before the start pulse, so a START in the first three clocks of rest is refused where it was taken before. A host that has read rest in STATUS always comes later.
- Behind a DEF_ADDR write the next one waits, so that a CDF row leaves before its words are written again. Without that the pipe would have broken it.
- A read waits until nothing is on the way: up to four clocks.
- The address window (K60-282) is cleared by `aresetn` alone, as before.

**How it is shown.** `tools/prove_reg_bus.sh` (suite `reg_bus_prove`): by induction, for any writes at any distance, with `dec_top` and the DMA engines free to answer anything: a tap with all groups equals `dec_host`'s
registers in every clock, it starts what `dec_host` starts in the same clock and nothing else, no register was written in the three clocks before a start, no refused frame start arrives. For eight lanes and four. With the START wait, the refusal
or the CDF wait taken out the proof fails. `dec_host_regprobe` compares six taps in a decode; a tap one clock late and a turned bit are caught.

**Do today's wires route? No.** Whole decoder of beea113 (four engines, two tiles each), the plan of docs/chip-floorplan.md (23 parts, die 9.8 mm wide) with positions unchanged, global routing with OpenROAD:

| | nets at the top | of them at `hst` | over-full | the router |
|---|---:|---:|---:|---|
| as it is | 17,566 | 6,792 | at least 209,719 | **gives up**: 1,305 wires through one cell, limit 1,300 |
| registers copied in the parts | 12,687 | 1,913 | 2,514 | finishes |
| batch 33, the figure used so far | 13,098 | | 2,047 | finishes |

The first figure adds up the router's own list, which ends at 20,000 places, so it is a lower bound; the same list gives 2,044 for the second line. Three quarters of it (157,609) lie on nets of `hst`, most on the 1,092 that go to `rcg` and all four engines.
The longest register wire, to an engine, is 5.3 mm from pin to pin (straight distance; nothing was routed), about 0.7 ns at the 0.14 ns/mm that tools/chip_wire.py models for metal5 and metal6. So the length does no harm, the number does.
The plan was not placed again for either line.

**The same with other plans.** All on the netlist of beea113, the wiring changed in the model of the floorplan, not in the RTL. "Branch points": a long net is split at repeaters on its way, so that several sinks share one trunk.

| variant | over-full | the router |
|---|---:|---|
| register pins spread over all soft parts | | gives up (1,301 wires in one cell) |
| the same with branch points | 209,088 | finishes |
| parts placed again for these wires | | gives up (1,304) |
| the same with branch points | 295,014 | finishes |
| a copy in each part | 2,514 | finishes |
| one copy for two neighbouring engines, in the channel between them | 3,015 | finishes |

So no other plan saves today's wires, and the copies are needed. The shared copy costs 501 in the model and saves two sets of about 1,070 flip-flops; it is what is built. The second engine of a pair must be mirrored.

## Steps 2 to 4: the copies as built

| copy (`rtl/dec_top.sv`, `g_cp`) | groups |
|---|---|
| one for every two engines | `hdr`, `ihdr`, the motion field's distances |
| reconstruction | `hdr`, `ihdr`, `rh`, the reference table, the current picture |
| the lanes' part (`teg`) | `hdr`, the lanes' columns, order and mask |
| each filter plane | `lh`, `ch`; luma's also `hdr` |

The loader, the projection and the frame-state writer stand with `dec_host` and keep its registers.

**Smaller than the whole registers.**

- `gm_params`: 14 bits of 24, 15 for the two diagonal elements, which stand around 1.0. No other value can come out of the syntax (AV1 specification 5.9.25, `read_global_param`; the derivation is at `reg_gm` in `rtl/reg_bus_pkg.sv`). A simulation stops at a start with a value outside.
- `lh`, `ch`: a filter plane keeps its own segment features, levels and strengths (`reg_lh`, `reg_ch`). `tools/prove_reg_small.sh` (suite `reg_small_prove`) proves for every input that `lf_edge` and `cdef_str` answer the same with the small copy as with the whole registers; with a needed field taken out it fails, three times of three.
- `hdr`, `ihdr`: reconstruction, the lanes and luma's chain keep the fields they read (`reg_hdr`, `reg_ihdr`): 70, 1 and 86 of 245 bits of `hdr`. The engines keep the whole of it. `dec_top`'s ports get the 27 and 7 bits that the loader,
  the projection and the frame-state writer read; `dec_host` ties the rest, in the simulation too. This must stand in the RTL: the synthesis keeps the modules apart, so a register that drives an unread port is built. `tools/prove_reg_read.sh`
  (suite `reg_read_prove`) follows every bit through the elaborated design and fails when a part reads one that its copy leaves out; with a needed field taken out it fails, three times of three.

**What the chip cannot read back.** With `REG_COPIES=1` the headers (0x080 .. 0x17C, 0x200 .. 0x2FC), REF_SLOT, REF_CFG, the lanes' columns and LANE_ORDER read 0, and CFG bit 23 says so. The reference table reads 0 in every build, as before.
FBX in CFG is bits 22:16 now; without the copies the word is what it was, bit for bit (`dec_host_read`). The host software reads none of these registers; `HostDecoder` refuses to when bit 23 is set.

**How it is shown.** In simulation each copy is compared with `dec_host`'s registers in every clock, and a difference ends the run. Suites with `REG_COPIES=1`: `dec_host_cp_lanes`, `dec_host_cp_inter` (the pictures and the simulated time of `dec_host_inter_pk10`),
`dec_host_cp_read`, and `dec_host_cp_bit`, where one bit arrives wrong and must be caught.

**What it costs, synthesised** (whole decoder, nangate45, before placement; one NAND2 is 0.798 um2):

| | area, um2 | flip-flops | against today's wires |
|---|---:|---:|---:|
| wires (beea113) | 5,202,566 | 308,779 | |
| copies, `dec_host`'s registers only hidden from the reads (599a28b) | 5,262,390 | 316,660 | +75.0 kNAND2 |
| copies as they are now | 5,203,863 | 309,326 | +1.6 kNAND2 |

The copies are not that cheap by themselves. `dec_host` fell from 13,657 to 7,177 flip-flops, and part of that has nothing to do with them: words of the header windows that no field uses, which were built only to be read back.

**Whether it routes.** The real netlist, every net from it, the plan with positions unchanged and the engine pairs' copies in the channels between the engines: the router **finishes, 2,882 over-full** (2,060 of 14,927 nets at `hst`, 6,835 of 17,566 before).
Where it is over-full, what the pins do to the figure (5,284 with one pin layout for all four engines) and what would help: docs/chip-engine-wires.md.
This figure replaces the 2,047 of batch 33. That one is lower, but it is another netlist (one tile an engine). The outlines are those of batch 33, the pins stand where the model puts them, there are no cells, no clock and no power grid in it, and the second engine of a pair is taken as mirrored.

## What goes where

| part | copied bits | of which | wires from `hst` today | after |
|---|---:|---|---:|---:|
| `ts0`..`ts3`, each | 1,387 | `ihdr` 1,168 (warp parameters 1,008), `hdr` 219 | 1,974 | 634 |
| `rcg` | 3,861 | reference table 2,240, `ihdr` 1,092, `rh` 212, current picture 216, `hdr` 69, rest 32 | 3,864 | 50 |
| `yg` | 731 | `lh` 385, `hdr` 245, `ch` 101 | 759 | 75 |
| `uch`, `vch`, each | 486 | `lh` 385, `ch` 101 | 500 | 61 |
| `pj` | 688 | motion-field sources and distances 664, `hdr` 24 | 694 | 53 |
| `teg` | 135 | lane columns 104, `hdr` 27, lanes in use 4 | 151 | 63 |
| **ten copies** | **11,935** | 5,372 different bits | | |

- The wires that stay are no registers: tile bytes, CDF rows, the bands of the segment map, read-back.
- `ip`, `itx`, `mc`, `lb`, `fb2`, `miy` use 1 to 6 bits (bit depth, superblock size). They take them from `rcg` or `yg`, not from the bus.
- `ts` keeps getting its column bounds from `teg` (26 wires an engine): they change with the tile. So does `rcg` (`hdr_rc`, `dec_top`).
- `fc_top` already registers the header once for itself (`hq`). That register becomes the copy, not one more behind it.
- With two tiles an engine (TPE = 2, batch 31) `teg` has eight lanes' columns and the lane order, about 130 bits more. The other rows do not change. To be counted again on the new netlist.

**Flip-flops.** 11,935 for the copies, about 530 for the bus (48 at the source, 48 at each of ten blocks), 14 for the resets: **12,500 more**, about 0.10 mm2 of 5.8.
On the chip the header, reference and motion-field registers are not read back, `dec_host` drops about 5,000 of its own, and it is **7,500 more**.
Nothing in `tb/` or `tools/` reads those windows back (searched by register name; the suites `dec_host_read` and `dec_host_cp_read` do since K60-277).

## The bus

48 wires, all from flip-flops: valid, word address (10), data (32), byte enables (4), and the chip's reset `aresetn` (1). No answer comes back.

    clock t      do_write in dec_host, as today (aw_v && w_v && !bvalid). The write response goes out as today
    t+1          the bus register in dec_host holds the write; the wires cross the die in this clock
    t+2          the input register of each block holds it; the block decodes the address
    t+3          the block's copy or start pulse is there       (today: t+1)

- One clock for the crossing is enough: the farthest block is 5.0 mm away, 0.85 ns with ordinary wires.
- **Starts, CTRL and the lane registers travel on the bus too.** A block that uses a start or the reset decodes it itself (0x00C, 0x008 bit 0), so a start cannot overtake a register. The engines get theirs from `teg`, as today.
- **Reset (request 6).** A block on the bus makes `rst = !aresetn || CTRL[0]` from its own copies, a flip-flop. The other thirteen (`rs`, `fb2`,
  the three `mi_store`s, the filters, `ip`, `itx`, `mc`, `lb`) get one wire each, decoded in `dec_host` at t+2 and registered in the block at t+3. All leave reset in the same clock.
- **Reads must wait.** Today a status read that follows a start sees `tile_done_lvl` already cleared: the start is there at t+1, the flag falls at t+2,
  and a master that waits for its write response cannot read before t+3. With the pipe the flag falls at t+4: the host would read the *previous* tile's "done"
  and go on. The same holds for "load done" and "save done", which `host_regs.py` polls right after their starts.
  So `do_read` waits until four clocks have passed since the last `do_write` (a four-bit shift register). Writes do not wait.

**Which status bits a start clears.** Each falls one register after the start: at t+2 today, at t+4 with the pipe. The four-clock wait covers all of them:

| write | bits it clears | where |
|---|---|---|
| START bit 0, tile | STATUS 1 tile done; 2 unsupported, the block syntax's share (nothing sets it at present); PERF_SYN, PERF_REC. It uses up the lanes' address and length (0x800 on, K60-121) | `dec_top` `tile_done_lvl`; `tile_fetch` `got`; `blk_syntax` |
| START bit 1, frame | STATUS 4 frame done; 2 unsupported, the window's share; DMA_STATUS 2 error, [23:16] rows; DMA_BEATS; FS_STATUS 1 error, [23:16] rows | `dec_top` `frame_done_lvl`, `win_unsup`; `dec_host` `dma_err`, `fl_rows`, `fs_err`, `fs_rows` |
| START bit 6, load | FS_STATUS 3 load done, 4 load error; STATUS 2 unsupported, the loader's and the projection's share | `dec_host` `ld_done_s`; `fs_load` `ld_err`; `mf_project` `mf_err` |
| START bit 7, save | FS_STATUS 6 save done, 7 save error. Bit 0 *rises*, for a save that waits (AV1-22, a1d9f69) | `dec_host` `sv_done_s`, `sv_err`, `sv_pend` |
| CTRL bit 0 | STATUS as above, PERF_SYN, PERF_REC, FS_STATUS 4; not the other bits of FS_STATUS, DMA_STATUS or DMA_BEATS, whose registers only `aresetn` and their starts clear. STATUS 5, tile reads owed, *rises* if the port's memory still owes an answer. Also FS_STATUS 8, failed reference read, which no start clears | `rst` |

STATUS 2 has one more source, a Golomb prefix past the limit (`coef_rd` `nonconformant`). No start clears it: it falls when the engine's next coefficient block begins, so a host that polls can miss it. AV1-21 has that.

**What AV1-21 changes in this table** (branch `av1-21-b32`, d178171, `dec_host` "The errors of a frame, held"; not merged when this was written). ERR (0x1E8) holds what went wrong since the last frame start, a bit a cause,
and STATUS 2 becomes the OR of ERR 0 to 6:

| write | what is new | where |
|---|---|---|
| START bit 0, tile | nothing: STATUS 2 leaves this row, no tile start clears an error | |
| START bit 1, frame | clears ERR 0 to 4 and 7 to 9, and the sources of 3 and 4 with them, so FS_STATUS 8 (failed reference read) falls here too. STATUS 2 falls unless ERR 5 or 6 stands | `dec_host` `err`; `recon_top` `mc_unsup`, `mem_err` |
| the same, ERR 5 and 6 (state load, motion projection) | **each takes the level of its source at the start**: the frame's loads run before it. The error of this frame's load stands through the start, without a clock at 0; an old one goes if a load since then has cleared the source | `err_in & 10'h060` |
| START bit 0, 1 or 7 with a bit depth other than 8 and 10 in the header | nothing starts. ERR 2 goes up in the clock after the start (bit 1 clears the others as above), STATUS 1 and 4 read done; a save ends with FS_STATUS 6 and 7. The first two last to the next start of a tile or frame | `dec_host` `fmt_bad`, `refused` |
| START bit 1 with STATUS 3, DMA_STATUS 3 or FS_STATUS 0 up (K60-280) | nothing starts and nothing is cleared. ERR 13 and with it STATUS 2 go up in the clock after the start, STATUS 1 and 4 read done. They stand until a START bit 1 is taken; START bit 0 starts nothing until then | `dec_host` `prev_open`, `early` |
| START bit 1 with a good depth and nothing up, ERR 10 (a tile register refused, or a tile that is not read; until batch 33: FIFO overflow, partial strobe) | cleared, unless the bad access came while no frame ran: then it stands through this start and goes with the next | `err10_next` |
| START bit 6, load | clears the sources (`ld_err`, `mf_err`, FS_STATUS 4), not ERR 5 and 6, so STATUS 2 leaves this row too | `fs_load`, `mf_project` |
| the same, ERR 11 (a read of tile bytes failed, K60-121) and 12 (a tile's bytes ran out, K60-282) | cleared. STATUS 2 is the OR of ERR 0 to 6 and 11 to 13 | `dec_host` `err` |
| CTRL bit 0 | clears all of ERR | `rst` |

The timing is the table's, one register after the start. The Golomb prefix is then ERR 0 and stands to the next frame start; the polling gap above is closed. Tested there without the pipe (`err_after_start` and `err_twice` in
`dec_host_quit`, `dec_host_rdberr`; their author's report).
**To look at when the pipe is wired in:** "no frame runs" is `!frame_busy`, which rises two clocks later behind the pipe. A bad access in those clocks right after START would count for this frame and for the next one too.
The same for `prev_open` (K60-280): behind the pipe a second START.frame two clocks after the first would find nothing busy yet.

**The rule for a new one: clear it from the start itself, not from a register behind it. Otherwise the wait has to grow by as many clocks.**

**A host that does not wait for its write response** can read the state from before its write. This is so today: a read address that arrives with the write is
answered in the clock the write is done. The pipe makes that window two clocks longer and closes it at the same place, the write response. When the taps are wired in, the
register description at the top of `dec_host.sv` gets this line: *wait for the write response before a read that depends on the write; a read after the response sees the write's effect.*

**Soft reset.** The copies are cleared by `aresetn` only, never by CTRL bit 0, exactly as `dec_host`'s registers are. The host relies on it: after the reset of each frame it
writes the CDEF header only if CDEF is on, and the reference table only for an inter frame (`tb/host_regs.py`).

## The module

`rtl/reg_bus_pkg.sv` has the bus (`reg_bus_t`, 48 wires), the groups and one struct for all registers (`reg_vals_t`). `rtl/reg_tap.sv` takes the bus and gives the struct, the starts and `rst`.
`KEEP` names the groups a block keeps; the others read 0 and are not built. Inside a group every bit is there: what a block does not read goes when the block is synthesised with its
tap. The groups are `hdr`, `ihdr`, `rh`, `lh`, `ch`, reference table, current picture, motion field, lanes. PERF_SEL (7 bits, for measuring) stays a wire to `rcg`.
`rst` follows `aresetn` one clock later than it follows CTRL bit 0. That is harmless: all taps do the same, and no write can come that early.

`ts`, `uch` and so on get a thin wrapper of tap and block; the wrapper is what is hardened. The blocks' own ports and benches do not change.
Several taps in one flat synthesis hold the same values: a tool that merges equal registers undoes the copies. On the card that is welcome; for the chip each block is
synthesised on its own. Not tried yet.

## No frame starts before the last copy has landed

1. **By construction.** Every write passes the same two registers on its way to every block, in order, one a clock. A write done at t lands at t+3
   everywhere; a start done at s > t lands at s+3. So whatever `dec_host` guarantees today between a register and a start, each block sees unchanged.
2. **Today's distance is two clocks or more**: `do_write` needs `!s_axi_bvalid`, which is high in the clock after each write. The one block that needs
   this distance, `tile_engines` (it takes the lanes through a register), has a check for it since K60-226 (`dec_host.sv`, "tile start one clock after a write").
3. **The host's order**, read in `tb/host_regs.py`: reset; reference table; header, `ihdr`, loader and motion-field registers, then START_LOAD (`load_seq`), wait for it;
   picture and frame-state addresses; `lh`, `ch`, CTRL, then START_FRAME (`frame_pipe_start`); for each tile row header, `rh`, `ihdr`, lanes, then START_TILE
   (`run_tile_row`), wait for tile done; at the end wait for frame done, the flush and the frame state. No register is written after the start that uses it.
4. **What is written while something runs.** The headers again at every tile row, while the filters still work on the rows before and the loader and `mf_project` on
   the bands ahead. Only `mi_row_start`, `mi_row_end`, `mi_col_start`, `mi_col_end` differ between tile rows; the other bits are written with the value they hold.
   The four are read by the engines, `teg` and `rcg`, which are idle after "tile done" (it waits for reconstruction, `dec_top.sv`, `done_pend`). `fs_load` and `mf_project` read
   `mi_rows` and `mi_cols` only. The filters register the whole header but use none of the four. So the copies are as safe as the registers are today.
5. **Combinations that must move together.** `tile_fetch` takes the tiles' addresses at `start[0]`, the flush its addresses at `start[1]`. Both are in `dec_host`, and
   therefore take the start from the end of the pipe, like every block. If they took it early, bytes could reach an engine that has not started.

**How it is shown.** The comparison with `dec_host`'s own registers is the heart of it, and it stays for good:

- `tb/reg_tap_chk.sv`, one beside each tap: the start and reset pulses in every clock, the whole copy at every start, against what `dec_host` had when it gave that start. `$fatal` at the first difference.
  The start pulse has to be compared too: a tap that is one clock late has all its registers in time, because two writes are two clocks apart.
- **Before the wiring** (`REG_PROBE=1` in `tb/runner.py`): six taps with the blocks' groups run beside a decoding `dec_host` and are compared with the registers it works from. Suite `dec_host_regprobe`.
  First run, on two clips: 10 frames bit-exact, each tap equal at all 40 starts. `dec_host_regprobe_late` puts one more register into the bus of one tap, `dec_host_regprobe_bit` turns one bit of
  one of its registers over; each passes only if the check ends the run.
- **After it** `dec_host` keeps today's registers for simulation only, as the other side of the comparison.
- `tb/test_reg_tap.py`, the module alone against a second model written from the register map, every bit in every clock: random writes to all 1,024 addresses with all byte
  enables, resets of both kinds; two frames with a soft reset between, the second without the registers the host leaves alone; a bus with one more register, which must fail.

**Cost in clocks:** two for each start: load, frame, each tile row, save. About eight for a frame with one tile row, of 1.5 million and more. A read waits at most four.

## Frames back to back

**Today nothing of the next frame is written while a frame runs.** `decode_frames_inter` waits for frame done, for the last row's flush and for the frame state, resets the
decoder and only then writes. The copies keep this and need no second set of registers.

What the waiting costs, from 115 whole-frame simulations at 3840 wide (32 to 34 bands, `[win]` lines, various commits; `chain` and `flush` after the last tile):

| | clocks |
|---|---:|
| filter chain after the last tile, then the last rows' flush: smallest and median | 133,440 |
| largest | 437,945 |
| share of all clocks in these frames | 3.6 % |
| share in the fastest frame (1.72 M clocks) | 14.7 % |

Since K60-302 the host software counts this for every frame (`docs/pace-counters.md`, "Whole pictures"); by the length of the frame: `docs/4k60-budget.md`.

At 330 MHz a 60 Hz frame has 5.5 M clocks, so the tail is 2.4 % of it, 8 % in the worst. Writing the registers is about 230 writes, under 1,000 clocks on a fast bus.

- **A second set of registers would win only those 1,000 clocks**, or the time of a slow host processor. For 12,000 flip-flops that is not worth it.
- **The tail can be won only if the next frame's tiles start while the filters finish this one.** For that the copies are the first step: each block takes the new
  header at its *own* frame edge. The engines, `teg`, `rcg` and `pj` could take the bus at once; the filter chain, `mi_store`, the flush and the frame-state writer need the old
  header until their last band. These are 731 + 2 x 486 bits and what `dec_host` keeps for the flush: about 2,000 more flip-flops, not 12,000. It also needs the end of today's
  reset between frames, stores that hold two frames' rows at once, and references that are complete before they are read. A project of its own; not proposed now.

## Decided, and what is left

1. **Reading back** the header, reference and motion-field windows: dropped for the chip by a parameter of `dec_host`, kept on the card. The default keeps it, so that nothing changes silently;
   `bin/chip_synth.sh` sets the chip's value. CTRL, status and the address registers stay readable everywhere. The parameter comes with the wiring: until then `dec_host` works from these registers.
2. **Wiring** after batch 31 is on main and after the RTL for damaged streams (AV1-21, on top of AV1-22), which changes the same lines of `dec_host`: batch 33 or one of its own. Before `ts` is hardened.
3. In that step: the pipe and the taps, the read wait, the parameter, the line in the register description, the checker beside every tap; and the table above again, from the RTL as it is then.

**Clock and area of `reg_tap` alone** (6d5d8b4, Nangate45, before layout and before timing repair; both numberings give the same figures). It needs 0.60 ns at most, so it does not touch the clock:

| groups of | needed ns | flip-flops | mm2 | k NAND2-eq |
|---|---:|---:|---:|---:|
| `ts` | 0.54 | 1,478 | 0.012 | 15 |
| `rcg` | 0.56 | 4,172 | 0.033 | 42 |
| `teg`, eight lanes | 0.49 | 557 | 0.004 | 5 |
| all of them | 0.60 | 5,576 | 0.044 | 55 |

A tap has more flip-flops than the first table says, because it keeps whole groups here; the rest goes with the block around it. With its enables and buffers a tap takes
7.9 um2 a flip-flop, so the 12,500 are about **0.10 mm2** of 5.8 (computed).
**Not checked:** the host software's writes other than `tb/host_regs.py` and the simulation bench's use of the same functions; a master that reads without waiting for the write response
(read in `dec_host`, not simulated); wrappers of tap and block, and a synthesis of several taps together.

## The registers by name, at batch 33 (K60-264)

The list for request 5 of docs/chip-floorplan.md. **Counted in the netlist of 75362db** (four engines, two tiles each); `dec_host.sv` has the same registers at ebcdbdf. The table at the top of this page was the count
at 32dbc94, with one tile an engine. A part's number is what it really reads, so the smallest copy it needs.

| register | bits | each engine | `rcg` | `teg` | `yg` | `uch`, `vch`, each | `hst`'s own | copy? |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| `ref_planes` (stride and base, 24 planes) | 1,728 | | 1,728 | | | | | yes |
| `ref_dims`, `ref_scales` | 512 | | 512 | | | | | yes |
| `ref_slot`, `ref_cfg` | 23 | | 23 | | | | | yes; `lb` takes 2 from `rcg` |
| `ihdr` | 1,175 | 1,168 | 1,092 | | | | 7 | yes |
| `hdr` | 245 | 219 | 69 | 27 | 245 | from `yg` | 24 to 27 | yes, see 1 below |
| `rh` | 213 | | 212 | | | | | yes; `ip` takes 1 from `rcg` |
| `lh` | 385 | | | | 385 | 385 | 24 | yes |
| `ch` | 101 | | | | 101 | 101 | | yes |
| `cur_planes`, `dma_cfg` (block copy) | 217 | | 217 | | | | the flush | yes |
| `mf_dst_dist` | 56 | 56 | | | | | | yes |
| `mf_src_*`, `mf_nsrc` | 608 | | | | | | 608 | stays: `pj` is in `hst` now |
| `ld_*`: bases, stride, options | 100 | | | | | | 100 | stays, `fsl` is in `hst` |
| `col_start`, `col_end`, `lane_order`, `eng_mask` | 240 | | | 240 | | | | yes, see 2 |
| **sum of the copies** | | **1,443** | **3,853** | **267** | **731** | **486** | | |

Rows are sums of the netlist's counts by name; `hdr` in `rcg` is the largest share, its small units read bits of the same 69.
All copies together: 4 x 1,443 + 3,853 + 267 + 731 + 2 x 486 = **11,595 flip-flops** (counted bits, no netlist with copies exists), and about 0.09 mm2 at the 7.9 um2 of the table above. `dec_host`'s
own registers are not taken off. `uch` and `vch` get `hdr` from `fc_top`'s register `hq`, as today; with copies of their own they need 245 bits each more.

**No copies, because they are no frame registers** and change while they are used: tile bytes and their valid bits (`in_data`, `ow_valid`), `def_*`, the flush's read address (`frd_*`), the frame-state writer's
beat and line, `perf_sel` (measuring only).

**Which change in the clock they are used, or near it.** A plain copy is one clock late, so these decide how it may be built:

1. `hdr.mi_row_start`, `mi_row_end`, `mi_col_start`, `mi_col_end`: written before every tile row while filters, loader and projection run. Read by the engines, `teg` and `rcg`, which stand still then. All other
   bits of `hdr`, and `ihdr` and `rh`, are written again with the value they have.
2. The lane registers, `eng_mask` included: `tile_engines` takes them through one register already and uses them at the tile start. The host's last write is two clocks or more before START, so **one register more
   uses up all of that distance**. The check in `dec_host.sv` ("tile start one clock after a write") must then be moved to the copy.
3. `start[0]`, `start[1]`, `start[6]` and CTRL bit 0 (`rst`): used in the very clock they are there. They are pulses, not registers to copy: either they pass as many registers as the copies do, or they overtake them.
4. Everything else is written before the start that uses it and stands still until that work is done.

So copies of the *values* (one register in each part, no bus) work if the starts and `rst` are delayed by the same clock. The bus above does that by construction, needs 48 wires a part
instead of up to 3,853, and has its module and checks. The router's 2,047 treats these wires as no load on the top at all, and only the bus comes near that: a copy of the values keeps every one of them.

## Decision note: the frame registers over the bus (K60-264, design only, no RTL)

**Recommendation: build the bus and the taps as designed above, with the smaller copies of the table below, and take the registers that only one part reads out of `dec_host`.** It is the only one of the four ways that
takes the wires off the top. It costs 8 clocks in a small frame and about 4,500 flip-flops net (7,500 with full copies).

Counts are from the netlist of 75362db (four engines, two tiles each) unless a line says otherwise; `dec_host`'s registers are the same since. K60-264 has since taken 182 wires more off `hst` to `teg`.

### Four ways

| | wires from `hst` to an engine | to `rcg` | all parts, added up | flip-flops, net | clocks a small frame |
|---|---:|---:|---:|---:|---:|
| 1. nothing | 1,583 | 3,878 | 12,608 | 0 | 0 |
| 2. a copy in each part, fed by the values | 1,583 | 3,878 | 12,608 | +11,600 | 1 a start |
| 3. each register once, in the part that uses most of it | 1,583, most from `rcg` instead | about 1,200 | about 9,700 | about 0 | 0 to 1 a start |
| **4. bus, copies where several parts read, once where one does** | **188** | **73** | **about 1,450** | **+4,500 to +7,500** | **2 a start** |

- **Way 1** has never routed: the router stopped with 1,305 wires through one cell (first netlist, docs/chip-floorplan.md). All its later figures, the 2,047 included, already assume way 4.
- **Way 3** helps `rcg` and `teg`, not the engines: all 1,443 register bits an engine reads are read by the other three too, so the trunk along the engines stays, and that trunk is what the router gave up on. The host would still need a bus to write them.
- Way 4's 1,450 are 12,608 less 11,595 plus nine times 48.

### Which part holds what

5,603 register bits in `dec_host`; 4,888 leave it.

| | bits | |
|---|---:|---|
| read by one part only: `rcg` 2,690 (reference table, `rh`, picture for block copy), `teg` 240 (lanes) | 2,930 | placed once, there. `cur_planes` and its format (217) stay in `dec_host` as well, the row flush uses them |
| read by several parts | 1,958 | copies: 8,665 bits |
| read in `hst` only (loader, projection, addresses) | 715 | stay |

**What a copy can leave out** (read in the RTL, not synthesised):

| | full | needed | saved, all copies |
|---|---:|---:|---:|
| `gm_params` in four engines and `rcg` | 1,008 | 588 | **2,100** |
| `lh` in the three chains | 385 | 245, 175, 175 | 560 |
| `ch` in the three chains | 101 | 53 | 144 |
| `hdr` in `yg` | 245 | about 80 | about 165 |
| **copies in all** | **11,595** | **about 8,600** | **about 3,000** |

- `gm_params`: a value is a coded number of at most 4,096 either way, shifted by a fixed amount, plus 1.0 in two of the six. 14 bits carry it, not 24. The tap stores 14 and gives back 24, wires only. This holds for
  every conformant stream; **values outside it from the host would be changed silently**, so the host must refuse them, and the tap checks it in simulation.
- `lh`, `ch`: luma uses two of the four segment features and levels, each chroma chain one; luma the luma strengths, chroma the chroma ones. The tap chooses by its `plane` pin when it is written, so U and V stay one layout.
- `hdr` in `yg` goes through the register `hq`, which takes every bit; behind it only sizes, formats, restoration and super-resolution fields have a reader.
- Nothing is worth decoding centrally: the big fields are tables, looked up by segment, reference or slot. A shared lookup would bring wires back.
- `ref_planes` (1,728) might shrink too if base and stride of a reference are multiples of 64 by rule, as the flush's are. The register description does not say so for references. Not counted.

**Flip-flops, net:** copies 11,595, `dec_host` gives up about 4,600, the bus takes 480 (48 at the source, 48 in each of nine parts): **+7,500**. With the smaller copies **+4,500**. At the 7.9 um2 a flip-flop of the table above that is
0.06 or 0.036 mm2, about 75 or 45 kNAND2: **more than the 40 kNAND2 that K60-264 was allowed**, so it needs its own yes. `dec_host` gives them up only on the chip, where these windows are not read back (decided above). On the card nothing is given up.

### How wide, how fast

- **One bus for all, 48 wires**, a 32-bit word a clock. Two halves would save about 17 wires a part and cost a clock more a start. The host's writes are at least two clocks apart, so it would keep up; keep it for the day the router asks.
- **A write is in every copy three clocks after `dec_host` takes it, one clock today.** START goes the same way in the same order, so work begins two clocks later. The registers themselves are never waited for.
- **A small frame** has four starts (load, frame, one tile row, save): 8 clocks. A 64x64 frame takes 20,613 from its load to its end: 0.04 %. Each further tile row costs 2. A read after a write waits up to four.

### No part starts on old values

- **One frame at a time, today.** There is no queue of frames, and the engines are never on different frames: they work on tiles of one tile row. The host waits for frame done, the flush and the frame state before it writes the
  next header (`tb/host_regs.py`).
- **The order does it, not a wait.** All registers and starts pass one pipe with one length to every part. What was written before a start is in every copy when that start arrives, whoever is slow.
- **What the hardware does not guarantee, now or then:** that the host waits. A header written while a frame runs changes it under the filters. `dec_top` stops the simulation at a start with rows still to be
  written; on the chip nothing stops it. A small addition worth having with the bus: `dec_host` refuses START_FRAME while `frame_busy` or the flush is busy, and says so in ERR.
- **If frames are ever queued,** the pipe is not enough: the filters, `mi_store`s, flush and frame-state writer finish frame n while the engines begin n + 1. Then each of these parts needs a second bank (about 1,000 bits for the three
  chains with the small copies, 1,700 with full ones), filled by the bus and taken at that part's own frame edge, and START must wait until the last part has taken the one before. The taps are the place for it and the bus does not
  change. Not proposed now.
- **How it is checked:** `tb/reg_tap_chk.sv` beside every tap compares the whole copy with `dec_host`'s registers at every start. Built and tried on six taps; the missing piece is the wiring.

### A soft reset

It clears no copy, exactly as it clears no register today, and the host relies on that (it writes `ch` and the reference table only when they are used). CTRL bit 0 travels on the bus, so the resets of all parts start and end in the same
clock, and a write or start behind it stays behind it. `aresetn` clears the copies. A part that lost its reset would keep running on right registers: `reg_tap_chk` compares the reset pulse too.

### If it is built

Before `ts` is hardened, because its pins change. Steps: the pipe and the read wait in `dec_host` with the taps beside the old wires, compared (exists as `REG_PROBE`); then part by part onto the taps; then the smaller copies, each against the full one;
then the parameter that drops the registers in `dec_host`. The lane registers need care: today they are used two clocks after the last write at the earliest, and `tile_engines` has a register of its own there.
**Open when this was written:** no netlist with taps existed, the smaller copies were read and not built, and the router had not seen way 4 with K60-264's real netlist. See "Steps 2 to 4" above for what is built since.
