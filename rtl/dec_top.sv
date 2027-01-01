// Decoder top: tile_syntax (entropy decoding + syntax) -> recon_top (prediction, transforms, reconstruction) -> fb0,
// and behind it, superblock row by superblock row under the frame sequencer, the streaming filter chain (fc_top:
// deblocking, CDEF, super-resolution, loop restoration; docs/filter-chain.md), which writes the final picture into
// fb2. Software supplies the parsed headers (hdr_t / rec_hdr_t / lf_hdr_t / cdef_hdr_t), the CDF defaults and the tile
// bytes, pulses frame_start before the first tile and waits for frame_done; h_buf selects the picture the host reads.
module dec_top
  import px_pkg::*;
  import cdf_map_pkg::*;
  import syn_pkg::*;
  import reg_bus_pkg::*;
#(
    parameter int FBX = 10,                  // 1024 x 512 frame buffer: covers the test corpus (<= 640x360 + overhang)
    parameter int FBY = 9,
    parameter int ITX_LANES = 4,             // transform engines: 4 (throughput) or 2 (K26 area, +2.6% cycles)
    parameter int ITX_UNROLL = 0,            // 1: the inverse transform's unrolled engine (recon_top ITX_UNROLL, K60-165)
    parameter int IP_LANES = 4,              // the intra predictor's pixel lanes, 4 or 8 (recon_top IP_LANES, K60-172)
    parameter int FRAME_URAM = 0,             // 1: the final picture in on-chip single-port memories (rtl/pic_ring.sv)
                                             // 0: plain whole-picture frame memories (rtl/frame_mem.sv). That form is the TEST HARNESS, kept on
                                             // purpose (2026-11-22): the big correctness suites (corpus_full_rtl, argon_features, dec_inter*)
                                             // run on it because it simulates fast. No card image builds it: the card is FRAME_URAM = 1 with
                                             // the windows, which the dec_host suites, the gate's netlist replay and the card runs cover.
    parameter int FRAME_WIN = 0,             // not 0, with FRAME_URAM: a window build, whose picture lives in DRAM and leaves row by row
                                             //    (docs/picture-memory.md). Since K60-256 there is no ring of reconstruction's behind the number:
                                             //    the chain's row store serves it (docs/no-fb0.md), and every value but 0 builds the same decoder
    parameter int FRAME_WIN2 = 0,            // not 0, with FRAME_URAM: fb2 (the final picture) is a ring of FB2_SLOTS slots of 128 columns of a band
                                             //    (rtl/pic_ring.sv), flushed to DRAM in strips; 0: the whole picture, a simulation build
    parameter int FB2_SLOTS = 11,
    parameter int FL_STRIP = 512,            // luma columns of a strip (rtl/pic_flush.sv)
    parameter int SB128 = 0,                 // 1: the window build takes 128x128 superblocks too (128-line window rows, deeper mode-info rings)
    parameter int TE = 1,                     // tile engines: the tile columns of a tile row decoded at once (rtl/tile_engines.sv)
    parameter int TPE = 1,                   // tile columns an engine takes in turn, 1 or 2 (tile_engines TPE, K60-179): TE x TPE lanes
    parameter int REF_RING = 16,             // ref_fetch line buffers (recon_top REF_RING; the U200 build's U200_REF_RING)
    parameter int HW8 = 0,                   // 0: reference patches four words a cycle; 2: eight (recon_top HW8)
    parameter int PK10 = 0,                  // 1: the reference fetches read packed 10-bit pictures too (recon_top PK10, docs/packed-ref.md, K60-164)
    parameter int RCH2 = 0,                  // 1: the chroma lane's reference fetch on its own read channel m_rf2_axi_* (recon_top RCH2, K60-162)
    parameter int CQ_DEPTH = 16384,          // per tile engine: entries of the coefficient store (coef_rd, K60-201)
    parameter int EVQ_DEPTH = 4096,          // per tile engine: events of the deep store (ev_store, K60-202)
    parameter int BRQ_DEPTH = 1024,          // per tile engine: block records of the deep store (main words)
    parameter int XRQ_DEPTH = 1024,          // ... and their extension words (K60-291)
    parameter int SB_HOLD = 16,              // window builds: superblocks of 128 (four times as many of 64) reconstruction may have started and the
                                             // filter chain not read: the places of the mode-info stores (docs/column-chain.md section 9, K60-266); 2 or more
    parameter int REG_COPIES = 0,            // 1: every part takes the frame registers from a copy of its own on reg_bus (the chip; K60-277), 0: from the ports
    parameter int RST_E = 0,                 // 1: the engines take their reset from rst_e (dec_host), 0: from rst (the testbenches of dec_top)
    parameter int NBQ = 4                    // block records the reconstruction stage holds, 2 or more (recon_top / rec_fifo NBQ,
                                             //    docs/prediction-lookahead.md, K60-208)
) (
    input  logic              clk,
    input  logic              rst,
    input  logic [TE-1:0]     rst_e,           // the tile engines' own copies of rst, equal to it in every clock (dec_host: registers near each); RST_E = 1
    input  reg_bus_t          reg_bus = '0,      // the host's register writes (rtl/reg_bus_src.sv; REG_COPIES = 1)
    input  hdr_t              hdr,
    input  ihdr_t             ihdr,
    input  rec_hdr_t          rh,
    input  lf_hdr_t           lh,
    input  cdef_hdr_t         ch,
    // tile bytes, one feed per lane (tile t of engine e is lane TPE * e + t: rtl/tile_engines.sv)
    input  logic [TE*TPE*8-1:0] in_data,
    input  logic [TE*TPE-1:0] in_valid,
    output logic [TE*TPE-1:0] in_ready,
    input  logic [TE*TPE-1:0] in_eos,
    // cdf defaults
    input  logic              def_we,
    input  logic [CDF_AW-1:0] def_addr,
    input  logic [1:0]        def_grp,
    input  logic [63:0]       def_data,
    input  logic              rb_en,           // cdf read-back (tile_syntax)
    input  logic [CDF_AW-1:0] rb_addr,
    input  logic [1:0]        rb_grp,
    input  logic [$clog2(TE * TPE > 1 ? TE * TPE : 2)-1:0] rb_sel,   // the lane read back
    output logic [63:0]       rb_data,
`ifndef SYNTHESIS
    // the motion field written by a testbench (dec_top's inter benches, builds without the projection engine; tb/test_tile_syntax.py
    // load_frame_state). Simulation only: the decoder's field comes from mf_project
    input  logic              mf_we = 1'b0,
    input  logic [MIW-2:0]    mf_wy8 = '0, mf_wx8 = '0,
    input  mf_ent_t           mf_went = '0,
`endif
    // inter frames: the previous segmentation map band (host-written in builds without the loader)
    input  logic              sp_we,
    input  logic [MIW-1:0]    sp_wrow,
    input  logic [MIW-5:0]    sp_wwc,
    input  logic [47:0]       sp_wdata,
    // control
    // ---- inter prediction (stage 2a): the reference slot table (dec_host registers) and ref_fetch's AXI read master
    input  logic [20:0]       ref_slot,            // slot of LAST_FRAME + i at [3i +: 3]
    input  logic [1727:0]     ref_planes,          // slot s, plane p: {stride[31:0], base[39:0]} at [72 (3s + p) +: 72]
    input  logic [255:0]      ref_dims,            // slot s: {frame height[15:0], upscaled width[15:0]} at [32s +: 32]
    input  logic [255:0]      ref_scales,          // slot s: {yScale[15:0], xScale[15:0]} (7.11.3.3, 16384 = unscaled) at [32s +: 32]
    input  logic              ref_fmt16,
    input  logic              ref_pk10,            // with ref_fmt16: the references are stored packed (PK10 builds; else ignored)
    input  logic [215:0]      cur_planes,          // the current picture's flush layout (dec_host DMA plane registers): intra block copy
    input  logic              cur_fmt16,
    input  logic              cur_pk10,            // with cur_fmt16: the current picture's flush is packed (PK10 builds; else ignored)
    output logic [39:0]       m_axi_araddr,
    output logic [7:0]        m_axi_arlen,
    output logic [2:0]        m_axi_arsize,
    output logic [1:0]        m_axi_arburst,
    output logic [3:0]        m_axi_arcache,
    output logic              m_axi_arvalid,
    input  logic              m_axi_arready,
    input  logic [63:0]       m_axi_rdata,
    input  logic [1:0]        m_axi_rresp,
    input  logic              m_axi_rlast,
    input  logic              m_axi_rvalid,
    output logic              m_axi_rready,
    // reference fetch's own read channel: 64 bytes a beat (2026-11-22; it shared the 64-bit channel before)
    output logic [39:0]       m_rf_axi_araddr,
    output logic [7:0]        m_rf_axi_arlen,
    output logic [2:0]        m_rf_axi_arsize,
    output logic [1:0]        m_rf_axi_arburst,
    output logic [3:0]        m_rf_axi_arcache,
    output logic              m_rf_axi_arvalid,
    input  logic              m_rf_axi_arready,
    input  logic [511:0]     m_rf_axi_rdata,
    input  logic [1:0]        m_rf_axi_rresp,
    input  logic              m_rf_axi_rlast,
    input  logic              m_rf_axi_rvalid,
    output logic              m_rf_axi_rready,
    // the chroma lane's reference fetch on a read channel of its own (RCH2 = 1; idle with 0), 64 bytes a beat (K60-162)
    output logic [39:0]       m_rf2_axi_araddr,
    output logic [7:0]        m_rf2_axi_arlen,
    output logic [2:0]        m_rf2_axi_arsize,
    output logic [1:0]        m_rf2_axi_arburst,
    output logic [3:0]        m_rf2_axi_arcache,
    output logic              m_rf2_axi_arvalid,
    input  logic              m_rf2_axi_arready,
    input  logic [511:0]     m_rf2_axi_rdata,
    input  logic [1:0]        m_rf2_axi_rresp,
    input  logic              m_rf2_axi_rlast,
    input  logic              m_rf2_axi_rvalid,
    output logic              m_rf2_axi_rready,
    input  logic              tile_start,
    input  logic [TE*TPE-1:0] eng_mask,            // lanes of this tile row (0: lane 0, the header's columns)
    input  logic [TE*TPE*MIW-1:0] col_start,       // MiColStart / MiColEnd per lane
    input  logic [TE*TPE*MIW-1:0] col_end,
    input  logic [TE*TPE*$clog2(TE * TPE > 1 ? TE * TPE : 2)-1:0] lane_order = '0,   // the lanes from left to right (tile_engines); 0: as
                                                   //    numbered, right for one tile an engine (dec_host LANE_ORDER, 0x340)
    output logic              tile_busy,
    output logic              tile_row,            // a tile row in progress: tile_start until tile_done (reconstruction has taken the last event)
    output logic              tile_done,           // syntax finished and every block reconstructed (1-cycle pulse)
    output logic              tile_done_lvl,       // same, held until the next tile_start (for slow pollers)
    // what is wrong with the frame, by cause (AV1-21; dec_host holds the bits for ERR): [0] a Golomb length past the limit of
    // the specification, [1] an intra block copy vector it forbids, [2] a tile outside the window build's limits or outside a frame, [3] an inter feature
    // reconstruction does not have, [4] a reference read failed on the AXI bus, [5] a frame-state load did, [6] a motion
    // projection's read did. [0] and [1] may last a clock or a few, the others hold
    output logic [6:0]        err,
    output logic              err_pad,             // pulse: a tile whose bytes ran out: the picture is not the stream's
    output logic              mem_err,             // a reference read failed on the AXI bus (recon_top): the frame is not trustworthy
    output logic [31:0]       perf_syn_stall,      // tile cycles the syntax decoder held a transform block waiting for reconstruction
    output logic [31:0]       perf_rec_idle,       // tile cycles reconstruction had nothing to do (syntax-bound)
    input  logic [6:0]        perf_sel,            // reconstruction's state counters, one at a time (recon_top)
    output logic [31:0]       perf_val,
    // frame sequencer: the filter chain trails the tile decoder by superblock rows; software pulses frame_start
    // after the headers, feeds the tiles as usual and waits for frame_done
    input  logic              frame_start,
    input  logic [5:0]        n_tile_cols,         // tile columns: a superblock row is decoded once every column passed it
    output logic              frame_busy,
    output logic              frame_done,          // 1-cycle pulse
    output logic              frame_done_lvl,      // held until the next frame_start
    // window frame memory (FRAME_WIN > 0): superblock rows released for the flush to DDR, and the flushes done
    output logic              row_final,           // 1-cycle pulse: superblock row row_final_idx is final; with the ring: one more strip is
    output logic [SBW-1:0]    row_final_idx,       // (without the ring)
    input  logic              flush_done,          // 1-cycle pulse: one more superblock row of the picture is in DRAM
    input  logic              fl_strip_done = 1'b0, // 1-cycle pulse: one more strip is (block-copy frames; flush_done comes with a row's last)
    // the flush's read of the final picture (2026-11-24, K60-37): fb2's two read ports, which no decoder stage uses.
    // fl_re asks for the groups at fl_x and fl_x + 4 of line fl_y; both are on fl_rdata8 two cycles later (always served).
    input  logic              fl_re,
    input  logic [1:0]        fl_plane,
    input  logic [FBX-1:0]    fl_x,
    input  logic [FBY-1:0]    fl_y,                // with the ring: the slot, the line in it and x say it, fl_y is for checks
    input  logic [3:0]        fl_slot,
    input  logic [6:0]        fl_line,
    input  logic [2:0]        fl_free,             // so many slots have been read for the last time
    output logic [8*PW-1:0]   fl_rdata8,           // {the group at fl_x + 4, the group at fl_x}, lane 0 lowest
    // frame-state sideband (rtl/frame_state_w.sv): finished rows for dec_host's sideband DMA + its read port
    // frame-state loader (rtl/fs_load.sv, stage B): the segment map and the CDF rows from the reference slot's areas
    input  logic              ld_start,
    input  logic [3:0]        ld_cfg,             // bit 3: the motion-field projection (rtl/mf_project.sv) after the loads
    input  logic [2:0]        mf_nsrc,
    input  logic [199:0]      mf_src_base,
    input  logic [79:0]       mf_src_rowb,
    input  logic [4:0]        mf_src_sign,
    input  logic [39:0]       mf_src_tocur,
    input  logic [279:0]      mf_src_off,
    input  logic [55:0]       mf_dst_dist,
    input  logic [39:0]       ld_seg_base,
    input  logic [15:0]       ld_seg_rowb,
    input  logic [39:0]       ld_cdf_base,
    output logic              ld_busy,
    output logic              ld_done,
    output logic              ld_err,
    output logic              pj_busy,             // the motion projection is under way: it goes on behind ld_done, up to the frame's last band
    output logic              fs_row_ready,
    output logic [SBW-1:0]    fs_row_idx,
    input  logic              fs_done,
    output logic              fs_owed,             // rows of the frame not written yet
    input  logic              fs_rd_sel,
    input  logic [4:0]        fs_rd_line,
    input  logic [8:0]        fs_rd_beat,
    input  logic              fs_rd_buf,
    output logic [63:0]       fs_rd_data,
    // frame buffer host read port (registered): h_buf 0 = fb0 (the reconstruction), 1 = fb2 (the final picture)
    input  logic              h_buf,
    input  logic [1:0]        h_plane,
    input  logic [FBX-1:0]    h_x,
    input  logic [FBY-1:0]    h_y,
    output logic [PW-1:0]     h_rdata,
    output logic [4*PW-1:0]   h_rdata4,            // the four samples of h_x's aligned group, lane 0 lowest
    output logic              h_ok                 // the host read sampled at the last edge was served (the UltraRAM shares a slot)
);
    // Who reads which frame registers from where. REG_COPIES = 0: all from the ports. 1 (the chip): each part from its own copy, which listens to the
    // host's register writes on reg_bus (rtl/reg_tap.sv, docs/chip-registers.md, K60-277); two neighbouring engines share one, in the channel between
    // them. The ports then feed only what stands with dec_host's own registers: the loader, the projection, the frame-state writer;
    // dec_host ties what those do not read, and compares the copies with its registers in simulation.
    hdr_t hdr_y, hdr_q, hdr_r; hdr_t [TE-1:0] hdr_c; ihdr_t ihdr_r; ihdr_t [TE-1:0] ihdr_c; rec_hdr_t rh_r; lf_hdr_t [2:0] lh_c; cdef_hdr_t [2:0] ch_c;
    logic [TE-1:0][55:0] dst_c; logic [20:0] ref_slot_r; logic [1727:0] ref_planes_r; logic [255:0] ref_dims_r, ref_scales_r; logic [1:0] ref_cfg_r, cur_cfg_r; logic [215:0] cur_planes_r;
    localparam int NLQ = TE * TPE, LWQ = $clog2(NLQ > 1 ? NLQ : 2);
    logic [NLQ-1:0] eng_mask_q; logic [NLQ*MIW-1:0] col_start_q, col_end_q; logic [NLQ*LWQ-1:0] lane_order_q; logic [5:0] n_tile_cols_q;
    if (REG_COPIES != 0) begin : g_cp
        localparam int NP = (TE + 1) / 2;
        localparam int K_ENG = K_HDR | K_IHDR | K_DST, K_REC = K_HDR | K_IHDR | K_RH | K_REF | K_CUR;
        reg_bus_t bus_f;                                   // the last engine pair's bus; +cp_fault (simulation): one bit of the word at 0x204 arrives wrong
