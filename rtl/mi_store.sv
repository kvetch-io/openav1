// Per-4x4 frame state for the in-loop filters of ONE plane (spec arrays MiSizes, Skips, SegmentIds, DeltaLFs and
// LoopfilterTxSizes[plane]), in 2^SLW places of a 64x64 superblock, or a quarter as many of 128x128. The user names the place with
// every request (dec_top: the superblock's raster number modulo the places; docs/column-chain.md section 9, K60-266). dec_top has
// three stores, written by the same requests, because the chain's three planes read at the same time; each keeps only what its
// plane reads (docs/chip-memory-size.md, K60-242):
//   lf_info : the block's mode info, written per block (blk_we iterates the block's bh4 x bw4 area). Of the four filter
//             deltas only the plane's own: two for luma (vertical and horizontal edges), one for chroma.
//             With SUB (4:2:0 only) a chroma plane keeps the odd rows and columns alone: deblocking reads (row | 1, col | 1)
//   lf_tx   : transform size, written per transform block of the plane (tx_we: a row of units a clock)
//   cdef_idx per 64x64 unit (luma only; read with lf_info, for rtl/cdef_info.sv) and the plane's loop-restoration unit records,
//             which are the whole picture's
// Both writers run as small FSMs with busy flags; reads are registered (1-cycle latency).
// Storage is written so that synthesis maps it to block RAM: see the notes at each array.
module mi_store
  import syn_pkg::*;
#(
    parameter int PL   = 0,                 // the plane
    parameter int SUB  = 0,                 // 1: chroma is always 4:2:0 (the window build)
    parameter int SLW  = 8,                 // log2 of the places for a 64x64 superblock
    parameter int LRR  = 4,                 // loop-restoration unit rows and columns (log2): of the whole picture, see lr_units below
    parameter int LRC  = 4
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        sb128,              // the places are of 128x128 superblocks (their numbers use the low SLW - 2 bits)
    // block write: the block at (r, c), bw4 x bh4 units, in superblock place blk_slot
    input  logic        blk_we,
    input  logic [SLW-1:0] blk_slot,
    input  logic [MIW-1:0] blk_r, blk_c,
    input  logic [5:0]  blk_bw4, blk_bh4,
    input  mi_lf_t      blk_data,
    input  logic        dlf_multi,         // delta_lf_multi of the frame: 0 = every plane and pass takes delta_lf[0]
    output logic        blk_busy,
    // transform-block write: plane, position and size in 4x4 units of the plane
    input  logic        tx_we,
    input  logic [SLW-1:0] tx_slot,
    input  logic [1:0]  tx_plane,
    input  logic [MIW-1:0] tx_row, tx_col,
    input  logic [4:0]  tx_w4, tx_h4,
    input  logic [4:0]  tx_sz,
    output logic        tx_busy,
    // reads (registered), all in superblock place rd_slot, in a clock with rd_re; the answers hold for the next clock only
    input  logic        rd_re,
    input  logic [SLW-1:0] rd_slot,
    input  logic [MIW-1:0] rd_row, rd_col,
    output mi_lf_t      rd_info,              // the deltas the plane does not use hold the one it does
    output logic [3:0]  rd_cdef,              // {coded, cdef_idx} of the 64x64 unit rd_row, rd_col lies in
    input  logic [MIW-1:0] txr_row, txr_col,
    output logic [4:0]  txr_sz,
    // cdef_idx per 64x64 unit of superblock place cd_slot: cleared per superblock (cd_clr: its 1 or 4 units), set per block
    // (cd_we: units of the mask, relative to the superblock's top-left unit)
    input  logic        cd_clr,
    input  logic        cd_we,
    input  logic [SLW-1:0] cd_slot,
    input  logic [3:0]  cd_mask,              // units (i*2+j) covered; ignored (unit 0) when !sb128
    input  logic [2:0]  cd_idx,
    // loop-restoration unit records (from tile_syntax lr_done / lr_rec); read registered
    input  logic        lr_we,
    input  lr_rec_t     lr_rec,
    input  logic        lrr_re,
    input  logic [SBW-1:0] lrr_row, lrr_col,
    output lr_unit_t    lrr_rec
);
    // the mode info and transform memories' address bits: a 4:2:0 chroma plane has half the rows and half the columns
    localparam int HALF = (PL != 0 && SUB != 0) ? 1 : 0;
    localparam int K = 4 - HALF, AW = SLW + 2 * K;                // log2 of the plane's rows and columns in a 64x64 superblock
    // Each store is one always_ff holding only the write and the registered read of a flat vector array, with
    // plain address/data signals and the struct cast outside: the shape synthesis infers RAM from (never from an array
    // of structs). One write port, one read port.
    localparam int ND = (PL == 0) ? 2 : 1;                       // filter deltas kept
    localparam int IW = 13 + 7 * ND, LW = 64;
    /* verilator lint_off UNUSEDSIGNAL */                       // the rows and columns above the superblock are the place's
    function automatic logic [AW-1:0] adr(input logic big, input logic [SLW-1:0] slot, input logic [MIW-1:0] row, input logic [MIW-1:0] col);
        adr = big ? {slot[SLW-3:0], row[K:0], col[K:0]} : {slot, row[K-1:0], col[K-1:0]};
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */
    (* ram_style = "ultra" *) logic [IW-1:0] lf_info [0:(1 << (AW)) - 1];
    logic          i_we; logic [MIW-1:0] i_wr, i_wc; logic [AW-1:0] i_waddr, i_raddr; logic [IW-1:0] i_wdata, i_rdata;
    always_ff @(posedge clk) begin
        if (i_we && (HALF == 0 || (i_wr[0] && i_wc[0]))) lf_info[i_waddr] <= i_wdata;
        if (rd_re) i_rdata <= lf_info[i_raddr];
