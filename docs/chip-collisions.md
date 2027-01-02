# Memories read and written at one address in one clock (K60-311)

A compiled memory with a write port and a read port usually leaves a read undefined when its word is written in the same clock. The RTL, the
FPGA's memories give the old word, and so did the lockstep (`tools/chip_lockstep.py`): none of them showed a decoder that needs it. Since K60-311 the suites
and the lockstep invert such a word ("So that it cannot come back", below).

`tools/chip_collide.py` runs the synthesised netlist beside the RTL with memories that return such a word **inverted**, and compares every output in
every clock (a channel's address and data while it is valid). Netlist: 55fb240b, `REF_CACHE=16`, 1,265 memories. 1,194 of them have separate write
and read ports: 1,178 with one read port, 16 with two. The other 71 have one port and cannot collide.

## Result

| | memories |
|---|---:|
| collided, and the output changed | 6 (`sr_stream` tg, fixed: BUG-115) |
| collided, and no output changed | 684 |
| never collided in these runs | 504 |

Runs: the lockstep's six streams and test10111 frame 1 with all memories inverting; then ten more streams (screen content, palette, intra block
copy, four tile engines, 128x128 superblocks, segmentation, motion field, super-resolution) with all but `tg`. Only test10111 found the fault; the
six streams of the lockstep did not. After the fix test10111 frame 1 and `superres_tall_10bit` run with all memories inverting: no difference.

"No output changed" holds for these streams. It is not a proof.

### The fault

`sr_stream` wrote a line's number (`tg`) again in every column, often in the clock in which the line was read for the picture. The number is the same, so
neither the RTL nor the card can show it; in a chip the line could have gone to another place in the picture. Now the first column alone writes it.
The RTL stops the simulation if a later column brings another number, or if a word of `tg` or of the window's columns is used that was written
in the clock of its read (`tools/sr_stream_faults.sh` plants each).

### Collided, no output changed

| memory | collided / all | collisions | why it does no harm (from the RTL) |
|---|---:|---:|---|
| fc_rstore | 556 / 768 | 79,108 | a word is read for all its samples; a check stops a chain read of a word still in the write register. Since K60-266 F2 these are 192 memories of four samples a word (`sram_1r1w`), and a check stops the simulation if either reader reads a word in the clock in which any of its samples is written |
| recon_top g_mk | 8 / 8 | 57,296 | read in every clock |
| blk_ctx a_lvl, above_rec | 8 / 8 | 90,278 | read in every clock; a query waits for the writer |
| blk_ctx seg_prev | 4 / 4 | 118 | read in every clock; a check stops a write during a query |
| ipred fi_b | 4 / 4 | 19,269 | the written word is taken from a bypass |
| fc_top dmem | 2 / 2 | 19,030 | read in every clock |
| rec_fifo tx_q, blk_q | 6 / 8 | 16,768 | tx_q read in every clock; blk_q has a bypass, and a check against the word held |
| edge_line | 32 / 32 | 11,414 | read in every clock; a check in `dec_top` stops the use of a sample written in the clock of its read (2027-01-01) |
| mv_mem m_sb, m_lf | 8 / 8 | 9,856 | only the last block's fill can run (the next one's write waits for it, `S_RBC`), and `blk_syntax` answers a read inside that block from `last_ent`. Another position with the same address counts as not written, or another store answers. Checked |
| lr_stream g_cb | 12 / 12 | 3,920 | all four columns are read, the arriving one too |
| sr_stream g_cb | 34 / 36 | 1,206 | all six columns are read, the arriving one too; checked since BUG-115 |
| ref_cache tmem | 2 / 2 | 1,326 | bypass |
| mf_project bq, seg_band, frame_state_w (2), pal_syntax cmap | 8 / 11 | 833 | read in every clock |

"Read in every clock" says why collisions are frequent. That the word of such a clock is not used is what the inverting runs show, for these streams.

### Never collided

