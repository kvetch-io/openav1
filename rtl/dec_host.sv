// Host interface for the FPGA builds: an AXI4-Lite register file around dec_top, so that software on the PS
// (or a JTAG master) drives the decoder the way tb/test_dec_host_inter.py does: headers and CDF defaults written
// into registers, tile bytes pushed into a FIFO, the frame and its tiles started, done bits polled. The picture
// leaves by the row flush alone, into external memory. Everything runs on clk (the AXI clock is the
// decoder clock; the PS side's own clock domain crossing is in its interconnect). Register map (byte offsets,
// 32-bit words; the words of a wide field are little-endian: word 0 = bits 31:0):
//   0x000 ID        R   32'hA71D_0001
//   0x004 CFG       R   {TPE - 1 [3:0], TE[3:0], FBX[7:0], FBY[7:0], ITX_LANES[3:0], PK10, EOS_PER_ENGINE, SB128, FRAME_URAM}
//                       (bit 3: the build reads packed 10-bit reference pictures, REF_CFG bit 1; docs/packed-ref.md)
//                       (bit 2: a CTRL write with bit 8 ends the stream of the engine CTRL[27:24] selects, as soon as that
//                       engine's bytes are in; images without it end every engine's stream with one write at the end)
//                       ([31:28]: tile columns an engine can take, less one: 0 = one a lane, the lanes are the engines;
//                       1 = two, lane 2e + t is tile t of engine e. K60-226, docs/eight-columns.md section 13)
//   0x008 CTRL      RW  bit 0 rst (decoder + FIFO reset while set; the two DRAM writers finish and answer for the burst
//                       in hand, drop the rest and go idle: wait for DMA_STATUS bit 3 and FS_STATUS bit 0 to clear), 8 eos (no more bytes for this tile: in_eos once
//                       the FIFO drains; cleared by a tile start), [21:16] n_tile_cols. Bits 1-5 are stored and do
//                       nothing (until 2026-11 bit 1 chose the frame sequencer, which every frame now runs under, 2-4
//                       belonged to the frame-wide filter stages, and 5 chose the buffer of the register read-back,
//                       HADDR / HDATA at 0x024 - 0x034, which went with the software-started picture DMA at 0x184:
//                       the picture leaves the card by the row flush alone)
//   0x00C START     W   one-cycle pulses: bit 0 tile_start (also empties the tile FIFO: push the bytes after it),
//                       1 frame_start (before the first tile of every frame), 6 state load, 7 CDF save; 2-5 do nothing
//   0x010 STATUS    R   bit 0 tile_busy, 1 tile_done_lvl, 2 error (a decoder bit of ERR, 0x1E8, is set), 3 frame_busy, 4 frame_done_lvl,
//                       5-12 read 0, 13 in_ready, 14 fifo overflow or a
//                       push with a partial write strobe (sticky until rst), 15 fifo empty (and no byte pending),
//                       [31:16] free FIFO words
//   0x014 PERF_SYN  R   perf_syn_stall       0x018 PERF_REC  R   perf_rec_idle
//   0x1E0 PERF_SEL  RW  [6:0] which of reconstruction's state counters PERF_VAL shows: [5] = 1 a block-FSM state,
//                       0 a transform-FSM state, [4:0] the state (rtl/recon_top.sv bst_t / rst_t; tb/host_regs.py has the names);
//                       [6:5] = 2 inside motion compensation, 3 the pace counters (rtl/pace_cnt.sv, docs/pace-counters.md): 96 reads
//                       {16'hACE5, TE} (an image without them: a count), 97 clocks lost to late bytes, 104 + e engine e's own, 112 + e its lateness
//   0x1E8 ERR       R   what went wrong since the last frame start (or reset), one sticky bit a cause; the host reads it when
//                       the frame has ended and its rows are written (AV1-21, docs/damaged-streams.md). The stream: 0 a Golomb
//                       length past the specification's 20, 1 an intra block copy vector it forbids, 2 a tile outside the build's limits (superblock size, chroma
//                       format, tile columns) or outside a frame, or a start with a bit depth other than 8 and 10 in the header (nothing is started then: below), 3 an inter feature reconstruction does not have. The bus:
//                       4 a reference read, 5 a frame-state load, 6 a motion-projection read, 7 a picture row's write,
//                       8 a sideband write, 9 a CDF save's write. The host: 10 the tile FIFO overflowed or took a push with
//                       a partial strobe. Bits 0 - 6 are also STATUS bit 2. START bit 1 clears them all but 5 and 6, which take
//                       what the loads before it left, and 10, which stands for the frame that starts if the access came
//                       while no frame ran. No soft reset is needed between two frames for the second one's errors to show
//   0x1E4 PERF_VAL  R   clocks reconstruction spent in that state since the decoder's last reset
//   0x01C DATA1     W   push one tile byte [7:0]        0x020 DATA4  W  push four bytes, [7:0] first (into the FIFO of
//                       lane CTRL[26:24]; STATUS bits 13 / 14 and [31:16] describe that lane's FIFO; CDF read-back too)
//   0x038 TILE_ENG  RW  lanes of the tile row [TE*TPE-1:0] (0: lane 0 with the header's columns); START.tile starts them all
//   With TPE = 1 (a lane is an engine):
//   0x060 + 4e      RW  engine e MiColStart [12:0] / MiColEnd [28:16] (TE > 1 and TILE_ENG != 0)
//   0x070 + 4e      R   engine e FIFO: free words [31:16], in_ready [1], empty [0]
//   With TPE = 2 these two read 0, and instead (eight lanes do not fit there):
//   0x300 + 4l      RW  lane l's columns, as 0x060; lane 2e has the lower column of engine e's two
//   0x320 + 4l      R   lane l's FIFO, as 0x070
//   0x340 LANE_ORDER RW the lanes from left to right: the lane in place p at [4p +: 3], every lane once (0: as numbered)
//                       (a push into a full FIFO, or one whose write strobe is not the whole word, is dropped
//                       and sets STATUS bit 14: poll the free count; make each push one 32-bit bus transfer)
//   0x02C DEF_ADDR  W   CDF default row address; the write strobes def_we with DEF_DATA. Bit 31 set: read back
//                       that row of the tile's working store into DEF_DATA[0..7] instead (the adapted CDFs after a tile;
//                       only between tiles: a decoding tile owns the store). Reads wait until the row is in.
//   0x040-0x05C DEF_DATA[0..7]  RW  246-bit default row
//   0x080-0x0BC HDR[0..15]  RW  syn_pkg::hdr_t     0x0C0-0x0FC RH[0..15]  RW  rec_hdr_t
//   0x100-0x13C LH[0..15]   RW  lf_hdr_t           0x140-0x17C CH[0..15]  RW  cdef_hdr_t
//   0x200-0x2FC IH[0..63]   RW  syn_pkg::ihdr_t (the inter frame header; zero for intra frames)
//   (0x300 .. 0x310 were the host-written motion field and segment map until 2026-11-19: the card loads the
//   segment map and projects the motion field itself, registers 0x700 on; docs/frame-state.md, docs/motion-field-band.md)
//   Reference slot table (stage 2a inter prediction; ref_fetch reads the slots through m_axi's read channels):
//   0x400 + 0x40 s + 0x10 p   slot s (0..7), plane p (0..2): +0 BASE_LO, +4 BASE_HI (bits 39:32), +8 STRIDE (bytes);
//   0x400 + 0x40 s + 0x30     slot s SIZE {frame height[31:16], upscaled width[15:0]} in luma samples
//   0x400 + 0x40 s + 0x34     slot s SCALE {yScale[31:16], xScale[15:0]} of 7.11.3.3 for the current frame
//                             (((RefUpscaledWidth << 14) + FrameWidth / 2) / FrameWidth; 16384 = unscaled)
//   0x600 REF_SLOT  RW  the slot of LAST_FRAME + i at [3i +: 3] (ref_frame_idx)      0x604 REF_CFG  RW  bit 0 fmt16,
//                             bit 1 with bit 0 in a PK10 build: the references are stored packed, 51 10-bit samples a 64-byte beat,
//                             their strides the packed ones (docs/packed-ref.md; ignored when CFG bit 3 is clear)
//   Picture DMA (the decoded frame into DDR through the write channel of m_rf_axi, 512-bit data, 40-bit address;
//   until 2026-12-01 it used m_axi's 64-bit one, which now carries the frame state alone: K60-101):
//   0x180 DMA_CFG   RW  bit 0 fmt16 (16-bit little-endian samples; else one byte per sample, 8-bit pictures),
//                       bit 1 with bit 0 in a PK10 build (CFG bit 3): the picture is written packed, 51 10-bit samples a
//                       64-byte beat, every row on whole beats (docs/packed-ref.md; for 10-bit pictures only),
//                       [5:4] number of planes - 1, bit 8 auto-flush (window builds, FRAME_WIN > 0: every superblock
//                       row the decoder releases is written to the plane bases / strides as it becomes final; program
//                       the planes before START.frame and wait for DMA_STATUS bit 3 to clear after frame_done)
//   0x188 DMA_STATUS R  bit 0 busy (a row is being written), 2 error (a BRESP other than OKAY, sticky until the
//                       next frame start),
//                       3 flush busy (rows queued or being written), [23:16] rows flushed since the last frame start
//   0x18C DMA_BEATS  R  64-byte beats written since the last frame start (8-byte beats until 2026-12-01)
//   Frame-state sideband (rtl/frame_state_w.sv, docs/frame-state.md; window builds): per finished superblock row
//   the card writes its MV words (8x8 units, 2 per beat) and segment ids (4x4 units, one byte each) to DDR:
//   0x1C0 FS_CFG     RW  bit 0 enable (rows are dropped when clear)
//   0x1C4 FS_MV_LO / 0x1C8 FS_MV_HI    RW  MV area base (40-bit); 0x1CC FS_MV_ROWB  RW  bytes per 8x8 line (multiple of 8)
//   0x1D0 FS_SEG_LO / 0x1D4 FS_SEG_HI  RW  segment-id area base;  0x1D8 FS_SEG_ROWB RW  bytes per 4x4 line (multiple of 8)
//   0x1DC FS_STATUS  R   bit 0 sideband or CDF save busy (after frame done: until the frame's last row is written), 1 sideband error (BRESP), 2 load busy, 3 load done (sticky), 4 load error,
//                       5 save busy, 6 save done (sticky), 7 save error, 8 a reference read failed on the AXI bus (until the next
//                       frame start or reset, also ERR bit 4), [23:16] sideband rows written since the frame start
//   Frame-state loader / CDF save (rtl/fs_load.sv, stage B): START bit 6 loads the segment map and / or the CDF rows from
//   the reference slot's areas (before the frame's first tile); START bit 7 saves lane SV_ENG's CDF rows to SV_CDF
//   (after the context tile's row, before the next tile row starts):
//   0x700 LD_CFG     RW  bit 0 load the segment map, bit 1 load the CDF rows, bit 2 zero the segment map (PrevSegmentIds = 0),
//                       bit 3 project the motion field after the loads (rtl/mf_project.sv, spec 7.9) from the table below:
//   0x724 MF_NSRC    RW  sources to project, 0..5, in the spec's order;  0x728 / 0x72C MF_DST  RW  refToDst for destinations
//                       1..4 / 5..7 (signed bytes, destination d at byte (d - 1) % 4)
//   0x740 + 0x20 s   source s (0..4): +0 BASE_LO, +4 BASE_HI (its MV sideband area), +8 ROWB (bytes per 8x8 line),
//                       +C {sign[8] (1: dstSign = +1), refToCur[7:0] signed}, +10 OFF0 (refOffset of saved references
//                       1..4, signed bytes), +14 OFF1 (references 5..7)
//   0x704 LD_SEG_LO / 0x708 LD_SEG_HI  RW  segment-id area; 0x70C LD_SEG_ROWB RW bytes per 4x4 line
//   0x710 LD_CDF_LO / 0x714 LD_CDF_HI  RW  CDF area to load (CDF_ROWS x 32 bytes)
//   0x718 SV_CDF_LO / 0x71C SV_CDF_HI  RW  CDF area to save into;  0x720 SV_ENG RW the lane whose rows are saved
//   0x190 + 0x10 p  plane p (0..2): +0 BASE_LO (bits 31:0), +4 BASE_HI (bits 39:32), +8 STRIDE (bytes),
//                       +C SIZE {height[31:16], width[15:0]} in samples. Base and stride are multiples of 64 (the
//                       driver rounds the stride up); a row goes out as 64-byte beats, the last with the byte strobes
//                       of the samples that exist, in INCR bursts of up to 64 beats that never cross 4 KB.
// Reads of other words return 0; writes are ignored. (tb/host_regs.py holds this map for the tests and for
// the host software, tools/host/decode.py.)
module dec_host
    import syn_pkg::*;
    import cdf_map_pkg::*;
