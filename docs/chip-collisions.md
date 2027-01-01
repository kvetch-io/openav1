# Memories read and written at one address in one clock (K60-311)

A compiled memory with a write port and a read port usually leaves a read undefined when its word is written in the same clock. The RTL, the
FPGA's memories and the lockstep (`tools/chip_lockstep.py`) all give the old word, so none of them shows a decoder that needs it.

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
| fc_rstore | 556 / 768 | 79,108 | a word is read for all its samples; a check stops a chain read of a word still in the write register |
| recon_top g_mk | 8 / 8 | 57,296 | read in every clock |
| blk_ctx a_lvl, above_rec | 8 / 8 | 90,278 | read in every clock; a query waits for the writer |
| blk_ctx seg_prev | 4 / 4 | 118 | read in every clock; a check stops a write during a query |
| ipred fi_b | 4 / 4 | 19,269 | the written word is taken from a bypass |
| fc_top dmem | 2 / 2 | 19,030 | read in every clock |
| rec_fifo tx_q, blk_q | 6 / 8 | 16,768 | tx_q read in every clock; blk_q has a bypass, and a check against the word held |
| edge_line | 32 / 32 | 11,414 | read in every clock |
| mv_mem m_sb, m_lf | 8 / 8 | 9,856 | not followed in the RTL: **rests on the runs alone** |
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
| **open** | 51 | mc_filt strip (8) and parked prediction (8), itx2d g_res (16), lr_bstore (12), mi_store lr_units (3), mv_mem m_l1 (4): the order of read and write hangs on two units' progress or on a count of clocks, and no check holds it |

Where the table names no check, the reason comes from reading the RTL.

## So that it cannot come back

1. **In every suite: a word written while it is read comes out inverted.** In `sram_1r1w`, and in a macro for the arrays outside it, for simulation only:

       `define SRAM_READ(q, mem, ra, we, wa) q <= (we) && (wa) == (ra) ? ~mem[ra] : mem[ra];   // synthesis: q <= mem[ra]

   Used and written in one clock then gives a wrong picture, with no definition of "used" for each reader. An error on every collision is
   not possible: 684 memories collide without harm. `mi_store`, `mv_mem` and `lr_bstore` already invert what is read without an enable.
2. **In every batch: the lockstep with inverting memories, in place of the plain one** (`bin/round.sh`, `chip`). It takes every memory from the netlist,
   also one that nobody put into the macro. It shows what the plain one shows, except that address and data are compared while valid only.
   Measured with three jobs on a busy machine: the six streams 2,056 s once the netlist is compiled; netlist, bench, test10111 frame 1 and `superres_tall_10bit` together
   2,123 s, 8.7 GB at most. test10111 frame 1 has to be in the list: the six streams do not find the fault above.
3. **Checks for the 51 open ones**, as `itx2d g_bank` has.
4. **Read enables** where a memory is read in every clock. This saves power too, and makes an error on collision possible there. Bits read in every clock:
   blk_ctx above_rec 1,536; lr_stream g_cb 960; blk_ctx a_lvl 512; rec_fifo tx_q 432; edge_line 320; ipred fi_b 320; blk_ctx seg_prev 192 and
   seg_strip 192; seg_band 192; recon_top mi_map 128 and g_mk 112; mf_project bq 91; frame_state_w 58 and 48; fc_top dmem 14; pal_syntax cmap 12.
   `sr_stream tg` is read in every clock the pipeline moves; with `rd` as its enable its last, unused collisions go as well.