`ifdef SYNTHESIS
        assign bus_f = reg_bus;
`else
        logic cp_fault; initial cp_fault = $test$plusargs("cp_fault") != 0;
        always_comb begin bus_f = reg_bus; if (cp_fault && reg_bus.a == 10'h081) bus_f.d[3] = !reg_bus.d[3]; end
`endif
        reg_vals_t v_r, v_q; reg_vals_t [2:0] v_p; reg_vals_t [NP-1:0] v_e;
        for (genvar i = 0; i < NP; i++) begin : g_e
            reg_tap #(.GO(0), .GM14(1), .KEEP(K_ENG), .NL(NLQ), .TPE(TPE)) u_tap (.clk, .bus(i == NP - 1 ? bus_f : reg_bus), .v(v_e[i]), .start(), .rst());
        end
        for (genvar i = 0; i < TE; i++) begin : g_ec
            assign hdr_c[i] = v_e[i / 2].hdr; assign ihdr_c[i] = v_e[i / 2].ihdr; assign dst_c[i] = v_e[i / 2].mf_dst_dist;
        end
        reg_tap #(.GO(0), .WHO(R_REC), .GM14(1), .KEEP(K_REC), .NL(NLQ), .TPE(TPE)) u_rec (.clk, .bus(reg_bus), .v(v_r), .start(), .rst());
        reg_tap #(.GO(0), .WHO(R_TEG), .KEEP(K_HDR | K_LANE), .NL(NLQ), .TPE(TPE)) u_teg (.clk, .bus(reg_bus), .v(v_q), .start(), .rst());
        for (genvar p = 0; p < 3; p++) begin : g_p
            reg_tap #(.GO(0), .WHO(R_LUMA), .PL(p), .KEEP(K_LH | K_CH | (p == 0 ? K_HDR : 0)), .NL(NLQ), .TPE(TPE)) u_tap (.clk, .bus(reg_bus), .v(v_p[p]), .start(), .rst());
            assign lh_c[p] = v_p[p].lh; assign ch_c[p] = v_p[p].ch;
        end
        assign hdr_y = v_p[0].hdr; assign hdr_q = v_q.hdr; assign hdr_r = v_r.hdr; assign ihdr_r = v_r.ihdr; assign rh_r = v_r.rh;
        assign ref_slot_r = v_r.ref_slot; assign ref_planes_r = v_r.ref_planes; assign ref_dims_r = v_r.ref_dims; assign ref_scales_r = v_r.ref_scales; assign ref_cfg_r = v_r.ref_cfg;
        assign cur_planes_r = v_r.cur_planes; assign cur_cfg_r = {(PK10 != 0) && v_r.cur_cfg[1] && v_r.cur_cfg[0], v_r.cur_cfg[0]};
        assign eng_mask_q = v_q.eng_mask[NLQ-1:0]; assign col_start_q = v_q.col_start[NLQ*MIW-1:0]; assign col_end_q = v_q.col_end[NLQ*MIW-1:0]; assign n_tile_cols_q = v_q.n_tile_cols;
        for (genvar i = 0; i < NLQ; i++) begin : g_lo
            assign lane_order_q[LWQ * i +: LWQ] = (TPE > 1) ? v_q.lane_order[4 * i +: LWQ] : '0;
        end
    end else begin : g_nocp
        assign hdr_y = hdr; assign hdr_q = hdr; assign hdr_r = hdr; assign hdr_c = {TE{hdr}}; assign ihdr_r = ihdr; assign ihdr_c = {TE{ihdr}}; assign rh_r = rh;
        assign lh_c = {3{lh}}; assign ch_c = {3{ch}}; assign dst_c = {TE{mf_dst_dist}};
        assign ref_slot_r = ref_slot; assign ref_planes_r = ref_planes; assign ref_dims_r = ref_dims; assign ref_scales_r = ref_scales; assign ref_cfg_r = {ref_pk10, ref_fmt16};
        assign cur_planes_r = cur_planes; assign cur_cfg_r = {cur_pk10, cur_fmt16};
        assign eng_mask_q = eng_mask; assign col_start_q = col_start; assign col_end_q = col_end; assign lane_order_q = lane_order; assign n_tile_cols_q = n_tile_cols;
    end
    logic ts_done, tx_ack, pm_plane;
    logic cq_pop, cq_wait; logic [30:0] cq_data; logic [5:0] pm_x, pm_y; logic [2:0] pm_idx;
    logic ts_golomb, ts_ibc;
    // Window builds narrow the per-4x4 stores to the rows in play: motion info 32 rows (the MV stack looks one
    // superblock row up), the filters' info and reconstruction's mode map 64 rows (the four superblock rows live
    // between reconstruction and the flush); their row index is simply truncated, i.e. a ring.
    // the motion-field and segmentation-map bands hold four 64-pixel bands of the PREVIOUS frame's tables in window builds
    // (filled band by band ahead of the engines), the whole picture otherwise (the test bench writes them before the frame)
    // ---- the frame-state loader (rtl/fs_load.sv): its band and CDF writes merge with the host's register writes
    logic           def_we_i, sp_we_i;
    logic [CDF_AW-1:0] def_addr_i; logic [1:0] def_grp_i; logic [63:0] def_data_i;
    logic [MIW-1:0] sp_wrow_i; logic [MIW-5:0] sp_wwc_i; logic [47:0] sp_wdata_i;
    logic [39:0]    ld_araddr; logic [7:0] ld_arlen; logic ld_arvalid, ld_arready, ld_rvalid, ld_rready;
    logic           ld_sp_we, ld_def_we; logic [MIW-1:0] ld_sp_wrow; logic [MIW-5:0] ld_sp_wwc; logic [47:0] ld_sp_wdata; logic [CDF_AW-1:0] ld_def_addr; logic [1:0] ld_def_grp; logic [63:0] ld_def_data;
    // the loader group: fs_load (segment map, CDF rows) and, with ld_cfg[3], mf_project, started together: the engine clears the
    // band while fs_load reads, then takes the read channel once fs_load is idle (src_go); one busy / done to the host
    logic           fsl_busy, fsl_done, fsl_err, pj_err, pj_start;
    logic           sg_band_en, sg_band_go, fsl_bands_all; logic [MIW-5:0] fsl_bands_done;   // the segment map band by band (docs/segment-map-band.md)
    logic           ld_rd_req, ld_rd_busy, pj_rd_req, pj_rd_busy, rd_own_ld, rd_own_pj;      // the read channel's port 1: who has it
    logic           band_en, bands_all; logic [MIW-5:0] bands_ready; logic [MIW-4:0] band_lim;   // both tables, for the engines' hold
    logic           mf_band_en, mf_band_go, mf_bands_all; logic [MIW-5:0] mf_bands_done;   // the field band by band (docs/motion-field-band.md)
    logic [39:0]    pj_araddr; logic [7:0] pj_arlen;
    logic           pj_arvalid, pj_arready, pj_rvalid, pj_rready;
    logic           pj_we; logic [MIW-2:0] pj_wy8, pj_wx8; mf_ent_t pj_went;
    if (FRAME_WIN > 0) begin : g_fsl
        fs_load u_fsl (.clk, .rst, .hdr, .ld_start, .ld_cfg(ld_cfg[2:0]), .ld_seg_base, .ld_seg_rowb, .ld_cdf_base, .ld_busy(fsl_busy), .ld_done(fsl_done), .ld_err(fsl_err), .band_go(sg_band_go), .band_en(sg_band_en), .bands_done(fsl_bands_done), .bands_all(fsl_bands_all), .rd_req(ld_rd_req), .rd_grant(rd_own_ld), .rd_busy(ld_rd_busy),
            .m_axi_araddr(ld_araddr), .m_axi_arlen(ld_arlen),   // (the burst attributes are ref_fetch's: every reader uses the same)
            .m_axi_arvalid(ld_arvalid), .m_axi_arready(ld_arready), .m_axi_rdata, .m_axi_rresp, .m_axi_rlast, .m_axi_rvalid(ld_rvalid), .m_axi_rready(ld_rready),
            .sp_we(ld_sp_we), .sp_wrow(ld_sp_wrow), .sp_wwc(ld_sp_wwc), .sp_wdata(ld_sp_wdata), .def_we(ld_def_we), .def_addr(ld_def_addr), .def_grp(ld_def_grp), .def_data(ld_def_data));
        mf_project u_pj (.clk, .rst, .hdr, .mf_start(pj_start), .src_go(rd_own_pj), .rd_req(pj_rd_req), .rd_busy(pj_rd_busy), .band_go(mf_band_go), .bands_done(mf_bands_done), .bands_all(mf_bands_all), .mf_nsrc, .src_base(mf_src_base), .src_rowb(mf_src_rowb), .src_sign(mf_src_sign),
            .src_tocur(mf_src_tocur), .src_off(mf_src_off), .mf_err(pj_err), .busy(pj_busy),
            .m_axi_araddr(pj_araddr), .m_axi_arlen(pj_arlen),   // (the burst attributes are ref_fetch's: every reader uses the same)
            .m_axi_arvalid(pj_arvalid), .m_axi_arready(pj_arready), .m_axi_rdata, .m_axi_rresp, .m_axi_rlast, .m_axi_rvalid(pj_rvalid), .m_axi_rready(pj_rready),
            .mf_we(pj_we), .mf_wy8(pj_wy8), .mf_wx8(pj_wx8), .mf_went(pj_went));
        assign pj_start = ld_start && ld_cfg[3];
        // the host waits for fs_load's CDF rows alone: the segment map and the projection go on behind, band by band ahead
        // of the tile engines, which wait at a superblock row for its band (tile_engines). A read error of either flags the frame.
        // Port 1 of the read channel has one owner at a time, held while that reader asks or reads; the loader goes first
        // (a band: the segment map's lines, then the projection's).
        always_ff @(posedge clk) begin
            if (rst) begin rd_own_ld <= 1'b0; rd_own_pj <= 1'b0; end
            else if (rd_own_ld) rd_own_ld <= ld_rd_req || ld_rd_busy;
            else if (rd_own_pj) rd_own_pj <= pj_rd_req || pj_rd_busy;
            else if (ld_rd_req) rd_own_ld <= 1'b1;
            else if (pj_rd_req) rd_own_pj <= 1'b1;
        end
        assign ld_busy = fsl_busy;
        assign ld_done = fsl_done;
        assign ld_err  = fsl_err;
        always_ff @(posedge clk) begin
            if (rst) mf_band_en <= 1'b0;
            else if (ld_start) mf_band_en <= ld_cfg[3];      // each load says it anew: a frame without the field must not wait for bands of the one before
        end
    end else begin : g_nofsl
        assign ld_busy = 1'b0; assign ld_done = 1'b0; assign ld_err = 1'b0; assign fsl_busy = 1'b0; assign fsl_done = 1'b0; assign fsl_err = 1'b0; assign fsl_bands_done = '0; assign fsl_bands_all = 1'b0; assign sg_band_en = 1'b0;
        assign ld_rd_req = 1'b0; assign ld_rd_busy = 1'b0; assign pj_rd_req = 1'b0; assign pj_rd_busy = 1'b0; assign rd_own_ld = 1'b0; assign rd_own_pj = 1'b0;
        assign pj_err = 1'b0; assign pj_busy = 1'b0; assign pj_start = 1'b0;
        assign mf_band_en = 1'b0; assign mf_bands_done = '0; assign mf_bands_all = 1'b0;
        assign ld_araddr = '0; assign ld_arlen = '0;
        assign ld_arvalid = 1'b0; assign ld_rready = 1'b0;
        logic unused_ld_rd;                                  // no loader in this build: nothing reads the 64-bit channel's data
        assign unused_ld_rd = &{1'b0, m_axi_rdata, m_axi_rresp, m_axi_rlast};
        assign pj_araddr = '0; assign pj_arlen = '0;
        assign pj_arvalid = 1'b0; assign pj_rready = 1'b0;
        assign ld_sp_we = 1'b0; assign ld_sp_wrow = '0; assign ld_sp_wwc = '0; assign ld_sp_wdata = '0; assign ld_def_we = 1'b0; assign ld_def_addr = '0; assign ld_def_grp = '0; assign ld_def_data = '0;
        assign pj_we = 1'b0; assign pj_wy8 = '0; assign pj_wx8 = '0; assign pj_went = '0;
    end
    // the 64-bit read channel: the frame-state loader or the projection engine, whichever owns it (rd_own_ld /
    // rd_own_pj above: one at a time, released only with no beat in flight). Both read during the decode, band by band
    // ahead of the tile engines (docs/motion-field-band.md, docs/segment-map-band.md), in 8-byte INCR bursts.
    // Reference fetch has its own channel (m_rf_axi_*, 64 bytes a beat).
    logic [39:0]    ls_araddr; logic [7:0] ls_arlen; logic ls_arvalid, ls_arready, ls_rvalid, ls_rready;
    assign ls_araddr  = rd_own_ld ? ld_araddr  : pj_araddr;
    assign ls_arlen   = rd_own_ld ? ld_arlen   : pj_arlen;
    assign ls_arvalid = rd_own_ld ? ld_arvalid : (rd_own_pj && pj_arvalid);
    assign ls_rready  = rd_own_ld ? ld_rready  : pj_rready;
    assign ld_arready = rd_own_ld && ls_arready;   assign pj_arready = rd_own_pj && ls_arready;
    assign ld_rvalid  = rd_own_ld && ls_rvalid;    assign pj_rvalid  = rd_own_pj && ls_rvalid;
    // the engines' hold counts the bands that every band-wise table of the frame has; each table is let on by its own count
    assign band_en     = mf_band_en || sg_band_en;
    assign bands_ready = !sg_band_en ? mf_bands_done : !mf_band_en ? fsl_bands_done : (mf_bands_done < fsl_bands_done) ? mf_bands_done : fsl_bands_done;
    assign bands_all   = (!mf_band_en || mf_bands_all) && (!sg_band_en || fsl_bands_all);
    assign mf_band_go  = mf_band_en && ((MIW-3)'(mf_bands_done) < band_lim);
    assign sg_band_go  = sg_band_en && ((MIW-3)'(fsl_bands_done) < band_lim);
`ifndef SYNTHESIS
    // What the limit exists for: a band that an engine reads is the one of this frame, and nothing is written over it. Every write names its band,
    // and a superblock starts only when the ring has its bands, by those names.
    logic [MIW-5:0] mf_tag [4], sg_tag [4]; logic ld_mine;    // the band each place of the ring holds; this frame had a load
    int n_bandchk; initial n_bandchk = 0;
    always_ff @(posedge clk) begin
        if (rst || ld_start) for (int i = 0; i < 4; i++) begin mf_tag[i] <= '1; sg_tag[i] <= '1; end
        else begin
            if (pj_we)    mf_tag[pj_wy8[4:3]]     <= (MIW-4)'(pj_wy8 >> 3);
            if (ld_sp_we) sg_tag[ld_sp_wrow[5:4]] <= (MIW-4)'(ld_sp_wrow >> 4);
        end
        ld_mine <= !rst && (ld_start || (ld_mine && !frame_done));
    end
    for (genvar e = 0; e < TE; e++) begin : g_band_own
        logic [MIW-5:0] b0; logic two;                       // the superblock row's band; it has a second one
        assign b0 = (MIW-4)'(u_ts.e_sb_r[e] >> 4);
        assign two = hdr.sb128 && (32'(b0) + 1) * 16 < 32'(hdr.mi_rows);
        always_ff @(posedge clk) if (!rst && ld_mine) begin
            if (u_ts.e_busy[e] && ((pj_we && 32'(pj_wy8 >> 3) >= 32'(b0) + 4) || (ld_sp_we && 32'(ld_sp_wrow >> 4) >= 32'(b0) + 4)))
                $fatal(1, "[dec_top] t=%0t a band is written over that engine %0d still needs (band %0d): motion field %b row %0d, segment map %b row %0d", $time, e, b0, pj_we, pj_wy8, ld_sp_we, ld_sp_wrow);
            if (u_ts.e_sb_start[e]) begin
                if (mf_band_en && (mf_tag[b0[1:0]] != b0 || (two && mf_tag[b0[1:0] + 2'd1] != b0 + (MIW-4)'(1))))
                    $fatal(1, "[dec_top] t=%0t engine %0d starts in band %0d, the motion field has bands %0d %0d %0d %0d", $time, e, b0, mf_tag[0], mf_tag[1], mf_tag[2], mf_tag[3]);
                if (sg_band_en && (sg_tag[b0[1:0]] != b0 || (two && sg_tag[b0[1:0] + 2'd1] != b0 + (MIW-4)'(1))))
                    $fatal(1, "[dec_top] t=%0t engine %0d starts in band %0d, the segment map has bands %0d %0d %0d %0d", $time, e, b0, sg_tag[0], sg_tag[1], sg_tag[2], sg_tag[3]);
            end
        end
    end
    always @(posedge clk) if (!rst && ld_mine && u_ts.e_sb_start[0] && (mf_band_en || sg_band_en)) n_bandchk <= n_bandchk + 1;
    final if (n_bandchk != 0) $display("[bands] engine 0 started %0d superblocks on bands that were its own", n_bandchk);
    // The property the hold exists for, checked on each table's own count (not on the combined one the engines wait on):
    // no superblock starts before its band of every band-wise table is in. A decoder without the wait fails here whether
    // or not the stale band happens to hold the same values (2026-11-20: such a decoder passed three picture-compare runs).
    for (genvar e = 0; e < TE; e++) begin : g_band_chk
        always_ff @(posedge clk) if (!rst && u_ts.e_sb_start[e]) begin
            if (sg_band_en && !fsl_bands_all && (MIW-3)'(fsl_bands_done) < (MIW-3)'(u_ts.e_sb_r[e] >> 4) + (hdr.sb128 ? (MIW-3)'(2) : (MIW-3)'(1)))
                $fatal(1, "[dec_top] t=%0t engine %0d starts superblock row %0d with %0d bands of the segment map in", $time, e, u_ts.e_sb_r[e] >> 4, fsl_bands_done);
            if (mf_band_en && !mf_bands_all && (MIW-3)'(mf_bands_done) < (MIW-3)'(u_ts.e_sb_r[e] >> 4) + (hdr.sb128 ? (MIW-3)'(2) : (MIW-3)'(1)))
                $fatal(1, "[dec_top] t=%0t engine %0d starts superblock row %0d with %0d bands of the motion field in", $time, e, u_ts.e_sb_r[e] >> 4, mf_bands_done);
        end
    end
`endif
    assign m_axi_araddr  = ls_araddr;
    assign m_axi_arlen   = ls_arlen;
    assign m_axi_arvalid = ls_arvalid;
    assign ls_arready    = m_axi_arready;
    assign ls_rvalid     = m_axi_rvalid;
    assign m_axi_rready  = ls_rready;
    assign m_axi_arsize  = 3'b011;                            // 8 bytes
    assign m_axi_arburst = 2'b01;                             // INCR
    assign m_axi_arcache = 4'b0011;
    assign def_we_i   = def_we | ld_def_we;
    assign def_addr_i = ld_def_we ? ld_def_addr : def_addr;
    assign def_grp_i  = ld_def_we ? ld_def_grp : def_grp;
    assign def_data_i = ld_def_we ? ld_def_data : def_data;
    assign sp_we_i    = sp_we | ld_sp_we;
    assign sp_wrow_i  = ld_sp_we ? ld_sp_wrow : sp_wrow;
    assign sp_wwc_i   = ld_sp_we ? ld_sp_wwc : sp_wwc;
    assign sp_wdata_i = ld_sp_we ? ld_sp_wdata : sp_wdata;
    // declared ahead of their first use (the tile engines' connections below): Vivado makes an implicit 1-bit net of an
    // identifier used before its declaration, and Verilator 5.055 refuses it
    logic ev_valid_rc;                              // ev_valid as the reconstruction stage sees it (held by the window)
    logic ev_valid, ev_pop; logic [1:0] ev_kind; logic [MIW-1:0] ev_sb_r, ev_sb_c; blk_rec_t ev_blk; tx_rec_t ev_tx;
    logic [$clog2(NBQ)-1:0] ev_slot, nb_slot; logic n2_valid; tx_rec_t n2_tx; logic [$clog2(NBQ)-1:0] n2_slot; logic ev_taken, nb_valid, nb_at_head, nb_pop; blk_rec_t nb_blk;   // early block take (rec_fifo)
    logic u_rc_blk_take; logic u_rc_ready [0:NBQ-1];         // for the completion marker
    logic [SBW-1:0] sbm_row; logic [MIW-1:0] sbm_col;        // reconstructed so far (rtl/sb_marker.sv)
    logic mih_sb, mih_nb;                           // the next superblock has no place in the mode-info stores yet
    logic nb_sb, nb_sb_ack, ev_sb_early; logic [MIW-1:0] nb_sb_r, nb_sb_c;            // ... across a superblock start
    logic rc_busy;
    logic [31:0] pace_val;                          // pace_cnt's counters (PERF_SEL 96 + ..)
    logic [MIW-1:0] rc_col_start, rc_col_end;
    logic tx_done;                                  // the current engine offers a transform record (tx_ack: it is taken)
    logic lr_done; lr_rec_t lr_rec;                 // a loop-restoration unit's record for mi_store
`ifndef SYNTHESIS
    // the current engine's records as they stream to its queues: read by the benches and the +vis trace, and by nothing in
    // the decoder. They were outputs of tile_engines, whose merge of 684 bits an engine stayed in the netlist (K60-236)
    /* verilator lint_off UNUSEDSIGNAL */            // read from outside the RTL
    logic blk_done; blk_rec_t blk_rec; tx_rec_t tx_rec;
    /* verilator lint_on UNUSEDSIGNAL */
    assign blk_done = u_ts.e_blk_done[u_ts.cur_e];
    assign blk_rec  = u_ts.e_blk_rec[u_ts.cur_e];
    assign tx_rec   = u_ts.e_tx_rec[u_ts.cur_e];
`endif
    tile_engines #(.TE(TE), .TPE(TPE), .NBQ(NBQ), .ML2C(FBX - 2), .MFL2R(FRAME_WIN > 0 ? 5 : FBY - 3), .MFL2C(FBX - 3),
                   .SPL2R(FRAME_WIN > 0 ? 6 : FBY - 2), .SPL2W(FBX - 6), .CQ_DEPTH(CQ_DEPTH), .EVQ_DEPTH(EVQ_DEPTH), .BRQ_DEPTH(BRQ_DEPTH), .XRQ_DEPTH(XRQ_DEPTH)) u_ts (
                   .clk, .rst, .rst_e(RST_E != 0 ? rst_e : {TE{rst}}), .hdr(hdr_q), .hdr_c, .ihdr_c, .eng_mask(eng_mask_q), .lane_order(lane_order_q), .band_en, .bands_ready, .bands_all, .band_lim, .col_start(col_start_q), .col_end(col_end_q),
                   .in_data, .in_valid, .in_ready, .in_eos, .def_we(def_we_i), .def_addr(def_addr_i), .def_grp(def_grp_i), .def_data(def_data_i), .rb_en, .rb_addr, .rb_grp, .rb_sel, .rb_data,
`ifndef SYNTHESIS
                   .mf_we(mf_we | pj_we), .mf_wy8(pj_we ? pj_wy8 : mf_wy8), .mf_wx8(pj_we ? pj_wx8 : mf_wx8), .mf_went(pj_we ? pj_went : mf_went), .mf_dst_dist(dst_c),
`else
                   .mf_we(pj_we), .mf_wy8(pj_wy8), .mf_wx8(pj_wx8), .mf_went(pj_went), .mf_dst_dist(dst_c),
`endif
                   .sp_we(sp_we_i), .sp_wrow(sp_wrow_i), .sp_wwc(sp_wwc_i), .sp_wdata(sp_wdata_i),
                   .ld_start, .tile_start, .tile_busy, .tile_done(ts_done), .err_pad, .err_golomb(ts_golomb), .err_ibc(ts_ibc),
                   .ev_valid, .ev_kind, .ev_sb_r, .ev_sb_c, .ev_blk, .ev_tx, .ev_pop, .ev_slot, .ev_taken, .n2_valid, .n2_tx, .n2_slot, .nb_valid, .nb_blk, .nb_slot, .nb_at_head, .nb_pop, .nb_sb, .nb_sb_r, .nb_sb_c, .nb_sb_ack, .ev_sb_early,
                   .rc_busy, .rc_col_start, .rc_col_end,
                   .cq_pop, .cq_data, .cq_wait, .pm_plane, .pm_x, .pm_y, .pm_idx,
                   .lr_done, .lr_rec, .tx_done, .tx_ack, .pace_sel(perf_sel[4:0]), .pace_val);
    // deep store and event queue (inside tile_engines, one each per engine): the syntax decoder runs ahead of
    // reconstruction, past palette blocks too while a colour-map slot is free (tile_engines, K60-213)
    logic [31:0] rc_perf_val;

    logic fb_re; logic [1:0] fb_plane; logic [FBX-1:0] fb_x; logic [FBY-1:0] fb_y; logic [PW-1:0] fb_rdata;
    logic fb2_we; logic [1:0] fb2_plane; logic [FBX-1:0] fb2_x; logic [FBY-1:0] fb2_y; logic [PW-1:0] fb2_wdata;
    logic fb4_we; logic [1:0] fb4_plane; logic [FBX-1:0] fb4_x; logic [FBY-1:0] fb4_y; logic [4*PW-1:0] fb4_wdata, fb_rdata4;
    // the residual add's reads and writes of an aligned run of 16 samples (K60-139)
    logic [3:0] fb_ph;                                       // of a read of 16 samples, the groups of four used
    logic fb_r16; logic [16*PW-1:0] fb_rdata16;                   // fb_rdata*: the row store's answers (fc_rstore, below)
`ifndef SYNTHESIS
    logic [PW-1:0] fb0_rdata; logic [4*PW-1:0] fb0_rdata4; logic [16*PW-1:0] fb0_rdata16;   // the same reads answered by the reference
`endif
    logic [SBW-1:0] fb2_cols;                                               // and the 64-sample columns of the next one that are
    logic [SBW-1:0] fb2_free;                                               // superblock rows of the picture that are in DRAM (assigned with the window holds, below)
    logic fb16_we; logic [1:0] fb16_plane; logic [FBX-1:0] fb16_x; logic [FBY-1:0] fb16_y; logic [16*PW-1:0] fb16_wdata; logic [15:0] fb16_be;
    logic [3:0] fb4_be; logic mc_unsup;
    // the chroma lane's two write streams (recon_top / mc_lane, K60-105): the second is the next group of the first's line
    logic fb4c_we, fb4d_we; logic [1:0] fb4c_plane; logic [FBX-1:0] fb4c_x, fb4d_x; logic [FBY-1:0] fb4c_y; logic [4*PW-1:0] fb4c_wdata, fb4d_wdata; logic [3:0] fb4c_be;
    logic fb_col; logic [4*PW-1:0] fb_rcol;                                  // the left edge's reads: a column of four samples (fc_rstore rc_col)
    logic fb_edge, el_sel, el_sel1; logic [PW-1:0] el_rdata; logic [4*PW-1:0] el_rdata4;   // intra edge reads from the unfiltered last-line copy (edge_line)
    logic mi_blk_we, mi_blk_busy, mi_tx_we, mi_tx_busy; logic [MIW-1:0] mi_blk_r, mi_blk_c, mi_tx_row, mi_tx_col; logic [5:0] mi_blk_bw4, mi_blk_bh4;
    mi_lf_t mi_blk_data; logic [1:0] mi_tx_plane; logic [4:0] mi_tx_w4, mi_tx_h4, mi_tx_sz;
    logic mi_cd_clr, mi_cd_we; logic [SBW-1:0] mi_cd_row64, mi_cd_col64; logic [3:0] mi_cd_mask; logic [2:0] mi_cd_idx;
    // reconstruction's header: the frame's, with the tile column bounds of the engine whose block it is working on
    // (is_inside for neighbour availability, the superblock clip at the tile's right edge); the arbiter switches
    // engines only while reconstruction is idle
    hdr_t hdr_rc;
    always_comb begin hdr_rc = hdr_r; hdr_rc.mi_col_start = rc_col_start; hdr_rc.mi_col_end = rc_col_end; end
    recon_top #(.FBX(FBX), .FBY(FBY), .NBQ(NBQ), .ML2R(FRAME_WIN > 0 ? 5 + SB128 : FBY - 2), .ML2C(FBX - 2), .ITX_LANES(ITX_LANES), .ITX_UNROLL(ITX_UNROLL), .IP_LANES(IP_LANES), .SB_HOLD(SB_HOLD), .FRAME_WIN(FRAME_WIN), .REF_RING(REF_RING), .HW8(HW8), .PK10(PK10), .RCH2(RCH2)) u_rc (.clk, .rst, .hdr(hdr_rc), .rh(rh_r),
                                            .ev_valid(ev_valid_rc), .ev_kind, .ev_sb_r, .ev_sb_c, .ev_tx, .ev_pop,
                                            .n2_valid, .n2_tx, .n2_slot, .ev_slot, .ev_taken, .nb_valid(nb_valid && !mih_nb), .nb_blk, .nb_slot, .nb_at_head, .nb_pop, .nb_sb, .nb_sb_r, .nb_sb_c, .nb_sb_ack, .ev_sb_early,
                                            .cq_pop, .cq_data, .pm_plane, .pm_x, .pm_y, .pm_idx, .busy(rc_busy), .perf_sel, .perf_val(rc_perf_val),
                                            .mi_blk_we, .mi_blk_r, .mi_blk_c, .mi_blk_bw4, .mi_blk_bh4, .mi_blk_data, .mi_blk_busy, .o_blk_take(u_rc_blk_take), .o_blk_ready(u_rc_ready),
                                            .mi_tx_we, .mi_tx_plane, .mi_tx_row, .mi_tx_col, .mi_tx_w4, .mi_tx_h4, .mi_tx_sz, .mi_tx_busy,
                                            .mi_cd_clr, .mi_cd_we, .mi_cd_row64, .mi_cd_col64, .mi_cd_mask, .mi_cd_idx,
                                            .fb_re, .fb_plane, .fb_x, .fb_y, .fb_rdata, .fb_rdata4, .rows_out(fb2_free), .cols_out(fb2_cols), .fb_r16, .fb_ph, .fb_rdata16,
                                            .fb_edge, .el_sel, .el_rdata, .el_rdata4, .fb_col, .fb_rcol,
                                            .fb2_we, .fb2_plane, .fb2_x, .fb2_y, .fb2_wdata,
                                            .fb16_we, .fb16_plane, .fb16_x, .fb16_y, .fb16_wdata, .fb16_be, .fb4_we, .fb4_plane, .fb4_x, .fb4_y, .fb4_wdata, .fb4_be,
                                            .fb4c_we, .fb4c_plane, .fb4c_x, .fb4c_y, .fb4c_wdata, .fb4c_be, .fb4d_we, .fb4d_x, .fb4d_wdata,
                                            .ihdr(ihdr_r), .ref_slot(ref_slot_r), .ref_planes(ref_planes_r), .ref_dims(ref_dims_r), .ref_scales(ref_scales_r), .ref_fmt16(ref_cfg_r[0]), .ref_pk10(ref_cfg_r[1]), .cur_planes(cur_planes_r), .cur_fmt16(cur_cfg_r[0]), .cur_pk10(cur_cfg_r[1]), .frame_start, .mc_unsup, .mem_err,
                                            .m_axi_araddr(m_rf_axi_araddr), .m_axi_arlen(m_rf_axi_arlen), .m_axi_arsize(m_rf_axi_arsize), .m_axi_arburst(m_rf_axi_arburst), .m_axi_arcache(m_rf_axi_arcache),
                                            .m_axi_arvalid(m_rf_axi_arvalid), .m_axi_arready(m_rf_axi_arready), .m_axi_rdata(m_rf_axi_rdata), .m_axi_rresp(m_rf_axi_rresp), .m_axi_rlast(m_rf_axi_rlast), .m_axi_rvalid(m_rf_axi_rvalid), .m_axi_rready(m_rf_axi_rready),
                                            .m_axi2_araddr(m_rf2_axi_araddr), .m_axi2_arlen(m_rf2_axi_arlen), .m_axi2_arsize(m_rf2_axi_arsize), .m_axi2_arburst(m_rf2_axi_arburst), .m_axi2_arcache(m_rf2_axi_arcache),
                                            .m_axi2_arvalid(m_rf2_axi_arvalid), .m_axi2_arready(m_rf2_axi_arready), .m_axi2_rdata(m_rf2_axi_rdata), .m_axi2_rresp(m_rf2_axi_rresp), .m_axi2_rlast(m_rf2_axi_rlast), .m_axi2_rvalid(m_rf2_axi_rvalid), .m_axi2_rready(m_rf2_axi_rready));

    // ---- the streaming filter chain's side of the shared stores (the chain itself is instantiated after the frame sequencer)
    localparam int FCW = FBX - 2;
    logic [2:0][MIW-1:0] fc_rd_row, fc_rd_col, fc_txr_row, fc_txr_col;
    logic [2:0][SBW-1:0] fc_lrr_row, fc_lrr_col; logic [2:0] fc_lrr_re, fc_bk_re;
    logic [2:0]          fc_sb_read;                   // a plane has read a superblock's mode info for the last time
    logic                fc_busy, fc_done;             // the chain as the sequencer's per-row stage
    // its output: a line segment a plane, any of them in one clock, from the band's first line fc_y0 on
    logic [2:0]            fc_out_valid;
    logic [2:0][8*PW-1:0]  fc_out_line;
    logic [2:0][1:0]       fc_out_n4;
    logic [2:0][FCW-1:0]   fc_out_col;
    logic signed [2:0][8:0] fc_out_y;
    logic [2:0][FBY-1:0]   fc_y0;
    logic                  ring_busy;                  // a segment on its way into fb2
    localparam bit RING = (FRAME_URAM != 0) && (FRAME_WIN2 > 0);
    logic                  fb2_hold, fb2_strip, fb2_closed;     // luma's CDEF must wait for a slot; one more strip is final; all of the bands done are out
    logic [FCW:0]          cd_col_y;
    // the chain's band (superblock row) under the frame sequencer
    logic [MIW-1:0] fc_row_first, fc_row_last;
    logic           fc_go;
    logic [SBW-1:0] fc_next;                                // the next superblock row the chain will filter
    logic [SBW-1:0] n_rows;                                 // superblock rows of the picture
    logic           fc_pend;                                // a band's start is issued, its end not yet seen
    // A frame with block copy: its filters are off, and the chain passes every band without the shift, as if it were the picture's first and last
    // (docs/column-chain.md section 11). Else a copy could wait for lines that leave only with the superblock row it stands in.
    logic           fc_flat;
    assign fc_flat = RING && hdr_y.allow_intrabc;
    int             ib_fault;                               // planted faults, bin/ibc_where.sh: 2 the samples left for the next strip forgotten, 3 a row's columns kept for the next row
`ifdef SYNTHESIS
    assign ib_fault = 0;
`else
    initial if (!$value$plusargs("ib_fault=%d", ib_fault)) ib_fault = 0;
`endif
    logic [5:0]     fc_n_blk;                               // the band's 4x4 rows
    // The mode-info stores (mi_store, one a plane) keep SB_HOLD superblocks of 128, or four times as many of 64: a superblock's place
    // is its number in raster order modulo the places (a power of two). Reconstruction starts a superblock, or takes a block of it
    // early, only while fewer than SB_HOLD are started and not read by every plane's deblocking stage, which is the stores' only
    // reader (the chain keeps what CDEF needs, rtl/cdef_info.sv): docs/column-chain.md section 9.
    // A whole-picture build (simulation: tile columns may come one after another) has a place for every superblock and no hold.
    // The loop-restoration records are written by the tile engines, which nothing holds to a row: unit rows (64 lines) of the
    // tallest picture (BUG-76).
    localparam int MI_SLW = FRAME_WIN > 0 ? $clog2(SB_HOLD) + 2 : FBX - 6 + FBY - 6;       // log2 of the places for a 64x64 superblock
    localparam int MI_LRR = FBY - 6;
    logic [MI_SLW-1:0] mi_blk_slot, mi_tx_slot, mi_cd_slot; logic [2:0][MI_SLW-1:0] fc_rd_slot;
    logic [MI_SLW-1:0] fc_rd_base;                           // the place of the band's first superblock; lf_feed counts on from it
    logic [3:0][MI_SLW-1:0] rs_wbase;                       // the row store's copy of the rows' places
    logic              mih_start;                            // a superblock's first write may come: its start, or the clear done early for it
    logic [4:0]        mih_sh;                               // log2 of a superblock's 4x4 units
    logic [MIW-1:0]    mih_r, mih_c, mih_tr, mih_tc;         // the start's position; the transform block's in luma units
    assign mih_sh = hdr_y.sb128 ? 5'd5 : 5'd4;
    assign mih_start = nb_sb_ack || (ev_valid_rc && ev_pop && (ev_kind == 2'd2) && !ev_sb_early);
    assign mih_r = nb_sb_ack ? nb_sb_r : ev_sb_r; assign mih_c = nb_sb_ack ? nb_sb_c : ev_sb_c;
    assign mih_tr = mi_tx_row << ((mi_tx_plane != 2'd0) && hdr_y.ssy); assign mih_tc = mi_tx_col << ((mi_tx_plane != 2'd0) && hdr_y.ssx);
    int f1_fault;
`ifdef SYNTHESIS
    assign f1_fault = 0;
`else
    initial if (!$value$plusargs("f1_fault=%d", f1_fault)) f1_fault = 0;     // docs/column-chain.md section 9: planted faults
`endif
    generate if (FRAME_WIN > 0) begin : g_mih
        localparam int OW = MI_SLW + 1;
        logic [MI_SLW-1:0] n_start;                          // superblocks started, modulo the places
        logic [3:0][MI_SLW-1:0] wbase;                       // the place a row's column 0 has or would have, by the row modulo 4 (started
                                                             // superblock's row and the three above it, which block copies read; no more, because a row starts when nothing of the rows above is open: the check below)
        assign rs_wbase = wbase;
        logic [MI_SLW-1:0] rbase, n_wide;                    // the same for the chain's band; superblocks in a row
        logic [2:0][OW-1:0] occ;                             // started and not read by the plane
        logic              full;
        logic [2:0]        pl_on;
        logic [SBW-1:0]    band_q;                           // the band rbase stands for
        assign pl_on = (hdr_y.mono || f1_fault == 2) ? 3'b001 : 3'b111;
        always_comb begin
            full = 1'b0;
            for (int p = 0; p < 3; p++) if (pl_on[p] && occ[p] >= OW'((hdr_y.sb128 ? SB_HOLD : 4 * SB_HOLD) + (f1_fault == 1 ? 1 : 0))) full = 1'b1;
        end
        assign mih_sb = full && ev_valid && (ev_kind == 2'd2) && (!ev_sb_early || f1_fault == 6);
        assign mih_nb = full && nb_sb && (f1_fault != 5);
        always_ff @(posedge clk) begin
            n_wide <= MI_SLW'((hdr_y.mi_cols + (MIW'(1) << mih_sh) - MIW'(1)) >> mih_sh);
            if (rst || frame_start) begin
                n_start <= '0; rbase <= '0; band_q <= '0; occ <= '0;
            end else begin
                if (mih_start) begin
                    n_start <= n_start + MI_SLW'(1);
                    wbase[2'(mih_r >> mih_sh)] <= n_start - MI_SLW'(mih_c >> mih_sh);
                end
                if (band_q != fc_next) begin band_q <= band_q + SBW'(1); rbase <= rbase + n_wide; end
                for (int p = 0; p < 3; p++) occ[p] <= pl_on[p] ? occ[p] + OW'(mih_start) - OW'(fc_sb_read[p]) : '0;
            end
        end
        assign mi_blk_slot = wbase[2'(mi_blk_r >> mih_sh)] + MI_SLW'(mi_blk_c >> mih_sh);
        assign mi_tx_slot = wbase[2'(mih_tr >> mih_sh)] + MI_SLW'(mih_tc >> mih_sh);
        assign mi_cd_slot = mi_cd_clr ? n_start : wbase[2'(hdr_y.sb128 ? mi_cd_row64 >> 1 : mi_cd_row64)] + MI_SLW'(hdr_y.sb128 ? mi_cd_col64 >> 1 : mi_cd_col64);
        assign fc_rd_base = rbase - ((f1_fault == 7) ? n_wide : '0);
    end else begin : g_no_mih
        assign mih_sb = 1'b0; assign mih_nb = 1'b0; assign rs_wbase = '0;
        function automatic logic [MI_SLW-1:0] whole(input logic big, input logic [MIW-1:0] r, input logic [MIW-1:0] c);
            whole = big ? MI_SLW'({(FBY-7)'(r >> 5), (FBX-7)'(c >> 5)}) : {(FBY-6)'(r >> 4), (FBX-6)'(c >> 4)};
        endfunction
        assign mi_blk_slot = whole(hdr_y.sb128, mi_blk_r, mi_blk_c);
        assign mi_tx_slot = whole(hdr_y.sb128, mih_tr, mih_tc);
        assign mi_cd_slot = whole(hdr_y.sb128, MIW'(mi_cd_row64) << 4, MIW'(mi_cd_col64) << 4);
        assign fc_rd_base = whole(hdr_y.sb128, fc_row_first, '0);
    end endgenerate
    // per-4x4 state, read by the chain: its luma plane reads this store, its chroma planes two more (below)
    mi_lf_t rd_info; logic [4:0] txr_sz; lr_unit_t lrr_rec;
    logic [3:0] rd_cdef;
    mi_store #(.PL(0), .SLW(MI_SLW), .LRR(MI_LRR), .LRC(FBX - 6)) u_mi (.clk, .rst, .sb128(hdr_y.sb128), .blk_slot(mi_blk_slot), .tx_slot(mi_tx_slot), .rd_slot(fc_rd_slot[0]), .cd_slot(mi_cd_slot), .dlf_multi(lh_c[0].delta_lf_multi), .blk_we(mi_blk_we), .blk_r(mi_blk_r), .blk_c(mi_blk_c), .blk_bw4(mi_blk_bw4), .blk_bh4(mi_blk_bh4), .blk_data(mi_blk_data), .blk_busy(mi_blk_busy),
                   .tx_we(mi_tx_we), .tx_plane(mi_tx_plane), .tx_row(mi_tx_row), .tx_col(mi_tx_col), .tx_w4(mi_tx_w4), .tx_h4(mi_tx_h4), .tx_sz(mi_tx_sz), .tx_busy(mi_tx_busy),
                   .rd_re(fc_bk_re[0]), .rd_row(fc_rd_row[0]), .rd_col(fc_rd_col[0]), .rd_info, .rd_cdef,
                   .txr_row(fc_txr_row[0]), .txr_col(fc_txr_col[0]), .txr_sz,
                   .cd_clr(mi_cd_clr), .cd_we(mi_cd_we), .cd_mask(mi_cd_mask), .cd_idx(mi_cd_idx),
                   .lr_we(lr_done), .lr_rec, .lrr_re(fc_lrr_re[0]), .lrr_row(fc_lrr_row[0]), .lrr_col(fc_lrr_col[0]), .lrr_rec);
    logic [PW-1:0] h_rdata0, h_rdata2; logic [4*PW-1:0] h_rdata40, h_rdata42; logic h_ok0, h_ok2;
    // ---- frame buffers
    // fb0 = the reconstruction, unfiltered. One reader and one writer, reconstruction: the chain reads its own row store
    // (fc_rstore, a mirror of these writes), and the references of later frames are the flushed final pictures
    logic w_rc_we; logic [3:0] w_rc_be; logic [1:0] w_rc_pl; logic [FBX-1:0] w_rc_x; logic [FBY-1:0] w_rc_y; logic [4*PW-1:0] w_rc_d;
    frame_mem_w #(.FBX(FBX), .FBY(FBY)) u_w_rc (.we1(fb2_we), .plane1(fb2_plane), .x1(fb2_x), .y1(fb2_y), .d1(fb2_wdata),
                                                .we4(fb4_we), .plane4(fb4_plane), .x4(fb4_x), .y4(fb4_y), .d4(fb4_wdata), .be4(fb4_be),
                                                .we(w_rc_we), .be(w_rc_be), .plane(w_rc_pl), .x(w_rc_x), .y(w_rc_y), .data(w_rc_d));
    // the unfiltered copy of every superblock row's last line, for the intra edge reads of the row below (so that
    // filtering a row need not wait for the next row's reconstruction: fc_ok)
    edge_line #(.FBX(FBX), .FBY(FBY)) u_el (.clk, .sb128(hdr_y.sb128), .ssy(hdr_y.ssy),
                                            .we(w_rc_we), .be(w_rc_be), .wplane(w_rc_pl), .wx(w_rc_x), .wy(w_rc_y), .wdata(w_rc_d),
                                            .we_c(fb4c_we), .be_c(fb4c_be), .wplane_c(fb4c_plane), .wx_c(fb4c_x), .wy_c(fb4c_y), .wdata_c(fb4c_wdata), .we_d(fb4d_we), .wx_d(fb4d_x), .wdata_d(fb4d_wdata),
                                            .we16(fb16_we), .be16(fb16_be), .wplane16(fb16_plane), .wx16(fb16_x), .wy16(fb16_y), .wdata16(fb16_wdata),
                                            .re(fb_re && fb_edge), .rplane(fb_plane), .rx(fb_x), .ry(fb_y),
                                            .sel_early(el_sel1), .sel(el_sel), .rdata(el_rdata), .rdata4(el_rdata4));
`ifndef SYNTHESIS
    // sim only: how many intra edge reads the copy answered in the frame, and how many of those differ from what the
    // frame memory returned for the same request (= reads of a sample reconstruction has since overwritten)
    int el_n, el_diff;
    always_ff @(posedge clk) begin
        if (rst || frame_start) begin el_n <= 0; el_diff <= 0; end
        else if (el_sel) begin
            el_n <= el_n + 1;
            if (el_rdata !== fb0_rdata) begin
                el_diff <= el_diff + 1;
                if (el_diff < 3) $display("[el] t=%0t edge read: copy %h, frame memory %h", $time, el_rdata, fb0_rdata);
            end
        end
        if (frame_done && el_n != 0) $display("[el] t=%0t frame: %0d last-line edge reads, %0d differ from the frame memory", $time, el_n, el_diff);
    end
`endif
`ifndef SYNTHESIS
    // fb0, simulation only since K60-256 (docs/no-fb0.md): the whole reconstructed picture, written and read as the frame memory
    // was. Every read answered by the row store is compared with it, and the benches read the reconstruction from it (h_buf 0)
    frame_mem #(.FBX(FBX), .FBY(FBY), .NRD(1), .NWR(3)) u_fb (.clk, .re(fb_re), .r_plane(fb_plane), .r_x(fb_x), .r_y(fb_y), .rdata(fb0_rdata), .r16(fb_r16), .rdata16(fb0_rdata16), .w16({2'b00, fb16_we}), .w_be16({32'd0, fb16_be}), .w_data16({(2*16*PW)'(0), fb16_wdata}), .rdata4(fb0_rdata4),
                                                                           .we({fb4d_we, fb4c_we, w_rc_we || fb16_we}), .w_be({4'hF, fb4c_be, w_rc_be}), .w_plane({fb4c_plane, fb4c_plane, fb16_we ? fb16_plane : w_rc_pl}), .w_x({fb4d_x, fb4c_x, fb16_we ? fb16_x : w_rc_x}), .w_y({fb4c_y, fb4c_y, fb16_we ? fb16_y : w_rc_y}), .w_data({fb4d_wdata, fb4c_wdata, w_rc_d}),
                                                                           .h_plane, .h_x, .h_y, .h_rdata(h_rdata0), .h_rdata4(h_rdata40), .h_ok(h_ok0));
`endif
    // fb2 = the final picture: written by the chain, a segment a plane and clock, read by the row flush, eight samples a clock (K60-37)
    generate if (RING) begin : g_fb2_ring
        // single-port memories (rtl/pic_ring.sv, K60-265); it has no host port (the decoder's host reads the picture from DRAM)
        logic [5:0] n_unit; logic two;                       // 128-column units of a band; the band needs two slots a unit (pic_flush's bl_two)
        always_ff @(posedge clk) n_unit <= 6'((17'(hdr_y.upscaled_width) + 17'd127) >> 7);
        assign two = (SB128 != 0) && hdr_y.sb128 && !fc_flat && fc_next != '0 && (fc_next + SBW'(1) >= n_rows) && fc_n_blk > 6'd24;
        pic_ring #(.FBX(FBX), .CW(FCW), .NS(FB2_SLOTS), .STRIP(FL_STRIP)) u_fb2 (.clk, .rst, .start(frame_start), .mono(hdr_y.mono), .n_unit,
            .use_sr(hdr_y.use_superres), .sr_denom(hdr_y.superres_denom), .band_go(fc_go), .band_end(fc_pend && fc_done), .band_twos(two), .band_first(fc_next == '0 || fc_flat),
            .cd_col(cd_col_y), .hold(fb2_hold), .strip(fb2_strip), .closed(fb2_closed), .free(fl_free),
            .in_valid(fc_out_valid), .in_line(fc_out_line), .in_n4(fc_out_n4), .in_col(fc_out_col), .in_y(fc_out_y), .busy(ring_busy),
            .rd_re(fl_re), .rd_plane(fl_plane), .rd_slot(fl_slot), .rd_line(fl_line), .rd_pair(fl_x[6:3]), .rd_data(fl_rdata8));
`ifndef SYNTHESIS
        // what lies in every place, against what the flush says it reads there: the frame, the line and the column of each group
        int   tg_f, tg_n; logic tg_off;                      // tg_off: set by a bench that runs the flush alone
        initial begin tg_f = 0; tg_off = 1'b0; end
        logic [2:0][FBY-1:0] tg_y; logic [2:0][FCW-1:0] tg_x;
        typedef struct packed {logic [15:0] f; logic [FBY-1:0] y; logic [FCW-1:0] x;} tag_t;
        tag_t tag [3][16][128][32];                            // 16: every number fl_slot can have
        initial for (int p = 0; p < 3; p++) for (int s = 0; s < 16; s++) for (int l = 0; l < 128; l++) for (int x = 0; x < 32; x++) tag[p][s][l][x] = '0;
        always @(posedge clk) begin
            if (frame_start || rst) begin tg_f <= (tg_f + 1) & 'hFFFF; tg_n <= 0; end
            if (!rst && fl_re) for (int g = 0; g < 2; g++) if (32'(fl_x) + 4 * g < ((32'(hdr_y.upscaled_width) + (fl_plane != 2'd0 ? 1 : 0)) >> int'(fl_plane != 2'd0))) begin
                automatic tag_t t = tag[fl_plane][fl_slot][fl_line][5'((32'(fl_x[6:2]) + g) & (fl_plane != 2'd0 ? 15 : 31))];
                automatic tag_t w = '{f: 16'(tg_f), y: fl_y, x: FCW'(32'(fl_x[FBX-1:2]) + g)};
                tg_n <= tg_n + 1;
                if (t != w && !tg_off) $fatal(1, "dec_top: the flush reads plane %0d line %0d group %0d in slot %0d line %0d, there lies line %0d group %0d (frame %0d, now %0d)",
                                   fl_plane, w.y, w.x, fl_slot, fl_line, t.y, t.x, t.f, w.f);
            end
            for (int p = 0; p < 3; p++) begin
                if (!rst && u_fb2.w_v[p]) for (int g = 0; g < (p == 0 ? 2 : 1); g++)
                    tag[p][u_fb2.w_s[p]][7'(u_fb2.w_l[p]) & (p == 0 ? 7'd127 : 7'd63)][5'((32'(tg_x[p]) + g) & (p == 0 ? 31 : 15))] <= '{f: 16'(tg_f), y: tg_y[p], x: tg_x[p] + FCW'(g)};
                tg_y[p] <= fc_y0[p] + FBY'($signed(fc_out_y[p])); tg_x[p] <= fc_out_col[p];
            end
            if (frame_done) $display("[slots] t=%0t frame: at most %0d of %0d slots in use, CDEF told to wait in %0d clocks, %0d groups compared", $time, u_fb2.u_slots.most, FB2_SLOTS, u_fb2.u_slots.n_hold, tg_n);
        end
`endif
        assign h_rdata2 = '0; assign h_rdata42 = '0; assign h_ok2 = 1'b0;
    end else begin : g_fb2_model
        // whole picture, any format: a port for each of a segment's two groups
        logic [5:0] mw; logic [5:0][1:0] mw_p; logic [5:0][FBX-1:0] mw_x; logic [5:0][FBY-1:0] mw_y; logic [5:0][4*PW-1:0] mw_d;
        always_comb for (int p = 0; p < 3; p++) for (int g = 0; g < 2; g++) begin
            mw[2*p + g] = fc_out_valid[p] && !rst && (g == 0 || fc_out_n4[p] == 2'd2); mw_p[2*p + g] = 2'(p);
            mw_x[2*p + g] = FBX'({fc_out_col[p], 2'b00}) + FBX'(4 * g); mw_y[2*p + g] = fc_y0[p] + FBY'($signed(fc_out_y[p]));
            mw_d[2*p + g] = fc_out_line[p][4*PW*g +: 4*PW];
        end
        assign ring_busy = 1'b0; assign fb2_hold = 1'b0; assign fb2_strip = 1'b0; assign fb2_closed = 1'b1;
`ifdef SYNTHESIS
        logic unused_ring; assign unused_ring = ^{fl_slot, fl_line, fl_free, cd_col_y};
`endif
        frame_mem #(.FBX(FBX), .FBY(FBY), .NRD(2), .NWR(6)) u_fb2 (.clk, .re({fl_re, fl_re}), .r_plane({fl_plane, fl_plane}), .r_x({fl_x + FBX'(4), fl_x}), .r_y({fl_y, fl_y}), .rdata(), .rdata16(), .rdata4(fl_rdata8),
                                                                            .we(mw), .w_be('1), .w_plane(mw_p), .w_x(mw_x), .w_y(mw_y), .w_data(mw_d),
                                                                            .h_plane, .h_x, .h_y, .h_rdata(h_rdata2), .h_rdata4(h_rdata42), .h_ok(h_ok2));
    end endgenerate
`ifdef SYNTHESIS
    assign h_ok = h_ok2; assign h_rdata = h_rdata2; assign h_rdata4 = h_rdata42;                 // fb2 alone
`else
    assign h_ok     = h_buf ? h_ok2     : h_ok0;
    assign h_rdata  = h_buf ? h_rdata2  : h_rdata0;
    assign h_rdata4 = h_buf ? h_rdata42 : h_rdata40;
`endif

    // ================================================================ frame sequencer: the chain's bands per superblock row
    // Row r of the frame is decoded once every tile column has reconstructed past it (row_cnt[r] >= n_tile_cols_q): a pass of
    // the reconstruction stream (the first superblock of the next row popped, or tile_done) counts for the lanes of
    // the tile row (n_pass): the tile engines merge the columns they run at once into one raster-ordered stream, so a
    // row of a two-engine tile row passes once and counts twice, while tiles fed one at a time (run_tile) pass it once
    // per column (2026-10-28: counting one pass per row started LF on a row whose other column was still undecoded,
    // seed 9 of the dec_host pipe suite: the tile edge deblocked against stale samples).
    // The chain filters band r (= superblock row r) as soon as row r is decoded: the intra edge reads of row r + 1 come
    // from the unfiltered copy in edge_line (since 2026-11-13; before that deblocking of row r waited for row r + 1).
    localparam int NSBR = 1 << (FBY - 6);                 // superblock rows (64-pixel; a 128 superblock counts as two entries' worth of mi rows)
    logic [4:0]  sb_shift;                                // log2(mi rows per superblock row)
    logic        seq_active, rows_seen;
    // frame geometry and stage enables follow the live header (the host loads it with the first tile, after frame_start)
    assign n_rows = SBW'((hdr_y.mi_rows + (MIW'(1) << sb_shift) - MIW'(1)) >> sb_shift);
    logic        fc_cdef_on;
    assign fc_cdef_on = hdr_y.enable_cdef && !hdr_y.coded_lossless && !hdr_y.allow_intrabc;
    logic        sb_pop; logic [SBW-1:0] sb_pop_row;
    assign sb_shift = hdr_y.sb128 ? 5'd5 : 5'd4;
    // A superblock event held back from the reconstruction stage by the window (mih_sb, above) still marks the end
    // of the previous row once reconstruction has finished its last block: the hold waits for a flush that waits
    // for the filter that waits for this row count (2026-10-14: a deadlock at the first held row otherwise). The
    // real pop later finds the row already counted and counts nothing twice.
    assign sb_pop = ev_valid && (ev_kind == 2'd2) && (ev_pop || (mih_sb && !rc_busy));
    assign sb_pop_row = SBW'(ev_sb_r >> sb_shift);
    // ---- window frame memories (docs/picture-memory.md). flushed_cnt counts flush_done pulses this frame: rows 0 .. flushed_cnt - 1 are in
    // DRAM. Band r done makes row r - 1 final (the band's output ends 19 lines above the band's end). With the ring the flush is told of
    // strips, by rtl/pic_slots.sv, which also holds the chain when no slot is free; without it, of rows as they become final (rel_upto, rel_next).
    logic [SBW-1:0] rel_upto, rel_next, flushed_cnt, strip_col;      // strip_col: the 64-sample columns of row flushed_cnt whose strips are answered
    logic [SBW-1:0] rel_upto_c;
    function automatic logic [SBW-1:0] dec1(input logic [SBW-1:0] a); return (a == SBW'(0)) ? SBW'(0) : a - SBW'(1); endfunction
    // "the chain past q+1" with next = q+2 is a count of q+1 final rows: next-1; a finished frame releases every row
    assign rel_upto_c = (fc_next >= n_rows) ? n_rows : fc_flat ? fc_next : dec1(fc_next);
    // The counts are used a cycle late. Every input only grows within a frame (the stage cursors, the flushed count), so
    // a stale count is at most one row short: a hold lasts a cycle longer, a release comes a cycle later, nothing is
    // released or started early. At 100 MHz routed the header's mi_rows through n_rows, the minimum, the
    // hold compare and the event pop into row_cnt was 29 logic levels (-0.44 ns).
    // Cleared with the frame (a stale rel_upto from the previous frame released rows at the next frame's start), and the
    // frame-done test below uses the live rel_upto_c (with the registered one, rel_next matched it a cycle before the last
    // rows were released: the 2026-10-26 nightly flushed 49,152 of 61,440 bytes).
    always_ff @(posedge clk) begin
        if (rst || frame_start) begin fb2_free <= '0; fb2_cols <= '0; rel_upto <= '0; end
        else begin
            fb2_free <= flushed_cnt; rel_upto <= rel_upto_c;
            // up to 50 samples left of a strip's right edge go out with the next strip (rtl/pic_flush.sv): 100 luma columns in chroma
            fb2_cols <= (strip_col == '0) ? '0 : strip_col - ((ib_fault == 2) ? SBW'(0) : SBW'(2));
        end
    end
    logic fs_hold;
    assign ev_valid_rc = ev_valid && !fs_hold && !mih_sb;
    // what holds reconstruction from outside, and the read channel's traffic: counters behind the block FSM's unused
    // indices (PERF_SEL 32 + 23 .. 31), since the decoder's reset; conditions registered first
    logic [31:0] perf_top [0:8];
    logic [8:0]  perf_tc;
    always_ff @(posedge clk) begin
        perf_tc <= {ev_valid_rc && ev_pop && ev_kind == 2'd2,             // 63: superblock events popped, each once (sb_pop is up for every clock of a window hold)
                    (m_rf_axi_arvalid && !m_rf_axi_arready) || (m_rf2_axi_arvalid && !m_rf2_axi_arready),   // 62: reference fetch's read address waits for the memory (RCH2: on either channel)
                    m_axi_rvalid && m_axi_rready,                    // 61: the loaders' read beats (8 bytes each; reference fetch's 64-byte beats: PERF_SEL 64 + .., M_rf_beats)
                    m_axi_arvalid && !m_axi_arready,                 // 60: the loaders' read address waits for the memory
                    tile_row,                                        // 59: clocks of the tile rows, to tile_done (the engines' tile_busy ends
                                                                     //     while reconstruction still takes events from their stores: BUG-57)
                    fb2_hold && fc_pend,                             // 58: luma's CDEF may not start its next block column: no free slot in fb2 (the flush behind)
                    ev_valid && fs_hold,                             // 57: held by the frame-state sideband writer
                    1'b0,                                            // 56: nothing (until K60-266 the hold of the row store, whose places are the mode-info stores' now: 55)
                    mih_sb || (mih_nb && nb_valid)};                 // 55: the next superblock, or an early block of it, has no place in the mode-info stores and the row store yet
        if (rst) for (int i = 0; i < 9; i++) perf_top[i] <= 32'd0;
        else for (int i = 0; i < 9; i++) if (perf_tc[i]) perf_top[i] <= perf_top[i] + 32'd1;
        perf_val <= (perf_sel[6:5] == 2'b11) ? pace_val : (perf_sel[6:5] == 2'b01 && perf_sel[4:0] >= 5'd23) ? perf_top[4'(perf_sel[4:0] - 5'd23)] : rc_perf_val;
    end
    // the frame-state sideband writer taps the popped block events (docs/frame-state.md)
    if (FRAME_WIN > 0) begin : g_fsw
        frame_state_w #(.FBX(FBX), .SB128(SB128)) u_fsw (.clk, .rst, .hdr, .ihdr, .frame_start, .tile_done,
            .ev_pop(ev_valid_rc && ev_pop), .ev_kind, .ev_blk, .fs_hold,
            .fs_row_ready, .fs_row_idx, .fs_done, .fs_owed, .fs_rd_sel, .fs_rd_line, .fs_rd_beat, .fs_rd_buf, .fs_rd_data);
    end else begin : g_nofsw
        assign fs_hold = 1'b0; assign fs_row_ready = 1'b0; assign fs_row_idx = '0; assign fs_owed = 1'b0; assign fs_rd_data = '0;
    end
    // the window build's limit (docs/frame-memory.md; its formats are dec_host's business, which starts no other): at most
    // TE x TPE tile columns (a tile column spans every row, so a window of the full width could never release one unless every
    // column of the row is decoded at once: rtl/tile_engines.sv). And in every build a tile needs its frame: the chain
    // runs under the sequencer, so a tile started without frame_start would never be filtered. Sticky until the next
    // frame, so software sees it after the tile (which may well have deadlocked on a hold).
    logic win_unsup;
    always_ff @(posedge clk) begin
        if (rst || frame_start) win_unsup <= 1'b0;
        else if ((FRAME_WIN > 0) && tile_busy && (32'(n_tile_cols_q) > TE * TPE                          // more tile columns than lanes
                                                  || 32'(n_tile_cols_q) != ((eng_mask_q == '0) ? 32'd1 : 32'($countones(eng_mask_q))))) win_unsup <= 1'b1;   // or tile columns one after another: superblocks out of raster order
        else if (tile_busy && !seq_active) win_unsup <= 1'b1;
    end
`ifdef SYNTHESIS
    // the build without a window is a simulation harness: a block copy from a row the store has lost has no DRAM to come from
    if (FRAME_WIN == 0) begin : g_no_window
        $error("dec_top: FRAME_WIN = 0 is a simulation build only (docs/no-fb0.md)");
    end
    if (!RING) begin : g_no_ring
        $error("dec_top: a whole final picture on the chip (FRAME_URAM or FRAME_WIN2 = 0) is a simulation build only");
    end
    // a block copy's source is out of the chip before the copy that reads it may have to wait for it (docs/column-chain.md section 11)
    if (FRAME_WIN > 0 && SB_HOLD < 12) begin : g_few_places
        $error("dec_top: block copy needs SB_HOLD >= 12; fewer is for tests without it");
    end
`endif
    assign err = {pj_err, fsl_err, mem_err, mc_unsup, win_unsup, ts_ibc, ts_golomb};
`ifndef SYNTHESIS
    // dec_host starts no such frame (fmt_bad); a bench that does tests nothing the decoder has. (Looked at with a tile: a bench
    // may pulse frame_start before it loads the header.)
    always_ff @(posedge clk) if (!rst && tile_start && hdr_y.bit_depth != 4'd8 && hdr_y.bit_depth != 4'd10)
        $fatal(1, "dec_top: a frame of %0d bits: 8 and 10 only (K60-247)", hdr_y.bit_depth);
    always_ff @(posedge clk) if (!rst && tile_start && FRAME_WIN > 0 && ((hdr_y.sb128 && SB128 == 0) || (!hdr_y.mono && !(hdr_y.ssx && hdr_y.ssy))))
        $fatal(1, "dec_top: a format the window build has not (superblocks of 128: %b, mono %b, subsampling %b%b)", hdr_y.sb128, hdr_y.mono, hdr_y.ssx, hdr_y.ssy);
`endif
    logic row_rel;
    assign row_final = RING ? fb2_strip : row_rel;
    always_ff @(posedge clk) begin
        row_rel <= 1'b0;
        if (rst || frame_start) begin
            rel_next <= '0; flushed_cnt <= '0; strip_col <= '0;
        end else begin
            if (!RING && seq_active && rel_next < rel_upto) begin
                row_rel <= 1'b1; row_final_idx <= rel_next; rel_next <= rel_next + SBW'(1);
            end
            if (flush_done) flushed_cnt <= flushed_cnt + SBW'(1);
            if ((flush_done && ib_fault != 3) || !fc_flat) strip_col <= '0; else if (fl_strip_done) strip_col <= strip_col + SBW'(FL_STRIP / 64);
        end
    end
    // Row fc_next reconstructed (every tile column: one merged stream), for the build without a window. A window build goes by the marker
    // below, which is ahead of the row only when all of it is done.
    logic row_dec;
    if (FRAME_WIN == 0) begin : g_row_cnt
        logic [7:0]  row_cnt [0:NSBR-1];
        logic [SBW-1:0] tile_row_prev; logic tile_row_valid;
        logic [7:0]  n_pass;                                // tile columns a pass of the reconstruction stream stands for: the
        assign n_pass = (eng_mask_q == '0) ? 8'd1 : 8'($countones(eng_mask_q));   // lanes of the tile row (one, when tiles come one at a time)
        assign row_dec = (fc_next >= n_rows) || (row_cnt[(FBY - 6)'(fc_next)] >= 8'(n_tile_cols_q));
        always_ff @(posedge clk)
            if (rst || frame_start) begin
                tile_row_valid <= 1'b0;
                for (int i = 0; i < NSBR; i++) row_cnt[i] <= 8'd0;
            end else if (seq_active) begin                  // row completion per tile
                if (sb_pop) begin
                    if (tile_row_valid && sb_pop_row != tile_row_prev) row_cnt[(FBY - 6)'(tile_row_prev)] <= row_cnt[(FBY - 6)'(tile_row_prev)] + n_pass;
                    tile_row_prev <= sb_pop_row; tile_row_valid <= 1'b1;
                end
                if (tile_done && tile_row_valid) begin row_cnt[(FBY - 6)'(tile_row_prev)] <= row_cnt[(FBY - 6)'(tile_row_prev)] + n_pass; tile_row_valid <= 1'b0; end
            end
    end else begin : g_no_row_cnt
        assign row_dec = (fc_next >= n_rows) || (sbm_row > fc_next);
    end
    // the band's mode-info rows, and whether it can start: its row decoded, the stores' writes settled, a free slot in fb2
    logic [MIW-1:0] sbm_early;                               // +sh_fault=6 (simulation): the marker one superblock early, must stop at the check of late writes
    logic fc_lim_all; logic [MIW-1:0] fc_lim_col;            // of the chain's band
    sb_marker #(.NBQ(NBQ)) u_sbm (.clk, .rst(rst || frame_start), .sb128(hdr_y.sb128), .mi_cols(hdr_y.mi_cols), .sb_start(ev_valid_rc && ev_pop && ev_kind == 2'd2), .sb_r(MIW'(ev_sb_r)), .sb_c(MIW'(ev_sb_c)),
        .rows_end(tile_done), .blk_take(u_rc_blk_take), .blk_slot(nb_slot), .blk_c(MIW'(nb_blk.c)), .ready(u_rc_ready), .mi_busy(mi_blk_busy || mi_tx_busy), .done_row(sbm_row), .done_col(sbm_col));
    always_ff @(posedge clk) begin fc_lim_all <= (FRAME_WIN == 0) || (sbm_row > fc_next); fc_lim_col <= (sbm_row == fc_next) ? sbm_col + sbm_early : '0; end
`ifdef SYNTHESIS
    assign sbm_early = '0;
`else
    assign sbm_early = (u_rs.sh_fault == 6) ? (MIW'(1) << sb_shift) : '0;
`endif
    logic fc_ok;
    always_comb begin
        fc_row_first = MIW'(fc_next) << sb_shift; fc_row_last = (MIW'(fc_next + SBW'(1)) << sb_shift) - MIW'(1);
        if (fc_row_last >= hdr_y.mi_rows) fc_row_last = hdr_y.mi_rows - MIW'(1);
        // (window builds: with its first superblock, and lf_feed waits for the others; whole-picture builds may decode tile
        // columns one after the other, so there a band waits for all of its row)
        fc_ok = (fc_next < n_rows) && fb2_closed && ((FRAME_WIN > 0) ? (sbm_row > fc_next || (sbm_row == fc_next && sbm_col != '0))
                                                                   : (row_dec && !mi_blk_busy && !mi_tx_busy));
    end
    always_ff @(posedge clk) begin
        fc_go <= 1'b0; frame_done <= 1'b0;
        if (rst) begin
            seq_active <= 1'b0; frame_busy <= 1'b0; frame_done_lvl <= 1'b0; rows_seen <= 1'b0;
            fc_pend <= 1'b0; fc_next <= SBW'(0);
        end else if (frame_start) begin
            seq_active <= 1'b1; frame_busy <= 1'b1; frame_done_lvl <= 1'b0;
            fc_pend <= 1'b0; fc_next <= SBW'(0);
            rows_seen <= 1'b0;
        end else if (seq_active) begin
            if (sb_pop) rows_seen <= 1'b1;
            // the chain's bands
            if (!fc_pend && !fc_busy && fc_ok) begin fc_go <= 1'b1; fc_pend <= 1'b1; end
            if (fc_pend && fc_done) begin fc_pend <= 1'b0; fc_next <= fc_next + SBW'(1); end
            // frame done: every band filtered, every row (strip) released (the flush queue sees them all)
            if (rows_seen && !tile_busy && (fc_next >= n_rows) && !fc_pend && (RING ? fb2_closed : rel_next == rel_upto_c && rel_upto == rel_upto_c)) begin
                seq_active <= 1'b0; frame_busy <= 1'b0; frame_done <= 1'b1; frame_done_lvl <= 1'b1;
            end
        end
    end

    // ================================================================ the streaming filter chain
    // Band r = superblock row r, started by the sequencer's fc_go when row r is reconstructed. The chain reads the row's
    // 4x4 blocks from its row store (a mirror of reconstruction's writes), the mode info from three stores written
    // alike (its planes read at the same time), and writes the final line segments into fb2. The band's
    // output ends 19 lines above the band's end, so row r - 1 is final when band r is done (rel_upto_c).
    logic [2:0]            fc_lf_on;
    logic                  fcb_busy, fcb_done, fc_ovf, fc_dn_l;
    logic [2:0]            bk_hold;                          // reconstruction has the bank: the chain asks again
    logic [2:0]            bk_re; assign fc_bk_re = bk_re;      // lf_feed reads a block and its mode info together
    logic [2:0][5:0]       bk_row;
    logic [2:0][FCW-1:0]   bk_col;
    logic [2:0][16*PW-1:0] bk_data;
    mi_lf_t [2:0]          fc_rd_info;
    logic [2:0][4:0]       fc_txr_sz;
    lr_unit_t [2:0]        fc_lrr_rec;
    logic                  lf_frame_on;
    always_comb begin
        lf_frame_on = (lh_c[0].level[5:0] != 6'd0) || (lh_c[0].level[11:6] != 6'd0);                // 7.14.1
        fc_lf_on = {lf_frame_on && (lh_c[0].level[23:18] != 6'd0), lf_frame_on && (lh_c[0].level[17:12] != 6'd0), lf_frame_on};
        fc_n_blk = 6'(fc_row_last - fc_row_first + MIW'(1));
        fc_y0[0] = FBY'({fc_row_first, 2'b00});
        fc_y0[1] = FBY'({fc_row_first >> hdr_y.ssy, 2'b00});
        fc_y0[2] = fc_y0[1];
    end
    // plane 0 reads the store u_mi above; planes 1 and 2 have one each, written by the same requests
    assign fc_rd_info[0] = rd_info; assign fc_txr_sz[0] = txr_sz;
    assign fc_lrr_rec[0] = lrr_rec;
    for (genvar p = 1; p < 3; p++) begin : g_mi
        // (the busy flags and the CDEF index of these two stores are plane 0's: left open)
        mi_store #(.PL(p), .SUB(FRAME_WIN > 0 ? 1 : 0), .SLW(MI_SLW), .LRR(MI_LRR), .LRC(FBX - 6)) u_mi (.clk, .rst, .sb128(hdr_y.sb128), .blk_slot(mi_blk_slot), .tx_slot(mi_tx_slot), .rd_slot(fc_rd_slot[p]), .cd_slot('0), .dlf_multi(lh_c[p].delta_lf_multi),
            .blk_we(mi_blk_we), .blk_r(mi_blk_r), .blk_c(mi_blk_c), .blk_bw4(mi_blk_bw4), .blk_bh4(mi_blk_bh4), .blk_data(mi_blk_data), .blk_busy(),
            .tx_we(mi_tx_we), .tx_plane(mi_tx_plane), .tx_row(mi_tx_row), .tx_col(mi_tx_col), .tx_w4(mi_tx_w4), .tx_h4(mi_tx_h4), .tx_sz(mi_tx_sz), .tx_busy(),
            .rd_re(fc_bk_re[p]), .rd_row(fc_rd_row[p]), .rd_col(fc_rd_col[p]), .rd_info(fc_rd_info[p]), .rd_cdef(),
            .txr_row(fc_txr_row[p]), .txr_col(fc_txr_col[p]), .txr_sz(fc_txr_sz[p]),
            .cd_clr(1'b0), .cd_we(1'b0), .cd_mask(4'd0), .cd_idx(3'd0),
            .lr_we(lr_done), .lr_rec, .lrr_re(fc_lrr_re[p]), .lrr_row(fc_lrr_row[p]), .lrr_col(fc_lrr_col[p]), .lrr_rec(fc_lrr_rec[p]));
    end
    // (the window build is 4:2:0 only: its chroma planes need half the rows and half the columns)
`ifndef SYNTHESIS
    logic [MIW-1:0] rs_row0;
    always_ff @(posedge clk) rs_row0 <= fc_row_first;
    logic [15:0] sh_stale; logic sh_lost, sh_late;                          // the comparison below
`endif
    // reconstruction's reads, answered by the row store too (K60-254); in this step the data goes to the comparison only
    logic rs_kill;
    assign rs_kill = el_sel1
`ifndef SYNTHESIS
        && (u_rs.sh_fault != 3)
`endif
        ;
    logic [PW-1:0] rs_rdata; logic [4*PW-1:0] rs_rdata4; logic [16*PW-1:0] rs_rdata16;
    fc_rstore #(.FBX(FBX), .FBY(FBY), .CW(FCW), .SLW(MI_SLW), .WHOLE(FRAME_WIN == 0), .SUB(FRAME_WIN > 0)) u_rs (.clk, .sb128(hdr_y.sb128), .ssx(hdr_y.ssx), .ssy(hdr_y.ssy), .wbase(rs_wbase),
        .we(w_rc_we), .be(w_rc_be), .wplane(w_rc_pl), .wx(w_rc_x), .wy(w_rc_y), .wdata(w_rc_d),
        .we_c(fb4c_we), .be_c(fb4c_be), .wplane_c(fb4c_plane), .wx_c(fb4c_x), .wy_c(fb4c_y), .wdata_c(fb4c_wdata), .we_d(fb4d_we), .wx_d(fb4d_x), .wdata_d(fb4d_wdata),
        .we16(fb16_we), .be16(fb16_be), .wplane16(fb16_plane), .wx16(fb16_x), .wy16(fb16_y), .wdata16(fb16_wdata),
        .bk_re, .bk_row, .bk_col, .bk_slot(fc_rd_slot), .bk_data, .bk_hold
        , .rc_re(fb_re), .rc_r16(fb_r16), .rc_ph(fb_ph), .rc_col(fb_col), .rc_rcol(fb_rcol), .rc_plane(fb_plane), .rc_x(fb_x), .rc_y(fb_y), .rc_kill(rs_kill), .rc_rdata(rs_rdata), .rc_rdata4(rs_rdata4), .rc_rdata16(rs_rdata16)
`ifndef SYNTHESIS
        , .row0(rs_row0), .sh_took({u_fc.g_p[2].u_pl.u_feed.issue, u_fc.g_p[1].u_pl.u_feed.issue, u_fc.g_p[0].u_pl.u_feed.issue}), .sh_clr(rst || frame_start), .rc_lost(sh_lost), .sh_stale, .sh_late
`endif
        );
    assign fb_rdata = rs_rdata; assign fb_rdata4 = rs_rdata4; assign fb_rdata16 = rs_rdata16;