| memory | number | why |
|---|---:|---|
| sram_1r1w, every user | 60 | a check stops the simulation (`COLLIDE = 0`) |
| fc_rstore | 212 | as the other 556 above |
| itx2d g_bank | 32 | a check stops the simulation |
| mf_band | 4 | a check stops the simulation |
| rec_fifo g_x, blk_q | 18 | a check compares the word offered with the one held |
| sr_stream g_cb | 2 | as the other 34 above |
| cdf_rows | 15 | may happen: `cdf_store` takes the written row from a bypass |
| mi_store lf_info, transform sizes | 51 | a superblock is read after all its writes are done |
| ref_fetch g_beat | 8 | a row is read after its last beat is in the memory |
| mc_filt patch | 16 | a run reads behind the writer's mark, which follows the write by a clock |
| mc_filt fifo_ram, fc_lfifo | 5 | read only when not empty |
| blk_ctx palettes, seg_strip | 20 | a query waits for the writer; the writer reads the word after the one it writes |
| lf_stream ctx_mem | 3 | one state machine writes column c and then reads column c + 1 |
| lr_stream cy_mem | 3 | a column is read before its first line is filtered and written after its last |
| recon_top mi_map | 1 | one state machine reads a block's neighbours, then writes the block |
| pal_syntax cmap | 3 | as the fourth, which collided |
| mc_filt strip | 8 | by a count of clocks: the vertical pass reads its first row late enough if the run has five rows; `h_owe` adds the clocks a shorter run lacks. Checked |
| mc_filt parked prediction | 8 | by a count of clocks: a run of list 1 reads list 0's words late enough if list 0 had eight rows; `v_take` waits for a shorter one. A stall delays the reads alone. Checked |
| itx2d g_res | 16 | with `ITX_UNROLL=1` (the chip): the first read is a clock after the last store, and the next block writes the other half. Not followed for `ITX_UNROLL=0`. Checked |
| lr_bstore | 12 | a column's boundary lines are written at least 17 clocks before they are read (next section). Checked |
| mi_store lr_units | 3 | by a count of clocks: a unit's record is stored about 14 clocks after the syntax has it; restoration reads it after reconstruction, deblocking and CDEF of that place. Checked |
| mv_mem m_l1 | 4 | two copies by the parity of the superblock row: the row above is not in the one being written. Checked |

Where the table names no check, the reason comes from reading the RTL. The counts of clocks were read there too, in a second audit of the order of events; none is proven.

All of this is about the word read. The word stored is taken to be right: a memory that spoils the stored word when both ports meet would need the 684 above to go.
Whether a compiled memory keeps it is in its datasheet.

### lr_bstore: how close a read comes to its write

Restoration reads a stripe's boundary lines without asking whether they are there (`rtl/fc_plane.sv`). Deblocked blocks go two ways: through CDEF, a FIFO and the
picture's upscaler to restoration, and through `lr_bconv` and the boundary lines' upscaler into `lr_bstore`. No signal passes from the one way to the other.

No stall can use the distance up:

- A block enters both ways in one clock. If `lr_bconv` cannot take it, CDEF does not get it either.
- Nothing can hold the boundary lines behind that point: `u_srb`'s `out_ready` is 1. Every hold on the other way (`lr_stream`, the FIFO, `col_hold`) delays the read alone.
- Without super-resolution a boundary line is written one or two clocks after its block. CDEF starts a column when all its blocks and the next column's are in.
- With super-resolution both upscalers work on the same columns in the same order and start together. For a column the boundary lines need at least 16 clocks less than
  the picture lines (`tools/boundary_room.py`, nightly, every height up to 2,304), so column by column the lead cannot shrink below that. The copy starts a clock after the
  column's last line: 17.

Measured on `fc_top`, 4:2:0, six picture sizes from 16x72 to 133x99 (last bands of one and two 8x8 rows among them), every boundary line read, in clocks:

