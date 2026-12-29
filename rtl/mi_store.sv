// Per-4x4 frame state for the in-loop filters of ONE plane (spec arrays MiSizes, Skips, SegmentIds, DeltaLFs and
// LoopfilterTxSizes[plane]), a ring of 2^ML2R 4x4 luma rows. dec_top has three, written by the same requests, because the
// chain's three planes read at the same time; each keeps only what its plane reads (docs/chip-memory-size.md, K60-242):
//   lf_info : the block's mode info, written per block (blk_we iterates the block's bh4 x bw4 area). Of the four filter
//             deltas only the plane's own: two for luma (vertical and horizontal edges), one for chroma.
//             With SUB (4:2:0 only) a chroma plane keeps the odd rows and columns alone: deblocking reads (row | 1, col | 1)
//   sk      : the skip flag again, for CDEF, which reads beside the deblocking filter (luma only: a chroma plane's CDEF
//             takes luma's decision)
//   lf_tx   : transform size, written per transform block of the plane (tx_we: a row of units a clock)
//   cdef_idx per 64x64 unit (luma only) and the plane's loop-restoration unit records
// Both writers run as small FSMs with busy flags; reads are registered (1-cycle latency).
// Storage is written so that synthesis maps it to block RAM: see the notes at each array.
module mi_store
  import syn_pkg::*;