`ifndef SYNTHESIS
    // K60-245 shadow (simulation only): every read of the row store answered by the reference fb0 too and compared, sample by sample of
    // those the reader uses; and the counts the design note needs. Readers: recon_top sh_kind; 1 = an edge read edge_line answers.
    localparam string SHN [6] = '{"edge", "edge_line", "cfl", "add", "ibc", "blend"};
    logic         sh2_lost;                          // the chain had the bank: no data
    logic         sh1_v, sh2_v, sh1_r16, sh2_r16; logic [2:0] sh1_k, sh2_k; logic [15:0] sh1_be, sh2_be; logic [1:0] sh1_xp, sh2_xp;
    logic [SBW-1:0] sh1_row, sh2_row, sh_cur, sh1_cur, sh2_cur; logic [1:0] sh1_pl; logic [FBX-1:0] sh1_x, sh2_x; logic [FBY-1:0] sh1_y, sh2_y;
    logic [16*PW-1:0] sh_ref, sh_data; int sh_back;
    // clocks in which the chain had a block to ask for and gave the bank to reconstruction: any plane, all frames (the bench prints it), and by plane in this frame
    int bk_waits, bk_wf [4], bk_run [3], bk_max [3]; logic [2:0] bk_gave; initial bk_waits = 0;
    for (genvar p = 0; p < 3; p++) begin : g_gave
        assign bk_gave[p] = bk_hold[p] && bk_re[p];
        always_ff @(posedge clk) if (rst || frame_start) bk_wf[p] <= 0; else if (bk_gave[p]) bk_wf[p] <= bk_wf[p] + 1;
        always_ff @(posedge clk) begin                       // the longest wait of one request
            bk_run[p] <= (rst || !bk_gave[p]) ? 0 : bk_run[p] + 1;
            if (rst || frame_start) bk_max[p] <= 0; else if (bk_gave[p] && bk_run[p] + 1 > bk_max[p]) bk_max[p] <= bk_run[p] + 1;
        end
    end
    always @(posedge clk) if (!rst && |bk_gave) bk_waits <= bk_waits + 1;
    always_ff @(posedge clk) begin
        if (rst || frame_start) bk_wf[3] <= 0; else if (|bk_gave) bk_wf[3] <= bk_wf[3] + 1;
        if (frame_done) $display("[bank] frame: the chain gave the row store's bank to reconstruction in %0d clocks (Y %0d, U %0d, V %0d), longest wait %0d %0d %0d", bk_wf[3], bk_wf[0], bk_wf[1], bk_wf[2], bk_max[0], bk_max[1], bk_max[2]);
    end
    int sh_nou [6], sh_n [6], sh_smp [6], sh_b1 [6], sh_b2 [6], sh_bad [6], sh_cf [6], sh_ahead, sh_nlate, sh_nbk, sh_clk;
    assign sh_back = 32'(sh2_cur) - 32'(sh2_row);
    always_comb begin
        sh_ref = sh2_r16 ? fb0_rdata16 : ((16*PW)'(fb0_rdata4) << (4*PW * sh2_xp));
        sh_data = sh2_r16 ? rs_rdata16 : ((16*PW)'(rs_rdata4) << (4*PW * sh2_xp));
    end
    always_ff @(posedge clk) begin
        if (rst || frame_start) begin
            sh_nou <= '{default: 0}; sh_n <= '{default: 0}; sh_smp <= '{default: 0}; sh_b1 <= '{default: 0}; sh_b2 <= '{default: 0}; sh_bad <= '{default: 0};
            sh_cf <= '{default: 0}; sh_ahead <= 0; sh_nlate <= 0; sh_nbk <= 0; sh_cur <= '0; sh_clk <= 0;
        end else sh_clk <= sh_clk + 1;
        if (rst) begin sh1_v <= 1'b0; sh2_v <= 1'b0; end
        else begin
            if (ev_valid_rc && ev_pop && ev_kind == 2'd2) sh_cur <= sb_pop_row;
            sh1_v <= fb_re; sh1_k <= (u_rc.sh_kind == 3'd0 && fb_edge && u_el.is_last(fb_plane, fb_y)) ? 3'd1 : u_rc.sh_kind; sh1_be <= u_rc.sh_be; sh1_r16 <= fb_r16; sh1_xp <= fb_x[3:2]; sh1_pl <= fb_plane;
            sh1_row <= SBW'(fb_y >> ((hdr_y.sb128 ? 7 : 6) - 32'((fb_plane != 2'd0) && hdr_y.ssy))); sh1_cur <= sh_cur; sh1_x <= fb_x; sh1_y <= fb_y;
            sh2_v <= sh1_v; sh2_lost <= sh_lost; sh2_k <= sh1_k; sh2_be <= sh1_be; sh2_r16 <= sh1_r16; sh2_xp <= sh1_xp; sh2_row <= sh1_row; sh2_cur <= sh1_cur; sh2_x <= sh1_x; sh2_y <= sh1_y;
            if (sh1_v) begin
                if (sh1_k > 3'd5) $fatal(1, "[nofb0] a read of the frame memory by nobody on the list (x %0d y %0d)", sh1_x, sh1_y);
                if (sh1_be == '0) sh_nou[sh1_k] <= sh_nou[sh1_k] + 1;
                if (sh_lost && sh1_be != '0) sh_cf[sh1_k] <= sh_cf[sh1_k] + 1;
                // the two readers never have one bank of a plane in the same clock: since K60-257 step B the chain works in reconstruction's own
                // row, and gives way by bk_hold (counted in bk_waits)
                if (sh_lost) $fatal(1, "[nofb0] t=%0t %s read x %0d y %0d plane %0d (row %0d): the filter chain reads the same bank of the row store", $time, SHN[sh1_k], sh1_x, sh1_y, sh1_pl, sh1_row);
                // a chip's memory gives anything for a word written in the clock of its read (K60-311). In the row store sram_1r1w stops on it; these reads are edge_line's
                if (sh1_k == 3'd1 && |(sh1_be[4 * sh1_xp +: 4] & u_el.clash)) $fatal(1, "[edge_line] t=%0t read x %0d y %0d plane %0d: a sample used is written in the clock of its read", $time, sh1_x, sh1_y, sh1_pl);
            end
            if (sh2_v && !frame_start) begin
                sh_n[sh2_k] <= sh_n[sh2_k] + 1; sh_smp[sh2_k] <= sh_smp[sh2_k] + $countones(sh2_be);
                if (sh2_be != '0) begin
                if (sh_back < 0) sh_ahead <= sh_ahead + 1;
                if (sh_back == 1) sh_b1[sh2_k] <= sh_b1[sh2_k] + 1;
                if (sh_back >= 2) sh_b2[sh2_k] <= sh_b2[sh2_k] + 1;
                end
                // the check that needs no second store: every sample used was written in this frame, for this superblock and line
                if (sh2_k != 3'd1 && |(sh2_be & sh_stale) && !$test$plusargs("sh_nofatal"))
                    $fatal(1, "[nofb0] t=%0t %s read x %0d y %0d (row %0d, reconstruction in row %0d): samples %h of %h overwritten or not yet written", $time, SHN[sh2_k], sh2_x, sh2_y, sh2_row, sh2_cur, sh2_be & sh_stale, sh2_be);
                if (sh2_k != 3'd1 && !sh2_lost && !sh2_r16 && rs_rdata !== rs_rdata4[PW * sh2_x[1:0] +: PW])
                    $fatal(1, "[nofb0] t=%0t %s read x %0d y %0d: the row store's one sample is not the group's", $time, SHN[sh2_k], sh2_x, sh2_y);
                if (sh2_k != 3'd1 && !sh2_lost)
                    for (int l = 0; l < 16; l++) if (sh2_be[l] && sh_ref[PW * l +: PW] !== sh_data[PW * l +: PW]) begin
                        sh_bad[sh2_k] <= sh_bad[sh2_k] + 1;
                        if (!$test$plusargs("sh_nofatal"))
                            $fatal(1, "[nofb0] t=%0t %s read x %0d y %0d lane %0d (row %0d, reconstruction in row %0d): fb0 %h, row store %h", $time, SHN[sh2_k], sh2_x, sh2_y, l, sh2_row, sh2_cur, sh_ref[PW * l +: PW], sh_data[PW * l +: PW]);
                    end
            end
            if (sh_late) sh_nlate <= sh_nlate + 1;
            if (sh_late && FRAME_WIN > 0) $fatal(1, "[nofb0] t=%0t a write into a block the filter chain has read (band %0d): the completion marker came early", $time, fc_next);
            if (|bk_re) sh_nbk <= sh_nbk + 1;
        end
        if (frame_done) begin
            $display("[nofb0] frame: sb128 %0d ibc %0d %0dx%0d, %0d clocks; chain reads in %0d clocks; writes behind the chain %0d; reads ahead of the row %0d",
                     hdr_y.sb128, hdr_y.allow_intrabc, 32'(hdr_y.mi_cols) * 4, 32'(hdr_y.mi_rows) * 4, sh_clk, sh_nbk, sh_nlate, sh_ahead);
            if (hdr_y.allow_intrabc)
                $display("[ibc] since the reset: %0d copies, plane fetches %0d on the chip, %0d DRAM, %0d both; loader: %0d samples in %0d reads; copies' clocks %0d: before it %0d, set-up %0d, waits for ref_fetch %0d, loader %0d, the other one %0d, queue or buffer %0d, last runs %0d, taken %0d, a row not in DRAM yet %0d; strips from the oldest superblock in the store %0d, from DRAM though one older %0d",
                         u_rc.ib_blk, u_rc.ib_n[0], u_rc.ib_n[1], u_rc.ib_n[2], u_rc.ib_smp, u_rc.ib_rd, u_rc.ib_all, u_rc.ib_st[0], u_rc.ib_st[1], u_rc.ib_st[2], u_rc.ib_st[3], u_rc.ib_st[4], u_rc.ib_st[5], u_rc.ib_st[6], u_rc.ib_st[7], u_rc.ib_st[8], u_rc.ib_far[0], u_rc.ib_far[1]);
            for (int k = 0; k < 6; k++) if (sh_n[k] != 0)
                $display("[nofb0]   %s: %0d reads (%0d of nothing used), %0d samples used; from the row above %0d, more rows above %0d; differ %0d; chain in the same bank %0d",
                         SHN[k], sh_n[k], sh_nou[k], sh_smp[k], sh_b1[k], sh_b2[k], sh_bad[k], sh_cf[k]);
        end
    end
`endif
    logic [2:0] bk_hold_c;
