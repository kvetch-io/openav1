# Code tour: one AV1 stream, in as bytes, out as pictures

Brought up to date 2026-12-25 on commit 32dbc94. Follow the bytes. There are no line numbers here, because they rot:
search for the names.

Sizes are given as "lines, gates". Lines are those of the file. Gates are thousands of NAND2 equivalents (k) from the
whole-decoder synthesis in Nangate45, before layout, without memories
(`python3 tools/chip_figures.py ~/chip/decoder-nangate45-32dbc94` on the build machine). The decoder is 7,734 k. That
synthesis has one tile column an engine; the card image has two (section 3). A block without a gate figure was too
small for the tool's table, or is not in the chip configuration.

## 0. Two decoders

- **The model** (`tb/`) is Python written from the AV1 specification, process by process, with the specification's
  names. `obu_parser.py` reads headers. `tile_model.py` decodes symbols and block syntax. `recon_model.py` predicts and
  transforms. `lf_model.py`, `cdef_model.py`, `superres_model.py` and `lr_model.py` are the filters. `seq_model.py`
  carries state from frame to frame. It is slow, and it is what the RTL is compared with.
- **The RTL** (`rtl/`) does the same in SystemVerilog. `dec_top.sv` is the decoder. `dec_host.sv` puts registers and
  DMA around it. `fpga/u200/` puts that behind PCIe on an Alveo card.

`dec_top` is built in two forms. The **window** form keeps only a few rows of the picture on the chip. The card and the
chip synthesis use it. The **whole-picture** form (`FRAME_URAM = 0`) exists only for simulation, because it runs fast.

## 1. Stream file to headers (host software)

`tools/host/decode.py` reads the file. `tb/obu_parser.py` cuts it into OBUs and parses the sequence header, the frame
headers and the tile sizes. What is left are the compressed bytes of each tile. The decoder never sees a header as
bits, only the parsed fields. Metadata OBUs are skipped, and layers outside operating point 0 are dropped.

## 2. The host's side of the decoder

**`tb/host_regs.py`** is the one driver. The testbenches and the card use the same code. `HostDecoder.decode_frames_inter`
is the frame loop. `run_tile_row` starts a row of tiles: it writes the headers, gives each tile column a lane
(`lanes_of`) and tells the decoder where in DRAM each tile's bytes are. `window_ok` says whether a frame fits the build. On the card, `tools/host/hostlib.c`
moves the registers in bulk, and `tools/host/xdma.py` is the PCIe access.

**`rtl/dec_host.sv`** (1,019 lines) is the other end. The register map is the comment at its top. It holds `tile_fetch.sv`,
which reads the tiles' bytes, and the DMA that writes finished rows of the picture, and the frame's state, to DRAM.

## 3. Tile bytes to blocks: the tile engines

**`tile_engines.sv`** (592 lines, 1,933 k with everything in this section) holds `TE` engines, four in the card image.
Each decodes its own tile column. With `TPE = 2` an engine takes two columns in turn, one superblock row of each,
so four engines serve eight columns ([eight-columns.md](eight-columns.md)). An arbiter hands their blocks to
reconstruction in raster order.

**`tile_syntax.sv`** (682 lines, about 454 k an engine) is one engine. It walks the partition tree and holds the blocks below.

- **`msac.sv`** (331 lines) is the arithmetic decoder of specification section 8.2. It has two stages, so it gives one
  symbol every two clocks at most; a literal's bit, which has half the range and no row, takes one (K60-286).
- **`cdf_store.sv`** (104) holds the adaptive probabilities. Its rows lie in three memories by width, for up to 2, 4 and 16
  symbols (**`cdf_rows.sv`**, 66); the row's number says which. **`sym_seq.sv`** (136) does one symbol from
  start to end: read the row, ask `msac`, write the adapted row back.
- **`blk_syntax.sv`** (2,003 lines, about 178 k) is the state machine for a block: modes, references, motion vectors,
  transform sizes and types.