#(
    parameter int FBX = 9,
    parameter int FBY = 9,
    parameter int ITX_LANES = 2,
    parameter int ITX_UNROLL = 0,            // 1: the inverse transform's unrolled engine (dec_top ITX_UNROLL, K60-165)
    parameter int IP_LANES = 4,              // the intra predictor's pixel lanes, 4 or 8 (dec_top IP_LANES, K60-172)
    parameter int FRAME_URAM = 1,
    parameter int FRAME_WIN = 0,             // the frame memory as a window of this many superblock rows (0: whole picture)
    parameter int FRAME_WIN2 = 0,            // fb2 (the final picture) as a ring of this many superblock rows (dec_top; 0: whole picture)
    parameter int FIFO_LW = 10,              // tile-byte FIFO: 2^FIFO_LW words of up to 4 bytes (one BRAM36 at 10)
    parameter int SB128 = 0,                 // 1: the window build takes 128x128 superblocks (dec_top SB128; CFG bit 1)
    parameter int TE = 1,                     // tile engines (dec_top TE; CFG[27:24]): the tile columns of a tile row decoded at once
    parameter int REF_RING = 16,             // ref_fetch line buffers (dec_top REF_RING)
    parameter int HW8 = 0,                   // 0: reference patches four words a cycle; 1, 2: eight (dec_top HW8)
    parameter int TPE = 1,                   // tile columns an engine can take in turn, 1 or 2 (dec_top TPE; CFG[31:28] + 1)
    parameter int FL_RDSTALL = 0,            // simulation only: the row flush's reads of the final picture are refused in n of 16 clocks, as a memory with
                                             // one port for both sides would (nothing in the decoder refuses one today; K60-263)
    parameter int PK10 = 0,                  // 1: packed 10-bit reference pictures (dec_top PK10, docs/packed-ref.md, K60-164; CFG bit 3)
    parameter int RCH2 = 0,                  // 1: the chroma lane's reference fetch on its own read channel m_rf2_axi_* (dec_top RCH2, K60-162)
    parameter int REF_CACHE = 0,             // KB of line cache in front of each reference fetch's read port (rtl/ref_cache.sv, K60-281; needs RCH2 = 1); 0: none
    parameter int CQ_DEPTH = 16384,          // per tile engine: coefficient store entries (dec_top CQ_DEPTH)
    parameter int EVQ_DEPTH = 4096,          // per tile engine: deep store events (dec_top EVQ_DEPTH)
    parameter int BRQ_DEPTH = 512,           // per tile engine: deep store block records (dec_top BRQ_DEPTH)
    parameter int NBQ = 4                    // block records the reconstruction stage holds (dec_top NBQ, K60-208)
) (
    input  logic        clk,
    input  logic        clk2x,
    input  logic        phase,
    input  logic        aresetn,
    // AXI4-Lite slave (the block design wraps this in fpga/u200/dec_host_v.v, which carries the interface attributes)
    input  logic [11:0] s_axi_awaddr,
    input  logic        s_axi_awvalid,
    output logic        s_axi_awready,
    input  logic [31:0] s_axi_wdata,
    input  logic [3:0]  s_axi_wstrb,
    input  logic        s_axi_wvalid,
    output logic        s_axi_wready,
    output logic [1:0]  s_axi_bresp,
    output logic        s_axi_bvalid,
    input  logic        s_axi_bready,
    input  logic [11:0] s_axi_araddr,
    input  logic        s_axi_arvalid,
    output logic        s_axi_arready,
    output logic [31:0] s_axi_rdata,
    output logic [1:0]  s_axi_rresp,
    output logic        s_axi_rvalid,
    input  logic        s_axi_rready,
    // AXI4 write master: the decoded picture into DDR (the read channels are tied off)
    output logic [39:0] m_axi_awaddr,
    output logic [7:0]  m_axi_awlen,
    output logic [2:0]  m_axi_awsize,
    output logic [1:0]  m_axi_awburst,
    output logic [3:0]  m_axi_awcache,
    output logic [2:0]  m_axi_awprot,
    output logic        m_axi_awvalid,
    input  logic        m_axi_awready,
    output logic [63:0] m_axi_wdata,
    output logic [7:0]  m_axi_wstrb,
    output logic        m_axi_wlast,
    output logic        m_axi_wvalid,
    input  logic        m_axi_wready,
    input  logic [1:0]  m_axi_bresp,
    input  logic        m_axi_bvalid,
    output logic        m_axi_bready,
    output logic [39:0] m_axi_araddr,
    output logic [7:0]  m_axi_arlen,
    output logic [2:0]  m_axi_arsize,
    output logic [1:0]  m_axi_arburst,
    output logic [3:0]  m_axi_arcache,
    output logic [2:0]  m_axi_arprot,
    output logic        m_axi_arvalid,
    input  logic        m_axi_arready,
    input  logic [63:0] m_axi_rdata,
    input  logic [1:0]  m_axi_rresp,
    input  logic        m_axi_rlast,
    input  logic        m_axi_rvalid,
    output logic        m_axi_rready,
    // reference fetch's own read channel: 64 bytes a beat (2026-11-22; it shared the 64-bit channel before)
    output logic [39:0] m_rf_axi_araddr,
    output logic [7:0]  m_rf_axi_arlen,
    output logic [2:0]  m_rf_axi_arsize,
    output logic [1:0]  m_rf_axi_arburst,
    output logic [3:0]  m_rf_axi_arcache,
    output logic [2:0]  m_rf_axi_arprot,
    output logic        m_rf_axi_arvalid,
    input  logic        m_rf_axi_arready,
    input  logic [511:0]m_rf_axi_rdata,
    input  logic [1:0]  m_rf_axi_rresp,
    input  logic        m_rf_axi_rlast,
    input  logic        m_rf_axi_rvalid,
    output logic        m_rf_axi_rready,
    // the picture flush's write channel beside it: 64 bytes a beat (K60-101)
    output logic [39:0] m_rf_axi_awaddr,
    output logic [7:0]  m_rf_axi_awlen,
    output logic [2:0]  m_rf_axi_awsize,
    output logic [1:0]  m_rf_axi_awburst,
    output logic [3:0]  m_rf_axi_awcache,
    output logic [2:0]  m_rf_axi_awprot,
    output logic        m_rf_axi_awvalid,
    input  logic        m_rf_axi_awready,
    output logic [511:0]m_rf_axi_wdata,
    output logic [63:0] m_rf_axi_wstrb,
    output logic        m_rf_axi_wlast,
    output logic        m_rf_axi_wvalid,
    input  logic        m_rf_axi_wready,
    input  logic [1:0]  m_rf_axi_bresp,
    input  logic        m_rf_axi_bvalid,
    output logic        m_rf_axi_bready,
    // the chroma lane's reference fetch on a read channel of its own (RCH2 = 1; idle with 0), 64 bytes a beat (K60-162)
    output logic [39:0] m_rf2_axi_araddr,
    output logic [7:0]  m_rf2_axi_arlen,
    output logic [2:0]  m_rf2_axi_arsize,
    output logic [1:0]  m_rf2_axi_arburst,
    output logic [3:0]  m_rf2_axi_arcache,
    output logic [2:0]  m_rf2_axi_arprot,
    output logic        m_rf2_axi_arvalid,
    input  logic        m_rf2_axi_arready,
    input  logic [511:0]m_rf2_axi_rdata,
    input  logic [1:0]  m_rf2_axi_rresp,
    input  logic        m_rf2_axi_rlast,
    input  logic        m_rf2_axi_rvalid,
    output logic        m_rf2_axi_rready
);
    localparam int HDR_W = $bits(hdr_t), RH_W = $bits(rec_hdr_t), LH_W = $bits(lf_hdr_t), CH_W = $bits(cdef_hdr_t), IH_W = $bits(ihdr_t);
    initial begin
        if (HDR_W > 512 || RH_W > 512 || LH_W > 512 || CH_W > 512) $error("dec_host: a header struct exceeds its 16-word window");
        if (IH_W > 2048) $error("dec_host: ihdr_t exceeds its 64-word window");
    end

    // ---------------------------------------------------------------- registers
    logic [31:0] ctrl;
    logic [31:0] def_w [8];
    logic [31:0] hdr_w [16], rh_w [16], lh_w [16], ch_w [16];
    logic [31:0] ih_w [64];
    logic        rst;                                        // decoder + FIFO reset
    assign rst = !aresetn || ctrl[0];
    // the read ports stand between two resets: the engines' side of each (axi_rd_guard.sv)
    logic [39:0] ls_araddr; logic [7:0] ls_arlen; logic ls_arvalid, ls_arready, ls_rvalid;
    logic [39:0] rf_araddr; logic [7:0] rf_arlen; logic rf_arvalid, rf_arready, rf_rvalid;
    logic [39:0] rf2_araddr; logic [7:0] rf2_arlen; logic rf2_arvalid, rf2_arready, rf2_rvalid;
    axi_rd_guard u_rg_ls (.clk, .aresetn, .quit(ctrl[0]), .e_araddr(ls_araddr), .e_arlen(ls_arlen), .e_arvalid(ls_arvalid), .e_arready(ls_arready), .e_rvalid(ls_rvalid), .e_rready(1'b1),
        .m_araddr(m_axi_araddr), .m_arlen(m_axi_arlen), .m_arvalid(m_axi_arvalid), .m_arready(m_axi_arready), .m_rlast(m_axi_rlast), .m_rvalid(m_axi_rvalid), .m_rready());
    logic        go_frame;                                   // a frame starts (below)
    // the decoder's side of the two reference fetches (d_*): straight to the guard, or through a cache each. The decoder takes every beat
    logic [39:0]  d_rf_araddr, d_rf2_araddr;
    logic [7:0]   d_rf_arlen, d_rf2_arlen;
    logic         d_rf_arvalid, d_rf2_arvalid, d_rf_arready, d_rf2_arready, d_rf_rlast, d_rf2_rlast, d_rf_rvalid, d_rf2_rvalid, d_rf_rready, d_rf2_rready;
    logic [511:0] d_rf_rdata, d_rf2_rdata;
    logic [1:0]   d_rf_rresp, d_rf2_rresp;
    logic         rf_rready, rf2_rready, g_rf_rready, g_rf2_rready;       // what the guard is told, what it tells the bus
    generate if (REF_CACHE != 0) begin : g_rcache
        if (RCH2 == 0) begin : g_no $error("dec_host: REF_CACHE needs RCH2 = 1 (rf_axi_mux takes every beat)"); end
        ref_cache #(.KB(REF_CACHE)) u_rf (.clk, .rst, .clear(go_frame), .s_araddr(d_rf_araddr), .s_arlen(d_rf_arlen), .s_arvalid(d_rf_arvalid), .s_arready(d_rf_arready),
            .s_rdata(d_rf_rdata), .s_rresp(d_rf_rresp), .s_rlast(d_rf_rlast), .s_rvalid(d_rf_rvalid),
            .m_araddr(rf_araddr), .m_arlen(rf_arlen), .m_arvalid(rf_arvalid), .m_arready(rf_arready), .m_rdata(m_rf_axi_rdata), .m_rresp(m_rf_axi_rresp), .m_rvalid(rf_rvalid), .m_rready(rf_rready));
        ref_cache #(.KB(REF_CACHE)) u_rf2 (.clk, .rst, .clear(go_frame), .s_araddr(d_rf2_araddr), .s_arlen(d_rf2_arlen), .s_arvalid(d_rf2_arvalid), .s_arready(d_rf2_arready),
            .s_rdata(d_rf2_rdata), .s_rresp(d_rf2_rresp), .s_rlast(d_rf2_rlast), .s_rvalid(d_rf2_rvalid),
            .m_araddr(rf2_araddr), .m_arlen(rf2_arlen), .m_arvalid(rf2_arvalid), .m_arready(rf2_arready), .m_rdata(m_rf2_axi_rdata), .m_rresp(m_rf2_axi_rresp), .m_rvalid(rf2_rvalid), .m_rready(rf2_rready));
        assign m_rf_axi_rready = g_rf_rready;
        assign m_rf2_axi_rready = g_rf2_rready;
    end else begin : g_no_rcache
        assign rf_araddr = d_rf_araddr;    assign rf2_araddr = d_rf2_araddr;
        assign rf_arlen = d_rf_arlen;      assign rf2_arlen = d_rf2_arlen;
        assign rf_arvalid = d_rf_arvalid;  assign rf2_arvalid = d_rf2_arvalid;
        assign d_rf_arready = rf_arready;  assign d_rf2_arready = rf2_arready;
        assign d_rf_rdata = m_rf_axi_rdata; assign d_rf2_rdata = m_rf2_axi_rdata;
        assign d_rf_rresp = m_rf_axi_rresp; assign d_rf2_rresp = m_rf2_axi_rresp;
        assign d_rf_rlast = m_rf_axi_rlast; assign d_rf2_rlast = m_rf2_axi_rlast;
        assign d_rf_rvalid = rf_rvalid;    assign d_rf2_rvalid = rf2_rvalid;
        assign rf_rready = 1'b1;           assign rf2_rready = 1'b1;
        assign m_rf_axi_rready = d_rf_rready; assign m_rf2_axi_rready = d_rf2_rready;
    end endgenerate
    axi_rd_guard u_rg_rf (.clk, .aresetn, .quit(ctrl[0]), .e_araddr(rf_araddr), .e_arlen(rf_arlen), .e_arvalid(rf_arvalid), .e_arready(rf_arready), .e_rvalid(rf_rvalid), .e_rready(rf_rready),
        .m_araddr(m_rf_axi_araddr), .m_arlen(m_rf_axi_arlen), .m_arvalid(m_rf_axi_arvalid), .m_arready(m_rf_axi_arready), .m_rlast(m_rf_axi_rlast), .m_rvalid(m_rf_axi_rvalid), .m_rready(g_rf_rready));
    axi_rd_guard u_rg_rf2 (.clk, .aresetn, .quit(ctrl[0]), .e_araddr(rf2_araddr), .e_arlen(rf2_arlen), .e_arvalid(rf2_arvalid), .e_arready(rf2_arready), .e_rvalid(rf2_rvalid), .e_rready(rf2_rready),
        .m_araddr(m_rf2_axi_araddr), .m_arlen(m_rf2_axi_arlen), .m_arvalid(m_rf2_axi_arvalid), .m_arready(m_rf2_axi_arready), .m_rlast(m_rf2_axi_rlast), .m_rvalid(m_rf2_axi_rvalid), .m_rready(g_rf2_rready));

    // ---------------------------------------------------------------- the decoder
    hdr_t      hdr;
    rec_hdr_t  rh;
    lf_hdr_t   lh;
    cdef_hdr_t ch;
    ihdr_t     ihdr;
    logic [511:0] hdr_f, rh_f, lh_f, ch_f;
    logic [2047:0] ih_f;
    always_comb begin
        for (int i = 0; i < 16; i++) begin
            hdr_f[32*i +: 32] = hdr_w[i]; rh_f[32*i +: 32] = rh_w[i]; lh_f[32*i +: 32] = lh_w[i]; ch_f[32*i +: 32] = ch_w[i];
        end
        for (int i = 0; i < 64; i++) ih_f[32*i +: 32] = ih_w[i];
        hdr = hdr_t'(hdr_f[HDR_W-1:0]); rh = rec_hdr_t'(rh_f[RH_W-1:0]); lh = lf_hdr_t'(lh_f[LH_W-1:0]); ch = cdef_hdr_t'(ch_f[CH_W-1:0]);
        ihdr = ihdr_t'(ih_f[IH_W-1:0]);
    end
    localparam int NL = TE * TPE;                              // lanes: a tile column's bytes, columns and CDFs (rtl/tile_engines.sv)
    localparam int LW = $clog2(NL > 1 ? NL : 2);
    logic [NL*8-1:0]   in_data;
    logic [NL-1:0]     in_valid, in_ready, in_eos;
    logic [LW-1:0]     lane_sel;                               // CTRL[26:24]: the lane DATA1 / DATA4 push to, the CDF read back, STATUS's FIFO
    logic [NL-1:0]     eng_mask_r;                             // the lanes of the tile row
    logic [NL*MIW-1:0] col_start_r, col_end_r;
    logic [31:0]       lane_order_r;                           // LANE_ORDER, a nibble a place (TPE > 1)
    logic [NL*LW-1:0]  lane_order;
    always_comb begin
        lane_order = '0;
        if (TPE > 1) for (int p = 0; p < NL; p++) lane_order[LW * p +: LW] = lane_order_r[4 * p +: LW];
    end
    // the lanes' columns and FIFO status: at 0x060 / 0x070 with a lane an engine, at 0x300 / 0x320 with two
    localparam int COL_W  = (TPE > 1) ? 'h0C0 : 'h018;         // word addresses
    localparam int FIFO_W = (TPE > 1) ? 'h0C8 : 'h01C;
    logic              def_we;
    logic [CDF_AW-1:0] def_addr;
    logic              rb_en, rb_l1;                 // cdf read-back: request pulse, row-in cycle
    logic [245:0]      rb_data;
    logic [245:0]      def_data;
    logic [7:0]        start;                                // tile, frame, (2-5 unused), state load, cdf save
    // The decoder has samples of 8 and 10 bits. With any other bit depth in the header a tile, a frame and a CDF save do not start:
    // no memory is written, ERR bit 2 goes up with the start, and STATUS shows the tile and the frame as done, so that no host waits
    // (docs/damaged-streams.md, K60-247). The state load only reads and does not look at the depth
    logic              fmt_bad, refused;
    logic              go_tile, go_save;
    always_ff @(posedge clk) begin
        fmt_bad <= (hdr.bit_depth != 4'd8) && (hdr.bit_depth != 4'd10);
        if (rst) refused <= 1'b0; else if (start[0] || start[1]) refused <= fmt_bad;
    end
    assign go_tile = start[0] && !fmt_bad;
    assign go_frame = start[1] && !fmt_bad;
    assign go_save = start[7] && !fmt_bad;
    logic              tile_busy, tile_done_lvl;
    logic [6:0]        dec_err;                              // dec_top's causes as they are
    logic [10:0]       err;                                  // ERR: held from the frame start on
    logic [31:0]       perf_syn_stall, perf_rec_idle, perf_val;
    logic [6:0]        perf_sel;
    logic              frame_busy, frame_done_lvl;
    logic              frd_re;                               // the row flush's read of the final picture: two groups a clock (dec_top fl_*)
    logic [1:0]        frd_plane;
    logic [FBX-1:0]    frd_x;
    logic [FBY-1:0]    frd_y;
    logic [8*px_pkg::PW-1:0] frd_data8;
    logic           row_final, flush_done;
    logic           dma_busy, dma_err;
    logic [39:0]    rs_base [8][3];                          // reference slot table (declared ahead of the dec_top instance below:
    logic [31:0]    rs_stride [8][3];                        // Vivado makes an implicit 1-bit wire of a name used before its declaration)
    logic [15:0]    rs_w [8], rs_h [8];
    logic [15:0]    rs_xs [8], rs_ys [8];                    // 7.11.3.3 scale factors per slot (for the current frame)
    logic [20:0]    ref_slot_r;
    logic [31:0]    ref_cfg_r;
    // frame-state sideband DMA (declared ahead of the dec_top instance)
    logic           fs_row_ready, fs_done, fs_owed, fs_rd_sel, fs_rd_buf;
    logic [SBW-1:0] fs_row_idx;
    logic [4:0]     fs_rd_line;
    logic [8:0]     fs_rd_beat;
    logic [63:0]    fs_rd_data;
    logic [31:0]    fs_cfg;
    logic [39:0]    fs_mv_base, fs_seg_base;
    logic [15:0]    fs_mv_rowb, fs_seg_rowb;
    logic           fs_active, fs_err;
    logic [7:0]     fs_rows;
    logic [39:0]    fs_addr;
    logic [4:0]     fs_len, fs_cnt;
    logic           fs_awvalid, fs_wvalid, fs_bready, fs_wlast;
    logic [31:0]    ld_cfg_r;
    logic [39:0]    ld_seg_base, ld_cdf_base, sv_cdf_base;
    logic [15:0]    ld_seg_rowb;
    logic           ld_busy, ld_done, ld_err, ld_done_s;
    logic [LW-1:0]  sv_eng;                                 // SV_ENG: the lane whose CDF rows are saved
    logic           sv_busy, sv_done_s, sv_err, sv_rb_en, sv_rb_l1;
    logic [CDF_AW-1:0] sv_row;
    logic [255:0]   sv_buf [4];                             // a group of up to 4 CDF rows (16 beats) on their way out
    logic [CDF_AW-1:0] sv_rb_row;                           // the row the read-back port shows
    logic [1:0]     sv_slot, sv_slot_d1, sv_wc;
    logic [2:0]     g_rows;                                  // rows read back into the group
    logic [4:0]     g_beats, g_done;                         // beats of the group, beats written
    logic [3:0]     sv_out;                                  // write bursts issued whose B has not arrived
    logic           mem_err;                                 // recon_top: a reference read failed (also ERR bit 4)
    // the projection engine's table (rtl/mf_project.sv): 5 sources x (base, rowb, sign + refToCur, 7 refOffsets), 7 refToDst
    logic [31:0]    mf_nsrc_r;
    logic [199:0]   mf_src_base;
    logic [79:0]    mf_src_rowb;
    logic [4:0]     mf_src_sign;
    logic [39:0]    mf_src_tocur;
    logic [279:0]   mf_src_off;
    logic [55:0]    mf_dst_dist;
    logic [215:0]   cur_planes;                              // the current picture's flush layout for intra block copy
    logic           fmt16;                                  // DMA_CFG bit 0, declared ahead of the core instance that takes it (cur_fmt16)
    logic           pk10;                                   // DMA_CFG bit 1 with bit 0 in a PK10 build: the flush is packed (cur_pk10)
    logic [1727:0]  ref_planes;
    logic [255:0]   ref_dims, ref_scales;
    dec_top #(.FBX(FBX), .FBY(FBY), .NBQ(NBQ), .ITX_LANES(ITX_LANES), .ITX_UNROLL(ITX_UNROLL), .IP_LANES(IP_LANES), .FRAME_URAM(FRAME_URAM), .FRAME_WIN(FRAME_WIN), .FRAME_WIN2(FRAME_WIN2), .SB128(SB128), .TE(TE), .TPE(TPE), .REF_RING(REF_RING), .HW8(HW8), .PK10(PK10), .RCH2(RCH2), .CQ_DEPTH(CQ_DEPTH), .EVQ_DEPTH(EVQ_DEPTH), .BRQ_DEPTH(BRQ_DEPTH)) u_dec (
        .clk, .clk2x, .phase, .rst, .hdr, .ihdr, .rh, .lh, .ch,
        .in_data, .in_valid, .in_ready, .in_eos,
        .def_we, .def_addr, .def_data, .rb_en(rb_en | sv_rb_en), .rb_addr(sv_busy ? sv_rb_row : def_addr), .rb_sel(sv_busy ? sv_eng : lane_sel), .rb_data,
        .ld_start(start[6]), .ld_cfg(ld_cfg_r[3:0]), .ld_seg_base, .ld_seg_rowb, .ld_cdf_base, .ld_busy, .ld_done, .ld_err,
        .mf_nsrc(mf_nsrc_r[2:0]), .mf_src_base, .mf_src_rowb, .mf_src_sign, .mf_src_tocur, .mf_src_off, .mf_dst_dist,
        // the segment-map write port is the dec_top testbenches' (builds without the loader); here the card loads it
        .sp_we(1'b0), .sp_wrow('0), .sp_wwc('0), .sp_wdata('0),
        .ref_slot(ref_slot_r), .ref_planes, .ref_dims, .ref_scales, .ref_fmt16(ref_cfg_r[0]), .ref_pk10(ref_cfg_r[1]), .cur_planes, .cur_fmt16(fmt16), .cur_pk10(pk10),
        .m_axi_araddr(ls_araddr), .m_axi_arlen(ls_arlen), .m_axi_arsize, .m_axi_arburst, .m_axi_arcache, .m_axi_arprot, .m_axi_arvalid(ls_arvalid), .m_axi_arready(ls_arready),
        .m_axi_rdata, .m_axi_rresp, .m_axi_rlast, .m_axi_rvalid(ls_rvalid), .m_axi_rready,
        .m_rf_axi_araddr(d_rf_araddr), .m_rf_axi_arlen(d_rf_arlen), .m_rf_axi_arsize, .m_rf_axi_arburst, .m_rf_axi_arcache, .m_rf_axi_arprot, .m_rf_axi_arvalid(d_rf_arvalid), .m_rf_axi_arready(d_rf_arready),
        .m_rf_axi_rdata(d_rf_rdata), .m_rf_axi_rresp(d_rf_rresp), .m_rf_axi_rlast(d_rf_rlast), .m_rf_axi_rvalid(d_rf_rvalid), .m_rf_axi_rready(d_rf_rready),
        .m_rf2_axi_araddr(d_rf2_araddr), .m_rf2_axi_arlen(d_rf2_arlen), .m_rf2_axi_arsize, .m_rf2_axi_arburst, .m_rf2_axi_arcache, .m_rf2_axi_arprot, .m_rf2_axi_arvalid(d_rf2_arvalid), .m_rf2_axi_arready(d_rf2_arready),
        .m_rf2_axi_rdata(d_rf2_rdata), .m_rf2_axi_rresp(d_rf2_rresp), .m_rf2_axi_rlast(d_rf2_rlast), .m_rf2_axi_rvalid(d_rf2_rvalid), .m_rf2_axi_rready(d_rf2_rready),
        .tile_start(go_tile), .eng_mask(eng_mask_r), .col_start(col_start_r), .col_end(col_end_r), .lane_order, .tile_busy, .tile_done(), .tile_done_lvl, .err(dec_err), .mem_err, .perf_sel, .perf_val, .perf_syn_stall, .perf_rec_idle,
        .frame_start(go_frame), .n_tile_cols(ctrl[21:16]), .frame_busy, .frame_done(), .frame_done_lvl,
        .row_final, .row_final_idx(), .flush_done,
        .fs_row_ready, .fs_row_idx, .fs_done, .fs_owed, .fs_rd_sel, .fs_rd_line, .fs_rd_beat, .fs_rd_buf, .fs_rd_data,
        .fl_re(frd_re), .fl_plane(frd_plane), .fl_x(frd_x), .fl_y(frd_y), .fl_rdata8(frd_data8),
        .h_buf(1'b1), .h_plane(2'd0), .h_x('0), .h_y('0), .h_rdata(), .h_rdata4(), .h_ok()
    );
    logic [CDF_AW-1:0] def_addr_r;
    always_comb begin
        def_addr = def_addr_r;
        for (int i = 0; i < 7; i++) def_data[32*i +: 32] = def_w[i];
        def_data[245:224] = def_w[7][21:0];
    end

    // ---------------------------------------------------------------- tile-byte FIFOs (words of 1..4 bytes), one per lane
    localparam int FD = 1 << FIFO_LW;
    logic               push;
    logic [33:0]        push_d;
    logic               badw_ev;                             // f_badw's cause, one clock
    logic [NL-1:0]      ovf_e;                               // a word pushed into a full FIFO, now
    logic               f_ovf, f_badw;                       // overflow (any engine) / partial-strobe push: both STATUS bit 14
    logic [NL-1:0]      f_ovf_e, f_empty_e;
    logic [NL-1:0]      eos_e;                               // end of stream per lane: set by a CTRL write with bit 8 for the
                                                             // lane it selects, cleared by a tile start (2026-10-28: one global
                                                             // bit set after every engine's bytes deadlocked a two-engine row whose
                                                             // first engine needed it to finish while the second held a palette block)
    logic [NL-1:0][FIFO_LW:0] f_free_e;                   // packed: the register read mux indexes it by engine (an unpacked
                                                             // array driven per element from the generate loop came out of Vivado
                                                             // returning engine 0's count for every engine; gate te2a/te2b 2026-10-29)
    assign lane_sel = (NL > 1) ? ctrl[24 +: LW] : '0;
    // A tile start empties the FIFOs: the arithmetic decoder leaves a tile's trailing bytes unread, and the next tile of
    // the same frame must not see them (2026-10-24: test47's third tile decoded from the second tile's tail; every
    // earlier stream through dec_host had one tile per frame). Software pushes a tile's bytes after its START.
    for (genvar e = 0; e < NL; e++) begin : g_fifo                // e: the lane
        logic [33:0]        fmem [0:FD-1];                   // {count-1, bytes}
        logic [FIFO_LW:0]   wptr, rptr;
        logic               f_empty, f_full;
        logic               ow_valid;                        // the word being handed out byte by byte
        logic [31:0]        ow;
        logic [1:0]         ow_n, ow_i;
        logic               take, ow_done, fetch, push_e;
        assign push_e  = push && (lane_sel == LW'(e));
        assign ovf_e[e] = push_e && f_full;
        assign f_empty = (wptr == rptr);
        assign f_full  = (wptr[FIFO_LW-1:0] == rptr[FIFO_LW-1:0]) && (wptr[FIFO_LW] != rptr[FIFO_LW]);
        assign f_free_e[e] = (FIFO_LW + 1)'(FD) - (wptr - rptr);
        assign f_empty_e[e] = !ow_valid && f_empty;
        assign take    = ow_valid && in_ready[e];
        assign ow_done = take && (ow_i == ow_n);
        assign fetch   = !f_empty && (!ow_valid || ow_done);
        always_ff @(posedge clk) begin
            if (rst || start[0]) begin wptr <= '0; rptr <= '0; ow_valid <= 1'b0; f_ovf_e[e] <= 1'b0; ow_i <= 2'd0; end
            else begin
                if (push_e) begin
                    if (f_full) f_ovf_e[e] <= 1'b1;
                    else begin fmem[wptr[FIFO_LW-1:0]] <= push_d; wptr <= wptr + 1'b1; end
                end
                if (fetch) begin
                    {ow_n, ow} <= fmem[rptr[FIFO_LW-1:0]]; rptr <= rptr + 1'b1; ow_valid <= 1'b1; ow_i <= 2'd0;
                end else if (ow_done) ow_valid <= 1'b0;
                else if (take) ow_i <= ow_i + 1'b1;
            end
        end
        assign in_valid[e] = ow_valid;
        assign in_data[e * 8 +: 8] = ow[8 * ow_i +: 8];
        assign in_eos[e]   = eos_e[e] && !ow_valid && f_empty;
    end
    assign f_ovf = |f_ovf_e;
    logic [FIFO_LW:0]   f_free;                              // the selected lane's, for STATUS
    logic               f_empty_sel, in_ready_sel;
    assign f_free = f_free_e[lane_sel];
    assign f_empty_sel = f_empty_e[lane_sel];
    assign in_ready_sel = in_ready[lane_sel];

    // ---------------------------------------------------------------- picture DMA engine (AXI4 write master)
    logic [31:0]    dma_cfg;
    always_comb begin
        for (int sl = 0; sl < 8; sl++) begin
            for (int pl = 0; pl < 3; pl++) ref_planes[72 * (3 * sl + pl) +: 72] = {rs_stride[sl][pl], rs_base[sl][pl]};
            ref_dims[32 * sl +: 32] = {rs_h[sl], rs_w[sl]};
            ref_scales[32 * sl +: 32] = {rs_ys[sl], rs_xs[sl]};
        end
    end
    logic [39:0]    dma_base [3];
    logic [31:0]    dma_stride [3];
    always_comb for (int p = 0; p < 3; p++) cur_planes[72 * p +: 72] = {dma_stride[p], dma_base[p]};   // the picture being decoded: intra block copy
    logic [15:0]    dma_w [3], dma_h [3];
    logic [31:0]    dma_beats;
    // The flush itself is rtl/pic_flush.sv (K60-263): it reads the final-picture memory eight samples a clock and writes 64-byte beats
    // on m_rf_axi's write channel. DMA_CFG bit 8 lets the rows out as the sequencer releases them.
    logic [7:0]     fl_rows;                                 // rows flushed since the last frame start
    logic           dma_pend;                                // a row in hand or queued, or answers owed
    assign fmt16 = dma_cfg[0];
    assign pk10 = (PK10 != 0) && dma_cfg[1] && dma_cfg[0];
    logic           frd_req, frd_rdy;
    assign frd_re = frd_req && frd_rdy;
    generate if (FL_RDSTALL == 0) begin : g_rdy
        assign frd_rdy = 1'b1;
    end else begin : g_rdstall
`ifdef SYNTHESIS
        $error("dec_host: FL_RDSTALL is for simulation");
`endif
        logic [15:0] lf;
        always_ff @(posedge clk) lf <= !aresetn ? 16'hACE1 : {lf[14:0], lf[15] ^ lf[13] ^ lf[12] ^ lf[10]};
        assign frd_rdy = 32'(lf[3:0]) >= FL_RDSTALL;
    end endgenerate
    pic_flush #(.FBX(FBX), .FBY(FBY), .SB128(SB128), .PK10(PK10)) u_flush (
        .clk, .aresetn, .quit(ctrl[0]), .frame_start(go_frame), .row_final,
        .en(dma_cfg[8]), .sb128(hdr.sb128), .fmt16, .pk10, .plane_n(dma_cfg[5:4]),
        .base({dma_base[2], dma_base[1], dma_base[0]}), .stride({dma_stride[2], dma_stride[1], dma_stride[0]}),
        .width({dma_w[2], dma_w[1], dma_w[0]}), .height({dma_h[2], dma_h[1], dma_h[0]}),
        .busy(dma_busy), .pending(dma_pend), .done(flush_done), .err(dma_err), .beats(dma_beats), .rows(fl_rows),
        .rd_re(frd_req), .rd_rdy(frd_rdy), .rd_plane(frd_plane), .rd_x(frd_x), .rd_y(frd_y), .rd_data(frd_data8),
        .awvalid(m_rf_axi_awvalid), .awready(m_rf_axi_awready), .awaddr(m_rf_axi_awaddr), .awlen(m_rf_axi_awlen),
        .wvalid(m_rf_axi_wvalid), .wready(m_rf_axi_wready), .wdata(m_rf_axi_wdata), .wstrb(m_rf_axi_wstrb), .wlast(m_rf_axi_wlast),
        .bvalid(m_rf_axi_bvalid), .bready(m_rf_axi_bready), .berr(m_rf_axi_bresp[1])
    );
    assign m_rf_axi_awsize  = 3'b110;                        // 64 bytes
    assign m_rf_axi_awburst = 2'b01;                         // INCR
    assign m_rf_axi_awcache = 4'b0011;                       // normal, non-cacheable, bufferable
    assign m_rf_axi_awprot  = 3'b000;
    // the 64-bit master's write channel: the frame-state sideband and the CDF save alone
    assign m_axi_awaddr  = fs_addr;
    assign m_axi_awlen   = 8'(fs_len - 5'd1);
    assign m_axi_awsize  = 3'b011;                           // 8 bytes
    assign m_axi_awburst = 2'b01;                            // INCR
    assign m_axi_awcache = 4'b0011;                          // normal, non-cacheable, bufferable
    assign m_axi_awprot  = 3'b000;
    assign m_axi_awvalid = fs_awvalid;
    assign m_axi_wdata   = sv_busy ? sv_buf[g_done[3:2]][64 * g_done[1:0] +: 64] : fs_rd_data;
    assign m_axi_wstrb   = 8'hFF;
    assign m_axi_wlast   = fs_wlast;
    assign m_axi_wvalid  = fs_wvalid;
    assign m_axi_bready  = fs_bready;
    logic           fs_go, fs_pend, fs_sel;
    // the read channels belong to ref_fetch (dec_top)

    // ---------------------------------------------------------------- frame-state sideband DMA
    // A finished superblock row (fs_row_ready from frame_state_w) is written as its 8x8 lines (MV words) then its 4x4
    // lines (segment bytes), each line at the area's running cursor (rows arrive in order; a frame start rewinds the
    // cursors to the bases). Lines of a partial last row are clipped to the frame. The engine takes the write channel
    // (its own, since the picture flush moved to m_rf_axi: K60-101) and answers fs_done when the row's buffer may be refilled.
    typedef enum logic [3:0] {FS_IDLE, FS_SEL, FS_LINE, FS_LEN, FS_AW, FS_RD, FS_W, FS_B, FS_DONE,
                              SV_RB, SV_WAIT, SV_LEN, SV_AW, SV_W, SV_DRAIN, SV_DONE} fsstate_t;
    fsstate_t       fss;
    logic [SBW-1:0] fs_row;
    logic [39:0]    fs_mv_cur, fs_seg_cur;                   // the next line's address per area
    logic [15:0]    fs_lines, fs_line;                       // lines of this row in the current area, the current line
    logic [15:0]    fs_line_beats;                           // beats per line (rowb / 8)
    logic [15:0]    fs_beats;                                // beats left in this line
    logic [12:0]    fs_beat;                                 // beat index within the line (the writer's read port)
    logic [15:0]    fs_rows_total;                           // 8x8 or 4x4 lines of the frame in this area
    logic [15:0]    fs_row_lines;                            // lines per superblock row in this area
    logic [9:0]     fs_to4k;
    assign fs_to4k = 10'((13'd4096 - 13'(fs_addr[11:0])) >> 3);
    logic           sv_pend;
    // a soft reset while a row or a save is written (AV1-21): as in the flush, the burst in hand is finished and answered,
    // the rest dropped, no done given, and FS_STATUS bit 0 (and bit 5, a save) stays up until then
    logic           fs_quit, fs_quit_q;
    assign fs_quit = ctrl[0] || fs_quit_q;
    // FS_STATUS bit 0: a row on its way or still in frame_state_w, or a CDF save from its START on (sv_pend: the save asked
    // for and not begun, one clock with nothing else to show for it)
    logic           fs_busy;
    assign fs_busy = fs_owed || fs_active || fs_pend || sv_pend;
    assign fs_go = (fss == FS_IDLE) && (fs_pend || sv_pend) && (fs_cfg[0] || sv_pend);
    assign fs_rows_total = fs_sel ? 16'(hdr.mi_rows) : 16'(hdr.mi_rows >> 1);
    assign fs_row_lines  = fs_sel ? ((SB128 != 0 && hdr.sb128) ? 16'd32 : 16'd16) : ((SB128 != 0 && hdr.sb128) ? 16'd16 : 16'd8);
    assign fs_rd_sel = fs_sel;
    assign fs_rd_buf = fs_row[0];
    assign fs_rd_line = fs_line[4:0];
    assign fs_rd_beat = fs_beat[8:0];
    assign fs_awvalid = (fss == FS_AW) || (fss == SV_AW);
    assign fs_wvalid  = (fss == FS_W) || (fss == SV_W);
    assign fs_bready  = (fss == FS_B) || sv_busy;         // the save keeps up to 4 write bursts in flight
    assign fs_wlast   = (fs_cnt == fs_len - 5'd1);
    always_ff @(posedge clk) begin
        fs_done <= 1'b0;
        if (!aresetn) begin
            fss <= FS_IDLE; fs_pend <= 1'b0; fs_active <= 1'b0; fs_sel <= 1'b0; fs_row <= '0; fs_err <= 1'b0; fs_rows <= '0;
            fs_mv_cur <= '0; fs_seg_cur <= '0; fs_lines <= '0; fs_line <= '0; fs_line_beats <= '0; fs_beats <= '0; fs_beat <= '0;
            fs_addr <= '0; fs_len <= '0; fs_cnt <= '0;
            sv_pend <= 1'b0; sv_busy <= 1'b0; sv_done_s <= 1'b0; sv_err <= 1'b0; sv_rb_en <= 1'b0; sv_rb_l1 <= 1'b0; sv_row <= '0; sv_rb_row <= '0; sv_slot <= '0; sv_slot_d1 <= '0; sv_wc <= '0; g_rows <= '0; g_beats <= '0; g_done <= '0; sv_out <= '0; ld_done_s <= 1'b0; fs_quit_q <= 1'b0;
        end else begin
            sv_rb_en <= 1'b0; sv_rb_l1 <= sv_rb_en; sv_slot_d1 <= sv_slot;
            if (sv_rb_l1) sv_buf[sv_slot_d1] <= {10'd0, rb_data};   // the row read back two cycles ago lands in its slot
            if (sv_busy && m_axi_bvalid && m_axi_bresp[1] && !fs_quit) sv_err <= 1'b1;
            sv_out <= sv_out + 4'((fss == SV_W) && m_axi_wready && fs_wlast) - 4'(sv_busy && m_axi_bvalid);
            if (start[7]) begin sv_pend <= go_save; sv_done_s <= !go_save; sv_err <= !go_save; end   // refused: over at once, with its error
            if (start[6]) ld_done_s <= 1'b0; else if (ld_done) ld_done_s <= 1'b1;
            if (fs_row_ready) begin fs_pend <= 1'b1; fs_row <= fs_row_idx; end
            if (go_frame) begin fs_mv_cur <= fs_mv_base; fs_seg_cur <= fs_seg_base; fs_rows <= '0; fs_err <= 1'b0; end
            case (fss)
                FS_IDLE: if (fs_quit) ;                                // in reset: nothing starts
                         else if (fs_pend && !fs_cfg[0]) begin fs_pend <= 1'b0; fs_done <= 1'b1; end   // disabled: drop the row
                         else if (fs_go && sv_pend) begin       // the CDF save first: the host waits on it between tile rows
                             fs_active <= 1'b1; sv_busy <= 1'b1; sv_pend <= 1'b0; sv_row <= '0; fs_addr <= sv_cdf_base; fss <= SV_RB;
                             g_rows <= '0; g_done <= '0; sv_out <= '0;
                         end
                         else if (fs_go) begin fs_active <= 1'b1; fs_pend <= 1'b0; fs_sel <= 1'b0; fss <= FS_SEL; end
                FS_SEL: if (fs_quit) fss <= FS_DONE; else begin                                // the lines of this row in area fs_sel (clipped to the frame)
                    fs_line <= '0;
                    fs_lines <= (16'(fs_row) * fs_row_lines + fs_row_lines <= fs_rows_total) ? fs_row_lines
                              : (16'(fs_row) * fs_row_lines < fs_rows_total) ? fs_rows_total - 16'(fs_row) * fs_row_lines : 16'd0;
                    fs_line_beats <= (fs_sel ? fs_seg_rowb : fs_mv_rowb) >> 3;
                    fss <= FS_LINE;
                end
                FS_LINE: if (fs_quit) fss <= FS_DONE; else begin
                    if (fs_line >= fs_lines || fs_line_beats == 16'd0) begin
                        if (fs_sel) fss <= FS_DONE; else begin fs_sel <= 1'b1; fss <= FS_SEL; end
                    end else begin
                        fs_addr <= fs_sel ? fs_seg_cur : fs_mv_cur; fs_beats <= fs_line_beats; fs_beat <= '0; fss <= FS_LEN;
                        if (fs_sel) fs_seg_cur <= fs_seg_cur + 40'(fs_seg_rowb); else fs_mv_cur <= fs_mv_cur + 40'(fs_mv_rowb);
                    end
                end
                FS_LEN: if (fs_quit) fss <= FS_DONE; else begin                                // the burst length before awvalid (awlen must be stable with it):
                    fs_len <= (fs_beats < 16'd16) ? ((fs_to4k < 10'(fs_beats)) ? 5'(fs_to4k) : 5'(fs_beats))   // up to 16 beats, not across 4 KB
                                                  : ((fs_to4k < 10'd16) ? 5'(fs_to4k) : 5'd16);
                    fs_cnt <= '0;
                    fss <= FS_AW;
                end
                FS_AW: if (m_axi_awready) fss <= FS_RD;
                FS_RD: fss <= FS_W;                          // the read port answers the beat's address a cycle later
                FS_W: if (m_axi_wready) begin
                    fs_addr <= fs_addr + 40'd8; fs_beat <= fs_beat + 13'd1; fs_beats <= fs_beats - 16'd1; fs_cnt <= fs_cnt + 5'd1;
                    fss <= fs_wlast ? FS_B : FS_RD;
                end
                FS_B: if (m_axi_bvalid) begin
                    if (m_axi_bresp[1] && !fs_quit) fs_err <= 1'b1;
                    if (fs_quit) fss <= FS_DONE;
                    else if (fs_beats == 16'd0) begin fs_line <= fs_line + 16'd1; fss <= FS_LINE; end
                    else fss <= FS_LEN;
                end
                FS_DONE: begin fs_active <= 1'b0; fss <= FS_IDLE; if (!fs_quit) begin fs_done <= 1'b1; fs_rows <= fs_rows + 8'd1; end end
                // the CDF save: groups of up to 4 rows (246 bits in 4 beats each) from engine sv_eng's store through the read-back
                // port, one row read back a cycle, written as one 16-beat burst (split at 4 KB), up to 4 bursts in flight (2026-11-03:
                // one row per round trip before, 1501 round trips a frame while the host waited between tile rows)
                SV_RB: if (fs_quit) fss <= SV_DRAIN; else begin                                 // read back the group's rows, one a cycle
                    sv_rb_en <= 1'b1; sv_rb_row <= cdf_row_of(sv_row); sv_slot <= g_rows[1:0]; sv_row <= sv_row + CDF_AW'(1); g_rows <= g_rows + 3'd1;
                    if (g_rows == 3'd3 || sv_row == CDF_AW'(CDF_ROWS - 1)) begin g_beats <= {g_rows + 3'd1, 2'b00}; sv_wc <= '0; fss <= SV_WAIT; end
                end
                SV_WAIT: if (fs_quit) fss <= SV_DRAIN; else begin sv_wc <= sv_wc + 2'd1; if (sv_wc == 2'd1) fss <= SV_LEN; end   // the last row lands two cycles after its read
                SV_LEN: if (fs_quit) fss <= SV_DRAIN; else if (sv_out < 4'd4) begin           // the burst: the group's remaining beats, not across 4 KB
                    fs_len <= (fs_to4k < 10'(g_beats - g_done)) ? 5'(fs_to4k) : 5'(g_beats - g_done);
                    fs_cnt <= '0; fss <= SV_AW;
                end
                SV_AW:  if (m_axi_awready) fss <= SV_W;
                SV_W:   if (m_axi_wready) begin
                    fs_addr <= fs_addr + 40'd8; fs_cnt <= fs_cnt + 5'd1; g_done <= g_done + 5'd1;
                    if (fs_wlast) begin
                        if (fs_quit) fss <= SV_DRAIN;
                        else if (g_done + 5'd1 != g_beats) fss <= SV_LEN;
                        else begin g_rows <= '0; g_done <= '0; fss <= (sv_row == CDF_AW'(CDF_ROWS)) ? SV_DRAIN : SV_RB; end
                    end
                end
                SV_DRAIN: if (sv_out == 4'd0) fss <= SV_DONE;   // every B answered
                SV_DONE: begin fs_active <= 1'b0; sv_busy <= 1'b0; sv_done_s <= !fs_quit; fss <= FS_IDLE; end
                default: fss <= FS_IDLE;
            endcase
            if (ctrl[0]) begin fs_pend <= 1'b0; sv_pend <= 1'b0; end
            fs_quit_q <= fs_quit && (fss != FS_IDLE) && (fss != FS_DONE) && (fss != SV_DONE);
        end
    end

    // The errors of a frame, held: a cause may be up for a few clocks only, and the host looks once, at the frame's end. A
    // cause that is itself held somewhere counts when it rises: the start clears ERR in the clock after START, and nothing of
    // the frame before comes back. Bits 5 and 6 are the exception: the frame's own loads run before its start, so the start
    // leaves a load's error standing (without a clock at 0: a host that reads right after START must not miss it), and
    // each load clears its error itself.
    // Bit 10 is an access of the host's, which can come between two frames as well: it counts as an event (STATUS
    // bit 14 stays up as it did), and one that comes while no frame runs also goes to the frame that starts next.
    logic [9:0]  err_in, err_was;
    logic        err10_next;                                  // an access between two frames was wrong: the next frame's error
    logic        ovf_ev;
    assign err_in = {sv_err, fs_err, dma_err, dec_err};
    assign ovf_ev = |ovf_e && !start[0];
    always_ff @(posedge clk) begin
        err_was    <= rst ? '0 : err_in;
        err[9:0]   <= rst ? '0 : (start[1] ? err_in & 10'h060 : err[9:0] | (err_in & ~(err_was & ~10'h060)))
                                 | {start[7] && fmt_bad, 6'd0, (start[0] || start[1]) && fmt_bad, 2'd0};   // a refusal counts each time: sv_err may still be up from the one before
        err[10]    <= !rst && (badw_ev || ovf_ev || (start[1] ? err10_next : err[10]));
        err10_next <= !rst && !start[1] && (err10_next || ((badw_ev || ovf_ev) && !frame_busy));
    end

    // ---------------------------------------------------------------- AXI4-Lite slave
    logic        aw_v, w_v, ar_v;
    logic [11:0] aw_a, ar_a;
    logic [31:0] w_d;
    logic [3:0]  w_s;
    logic        do_write, do_read;
    assign s_axi_awready = !aw_v;
    assign s_axi_wready  = !w_v;
    assign s_axi_arready = !ar_v && !s_axi_rvalid;
    assign s_axi_bresp   = 2'b00;
    assign s_axi_rresp   = 2'b00;
    assign do_write = aw_v && w_v && !s_axi_bvalid;
    logic [9:0] wi, ri;                                      // word index
    logic [2:0] mfs;                                         // the projection source a 0x740 + 0x20 s write addresses
    assign mfs = wi[5:3] - 3'd2;
    assign do_read  = ar_v && !(rb_en || rb_l1);
    assign wi = aw_a[11:2];
    assign ri = ar_a[11:2];
    function automatic logic [31:0] strb(input logic [31:0] old, input logic [31:0] nw, input logic [3:0] s);
        logic [31:0] r;
        for (int b = 0; b < 4; b++) r[8*b +: 8] = s[b] ? nw[8*b +: 8] : old[8*b +: 8];
        return r;
    endfunction
    logic [31:0] ctrl_nx;                                   // CTRL as this write leaves it (Vivado: no select on a function call)
    assign ctrl_nx = strb(ctrl, w_d, w_s);
    always_ff @(posedge clk) begin
        if (!aresetn) begin
            aw_v <= 1'b0; w_v <= 1'b0; ar_v <= 1'b0; s_axi_bvalid <= 1'b0; s_axi_rvalid <= 1'b0;
            ctrl <= 32'd0; eos_e <= '0; def_addr_r <= '0; eng_mask_r <= '0; col_start_r <= '0; col_end_r <= '0; lane_order_r <= '0;
            for (int i = 0; i < 8; i++) def_w[i] <= '0;
            for (int i = 0; i < 16; i++) begin hdr_w[i] <= '0; rh_w[i] <= '0; lh_w[i] <= '0; ch_w[i] <= '0; end
            for (int i = 0; i < 64; i++) ih_w[i] <= '0;
            start <= '0; push <= 1'b0; def_we <= 1'b0; f_badw <= 1'b0; badw_ev <= 1'b0; rb_en <= 1'b0; rb_l1 <= 1'b0;
            dma_cfg <= '0;
            fs_cfg <= '0; fs_mv_base <= '0; fs_seg_base <= '0; fs_mv_rowb <= '0; fs_seg_rowb <= '0; perf_sel <= 7'd0;
            ld_cfg_r <= '0; ld_seg_base <= '0; ld_seg_rowb <= '0; ld_cdf_base <= '0; sv_cdf_base <= '0; sv_eng <= '0;
            mf_nsrc_r <= '0; mf_src_base <= '0; mf_src_rowb <= '0; mf_src_sign <= '0; mf_src_tocur <= '0; mf_src_off <= '0; mf_dst_dist <= '0;
            for (int p = 0; p < 3; p++) begin dma_base[p] <= '0; dma_stride[p] <= '0; dma_w[p] <= '0; dma_h[p] <= '0; end
            for (int sl = 0; sl < 8; sl++) begin rs_w[sl] <= '0; rs_h[sl] <= '0; rs_xs[sl] <= 16'd16384; rs_ys[sl] <= 16'd16384; for (int pl = 0; pl < 3; pl++) begin rs_base[sl][pl] <= '0; rs_stride[sl][pl] <= '0; end end
            ref_slot_r <= '0; ref_cfg_r <= '0;
        end else begin
            start <= '0; push <= 1'b0; def_we <= 1'b0; badw_ev <= 1'b0;
            rb_en <= 1'b0; rb_l1 <= rb_en;
            if (rb_l1) begin for (int i = 0; i < 7; i++) def_w[i] <= rb_data[32*i +: 32]; def_w[7] <= 32'(rb_data[245:224]); end
            if (ctrl[0]) f_badw <= 1'b0;
            if (s_axi_awvalid && s_axi_awready) begin aw_a <= s_axi_awaddr; aw_v <= 1'b1; end
            if (s_axi_wvalid && s_axi_wready) begin w_d <= s_axi_wdata; w_s <= s_axi_wstrb; w_v <= 1'b1; end
            if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 1'b0;
            if (do_write) begin
                aw_v <= 1'b0; w_v <= 1'b0; s_axi_bvalid <= 1'b1;
                case (wi)
                    10'h002: begin
                        ctrl <= strb(ctrl, w_d, w_s);
                        if (w_s[1] && w_d[8]) eos_e[(NL > 1) ? ctrl_nx[24 +: LW] : '0] <= 1'b1;
                    end
                    10'h003: start <= w_d[7:0];
                    // a push must be one whole transfer: a narrow or split write (a byte-wise memcpy on the PS,
                    // first board run) is dropped and flagged like an overflow
                    10'h007: begin if (w_s[0]) begin push <= 1'b1; push_d <= {2'd0, 24'd0, w_d[7:0]}; end else begin f_badw <= 1'b1; badw_ev <= 1'b1; end end
                    10'h008: begin if (w_s == 4'hF) begin push <= 1'b1; push_d <= {2'd3, w_d}; end else begin f_badw <= 1'b1; badw_ev <= 1'b1; end end
                    10'h00B: begin def_addr_r <= cdf_row_of(w_d[CDF_AW-1:0]); if (w_d[31]) rb_en <= 1'b1; else def_we <= 1'b1; end
                    10'h00E: eng_mask_r <= w_d[NL-1:0];
                    default: ;
                endcase
                // 0x060 + 4e (TPE > 1: 0x300 + 4e): lane e's columns. Every register written below by a field index is written by constant
                // slices, one comparison per element: a part-select at a computed offset made a shifter per bit of
                // the whole vector (mf_src_off 1,390 / mf_src_base 1,045 / col_start_r 291 LUT for 280 / 200 / 52
                // flip-flops in image u200-k4bx80-3a22c6e)
                if (TPE > 1 && wi == 10'h0D0) lane_order_r <= w_d;                                            // 0x340
                if (NL > 1)
                    for (int e = 0; e < NL; e++)
                        if (int'(wi) == COL_W + e) begin
                            col_start_r[e * MIW +: MIW] <= w_d[MIW-1:0];
                            col_end_r[e * MIW +: MIW] <= w_d[16 +: MIW];
                        end
                case (wi)
                    10'h060: dma_cfg <= strb(dma_cfg, w_d, w_s);                                              // 0x180
                    10'h070: fs_cfg <= strb(fs_cfg, w_d, w_s);                                                // 0x1C0
                    10'h078: perf_sel <= w_d[6:0];                                                            // 0x1E0
                    10'h071: fs_mv_base[31:0] <= strb(fs_mv_base[31:0], w_d, w_s);                            // 0x1C4
                    10'h072: fs_mv_base[39:32] <= w_d[7:0];                                                   // 0x1C8
                    10'h073: fs_mv_rowb <= w_d[15:0];                                                         // 0x1CC
                    10'h074: fs_seg_base[31:0] <= strb(fs_seg_base[31:0], w_d, w_s);                          // 0x1D0
                    10'h075: fs_seg_base[39:32] <= w_d[7:0];                                                  // 0x1D4
                    10'h076: fs_seg_rowb <= w_d[15:0];                                                        // 0x1D8
                    10'h1C0: ld_cfg_r <= strb(ld_cfg_r, w_d, w_s);                                            // 0x700
                    10'h1C1: ld_seg_base[31:0] <= strb(ld_seg_base[31:0], w_d, w_s);                          // 0x704
                    10'h1C2: ld_seg_base[39:32] <= w_d[7:0];                                                  // 0x708
                    10'h1C3: ld_seg_rowb <= w_d[15:0];                                                        // 0x70C
                    10'h1C4: ld_cdf_base[31:0] <= strb(ld_cdf_base[31:0], w_d, w_s);                          // 0x710
                    10'h1C5: ld_cdf_base[39:32] <= w_d[7:0];                                                  // 0x714
                    10'h1C6: sv_cdf_base[31:0] <= strb(sv_cdf_base[31:0], w_d, w_s);                          // 0x718
                    10'h1C7: sv_cdf_base[39:32] <= w_d[7:0];                                                  // 0x71C
                    10'h1C8: sv_eng <= LW'(w_d);                                                              // 0x720
                    10'h1C9: mf_nsrc_r <= strb(mf_nsrc_r, w_d, w_s);                                          // 0x724
                    10'h1CA: mf_dst_dist[31:0] <= strb(mf_dst_dist[31:0], w_d, w_s);                          // 0x728
                    10'h1CB: mf_dst_dist[55:32] <= w_d[23:0];                                                 // 0x72C
                    10'h180: ref_slot_r <= 21'(strb({11'd0, ref_slot_r}, w_d, w_s));             // 0x600 (no select on a function call: Vivado Synth 8-12513)
                    10'h181: ref_cfg_r <= strb(ref_cfg_r, w_d, w_s);                          // 0x604
                    default: begin
                        if (wi[9:3] == 7'h02)        def_w[wi[2:0]] <= strb(def_w[wi[2:0]], w_d, w_s);       // 0x040
                        else if (wi[9:4] == 6'h02)   hdr_w[wi[3:0]] <= strb(hdr_w[wi[3:0]], w_d, w_s);       // 0x080
                        else if (wi[9:4] == 6'h03)   rh_w[wi[3:0]]  <= strb(rh_w[wi[3:0]], w_d, w_s);        // 0x0C0
                        else if (wi[9:4] == 6'h04)   lh_w[wi[3:0]]  <= strb(lh_w[wi[3:0]], w_d, w_s);        // 0x100
                        else if (wi[9:4] == 6'h05)   ch_w[wi[3:0]]  <= strb(ch_w[wi[3:0]], w_d, w_s);        // 0x140
                        else if (wi[9:6] == 4'h2) ih_w[wi[5:0]] <= strb(ih_w[wi[5:0]], w_d, w_s);   // 0x200: inter header window
                        else if (wi[9:7] == 3'b010) begin                                         // 0x400..0x5FC: the reference slot table
                            if (wi[3:2] != 2'd3) begin
                                case (wi[1:0])
                                    2'd0: rs_base[wi[6:4]][wi[3:2]][31:0]  <= strb(rs_base[wi[6:4]][wi[3:2]][31:0], w_d, w_s);
                                    2'd1: rs_base[wi[6:4]][wi[3:2]][39:32] <= w_d[7:0];
                                    2'd2: rs_stride[wi[6:4]][wi[3:2]]      <= strb(rs_stride[wi[6:4]][wi[3:2]], w_d, w_s);
                                    default: ;
                                endcase
                            end else if (wi[1:0] == 2'd0) begin rs_w[wi[6:4]] <= w_d[15:0]; rs_h[wi[6:4]] <= w_d[31:16]; end
                            else if (wi[1:0] == 2'd1) begin rs_xs[wi[6:4]] <= w_d[15:0]; rs_ys[wi[6:4]] <= w_d[31:16]; end
                        end
                        else if (wi[9:3] >= 7'h3A && wi[9:3] <= 7'h3E) begin                                   // 0x740..0x7DC: the projection sources
                            for (int s = 0; s < 5; s++)
                                if (mfs == 3'(s))
                                    case (wi[2:0])
                                        3'd0: mf_src_base[40 * s +: 32]       <= strb(mf_src_base[40 * s +: 32], w_d, w_s);
                                        3'd1: mf_src_base[40 * s + 32 +: 8]   <= w_d[7:0];
                                        3'd2: mf_src_rowb[16 * s +: 16]       <= w_d[15:0];
                                        3'd3: begin mf_src_sign[s] <= w_d[8]; mf_src_tocur[8 * s +: 8] <= w_d[7:0]; end
                                        3'd4: mf_src_off[56 * s +: 32]        <= strb(mf_src_off[56 * s +: 32], w_d, w_s);
                                        3'd5: mf_src_off[56 * s + 32 +: 24]   <= w_d[23:0];
                                        default: ;
                                    endcase
                        end
                        else if (wi[9:4] == 6'h06 && wi[3:2] != 2'd0) begin                                     // 0x190..0x1BC: planes 0..2
                            case (wi[1:0])
                                2'd0: dma_base[wi[3:2] - 2'd1][31:0]  <= strb(dma_base[wi[3:2] - 2'd1][31:0], w_d, w_s);
                                2'd1: dma_base[wi[3:2] - 2'd1][39:32] <= w_d[7:0];
                                2'd2: dma_stride[wi[3:2] - 2'd1]      <= strb(dma_stride[wi[3:2] - 2'd1], w_d, w_s);
                                default: begin dma_w[wi[3:2] - 2'd1] <= w_d[15:0]; dma_h[wi[3:2] - 2'd1] <= w_d[31:16]; end
                            endcase
                        end
                    end
                endcase
            end
            // a tile start ends the previous tile's end-of-stream
            if (start[0]) begin ctrl[8] <= 1'b0; eos_e <= '0; end
            if (s_axi_arvalid && s_axi_arready) begin ar_a <= s_axi_araddr; ar_v <= 1'b1; end
            if (s_axi_rvalid && s_axi_rready) s_axi_rvalid <= 1'b0;
            if (do_read) begin
                ar_v <= 1'b0; s_axi_rvalid <= 1'b1;
                if (NL > 1 && int'(ri) >= COL_W && int'(ri) < COL_W + NL) begin              // 0x060 / 0x300 + 4e: lane e's columns
                    for (int e = 0; e < NL; e++)                                                   // constant slices (see the writes)
                        if (int'(ri) == COL_W + e)
                            s_axi_rdata <= {3'd0, col_end_r[e * MIW +: MIW], 3'd0, col_start_r[e * MIW +: MIW]};
                end
                else if (int'(ri) >= FIFO_W && int'(ri) < FIFO_W + NL) begin                   // 0x070 / 0x320 + 4e: lane e's FIFO
                    for (int e = 0; e < NL; e++)                                                   // constant indices: Vivado's netlist
                        if (int'(ri) == FIFO_W + e)                                                    // fed engine 0's count to every
                            s_axi_rdata <= {16'(f_free_e[e]), 14'd0, in_ready[e], f_empty_e[e]};     // engine's read through a computed
                end                                                                                // index (gate te2a..te2c 2026-10-29)
                else if (TPE > 1 && ri == 10'h0D0) s_axi_rdata <= lane_order_r;
                else
                case (ri)
                    10'h000: s_axi_rdata <= 32'hA71D_0001;
                    10'h00E: s_axi_rdata <= 32'(eng_mask_r);
                    10'h001: s_axi_rdata <= {4'(TPE - 1), 4'(TE), 8'(FBX), 8'(FBY), 4'(ITX_LANES), 1'(PK10 != 0), 1'b1, 1'(SB128), 1'(FRAME_URAM)};   // bit 2: EOS per engine; bit 3: packed 10-bit references
                    10'h002: s_axi_rdata <= ctrl;
                    10'h004: s_axi_rdata <= {16'(f_free), f_empty_sel, f_ovf || f_badw, in_ready_sel, 8'd0,
                                             frame_done_lvl || refused, frame_busy, |err[6:0], tile_done_lvl || refused, tile_busy};
                    10'h005: s_axi_rdata <= perf_syn_stall;
                    10'h006: s_axi_rdata <= perf_rec_idle;
                    10'h060: s_axi_rdata <= dma_cfg;
                    10'h062: s_axi_rdata <= {8'd0, fl_rows, 12'd0, dma_pend, dma_err, 1'b0, dma_busy};
                    10'h063: s_axi_rdata <= dma_beats;
                    10'h078: s_axi_rdata <= {25'd0, perf_sel};
                    10'h079: s_axi_rdata <= perf_val;
                    10'h07A: s_axi_rdata <= 32'(err);
                    10'h070: s_axi_rdata <= fs_cfg;
                    10'h071: s_axi_rdata <= fs_mv_base[31:0];
                    10'h072: s_axi_rdata <= {24'd0, fs_mv_base[39:32]};
                    10'h073: s_axi_rdata <= {16'd0, fs_mv_rowb};
                    10'h074: s_axi_rdata <= fs_seg_base[31:0];
                    10'h075: s_axi_rdata <= {24'd0, fs_seg_base[39:32]};
                    10'h076: s_axi_rdata <= {16'd0, fs_seg_rowb};
                    10'h077: s_axi_rdata <= {8'd0, fs_rows, 7'd0, mem_err, sv_err, sv_done_s, sv_busy, ld_err, ld_done_s, ld_busy, fs_err, fs_busy};
                    10'h1C0: s_axi_rdata <= ld_cfg_r;
                    10'h1C1: s_axi_rdata <= ld_seg_base[31:0];
                    10'h1C2: s_axi_rdata <= {24'd0, ld_seg_base[39:32]};
                    10'h1C3: s_axi_rdata <= {16'd0, ld_seg_rowb};
                    10'h1C4: s_axi_rdata <= ld_cdf_base[31:0];
                    10'h1C5: s_axi_rdata <= {24'd0, ld_cdf_base[39:32]};
                    10'h1C6: s_axi_rdata <= sv_cdf_base[31:0];
                    10'h1C7: s_axi_rdata <= {24'd0, sv_cdf_base[39:32]};
                    10'h1C8: s_axi_rdata <= 32'(sv_eng);
                    10'h1C9: s_axi_rdata <= mf_nsrc_r;
                    10'h1CA: s_axi_rdata <= mf_dst_dist[31:0];
                    10'h1CB: s_axi_rdata <= {8'd0, mf_dst_dist[55:32]};
                    10'h180: s_axi_rdata <= {11'd0, ref_slot_r};
                    10'h181: s_axi_rdata <= ref_cfg_r;
                    default: begin
                        if (ri[9:3] == 7'h02)      s_axi_rdata <= def_w[ri[2:0]];
                        else if (ri[9:4] == 6'h02) s_axi_rdata <= hdr_w[ri[3:0]];
                        else if (ri[9:4] == 6'h03) s_axi_rdata <= rh_w[ri[3:0]];
                        else if (ri[9:4] == 6'h04) s_axi_rdata <= lh_w[ri[3:0]];
                        else if (ri[9:4] == 6'h05) s_axi_rdata <= ch_w[ri[3:0]];
                        else if (ri[9:6] == 4'h2)  s_axi_rdata <= ih_w[ri[5:0]];
                        else if (ri[9:4] == 6'h06 && ri[3:2] != 2'd0)
                            case (ri[1:0])
                                2'd0: s_axi_rdata <= dma_base[ri[3:2] - 2'd1][31:0];
                                2'd1: s_axi_rdata <= {24'd0, dma_base[ri[3:2] - 2'd1][39:32]};
                                2'd2: s_axi_rdata <= dma_stride[ri[3:2] - 2'd1];
                                default: s_axi_rdata <= {dma_h[ri[3:2] - 2'd1], dma_w[ri[3:2] - 2'd1]};
                            endcase
                        else                       s_axi_rdata <= 32'd0;
                    end
                endcase
            end
        end
    end
`ifndef SYNTHESIS
    int fl_rd_stalls;                                        // clocks a read of the row flush was refused, this frame (TS_FLUSH_SLOW)
    always_ff @(posedge clk) fl_rd_stalls <= (!aresetn || go_frame) ? 0 : fl_rd_stalls + 32'(frd_req && !frd_rdy);
    // The lanes, their columns and their order stand still from the tile start to the tile row's end (tile_engines takes them
    // through one register and reads them all the time), and a start comes two clocks after the last of them (K60-226)
    logic lanes_wr, lanes_wr_q;                               // a write to TILE_ENG, a lane's columns or LANE_ORDER, now and a clock ago
    logic row_run;                                            // from the start to tile_done (tile_busy ends with the engines, before their queues are empty)
    assign lanes_wr = do_write && (wi == 10'h00E || (NL > 1 && int'(wi) >= COL_W && int'(wi) < COL_W + NL) || (TPE > 1 && wi == 10'h0D0));
    always_ff @(posedge clk) begin
        lanes_wr_q <= lanes_wr;
        row_run <= !rst && (go_tile || (row_run && !tile_done_lvl));
        if (!rst && lanes_wr && (row_run || start[0])) $fatal(1, "dec_host: write to 0x%03h (%08h) while a tile row runs", {wi, 2'b00}, w_d);
        if (!rst && start[0] && lanes_wr_q) $fatal(1, "dec_host: tile start one clock after a write to the lanes' registers");
    end
    initial if (NL > 8) $fatal(1, "dec_host: %0d lanes, the register map has room for 8", NL);
    // The AXI masters' rules (AV1-22): what is offered stays, unchanged, until it is taken, and no burst crosses 4 KB.
    // Channels: 0-2 m_axi aw, w, ar; 3-5 m_rf_axi aw, w, ar; 6 m_rf2_axi ar. A soft reset (CTRL bit 0) is
    // no exception: the writers and axi_rd_guard keep an offer through it (AV1-21).
    logic [6:0]        ax_v, ax_r, ax_vq;                     // valid, ready; offered and not taken a clock ago
    logic [6:0][576:0] ax_p, ax_pq;                           // what the channel offers
    logic [4:0]        ax_4k;                                 // an address channel's burst crosses 4 KB: aw, ar of m_axi, aw, ar of m_rf_axi, ar of m_rf2_axi
    function automatic logic over4k(input logic [11:0] a, input logic [7:0] len, input logic [2:0] size);
        return 32'(a) + ((32'(len) + 32'd1) << size) > 32'd4096;
    endfunction
    assign ax_v = {m_rf2_axi_arvalid, m_rf_axi_arvalid, m_rf_axi_wvalid, m_rf_axi_awvalid, m_axi_arvalid, m_axi_wvalid, m_axi_awvalid};
    assign ax_r = {m_rf2_axi_arready, m_rf_axi_arready, m_rf_axi_wready, m_rf_axi_awready, m_axi_arready, m_axi_wready, m_axi_awready};
    assign ax_p = {577'({m_rf2_axi_arlen, m_rf2_axi_araddr}), 577'({m_rf_axi_arlen, m_rf_axi_araddr}), {m_rf_axi_wlast, m_rf_axi_wstrb, m_rf_axi_wdata},
                   577'({m_rf_axi_awlen, m_rf_axi_awaddr}), 577'({m_axi_arlen, m_axi_araddr}), 577'({m_axi_wlast, m_axi_wdata}), 577'({m_axi_awlen, m_axi_awaddr})};
    assign ax_4k = {m_rf2_axi_arvalid && over4k(m_rf2_axi_araddr[11:0], m_rf2_axi_arlen, m_rf2_axi_arsize), m_rf_axi_arvalid && over4k(m_rf_axi_araddr[11:0], m_rf_axi_arlen, m_rf_axi_arsize),
                    m_rf_axi_awvalid && over4k(m_rf_axi_awaddr[11:0], m_rf_axi_awlen, m_rf_axi_awsize), m_axi_arvalid && over4k(m_axi_araddr[11:0], m_axi_arlen, m_axi_arsize),
                    m_axi_awvalid && over4k(m_axi_awaddr[11:0], m_axi_awlen, m_axi_awsize)};
    always_ff @(posedge clk) begin
        ax_vq <= aresetn ? ax_v & ~ax_r : '0; ax_pq <= ax_p;
        if (aresetn) begin
            for (int c = 0; c < 7; c++)
                if (ax_vq[c] && (!ax_v[c] || ax_p[c] != ax_pq[c]))
                    $fatal(1, "dec_host: AXI channel %0d (0-2 m_axi aw w ar, 3-5 m_rf_axi aw w ar, 6 m_rf2_axi ar) %s before it was taken", c, ax_v[c] ? "changed" : "withdrawn");
            if (!rst && ax_4k != '0) $fatal(1, "dec_host: a burst crosses 4 KB (aw, ar of m_axi, aw, ar of m_rf_axi, ar of m_rf2_axi: %b)", ax_4k);
        end
    end
    // FS_STATUS bit 0 stays up from a CDF save's START until bit 6 says it is done (AV1-22)
    logic sv_asked;
    always_ff @(posedge clk)
        if (!aresetn) sv_asked <= 1'b0;
        else begin
            if (go_save) sv_asked <= 1'b1;
            if (sv_asked && !sv_done_s && !fs_busy) $fatal(1, "dec_host: FS_STATUS shows an idle sideband with a CDF save under way");
        end
`endif
`ifndef SYNTHESIS
    // Why a block copy waits for a row to reach DRAM (recon_top's ibc_wait), one reason a clock: simulation only, K60-255.
    // The awaited superblock row r is final when the chain has done band r + 1, whose output ends some 24 lines before its end.
    // 0 the chain has not done band r yet; 1 it is at band r + 1, which has the lines the copy reads; 2 it is at band r + 1, but
    // the lines are in fb2 already; 3 r is final, the flush has not come to it; 4 the flush reads r, not the copy's last
    // line yet; 5 it is past that line (read; the beats and answers follow); 6 all counted, the wait ends. iw_idle: the clocks of 0 .. 2 without the chain at work
    // Where the flush is: the row, plane and line pic_flush's reader is on (it may have two rows in hand), -1 before the first
    int iw_fr, iw_fp, iw_fy;
    always_ff @(posedge clk)
        if (!aresetn || go_frame) begin iw_fr <= -1; iw_fp <= 0; iw_fy <= 0; end
        else if (u_flush.r_take) begin
            iw_fp <= int'(frd_plane); iw_fy <= int'(frd_y);
            iw_fr <= int'(frd_y) / ((u_dec.hdr.sb128 ? 128 : 64) >> int'(frd_plane != 2'd0));
        end
    int iw [7]; int iw_idle, iw_line, iw_r, iw_n; logic iw_q;
    assign iw_r = int'(u_dec.u_rc.ibc_row);
    assign iw_line = int'(u_dec.u_rc.rf_y0[15:0]) + int'(u_dec.u_rc.rf_r_hi) - 4;           // in the plane's own lines
    always_ff @(posedge clk) begin
        iw_q <= u_dec.u_rc.rf_req_valid && u_dec.u_rc.ibc_wait;
        if (!aresetn) begin iw <= '{default: 0}; iw_idle <= 0; iw_n <= 0; end
        else if (u_dec.u_rc.rf_req_valid && u_dec.u_rc.ibc_wait) begin
            if (!iw_q) iw_n <= iw_n + 1;
            if (int'(u_dec.fc_next) < iw_r + 2) begin
                if (int'(u_dec.fc_next) <= iw_r) iw[0] <= iw[0] + 1;
                else if ((iw_line << u_dec.u_rc.mc_sy) + 24 >= (iw_r + 1) * (u_dec.hdr.sb128 ? 128 : 64)) iw[1] <= iw[1] + 1;
                else iw[2] <= iw[2] + 1;
                if (!u_dec.fc_busy) iw_idle <= iw_idle + 1;
            end else if (int'(fl_rows) > iw_r) iw[6] <= iw[6] + 1;
            else if (iw_fr < iw_r) iw[3] <= iw[3] + 1;
            else if (iw_fr == iw_r && (iw_fp < int'(u_dec.u_rc.mc_pl) || (iw_fp == int'(u_dec.u_rc.mc_pl) && iw_fy <= iw_line))) iw[4] <= iw[4] + 1;
            else iw[5] <= iw[5] + 1;
        end
        if (u_dec.frame_done && u_dec.hdr.allow_intrabc)
            $display("[ibcwait] since the reset: %0d requests waited; chain before the row's own band %0d, at the next band: that band has the lines %0d, they are in fb2 already %0d (of these three, chain not at work %0d); final, flush not there yet %0d, flush before the line %0d, line read, flush goes on %0d, end %0d",
                     iw_n, iw[0], iw[1], iw[2], iw_idle, iw[3], iw[4], iw[5], iw[6]);
    end
`endif
endmodule