`ifndef SYNTHESIS
        else i_rdata <= ~i_rdata;                       // an answer nobody asked for is wrong in every bit
        if (px_pkg::sram_clash(rd_re && i_we && (HALF == 0 || (i_wr[0] && i_wc[0])) && i_waddr == i_raddr)) i_rdata <= ~lf_info[i_raddr];
`endif
    end
    // entry: {bsize 5, skip 1, seg 3, ref0 3, mode_type 1, the plane's deltas}
    logic [6:0] r_d0, r_d1;
    assign r_d0 = i_rdata[6:0]; assign r_d1 = i_rdata[7 * (ND - 1) +: 7];
    assign rd_info = '{bsize: i_rdata[IW-1 -: 5], skip: i_rdata[IW-6], seg: i_rdata[IW-7 -: 3], ref0: i_rdata[IW-10 -: 3],
                       mode_type: i_rdata[IW-13], delta_lf: {r_d0, r_d0, r_d1, r_d0}};
    // lf_tx: 16 memories, one per phase of the address, whose low bits are the column, each with a sixteenth of the units: the
    // same bits as one memory, and a transform block's row of units (at most 16, 64 pixels) is written in one
    // clock, every phase it covers with its own write enable. (Until 2026-11-30 one unit a clock: a 64x64 block held
    // the next transform block 256 clocks in recon_top's R_MIW, 31 % of the reconstruction stage's clocks on the inter
    // frames of the five 4K clips, docs/recon-whatif.md, K60-137.)
    localparam int GW = AW - 4;
    logic t_wep; logic [15:0] t_ph; logic [GW-1:0] t_gwaddr, t_graddr; logic [AW-1:0] t_wa, t_ra; logic [4:0] t_wdata;
    logic [4:0] t_rd [16]; logic [3:0] txr_ph_q;
    for (genvar gk = 0; gk < 16; gk++) begin : g_ph
        (* ram_style = "block" *) logic [4:0] mem [0:(1 << GW) - 1];
        always_ff @(posedge clk) begin
            if (t_wep && t_ph[gk]) mem[t_gwaddr] <= t_wdata;
            if (rd_re && t_ra[3:0] == 4'(gk)) t_rd[gk] <= mem[t_graddr];          // one phase of the sixteen
`ifndef SYNTHESIS
            else t_rd[gk] <= ~t_rd[gk];                       // an answer nobody asked for is wrong in every bit
            if (px_pkg::sram_clash(rd_re && t_ra[3:0] == 4'(gk) && t_wep && t_ph[gk] && t_gwaddr == t_graddr)) t_rd[gk] <= ~mem[t_graddr];
`endif
        end
    end
    always_ff @(posedge clk) if (rd_re) txr_ph_q <= t_ra[3:0];
    assign txr_sz = t_rd[txr_ph_q];

    // ---- block writer
    logic [5:0]  bi, bj;
    logic [MIW-1:0] b_r, b_c;
    logic [SLW-1:0] b_s;
    logic [5:0]  b_w, b_h;
    mi_lf_t      b_d;
    always_ff @(posedge clk) begin
        if (rst) blk_busy <= 1'b0;
        else if (!blk_busy) begin
            if (blk_we) begin
                blk_busy <= 1'b1; b_s <= blk_slot; b_r <= blk_r; b_c <= blk_c; b_w <= blk_bw4; b_h <= blk_bh4; b_d <= blk_data; bi <= 6'd0; bj <= 6'd0;
            end
        end else begin
            if (bj + 6'd1 < b_w) bj <= bj + 6'd1;
            else begin
                bj <= 6'd0;
                if (bi + 6'd1 < b_h) bi <= bi + 6'd1;
                else blk_busy <= 1'b0;
            end
        end
    end

    // ---- transform-block writer: each clock the units of the row from tj to the end of the row or of the 16-column
    // group, whichever is first (a transform block is aligned to its width, so its row is one clock; any other
    // rectangle a test bench writes is split at the group boundaries)
    logic [4:0]  ti, tj;
    logic [MIW-1:0] t_cc;                                        // the first unit of this clock's write
    logic [4:0]  t_n;                                            // how many units it writes
    logic [1:0]  t_p;
    logic [MIW-1:0] t_r, t_c;
    logic [SLW-1:0] t_s;
    logic [4:0]  t_w, t_h, t_sz;
    logic        t_slow;                                         // simulation's +mi_slow: the writer stays busy 24 clocks longer, so that a
`ifndef SYNTHESIS                                                // block waits for it that never does otherwise (docs/key-frames.md, step n)
    logic mi_slow; logic [4:0] slow_q; initial mi_slow = $test$plusargs("mi_slow");
    always_ff @(posedge clk) slow_q <= (rst || !tx_busy) ? 5'd0 : slow_q + 5'(slow_q != 5'd24);
    assign t_slow = mi_slow && (slow_q != 5'd24);
`else
    assign t_slow = 1'b0;
`endif
    always_ff @(posedge clk) begin
        if (rst) tx_busy <= 1'b0;
        else if (!tx_busy) begin
            if (tx_we) begin
                tx_busy <= 1'b1; t_p <= tx_plane; t_s <= tx_slot; t_r <= tx_row; t_c <= tx_col; t_w <= tx_w4; t_h <= tx_h4; t_sz <= tx_sz; ti <= 5'd0; tj <= 5'd0;
            end
        end else begin
            if (tj + t_n < t_w) tj <= tj + t_n;
            else begin
                tj <= 5'd0;
                if (ti + 5'd1 < t_h) ti <= ti + 5'd1;
                else if (!t_slow) tx_busy <= 1'b0;
            end
        end
    end

    if (PL == 0) begin : g_luma
        // ---- cdef_idx per 64x64 unit, in four banks: of a 128x128 superblock the unit's (row, column) in it, else the place's
        // low two bits. The units a superblock writes in one clock (one, or a 2x2 square) lie in different banks, so each bank has
        // one write port and one read port. (Until 2026-12-01 one flop array written from four lanes: 18,066 LUTs of write
        // decode on the card, docs/footprint.md, K60-146.)
        localparam int BAW = SLW - 2;                                // bank address bits
        // The write is pipelined: clock 1 registers the request, clock 2 writes (35 logic levels in one, U200 inter build
        // 2026-10-24). The reader comes when the superblock is complete, so the extra clock is invisible to it.
        logic              cdq_clr;
        logic [3:0]        cdq_val, cd_we_b, cdq_we;                 // per bank: the request writes a unit there
        logic [BAW-1:0]    cdq_a, cdr_a;
        logic [1:0]        cdr_b;
        logic [3:0]        cd_q [4];                                 // each bank's entry at the read address
        always_comb
            for (int b = 0; b < 4; b++)
                cd_we_b[b] = (cd_clr || cd_we) && (sb128 ? (cd_clr || cd_mask[b]) : (cd_slot[1:0] == 2'(b)));
        assign cdr_a = sb128 ? rd_slot[BAW-1:0] : rd_slot[SLW-1:2];
        assign cdr_b = sb128 ? {rd_row[4], rd_col[4]} : rd_slot[1:0];
        always_ff @(posedge clk) begin
            cdq_clr <= cd_clr; cdq_val <= {1'b1, cd_idx};
            cdq_we <= cd_we_b; cdq_a <= sb128 ? cd_slot[BAW-1:0] : cd_slot[SLW-1:2];
            if (rd_re) rd_cdef <= cd_q[cdr_b];
`ifndef SYNTHESIS
            else rd_cdef <= ~rd_cdef;                       // an answer nobody asked for is wrong in every bit
`endif
        end
        for (genvar gb = 0; gb < 4; gb++) begin : g_cdb
            (* ram_style = "distributed" *) logic [3:0] mem [0:(1 << BAW) - 1];
            always_ff @(posedge clk) if (cdq_we[gb]) mem[cdq_a] <= cdq_clr ? 4'd0 : cdq_val;
            assign cd_q[gb] = mem[cdr_a];
        end
    end else begin : g_chroma
        assign rd_cdef = 4'd0;
        logic unused_luma;                                       // the requests of luma's CDEF
        assign unused_luma = &{1'b0, cd_clr, cd_we, cd_slot, cd_mask, cd_idx};
    end

    // ---- loop-restoration units: [unitRow][unitCol], 2^LRR x 2^LRC units of the plane, what the filter reads of a record
    // Units are at least 64 px. These are the whole picture's, not a place's: the records come from the tile engines as they
    // parse, and nothing holds a tile engine to the superblocks the per-4x4 arrays keep (BUG-76: 64x1088, 64-px units).
    localparam int LUR = LRR, LUC = LRC;
    // block RAM by attribute: Vivado chose block RAM in the card image and two UltraRAMs per store in a whole-decoder OOC
    // (K60-146); OOC (xcu200, ML2R 8 ML2C 10): block 7.5 tiles, ultra 2 URAM, LUTs within 6 of each other
    (* ram_style = "block" *) logic [LW-1:0] lr_units [0:(1 << (LUR + LUC)) - 1];
    logic [LUR+LUC-1:0] u_waddr, u_raddr; logic [LW-1:0] u_wdata, u_rdata;
    assign u_waddr = {LUR'(lr_rec.unit_row), LUC'(lr_rec.unit_col)};
    assign u_wdata = {lr_rec.lr_type, lr_rec.wiener, lr_rec.sgr_set, lr_rec.xqd};     // lr_unit_t
    assign u_raddr = {LUR'(lrr_row), LUC'(lrr_col)};
    always_ff @(posedge clk) begin
        if (lr_we && lr_rec.plane == 2'(PL)) lr_units[u_waddr] <= u_wdata;
        if (lrr_re) u_rdata <= lr_units[u_raddr];
`ifndef SYNTHESIS
        else u_rdata <= ~u_rdata;                       // an answer nobody asked for is wrong in every bit
        if (px_pkg::sram_clash(lrr_re && lr_we && lr_rec.plane == 2'(PL) && u_waddr == u_raddr)) u_rdata <= ~lr_units[u_raddr];
`endif
    end
    assign lrr_rec = lr_unit_t'(u_rdata);
`ifndef SYNTHESIS
    // a unit's record comes with the syntax of the superblock its first sample lies in, and a sample is filtered after its superblock is reconstructed
    always_ff @(posedge clk) if (!rst && lrr_re && lr_we && lr_rec.plane == 2'(PL) && u_waddr == u_raddr) $fatal(1, "mi_store: restoration unit %0d, %0d read in the clock of its write", lrr_row, lrr_col);
`endif

    // ---- store ports: the writers store one entry per cycle while busy (their FSMs step the indices)
    assign i_we = blk_busy && !rst;
    assign i_wr = b_r + MIW'(bi); assign i_wc = b_c + MIW'(bj);
    assign i_waddr = adr(sb128, b_s, i_wr >> HALF, i_wc >> HALF);
    assign i_raddr = adr(sb128, rd_slot, rd_row >> HALF, rd_col >> HALF);
    // the plane's deltas (7.14.4): delta_lf[pass] for luma, delta_lf[1 + plane] for chroma, delta_lf[0] without delta_lf_multi
    if (PL == 0) begin : g_wd0
        assign i_wdata = {b_d.bsize, b_d.skip, b_d.seg, b_d.ref0, b_d.mode_type, dlf_multi ? b_d.delta_lf[13:7] : b_d.delta_lf[6:0], b_d.delta_lf[6:0]};
    end else begin : g_wd
        assign i_wdata = {b_d.bsize, b_d.skip, b_d.seg, b_d.ref0, b_d.mode_type, dlf_multi ? b_d.delta_lf[7 * (PL + 1) +: 7] : b_d.delta_lf[6:0]};
    end
    assign t_wep = tx_busy && !rst && (t_p == 2'(PL));
    assign t_cc = t_c + MIW'(tj);
    always_comb begin
        logic [4:0] rem, room;
        rem = t_w - tj; room = 5'd16 - {1'b0, t_cc[3:0]};      // by the plane's column, whatever plane it is: the three stores' writers keep step (dec_top looks at one busy flag)
        t_n = (rem < room) ? rem : room;
        for (int k = 0; k < 16; k++) t_ph[k] = (5'(k) >= {1'b0, t_wa[3:0]}) && (5'(k) < {1'b0, t_wa[3:0]} + t_n);
    end
    assign t_wa = adr(sb128, t_s, t_r + MIW'(ti), t_cc);        // (a 4:2:0 plane has eight columns in a 64x64 superblock: phases 8 .. 15 are its odd rows)
    assign t_ra = adr(sb128, rd_slot, txr_row, txr_col);
    assign t_gwaddr = t_wa[AW-1:4];
    assign t_wdata = t_sz;
    assign t_graddr = t_ra[AW-1:4];
`ifndef SYNTHESIS
    // a block or a transform block given while its writer is busy would be lost (AV1-22)
    always_ff @(posedge clk) if (!rst) begin
        if (blk_we && blk_busy) $fatal(1, "mi_store: a block at row %0d column %0d while the writer is busy", blk_r, blk_c);
        if (t_wep && 32'(t_wa[3:0]) + 32'(t_n) > 32'd16) $fatal(1, "mi_store: a transform block's row at column %0d, %0d units, leaves its group", t_cc, t_n);
        if (tx_we && tx_busy) $fatal(1, "mi_store: a transform block at row %0d column %0d while the writer is busy", tx_row, tx_col);
    end
`endif
endmodule