- **`blk_ctx.sv`** (571 lines, 82 k) keeps what the blocks above and to the left said. Most symbols choose their
  probabilities by it.
- **`mv_stack.sv`** (771) builds the list of motion vector candidates. It reads the neighbours from `mv_mem.sv` (139) and
  the previous frames' motion from `mf_band.sv` (113).
- **`coef_rd.sv`** (635 lines, 110 k) reads the coefficients of a transform block. It stores only those that are not zero.
- **`pal_syntax.sv`** (518) and `pal_ctx.sv` (55) read palettes and their index maps. `lr_syntax.sv` (353) reads the
  restoration units. `seg_band.sv` (32) holds the previous segmentation map.

**`ev_store.sv`** (119) is a deep queue behind each engine. The engine can run ahead of reconstruction while there is room.
**`rec_fifo.sv`** (192) is the short window at its end, where reconstruction can look past the first block.

## 4. Blocks to samples: reconstruction

**`recon_top.sv`** (2,386 lines, 2,449 k with everything in this section) takes blocks and transform blocks in order. Two
state machines work side by side: one predicts, the other handles the residual
([recon-two-paths.md](recon-two-paths.md)). It holds up to four block records (`NBQ`).

Intra blocks:

- **`ipred.sv`** (1,070 lines, 416 k) predicts from the edges, all 13 modes and filter-intra. **`cfl.sv`** (249) predicts
  chroma from luma.
- **`edge_line.sv`** (132) keeps an unfiltered copy of each superblock row's last line. The next row predicts from it, while
  the filters already work on the row above.

Inter blocks:

- **`ref_fetch.sv`** (524) reads the reference samples from DRAM, 64 bytes a beat, and repeats the edge samples outside
  the picture. For intra block copy, `fb_fetch.sv` (144) takes what is still on the chip.
- **`mc_filt.sv`** (937 lines, 544 k) is the 8-tap filter in two passes. It also blends the two predictions of a compound
  block and does warped blocks. `warp_setup.sv` (297) computes the warp's parameters, `warp_strip.sv` (75)
  the reference patch of a warped strip and whether 64 x 64 fits.
- **`mc_lane.sv`** (266 lines, 611 k) is a second fetch and filter, for chroma, so that luma and chroma run side by side.

Residual:

- `recon_top` itself multiplies the coefficients by the quantiser. `qm_rom.sv` holds the quantiser matrices.
- **`itx2d.sv`** (906 lines, 506 k) is the inverse transform, rows then columns. It has two engines to choose from. The
  card and chip builds use `itx_unr.sv` (`ITX_UNROLL = 1`, 1,567 generated lines, 360 k), one vector a clock. The default in
  simulation is the smaller, slower `itx_lvl.sv` (2,869 generated lines).
- The sum of prediction and residual goes to the row store **`fc_rstore.sv`**, which holds the last 16 superblocks of 128 or
  64 of 64. Reconstruction reads its own samples back from it. (Until K60-256 a second memory, fb0, held them: [no-fb0.md](no-fb0.md).)

## 5. Samples to the final picture: the filters

`dec_top.sv` (796 lines) runs the filters behind reconstruction. When a superblock row is reconstructed in every tile
column, the chain filters that row.

- **`mi_store.sv`** (236) keeps what the filters must know of each 4x4 block: sizes, reference and mode, filter deltas. There are
  three, one a plane. Each has places for `SB_HOLD` = 16 superblocks of 128: reconstruction starts the next one only when all three planes
  have read the one that lies in its place ([column-chain.md](column-chain.md), section 9).
- **`cdef_info.sv`**, inside the luma chain, keeps the skip flags and `cdef_idx` from the deblock stage's reading until CDEF needs them.
- **`fc_rstore.sv`** (354) is the row store. It takes every write of reconstruction, and the chain reads a whole 4x4 block a clock from it. Its places are
  `mi_store`'s ([column-chain.md](column-chain.md), section 12).