`ifdef SYNTHESIS
    assign bk_hold_c = bk_hold;
`else
    // +sh_fault=5: the chain does not give way (the check above must stop it). +bk_slow=n (simulation): the chain's reads pause in n of 16 of the
    // 64-clock stretches, so that it is the slow side and reconstruction waits for places in the mode-info stores (bin/sb_hold.sh); +bk_slow_c=n: chroma's alone
    int bk_slow, bk_slow_c; logic bk_pause, bk_pause_c; logic [5:0] bk_t;
    initial begin if (!$value$plusargs("bk_slow=%d", bk_slow)) bk_slow = 0; if (!$value$plusargs("bk_slow_c=%d", bk_slow_c)) bk_slow_c = 0; end
    always_ff @(posedge clk) if (rst) begin bk_t <= '0; bk_pause <= 1'b0; bk_pause_c <= 1'b0; end else begin bk_t <= bk_t + 6'd1; if (bk_t == '1) begin bk_pause <= $urandom_range(15) < bk_slow; bk_pause_c <= $urandom_range(15) < bk_slow_c; end end
    assign bk_hold_c = (u_rs.sh_fault == 5) ? 3'b0 : bk_hold | {{2{bk_pause || bk_pause_c}}, bk_pause};
`endif
    fc_top #(.NBMAX(32), .CW(FCW), .SUB(FRAME_WIN > 0 ? 1 : 0), .SLW(MI_SLW)) u_fc (.clk, .rst, .hdr(hdr_y), .lh(lh_c), .ch(ch_c), .lf_on(fc_lf_on), .cdef_on(fc_cdef_on),
        .band_start(fc_go), .row0(fc_row_first), .n_blk(fc_n_blk), .first_band(fc_next == SBW'(0) || fc_flat), .last_band(fc_next + SBW'(1) >= n_rows || fc_flat), .lim_all(fc_lim_all), .lim_col(fc_lim_col), .cd_col_y, .cd_hold_y(fb2_hold),
        .busy(fcb_busy), .band_done(fcb_done), .err_ovf(fc_ovf),
        .bk_re, .bk_row, .bk_col, .bk_data, .bk_hold(bk_hold_c),
        .rd_row(fc_rd_row), .rd_col(fc_rd_col), .rd_base(fc_rd_base), .rd_slot(fc_rd_slot), .rd_info(fc_rd_info), .txr_row(fc_txr_row), .txr_col(fc_txr_col), .txr_sz(fc_txr_sz),
        .rd_cdef, .sb_read(fc_sb_read),
        .lrr_re(fc_lrr_re), .lrr_row(fc_lrr_row), .lrr_col(fc_lrr_col), .lrr_rec(fc_lrr_rec),
        .out_valid(fc_out_valid), .out_line(fc_out_line), .out_n4(fc_out_n4), .out_col(fc_out_col), .out_y(fc_out_y));
    // the stage is done for the sequencer when the band is and its last segments are in fb2
    always_ff @(posedge clk) begin
        fc_done <= 1'b0;
        if (rst || frame_start) fc_dn_l <= 1'b0;
        else begin
            if (fcb_done) fc_dn_l <= 1'b1;
            if (fc_dn_l && !ring_busy) begin fc_dn_l <= 1'b0; fc_done <= 1'b1; end
        end
    end
    assign fc_busy = fcb_busy || fc_dn_l || ring_busy;
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && fc_ovf) $error("[chain] a line was dropped at a FIFO");
`endif
    // tile_done once the syntax is finished and the reconstruction stage has drained
    logic done_pend;
    always_ff @(posedge clk) begin
        tile_done <= 1'b0;
        if (rst) begin done_pend <= 1'b0; tile_done_lvl <= 1'b0; tile_row <= 1'b0; perf_syn_stall <= 32'd0; perf_rec_idle <= 32'd0; end
        else begin
            if (tile_start) begin tile_done_lvl <= 1'b0; tile_row <= 1'b1; perf_syn_stall <= 32'd0; perf_rec_idle <= 32'd0; end
            else begin
                if ((tx_done && !tx_ack) || cq_wait) perf_syn_stall <= perf_syn_stall + 32'd1;   // queue full, or no room in the coefficient store
                if (tile_busy && !ev_valid && !rc_busy) perf_rec_idle <= perf_rec_idle + 32'd1;   // nothing queued
            end
            if (ts_done) done_pend <= 1'b1;
            if ((done_pend || ts_done) && !rc_busy && !ev_valid) begin done_pend <= 1'b0; tile_done <= 1'b1; tile_done_lvl <= 1'b1; tile_row <= 1'b0; end
        end
    end
    // ---- decode-progress trace for tools/vis_render.py: +vis=<file> (docs/vis-trace.md). Simulation only. ----
`ifdef VERILATOR
    int          vis_fd = 0;
    string       vis_path;
    logic [63:0] vis_cyc;
    initial begin
        if ($value$plusargs("vis=%s", vis_path)) vis_fd = $fopen(vis_path, "w");
    end
    always_ff @(posedge clk) begin
        if (rst || frame_start) vis_cyc <= 64'd0; else vis_cyc <= vis_cyc + 64'd1;
        if (vis_fd != 0 && !rst) begin
            if (tx_ack)
                $fwrite(vis_fd, "T %0d %0d %0d %0d %0d %0d\n", vis_cyc, tx_rec.plane, tx_rec.x, tx_rec.y,
                        blk_tables_pkg::tx_width(tx_rec.txsz), blk_tables_pkg::tx_height(tx_rec.txsz));
            if (fc_pend && fc_done)
                $fwrite(vis_fd, "F %0d L %0d %0d\n", vis_cyc, 32'(fc_row_first) * 4, 32'(fc_row_last) * 4 + 3);
            if (frame_done)
                $fwrite(vis_fd, "E %0d\n", vis_cyc);
        end
    end
`endif
`ifndef SYNTHESIS
    // The mode-info stores' places, checked apart from the rule above: who owns each, by raster number, given at a start. Every write must
    // find its superblock in its place, a start may only take a place every plane is done with, and every read of the chain must
    // find the superblock it is reading. At the end of a frame: the most places in use, the clocks starts were held, and how far
    // CDEF was behind lf_feed. A decoder in which nothing moves for 200,000 clocks although a superblock is held has stopped.
    logic [2:0] fc_issue;
    assign fc_issue = {u_fc.g_p[2].u_pl.u_feed.issue, u_fc.g_p[1].u_pl.u_feed.issue, u_fc.g_p[0].u_pl.u_feed.issue};
    if (FRAME_WIN > 0) begin : g_mih_chk
        int own [1 << MI_SLW];
        int sw, places, n_st, n_rd [3], occ_max, held_s, held_e, n_rows_ck, still;
        function automatic int num(input logic [MIW-1:0] r, input logic [MIW-1:0] c); return int'(r >> mih_sh) * sw + int'(c >> mih_sh); endfunction
        task automatic chk_w(input logic [1:0] pl, input logic [FBX-1:0] x, input logic [FBY-1:0] y);
            automatic int n = num(MIW'(y >> 2) << ((pl != 2'd0) && hdr_y.ssy), MIW'(x >> 2) << ((pl != 2'd0) && hdr_y.ssx));
            if (own[n % places] != n && !u_rs.chk_off[0]) $fatal(1, "[row store] a sample of superblock %0d written (plane %0d, x %0d, y %0d), its place holds %0d", n, pl, x, y, own[n % places]);
        endtask
        always_comb begin
            sw = (int'(hdr_y.mi_cols) + (1 << mih_sh) - 1) >> mih_sh;
            places = hdr_y.sb128 ? (1 << (MI_SLW - 2)) : (1 << MI_SLW);
        end
        always_ff @(posedge clk) begin
            if (rst || frame_start) begin
                for (int i = 0; i < (1 << MI_SLW); i++) own[i] <= -1;
                n_st <= 0; occ_max <= 0; held_s <= 0; held_e <= 0; n_rows_ck <= 0; still <= 0;
                for (int p = 0; p < 3; p++) n_rd[p] <= 0;
            end else if (seq_active && !win_unsup) begin               // (a frame the build refuses may do anything; the host gives it up)
                if (mih_start) begin
                    if (num(mih_r, mih_c) != n_st) $fatal(1, "[mi_store] superblock %0d started, %0d expected (raster order)", num(mih_r, mih_c), n_st);
                    for (int p = 0; p < (hdr_y.mono ? 1 : 3); p++)
                        if (own[n_st % places] >= n_rd[p] && !u_rs.chk_off[0]) $fatal(1, "[mi_store] superblock %0d takes the place of %0d, plane %0d has read %0d superblocks", n_st, own[n_st % places], p, n_rd[p]);
                    own[n_st % places] <= n_st; n_st <= n_st + 1;
                    if (n_st + 1 - n_rd[0] > occ_max) occ_max <= n_st + 1 - n_rd[0];
                end
                if (mi_blk_we && own[int'(mi_blk_slot) % places] != num(mi_blk_r, mi_blk_c) && !u_rs.chk_off[0]) $fatal(1, "[mi_store] block of superblock %0d written, its place holds %0d", num(mi_blk_r, mi_blk_c), own[int'(mi_blk_slot) % places]);
                if (mi_tx_we && own[int'(mi_tx_slot) % places] != num(mih_tr, mih_tc) && !u_rs.chk_off[0]) $fatal(1, "[mi_store] transform block of superblock %0d written, its place holds %0d", num(mih_tr, mih_tc), own[int'(mi_tx_slot) % places]);
                if (mi_cd_clr && int'(mi_cd_slot) % places != n_st % places) $fatal(1, "[mi_store] cdef_idx of superblock %0d cleared in place %0d", n_st, mi_cd_slot);
                if (mi_cd_we && !mi_cd_clr && own[int'(mi_cd_slot) % places] != num(MIW'(mi_cd_row64) << 4, MIW'(mi_cd_col64) << 4)) $fatal(1, "[mi_store] cdef_idx of superblock %0d written, its place holds %0d", num(MIW'(mi_cd_row64) << 4, MIW'(mi_cd_col64) << 4), own[int'(mi_cd_slot) % places]);
                for (int p = 0; p < 3; p++) begin
                    if (fc_issue[p] && own[int'(fc_rd_slot[p]) % places] != num(fc_rd_row[p], fc_rd_col[p]) && !u_rs.chk_off[0]) $fatal(1, "[mi_store] plane %0d reads superblock %0d, its place holds %0d", p, num(fc_rd_row[p], fc_rd_col[p]), own[int'(fc_rd_slot[p]) % places]);
                    if (fc_sb_read[p]) n_rd[p] <= n_rd[p] + 1;
                end
                // the row store has the same places: every sample goes to one that its superblock holds, so none goes to one the chain still reads,
                // whatever the value written
                if (w_rc_we) chk_w(w_rc_pl, w_rc_x, w_rc_y);
                if (fb4c_we) chk_w(fb4c_plane, fb4c_x, fb4c_y);
                if (fb4d_we) chk_w(fb4c_plane, fb4d_x, fb4c_y);
                if (fb16_we) chk_w(fb16_plane, fb16_x, fb16_y);
                // what wbase's four rows rest on: no prediction of the row before is open when a row starts. Two reasons, either is enough: the arbiter goes to
                // the next row only with reconstruction idle (tile_engines: advance), and a row's first superblock starts at the head of its queue (rec_fifo passes
                // a start of the same row only), behind a transform event of every block before it, which waits for the block's prediction. Plant: +f1_fault=8
                if (mih_start && (mih_c >> mih_sh) == '0)
                    begin n_rows_ck <= n_rows_ck + 1; for (int s = 0; s < NBQ; s++) if (!u_rc_ready[s]) $fatal(1, "[row store] superblock row %0d started, the prediction of block slot %0d is open", mih_r >> mih_sh, s); end
                if (mih_sb) held_s <= held_s + 1;
                if (mih_nb && nb_valid) held_e <= held_e + 1;
                still <= (mih_start || fc_issue != 3'd0 || flush_done || !(mih_sb || mih_nb)) ? 0 : still + 1;
                if (still == 200000) $fatal(1, "[mi_store] STANDSTILL: superblock %0d is held, read %0d %0d %0d, marker %0d/%0d", n_st, n_rd[0], n_rd[1], n_rd[2], sbm_row, sbm_col);
            end
            if (frame_done) $display("[mi_store] t=%0t frame: at most %0d superblocks started and not read (luma), %0d allowed; clocks held at a start %0d, before an early block %0d; CDEF at most %0d columns behind; %0d rows started, each with every prediction in",
                                     $time, occ_max, hdr_y.sb128 ? SB_HOLD : 4 * SB_HOLD, held_s, held_e, u_fc.g_p[0].u_pl.g_ci.u_ci.lag_max, n_rows_ck);
        end
    end
    always_ff @(posedge clk) if (!rst && lr_done && (32'(lr_rec.unit_row) >> MI_LRR) != 32'd0) $fatal(1, "[mi_store] restoration unit row %0d outside the store", lr_rec.unit_row);
    time trace_last_rc_w;                                                           // window trace (simulation only)
    always_ff @(posedge clk) if (w_rc_we) trace_last_rc_w <= $time;
    always_ff @(posedge clk) if (FRAME_WIN > 0 && !rst) begin                      // window trace (simulation only)
        if (fc_pend && fc_done) $display("[win] t=%0t band done row %0d (n_rows %0d) rel_upto->%0d", $time, fc_next, n_rows, (fc_next + SBW'(1) >= n_rows) ? n_rows : fc_next);
        if (row_final && !RING) $display("[win] t=%0t row_final %0d", $time, row_final_idx);
        if (row_final && RING) $display("[win] t=%0t strip final", $time);
        if (flush_done) $display("[win] t=%0t flush_done (flushed_cnt -> %0d)", $time, flushed_cnt + 1);
        if (frame_done) $display("[win] t=%0t frame_done rel_next %0d rel_upto %0d", $time, rel_next, rel_upto);
        if (frame_start) $display("[win] t=%0t frame_start n_rows %0d", $time, n_rows);
        if (fc_go) $display("[win] t=%0t band start row %0d MI rows %0d..%0d (hdr_y.mi_rows %0d, tile_busy %0d rc_busy %0d marker %0d/%0d, last recon fb0 write t=%0t)", $time, fc_next,
                            fc_row_first, fc_row_last, hdr_y.mi_rows, tile_busy, rc_busy, sbm_row, sbm_col, trace_last_rc_w);
        if (tile_done) $display("[win] t=%0t tile_done (rc_busy %0d, last recon fb0 write t=%0t)", $time, rc_busy, trace_last_rc_w);
        if (sb_pop) $display("[win] t=%0t sb_pop row %0d", $time, sb_pop_row);
    end
    // the chain's pace inside the decoder (simulation only): the clocks of every band, and at frame_done how long the
    // chain worked, waited for a decoded row or for a slot in fb2, and how long reconstruction stood held, by cause
    int rate_band_t, rate_busy, rate_bands, rate_hold_fc, rate_wait_row, rate_frame;
    always_ff @(posedge clk) begin
        if (rst || frame_start) begin
            rate_busy <= 0; rate_bands <= 0; rate_hold_fc <= 0; rate_wait_row <= 0; rate_frame <= 0; rate_band_t <= 0;
        end else if (seq_active) begin
            rate_frame <= rate_frame + 1;
            rate_band_t <= fc_go ? 0 : rate_band_t + 1;
            if (fc_pend) rate_busy <= rate_busy + 1;
            if (!fc_pend && !fc_busy && (fc_next < n_rows)) begin
                if (!row_dec) rate_wait_row <= rate_wait_row + 1;
            end
            if (fc_pend && fb2_hold) rate_hold_fc <= rate_hold_fc + 1;
            if (fc_pend && fc_done) begin
                rate_bands <= rate_bands + 1;
                $display("[rate] t=%0t band %0d: %0d clocks, %0d x %0d luma samples", $time, fc_next, rate_band_t + 1,
                         32'(hdr_y.mi_cols) * 4, (32'(fc_row_last) - 32'(fc_row_first) + 1) * 4);
            end
        end
        if (frame_done) $display("[rate] t=%0t frame: %0d clocks; chain busy %0d in %0d bands, waiting for a decoded row %0d, held by fb2 %0d",
                                 $time, rate_frame, rate_busy, rate_bands, rate_wait_row, rate_hold_fc);
    end
    // heartbeat (simulation only): the sequencer's state every 2^18 cycles while a frame is active, so a stalled twin
    // shows which stage is waiting for what (and whether simulated time still advances at all)
    int trace_hb;
    always_ff @(posedge clk) if (FRAME_WIN > 0 && !rst) begin
        trace_hb <= frame_start ? 0 : trace_hb + 1;
        if (seq_active && trace_hb[17:0] == 18'd0)
            $display("[win] t=%0t hb: tile_busy %0d rc_busy %0d ev valid/kind/pop %0d/%0d/%0d sb_r %0d hold sb/fb2 %0d%0d | band %0d pend %0d busy %0d | rel %0d/%0d flushed %0d free fb2 %0d | marker %0d/%0d",
                     $time, tile_busy, rc_busy, ev_valid, ev_kind, ev_pop, sb_pop_row, mih_sb, fb2_hold,
                     fc_next, fc_pend, fc_busy, rel_next, rel_upto, flushed_cnt, fb2_free,
                     sbm_row, sbm_col);
    end
`endif
`ifndef SYNTHESIS
    // A finished frame leaves no row in the sideband writer when the next one's reset or start comes: the host has waited
    // for FS_STATUS bit 0 (AV1-22). (A frame given up in the middle may.) The writer's own state, not fs_owed: it is the
    // check of that bit too.
    if (FRAME_WIN > 0) begin : g_fsw_chk
        always_ff @(posedge clk)
            if ((rst || frame_start) && frame_done_lvl && (!g_fsw.u_fsw.q_empty || g_fsw.u_fsw.cur_valid || g_fsw.u_fsw.fs != '0 || g_fsw.u_fsw.pend[0] || g_fsw.u_fsw.pend[1]))
                $fatal(1, "dec_top: reset or frame start with superblock rows of the finished frame not written yet (block queue %0d, rows waiting %0d)",
                       4'(g_fsw.u_fsw.q_w - g_fsw.u_fsw.q_r), 32'(g_fsw.u_fsw.pend[0]) + 32'(g_fsw.u_fsw.pend[1]));
    end
`endif
`ifndef SYNTHESIS
    // The sequencer's counts against what they stand for (AV1-22): a flush answers a released row, and a band is done
    // only with its last segments on their way into fb2's memories
    // Between frames too: after a soft reset no flush answers (dec_host gives the row up, AV1-21; dec_host_bad_abort).
    function automatic int fb2_row(input logic chroma, input logic [FBY-1:0] y);          // the superblock row of a plane's line
        return 32'(y) >> (5 + 32'(!(chroma && hdr_y.ssy)) + 32'(hdr_y.sb128));
    endfunction
    always_ff @(posedge clk) if (!rst && !frame_start) begin
        if (flush_done && flushed_cnt >= rel_upto_c) $fatal(1, "dec_top: flush %0d done with %0d rows final", 32'(flushed_cnt) + 1, rel_upto_c);
        if (FRAME_WIN > 0 && !RING && hdr_y.allow_intrabc && frame_busy && tile_busy) $fatal(1, "dec_top: block copy in a build with a frame window needs the slot ring (FRAME_WIN2)");
        if (FRAME_WIN > 0 && SB_HOLD < 12 && hdr_y.allow_intrabc && frame_busy && tile_busy) $fatal(1, "dec_top: block copy needs SB_HOLD >= 12, this build has %0d", SB_HOLD);
        if (fc_done && (ring_busy || (|fc_out_valid))) $fatal(1, "dec_top: band %0d done with a segment still on its way to fb2", fc_next);
        // without the ring: no write into a row released to the flush, no read but of rows released and not yet reported flushed (with it the
        // rules and their checks are rtl/pic_slots.sv's, and every read is compared with what was written there: g_fb2_ring)
        if (!RING) for (int p = 0; p < 3; p++) if (fc_out_valid[p]) begin
            if (fb2_row(p != 0, fc_y0[p] + FBY'($signed(fc_out_y[p]))) < 32'(rel_next))
                $fatal(1, "dec_top: rule 1: the chain writes plane %0d line %0d, %0d rows are released", p, fc_y0[p] + FBY'($signed(fc_out_y[p])), rel_next);
        end
        if (!RING && fl_re && (fb2_row(fl_plane != 2'd0, fl_y) < 32'(flushed_cnt) || fb2_row(fl_plane != 2'd0, fl_y) >= 32'(rel_next)))
            $fatal(1, "dec_top: rule 3: the flush reads plane %0d line %0d, rows %0d to %0d are its own", fl_plane, fl_y, flushed_cnt, 32'(rel_next) - 1);
    end
`endif
endmodule
