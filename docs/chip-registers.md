# Frame registers in every block: design on paper (K60-236, requests 5 and 6)

**Nothing here is built.** RTL is read at a3b6b67, wires are counted in the netlist of 32dbc94 (four engines, one tile each).
Why: docs/chip-floorplan.md, sections 4 and 6. As wired today `dec_host` drives 1,974 signals to each tile engine and 3,864 to
reconstruction, nearly all of them registers written before a frame, and the top does not route.

**The idea.** The host's register *write* is sent to all blocks, not the register's value. Each block keeps the words it uses.
`dec_host` itself takes its own registers, starts and pushes from the end of the same pipe, so everything a write does happens
two clocks later than today, everywhere in the same clock. The order and the distance between any two writes stay as they are.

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

**Flip-flops.** 11,935 for the copies, about 530 for the bus (48 at the source, 48 at each of ten blocks), 14 for the resets: **12,500 more**, 0.08 mm2 of 5.8.
If the host gives up reading the header, reference and motion-field registers back, `dec_host` can drop about 5,000 of its own and it is **7,500 more**.
Nothing in `tb/` or `tools/` reads those windows back (searched by register name). That is a decision: see the end.

## The bus

48 wires, all from flip-flops: valid, word address (10), data (32), byte enables (4), and the chip's reset `aresetn` (1). No answer comes back.

    clock t      do_write in dec_host, as today (aw_v && w_v && !bvalid). The write response goes out as today
    t+1          the bus register in dec_host holds the write; the wires cross the die in this clock
    t+2          the input register of each block holds it; the block decodes the address
    t+3          the block's copy, start pulse or push is there       (today: t+1)

- One clock for the crossing is enough: the farthest block is 5.0 mm away, 0.85 ns with ordinary wires.
- **Starts, CTRL and the lane registers travel on the bus too.** A block that uses a start or the reset decodes it itself (0x00C, 0x008 bit 0), so a start cannot overtake a register. The engines get theirs from `teg`, as today.
- **Reset (request 6).** A block on the bus makes `rst = !aresetn || CTRL[0]` from its own copies, a flip-flop. The other thirteen (`rs`, `fb2`,
  the three `mi_store`s, the filters, `ip`, `itx`, `mc`, `lb`) get one wire each, decoded in `dec_host` at t+2 and registered in the block at t+3. All leave reset in the same clock.
- **Reads must wait.** Today a status read that follows a start sees `tile_done_lvl` already cleared: the start is there at t+1, the flag falls at t+2,
  and a master that waits for its write response cannot read before t+3. With the pipe the flag falls at t+4: the host would read the *previous* tile's "done"
  and go on. The same holds for "load done" and "save done", which `host_regs.py` polls right after their starts, and for the FIFO's free space after a push.
  So `do_read` waits until four clocks have passed since the last `do_write` (a four-bit shift register). Writes do not wait.

In the RTL: one module, `reg_tap`, with the bus in and `hdr`, `ihdr`, `rh`, `lh`, `ch`, starts and `rst` out, a parameter for each window it keeps. `ts`, `uch` and so
on get a thin wrapper of tap and block; the wrapper is what is hardened. The blocks' own ports and benches do not change.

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
5. **Combinations that must move together.** Tile bytes start their FIFOs again at `start[0]`, the flush its addresses at `start[1]`. Both are in `dec_host`, and
   therefore take the start from the end of the pipe, like every block. If they took it early, bytes could reach an engine that has not started.

**How it will be shown when built.** In simulation `dec_host` keeps today's registers beside the pipe, and at every start each block's copy is compared with them, `$fatal` if one
differs. Fault to inject: one more register in one block's bus; the check must fire. All suites bit-exact, and clocks as today plus two for each start.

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

At 330 MHz a 60 Hz frame has 5.5 M clocks, so the tail is 2.4 % of it, 8 % in the worst. Writing the registers is about 230 writes, under 1,000 clocks on a fast bus.

- **A second set of registers would win only those 1,000 clocks**, or the time of a slow host processor. For 12,000 flip-flops that is not worth it.
- **The tail can be won only if the next frame's tiles start while the filters finish this one.** For that the copies are the first step: each block takes the new
  header at its *own* frame edge. The engines, `teg`, `rcg` and `pj` could take the bus at once; the filter chain, `mi_store`, the flush and the frame-state writer need the old
  header until their last band. These are 731 + 2 x 486 bits and what `dec_host` keeps for the flush: about 2,000 more flip-flops, not 12,000. It also needs the end of today's
  reset between frames, stores that hold two frames' rows at once, and references that are complete before they are read. A project of its own; not proposed now.

## To decide before the RTL

1. **Reading registers back**: drop it for the header, reference and motion-field windows (5,000 flip-flops less)? My proposal is yes for the chip, by a parameter, so
   that the card keeps it for debugging. CTRL, status and the address registers used in `dec_host` stay readable.
2. **When**: after batch 31, which changes `dec_host` and `tile_engines`. Before `ts` is hardened, because its pins change.

**Not checked:** the host software's writes other than `tb/host_regs.py` and the simulation bench's use of the same functions; a master that reads without waiting for the write response
(it is not safe today either); clock and area of `reg_tap`, which was not synthesised.