- **`fc_top.sv`** (131 lines, 2,348 k with everything below) runs one **`fc_plane.sv`** (228) for luma (1,001 k) and one
  for each chroma plane (672 k each). The stages in a plane:
  1. **Deblocking**: `lf_feed.sv` (143), `lf_edge.sv` (84), `lf_stream.sv` (318 lines, 141 k luma), `lf_filt.sv` (184).
  2. **CDEF**: `cdef_stream.sv` (495 lines, 439 k luma), with `cdef_dir.sv`, `cdef_str.sv` and `cdef_row.sv`.
  3. **Super-resolution**: `sr_stream.sv` (316 lines, 103 k). It passes samples through when it is off.
  4. **Loop restoration**: `lr_stream.sv` (542 lines, 239 k luma), with the Wiener filter (`lr_wiener_*.sv`) and the
     self-guided one (`lr_sgr_*.sv`). `lr_bconv.sv` and `lr_bstore.sv` keep the deblocked lines at stripe borders.
- **`pic_ring.sv`** is **fb2**, a ring of 11 slots, 128 columns each, of the finished picture. Each plane writes straight into its own memories, which
  have one port each (`sram_1rw.sv`): the flush reads a strip of columns only when the chain has left it. **`pic_slots.sv`** keeps the books and holds CDEF.

How the chain came about, and what each stage must remember: [filter-chain.md](filter-chain.md).

## 6. Out to DRAM, and on to the next frame

`dec_host` writes each finished strip of fb2 to DRAM. That picture is both the output and the reference for later frames.
10-bit pictures are packed, 51 samples in 64 bytes ([packed-ref.md](packed-ref.md)). The host reads the picture and
writes it to a file or compares it with dav1d's.

What the next frame needs besides samples also goes to DRAM and stays on the card:

- **`frame_state_w.sv`** (241) saves motion vectors and segment numbers. `dec_host` saves the CDFs.
- **`fs_load.sv`** (198) loads the CDFs and the segmentation map.
- **`mf_project.sv`** (330) projects the saved motion vectors onto the new frame, a band at a time.

The host keeps only the table that says which buffer is which reference (`CardSequenceState` in `tb/seq_model.py`).
More: [frame-state.md](frame-state.md).

## 7. Where to look when something is wrong

- One block against the model: `tb/test_<block>.py`, run with `python tb/runner.py <block>`.
- Whole frames in simulation: `tb/test_dec_top.py`, `tb/test_dec_inter.py`, `tb/test_dec_host_inter.py`.
- All suites: `tools/nightly.sh`. A suite made for a feature says how much of it it must have: `TS_NEED=palette:100,obmc:5` for
  the suites that decode streams, `OK_NEED=counter:n` for the unit benches. Only frames the RTL ran count, not those the
  model decoded alone, and with less the suite fails. The names and the reason are in `tb/features.py`; what a stream
  holds is printed by `tools/stream_features.py`. A new suite needs one of the two; set it at about half of what is there.
- Cases a night has stopped reaching: `python tools/suite_counts.py <old worktree>/logs/nightly-<tag>.txt <new worktree>/logs/nightly-<tag>.txt`
  compares every counter two nights printed, suite by suite, and lists those at 0 now or under a tenth, with the suites that still
  have them; first each counter once, with the number of suites. A reworded line is listed apart (`text`) and is no loss. To be run after a change that makes a block faster: what used to wait behind it may never fill again.
- The netlist: `bin/gate.sh` replays recorded clocks through what Vivado made.
- The card against dav1d: `fpga/u200/stream_to_video.sh`, or `tools/host/decode.py <stream> --ref <dav1d's .yuv>`.
- Where the clocks go: the counters `PERF_SEL` / `PERF_VAL` (`tools/host/decode.py --perf-tiles`, `--perf-recon`), and
  `pace_cnt.sv` ([pace-counters.md](pace-counters.md)).
