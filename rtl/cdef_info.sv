// What CDEF needs of the mode info, kept in the filter chain as lf_feed passes (docs/column-chain.md section 9, K60-266): per 8x8 luma
// block whether it is filtered (cdef_idx coded and not all four 4x4 units skipped) and per 64x64 unit its cdef_idx. lf_feed reads
// every block's mode info once, column by column; CDEF works a few columns behind it, and for its first blocks in the band above.
// So mi_store has one reader, and a superblock's place there is free as soon as lf_feed has passed.
//   ring  the last 16 columns of 4x4 (8 of 8x8) over the band's rows, in flip-flops: CDEF is at most 11 behind (seen; a tag checks it)
//   line  the band's last two rows of 8x8 for the band below, a word per 32 samples: {cdef_idx, 4 x 2 flags}. Two copies by the
//         band's parity: lf_feed passes a column before CDEF has read the band above's flags there
// The answer has the form of the reads it replaces (cdef_stream rd_skip, cdr_val), a clock after the address: every 4x4 unit of a
// block that is not filtered reads as skipped.
module cdef_info
  import syn_pkg::*;
#(
    parameter int CW = 10                    // log2 of the most 4x4 columns
) (
    input  logic            clk,
    input  logic            rst,
    input  logic            sb128,           // the band is 32 rows of 4x4, else 16
    input  logic            row0_lsb,        // the band's number, bit 0
    input  logic            band_start,
    input  logic            last_band,
    input  logic            on,              // CDEF is on in the frame
    // lf_feed's reads as their data arrive: a column of 4x4 blocks after the other, from the top
    input  logic            in_v,
    input  logic [4:0]      in_row,          // in the band
    input  logic [CW-1:0]   in_col,
    input  logic            in_last_col,     // the picture's last column
    input  logic            in_skip,
    input  logic [3:0]      in_cdef,         // the 64x64 unit's {coded, cdef_idx}
    // CDEF's reads: 4x4 unit of the picture
    input  logic            rd_en,
    input  logic [MIW-1:0]  rd_row, rd_col,
    output logic            rd_skip,
    output logic [3:0]      rd_cdef
);
    logic            par;                    // the band's copy of the line
    logic [15:0]     acc;                    // the 8x8 column passing: units skipped so far
    logic [15:0]     ring [8];               // [8x8 column][8x8 row]: filtered
    logic [2:0]      ridx [2][2];            // [64 column][64 row of the band]
    logic [7:0]      lw, lw_n;               // the line's word being filled
    logic [3:0]      r8;
    logic [2:0]      c8;
    logic            f, f_v, bot;
    logic [2:0]      c8r;                    // the read's column in the ring
    logic            par_r;
`ifdef SYNTHESIS
    localparam int fault = 0;
`else
    int fault; initial if (!$value$plusargs("f1_fault=%d", fault)) fault = 0;       // 3: a ring of 8 columns, 4: one copy of the line
`endif
    assign r8 = in_row[4:1];
    assign c8 = (fault == 3) ? {1'b0, in_col[2:1]} : in_col[3:1];
    assign f_v = in_v && in_row[0] && in_col[0];
    assign f = on && in_cdef[3] && !(acc[r8] && in_skip);
    assign bot = sb128 ? (r8[3:1] == 3'd7) : (r8[2:1] == 2'd3);
    always_comb begin lw_n = lw; if (f_v && bot) lw_n[{in_col[2:1], r8[0]}] = f; end
    always_ff @(posedge clk) begin
        if (rst) par <= 1'b0;
        else if (band_start) par <= !par;
        if (in_v) acc[r8] <= in_skip && (acc[r8] || (!in_row[0] && !in_col[0]));
        if (f_v) ring[c8][r8] <= f;
        if (in_v && in_row[3:0] == 4'd0 && in_col[3:0] == 4'd0) ridx[in_col[4]][in_row[4]] <= in_cdef[2:0];
        lw <= lw_n;
    end
    // ---------------------------------------------------------------- reads
    logic            above, above_q, r_f;
    logic [2:0]      l_sel, r_i;
    logic [10:0]     l_q;
    assign above = (sb128 ? rd_row[5] : rd_row[4]) != row0_lsb;
    assign c8r = (fault == 3) ? {1'b0, rd_col[2:1]} : rd_col[3:1];
    assign par_r = (fault == 4) ? par : !par;
    sram_1r1w #(.DW(11), .AW(CW - 2), .COLLIDE(1'b0)) u_line (.clk, .we(f_v && bot && r8[0] && !last_band && (in_col[2:1] == 2'd3 || in_last_col)), .wa({par, in_col[CW-1:3]}),
        .wd({in_cdef[2:0], lw_n}), .re(rd_en && above), .ra({par_r, rd_col[CW-1:3]}), .rd(l_q));
    always_ff @(posedge clk)
        if (rd_en) begin
            above_q <= above; l_sel <= {rd_col[2:1], rd_row[1]};
            r_f <= ring[c8r][{sb128 && rd_row[4], rd_row[3:1]}];
            r_i <= ridx[rd_col[4]][sb128 && rd_row[4]];
        end
`ifdef HELD_JUNK
        else begin above_q <= 1'($urandom); l_sel <= 3'($urandom); r_f <= 1'($urandom); r_i <= 3'($urandom); end
`endif
    assign rd_skip = !(above_q ? l_q[{1'b0, l_sel}] : r_f);
    assign rd_cdef = {1'b1, above_q ? l_q[10:8] : r_i};
`ifndef SYNTHESIS
    // every answer comes from the column and the band asked for: a tag a place, written with the column's last flag
    int band, c_in, c_rd, lag_max;
    int rt_c [8], rt_b [8], lt_b [1 << (CW - 2)];
    assign c_in = int'(in_col) / 2; assign c_rd = int'(rd_col) / 2;
    always_ff @(posedge clk) begin
        if (rst) begin
            band <= 0; lag_max <= 0;
            for (int i = 0; i < 8; i++) rt_b[i] <= -1;
            for (int i = 0; i < (1 << (CW - 2)); i++) lt_b[i] <= -1;
        end else begin
            if (band_start) band <= band + 1;
            if (f_v) begin rt_c[c8] <= c_in; rt_b[c8] <= band; end
            if (f_v && bot && r8[0]) lt_b[{par, in_col[CW-1:3]}] <= band;
            if (rd_en && !above) begin
                if (rt_b[c8r] != band || rt_c[c8r] != c_rd) $fatal(1, "cdef_info: CDEF asks for 8x8 column %0d of band %0d, its place holds column %0d of band %0d", c_rd, band, rt_c[c8r], rt_b[c8r]);
                if (int'(in_col) - int'(rd_col) > lag_max) lag_max <= int'(in_col) - int'(rd_col);
            end
            if (rd_en && above && lt_b[{par_r, rd_col[CW-1:3]}] != band - 1)
                $fatal(1, "cdef_info: CDEF asks for the line of band %0d at column %0d, its place holds band %0d", band - 1, c_rd, lt_b[{par_r, rd_col[CW-1:3]}]);
            if (in_v && in_last_col && !in_col[0]) $fatal(1, "cdef_info: a picture of an odd number of 4x4 columns");
        end
    end
`endif
endmodule