| holds (clocks held / clocks free, random up to) | without super-resolution | with it |
|---|---:|---:|
| none | 62 | 48 |
| all three, short: 12 / 40 | 62 | 65 |
| picture lines in front of the upscaler: 3,000 / 400 | 62 | 110 |
| picture lines in front of restoration: 3,000 / 400 | 62 | 48 |
| blocks in front of both ways: 3,000 / 400 | 50 | 82 |
| blocks: 300 / 12 | 50 | 82 |
| blocks 2,500 / 900 and picture lines 2,500 / 900 | 50 | 48 |
| blocks 200 / 60 and restoration 1,500 / 1,500 | 50 | 65 |

In the whole decoder (tile columns, 128x128 superblocks, super-resolution on inter frames) the least was 62 clocks.

The check in `fc_plane` stops a simulation in which the distance is below 17. An interlock would compare the columns written with the column wanted,
but a band without a boundary row writes none, so it would also need to know which bands do. It is not built: it would guard a case that the count excludes.

## So that it cannot come back

1. **In every suite a word written while it is read comes out inverted** (simulation only: the netlist is that of the RTL with comments in place of these lines, byte for byte). One function, `px_pkg::sram_clash`, and one line at
   the read of `sram_1r1w` and of every other array of 1,024 bits or more with a write and a read port:

       if (px_pkg::sram_clash(we && wa == ra)) q <= ~mem[ra];

   A word that is used then gives a wrong picture, with no definition of "used" for each reader. An error on every collision is not possible: 684 memories collide without harm.
   `SRAM_OLD` gives the old word as before. `tb/runner.py` sets it for the netlist benches and for recordings that are replayed against a netlist.
2. **In every batch the lockstep with inverting memories, in place of the plain one** (`bin/round.sh`, `chip`). It takes every memory from the netlist,
   also those below 1,024 bits. The RTL beside it must not invert: then both sides would make the same mistake. A bench built without `SRAM_OLD` does not compile.
   valid and ready are compared in every clock, a channel's address and data while it is valid. test10111 frame 1 runs beside the six streams, which do not find the fault above.
   Tried on the line before BUG-115: the six streams pass, test10111 frame 1 differs from clock 36,142 on. One stream (mf_small_8bit, 244,221 clocks) with everything built:
   2,246 s and 2,851 s of processor time with inversion, 2,370 s and 2,960 s without, on a busy machine: no cost that shows.
3. **A check for each of the 51 memories whose order hung on two units or on a count of clocks.** `tools/collide_faults.sh` (nightly) plants a mistake for each:
   the check has to stop it.
4. **Read enables** where a memory is read in every clock (K60-316). Bits read in every clock:
   blk_ctx above_rec 1,536; lr_stream g_cb 960; blk_ctx a_lvl 512; rec_fifo tx_q 432; edge_line 320; ipred fi_b 320; blk_ctx seg_prev 192 and
   seg_strip 192; seg_band 192; recon_top mi_map 128 and g_mk 112; mf_project bq 91; frame_state_w 58 and 48; fc_top dmem 14; pal_syntax cmap 12.
   `sr_stream tg` is read in every clock the pipeline moves; with `rd` as its enable its last, unused collisions go as well.

**Where a difference starts: `tools/chip_lockstep.py --ports`.** The outputs alone say when the netlist leaves the RTL, not where. With `--ports` every port of every module with a
clock is compared too, and the report names the first that differs, outputs before inputs. On the netlist with BUG-121 (test10111 frame 1) the decoder's outputs differ from clock 77,716;
the first port is `bk_hold` of the row store at clock 63,048 of its own clock. With that line corrected 5,258 ports are compared over 251,027 clocks and none differs, nor on `inter_gm_8bit`
frame 1 (48,229 clocks). Not compared: 2,431 ports of memories, clock cells, the top and five kinds of modules without a clock; the result names them.
Two inputs may differ while nobody takes them, the global parameters and the distance weights of a block without that reference; they are compared only when they are taken (PORT_WHEN).
Batch 41's netlist (eb8df9c1): seven frames, 0 of 5,263 ports differ: `inter_gm_8bit` 1 and 5, test4592 0, `te4_flat_8bit` 3, test8899 4, `inter_masks_10bit` 4, test10111 1.
Exit status of both tools: 1 if something differs, 2 if nothing was judged.