#(
    parameter int PL   = 0,                 // the plane
    parameter int SUB  = 0,                 // 1: chroma is always 4:2:0 (the window build)
    parameter int ML2R = 8,                 // 4x4 luma rows and columns (log2)
    parameter int LRR  = ML2R - 4,          // loop-restoration unit rows (log2): of the whole picture, see lr_units below
    parameter int ML2C = 8
) (
    input  logic        clk,
    input  logic        rst,
    // block write: the block at (r, c), bw4 x bh4 units
    input  logic        blk_we,
    input  logic [MIW-1:0] blk_r, blk_c,
    input  logic [5:0]  blk_bw4, blk_bh4,
    input  mi_lf_t      blk_data,
    input  logic        dlf_multi,         // delta_lf_multi of the frame: 0 = every plane and pass takes delta_lf[0]
    output logic        blk_busy,
    // transform-block write: plane, position and size in 4x4 units of the plane
    input  logic        tx_we,
    input  logic [1:0]  tx_plane,
    input  logic [MIW-1:0] tx_row, tx_col,
    input  logic [4:0]  tx_w4, tx_h4,
    input  logic [4:0]  tx_sz,
    output logic        tx_busy,
    // reads (registered)
    input  logic [MIW-1:0] rd_row, rd_col,
    output mi_lf_t      rd_info,              // the deltas the plane does not use hold the one it does
    input  logic [MIW-1:0] rd2_row, rd2_col,     // second read port (CDEF, concurrent with the deblocking filter)
    output logic        rd2_skip,
    input  logic [MIW-1:0] txr_row, txr_col,
    output logic [4:0]  txr_sz,
    // cdef_idx per 64x64 unit: cleared per superblock (cd_clr: 1 or 4 units from the superblock's top-left
    // unit), set per block (cd_we: units of the mask, relative to the superblock's top-left unit), read (registered)
    input  logic        cd_clr,
    input  logic        cd_we,
    input  logic [SBW-1:0]  cd_row64, cd_col64,   // superblock top-left unit
    input  logic        cd_sb128,
    input  logic [3:0]  cd_mask,              // units (i*2+j) covered; ignored (unit 0) when !cd_sb128
    input  logic [2:0]  cd_idx,
    input  logic [SBW-1:0]  cdr_row64, cdr_col64,
    output logic [3:0]  cdr_val,              // {valid, idx}
    // loop-restoration unit records (from tile_syntax lr_done / lr_rec); read registered
    input  logic        lr_we,
    input  lr_rec_t     lr_rec,
    input  logic [SBW-1:0] lrr_row, lrr_col,
    output lr_unit_t    lrr_rec
);
    // the mode info and transform memories' address bits: a 4:2:0 chroma plane has half the rows and half the columns
    localparam int HALF = (PL != 0 && SUB != 0) ? 1 : 0;
    localparam int AR = ML2R - HALF, AC = ML2C - HALF;
    // Each store is one always_ff holding only the write and the registered read of a flat vector array, with
    // plain address/data signals and the struct cast outside: the shape synthesis infers RAM from (never from an array
    // of structs). One write port, one read port.
    localparam int ND = (PL == 0) ? 2 : 1;                       // filter deltas kept
    localparam int IW = 13 + 7 * ND, LW = 64;
    function automatic logic [AR+AC-1:0] idx(input logic [MIW-1:0] row, input logic [MIW-1:0] col);
        idx = {AR'(row >> HALF), AC'(col >> HALF)};
    endfunction
    (* ram_style = "ultra" *) logic [IW-1:0] lf_info [0:(1 << (AR + AC)) - 1];
    logic          i_we; logic [MIW-1:0] i_wr, i_wc; logic [AR+AC-1:0] i_waddr, i_raddr; logic [IW-1:0] i_wdata, i_rdata;
    always_ff @(posedge clk) begin
        if (i_we && (HALF == 0 || (i_wr[0] && i_wc[0]))) lf_info[i_waddr] <= i_wdata;
        i_rdata <= lf_info[i_raddr];
    end
    // entry: {bsize 5, skip 1, seg 3, ref0 3, mode_type 1, the plane's deltas}
    logic [6:0] r_d0, r_d1;
    assign r_d0 = i_rdata[6:0]; assign r_d1 = i_rdata[7 * (ND - 1) +: 7];
    assign rd_info = '{bsize: i_rdata[IW-1 -: 5], skip: i_rdata[IW-6], seg: i_rdata[IW-7 -: 3], ref0: i_rdata[IW-10 -: 3],
                       mode_type: i_rdata[IW-13], delta_lf: {r_d0, r_d0, r_d1, r_d0}};
    // lf_tx: 16 memories, one per column phase (col % 16) of the plane, each (rows) x (columns / 16) entries: the
    // same bits as one memory, and a transform block's row of units (at most 16, 64 pixels) is written in one
    // clock, every phase it covers with its own write enable. (Until 2026-11-30 one unit a clock: a 64x64 block held
    // the next transform block 256 clocks in recon_top's R_MIW, 31 % of the reconstruction stage's clocks on the inter
    // frames of the five 4K clips, docs/recon-whatif.md, K60-137.)
    localparam int GW = AR + AC - 4;
    logic t_wep; logic [15:0] t_ph; logic [GW-1:0] t_gwaddr, t_graddr; logic [4:0] t_wdata;
    logic [4:0] t_rd [16]; logic [3:0] txr_ph_q;
    for (genvar gk = 0; gk < 16; gk++) begin : g_ph
        (* ram_style = "block" *) logic [4:0] mem [0:(1 << GW) - 1];
        always_ff @(posedge clk) begin
            if (t_wep && t_ph[gk]) mem[t_gwaddr] <= t_wdata;
            t_rd[gk] <= mem[t_graddr];
        end
    end
    always_ff @(posedge clk) txr_ph_q <= txr_col[3:0];
    assign txr_sz = t_rd[txr_ph_q];

    // ---- block writer
    logic [5:0]  bi, bj;
    logic [MIW-1:0] b_r, b_c;
    logic [5:0]  b_w, b_h;
    mi_lf_t      b_d;
    always_ff @(posedge clk) begin
        if (rst) blk_busy <= 1'b0;
        else if (!blk_busy) begin
            if (blk_we) begin
                blk_busy <= 1'b1; b_r <= blk_r; b_c <= blk_c; b_w <= blk_bw4; b_h <= blk_bh4; b_d <= blk_data; bi <= 6'd0; bj <= 6'd0;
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
                tx_busy <= 1'b1; t_p <= tx_plane; t_r <= tx_row; t_c <= tx_col; t_w <= tx_w4; t_h <= tx_h4; t_sz <= tx_sz; ti <= 5'd0; tj <= 5'd0;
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
        // ---- the skip flags for CDEF
        (* ram_style = "block" *) logic sk [0:(1 << (AR + AC)) - 1];
        logic [AR+AC-1:0] sk_ra;
        assign sk_ra = idx(rd2_row, rd2_col);
        always_ff @(posedge clk) begin
            if (i_we) sk[i_waddr] <= i_wdata[IW-6];
            rd2_skip <= sk[sk_ra];
        end
        // ---- cdef_idx per 64x64 unit, in four banks by the unit's (row, column) parity: the units a superblock writes in one
        // clock (one, or a 2x2 square for 128x128) lie in different banks, so each bank has one write port and one read port,
        // the shape of distributed RAM. (Until 2026-12-01 one flop array written from four lanes: on the card image
        // u200-k4bx80-3a22c6e its 4,096 flops came with 18,066 LUTs of write decode and 1,092 of read mux, docs/footprint.md,
        // K60-146.) Bank b = row parity * 2 + column parity; a unit's address in its bank is its index without those two bits.
        // Needs ML2R, ML2C >= 6 (two or more unit-row and unit-column bits).
        localparam int UR = ML2R - 4, UC = ML2C - 4;                 // unit row / column index bits
        localparam int BAW = UR + UC - 2;                            // bank address bits
        function automatic logic [UR+UC-1:0] uidx(input logic [SBW-1:0] r64, input logic [SBW-1:0] c64);
            uidx = {UR'(r64), UC'(c64)};
        endfunction
        /* verilator lint_off UNUSEDSIGNAL */                       // u[UC] and u[0] pick the bank, not the address
        function automatic logic [BAW-1:0] baddr(input logic [UR+UC-1:0] u);
            baddr = {u[UR+UC-1:UC+1], u[UC-1:1]};
        endfunction
        /* verilator lint_on UNUSEDSIGNAL */
        // The write is pipelined: cycle 1 registers the request (each bank's address, whether it writes, the value), cycle 2
        // writes. The header's sb128 fan-out, the +1 adders and the 4-lane x 2^(ML2R+ML2C-8) enable decode in one
        // cycle were 35 logic levels (-4.5 ns at 100 MHz, U200 inter build 2026-10-24). CDEF reads a unit a superblock row
        // after the block that set it, so the extra cycle is invisible to the reader.
        logic              cdq_clr;
        logic [3:0]        cdq_val;
        logic [3:0]        cd_we_b;                                  // per bank: the request writes a unit there
        logic [BAW-1:0]    cd_a_b [4];
        logic [3:0]        cdq_we;
        logic [BAW-1:0]    cdq_a [4];
        logic [UR+UC-1:0]  cdr_u;
        logic [3:0]        cd_q [4];                                 // each bank's entry at the read address
        always_comb
            for (int b = 0; b < 4; b++) begin
                logic [1:0] bb;
                logic       i, j;                                    // the lane (unit row / column offset) that lands in bank b
                bb = 2'(b);
                i = bb[1] ^ cd_row64[0]; j = bb[0] ^ cd_col64[0];
                cd_a_b[b] = baddr(uidx(cd_row64 + SBW'(i), cd_col64 + SBW'(j)));
                cd_we_b[b] = (cd_clr || cd_we) && ((!i && !j) || cd_sb128) && (cd_clr || !cd_sb128 || cd_mask[{i, j}]);
            end
        assign cdr_u = uidx(cdr_row64, cdr_col64);
        always_ff @(posedge clk) begin
            cdq_clr <= cd_clr; cdq_val <= {1'b1, cd_idx};
            cdq_we <= cd_we_b; cdq_a <= cd_a_b;
            cdr_val <= cd_q[{cdr_u[UC], cdr_u[0]}];
        end
        for (genvar gb = 0; gb < 4; gb++) begin : g_cdb
            (* ram_style = "distributed" *) logic [3:0] mem [0:(1 << BAW) - 1];
            always_ff @(posedge clk) if (cdq_we[gb]) mem[cdq_a[gb]] <= cdq_clr ? 4'd0 : cdq_val;
            assign cd_q[gb] = mem[baddr(cdr_u)];
        end
    end else begin : g_chroma
        assign rd2_skip = 1'b0; assign cdr_val = 4'd0;
        logic unused_luma;                                       // the requests of luma's CDEF
        assign unused_luma = &{1'b0, rd2_row, rd2_col, cd_clr, cd_we, cd_row64, cd_col64, cd_sb128, cd_mask, cd_idx, cdr_row64, cdr_col64};
    end

    // ---- loop-restoration units: [unitRow][unitCol], 2^LRR x 2^(ML2C-4) units of the plane, what the filter reads of a record
    // Units are at least 64 px. The columns are bounded by ML2C; the rows by LRR, not by ML2R: the records come from the tile
    // engines as they parse, and nothing holds a tile engine to the rows the per-4x4 arrays keep (recon writes those and is held
    // by the picture window). With 2^(ML2R-4) = 16 rows a light picture's records were overwritten before the filter
    // read them (BUG-76: 64x1088, 64-px units), so dec_top gives the unit rows of the tallest picture.
    localparam int LUR = LRR, LUC = ML2C - 4;
    // block RAM by attribute: Vivado chose block RAM in the card image and two UltraRAMs per store in a whole-decoder OOC
    // (K60-146); OOC (xcu200, ML2R 8 ML2C 10): block 7.5 tiles, ultra 2 URAM, LUTs within 6 of each other
    (* ram_style = "block" *) logic [LW-1:0] lr_units [0:(1 << (LUR + LUC)) - 1];
    logic [LUR+LUC-1:0] u_waddr, u_raddr; logic [LW-1:0] u_wdata, u_rdata;
    assign u_waddr = {LUR'(lr_rec.unit_row), LUC'(lr_rec.unit_col)};
    assign u_wdata = {lr_rec.lr_type, lr_rec.wiener, lr_rec.sgr_set, lr_rec.xqd};     // lr_unit_t
    assign u_raddr = {LUR'(lrr_row), LUC'(lrr_col)};
    always_ff @(posedge clk) begin
        if (lr_we && lr_rec.plane == 2'(PL)) lr_units[u_waddr] <= u_wdata;
        u_rdata <= lr_units[u_raddr];
    end
    assign lrr_rec = lr_unit_t'(u_rdata);

    // ---- store ports: the writers store one entry per cycle while busy (their FSMs step the indices)
    assign i_we = blk_busy && !rst;
    assign i_wr = b_r + MIW'(bi); assign i_wc = b_c + MIW'(bj);
    assign i_waddr = idx(i_wr, i_wc);
    assign i_raddr = idx(rd_row, rd_col);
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
        rem = t_w - tj; room = 5'd16 - {1'b0, t_cc[3:0]};
        t_n = (rem < room) ? rem : room;
        for (int k = 0; k < 16; k++) t_ph[k] = (5'(k) >= {1'b0, t_cc[3:0]}) && (5'(k) < {1'b0, t_cc[3:0]} + t_n);
    end
    function automatic logic [GW-1:0] gidx(input logic [MIW-1:0] row, input logic [MIW-1:0] col);
        gidx = {AR'(row), col[AC-1:4]};
    endfunction
    assign t_gwaddr = gidx(t_r + MIW'(ti), t_cc);
    assign t_wdata = t_sz;
    assign t_graddr = gidx(txr_row, txr_col);
`ifndef SYNTHESIS
    // a block or a transform block given while its writer is busy would be lost (AV1-22)
    always_ff @(posedge clk) if (!rst) begin
        if (blk_we && blk_busy) $fatal(1, "mi_store: a block at row %0d column %0d while the writer is busy", blk_r, blk_c);
        if (tx_we && tx_busy) $fatal(1, "mi_store: a transform block at row %0d column %0d while the writer is busy", tx_row, tx_col);
    end
`endif
endmodule
