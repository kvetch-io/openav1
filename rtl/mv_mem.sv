// Motion information of the tile being decoded, per 4x4 luma unit (spec IsInters / RefFrames / Mvs / MiSizes as the MV
// stack needs them): written per block by the syntax stage as soon as the block's mode info is complete (area fill, one unit
// a clock, `busy` while it runs), read one position a clock. rd_ent / rd_written answer TWO clocks after rd_row / rd_col:
// the memories' output registers, then the choice between them registered.
//
// Only what can be read again is kept (K60-252; the rules and the proof: docs/motion-stores.md). For a block of the superblock
// at sb_r, sb_c every reader stays inside its tile and
//   - in the superblock itself and up to five columns to its left:            m_sb   32 rows x 64 columns, row and column modulo
//   - in the row above the superblock, from one column left of the block on:  m_l1   the last row of a superblock row, 2 copies
//   - in the third and fifth row above it, at odd columns only:               m_lf   both rows, half the columns, fewer fields
// m_l1 has two copies, used in turn by superblock rows: the top-left read of a block at the superblock's left edge comes
// after the superblock to the left has stored its own last row at that column. No reader of rows -3 / -5 looks left of
// its block. A read outside this window answers with something else's entry: no user takes it (tb/mv_win_check.sv).
//
// rd_written: above the superblock and to its left everything in the tile is decoded; right of it nothing is. Inside it a
// column is decoded from the top down, so one row count a column (`dep`) says it. The counts take the whole block at once, not
// with the fill: the fill of a superblock's last block still runs while the next superblock is read, and would set them there.
// They are cleared at every superblock's start, so no answer depends on what a store held before.
module mv_mem
  import syn_pkg::*;
#(
    parameter int ML2C = 10                       // log2 of the frame's width in 4x4 units (a tile has at most 1024)
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        sb128,
    input  logic        sb_new,                   // the superblock at sb_r, sb_c starts (its first read comes later)
    input  logic [MIW-1:0] sb_r, sb_c,            // the superblock of the block being decoded
    input  logic        we,
    input  logic [MIW-1:0] w_r, w_c,
    input  logic [5:0]  w_bw4, w_bh4,
    input  mv_ent_t     w_data,
    output logic        busy,
    input  logic        clr,                      // a superblock row starts: see c_busy
    input  logic [MIW-1:0] rd_row, rd_col,
    output mv_ent_t     rd_ent,
    output logic        rd_written
);
    // The stored fields. A vector component has 15 bits (|Mv| < 1 << 14 by conformance, spec 6.10.25). The far rows are
    // read by the scans only, which take no more than mv_far_t.
    typedef struct packed {
        logic        is_inter;
        logic [3:0]  ref0, ref1;
        logic signed [14:0] mv_row, mv_col, mv1_row, mv1_col;
        logic        globalmv_fam;
        logic [4:0]  bsize;
    } mv_far_t;                                   // 75 bits
    typedef struct packed {
        mv_far_t     scan;
        logic        newmv_fam, skip_mode, comp_group_idx, compound_idx;
        logic [1:0]  interp0, interp1;
        logic        seg_pred;
    } mv_near_t;                                  // 84 bits
    function automatic mv_near_t pack(input mv_ent_t e);
        pack = '{scan: '{is_inter: e.is_inter, ref0: e.ref0, ref1: e.ref1, mv_row: 15'(e.mv_row), mv_col: 15'(e.mv_col),
                        mv1_row: 15'(e.mv1_row), mv1_col: 15'(e.mv1_col), globalmv_fam: e.globalmv_fam, bsize: e.bsize},
                 newmv_fam: e.newmv_fam, skip_mode: e.skip_mode, comp_group_idx: e.comp_group_idx, compound_idx: e.compound_idx,
                 interp0: e.interp0, interp1: e.interp1, seg_pred: e.seg_pred};
    endfunction
    function automatic mv_ent_t unpack(input mv_near_t n);
        unpack = '{is_inter: n.scan.is_inter, ref0: n.scan.ref0, ref1: n.scan.ref1, mv_row: 16'(n.scan.mv_row), mv_col: 16'(n.scan.mv_col),
                   mv1_row: 16'(n.scan.mv1_row), mv1_col: 16'(n.scan.mv1_col), newmv_fam: n.newmv_fam, globalmv_fam: n.scan.globalmv_fam,
                   bsize: n.scan.bsize, skip_mode: n.skip_mode, comp_group_idx: n.comp_group_idx, compound_idx: n.compound_idx,
                   interp0: n.interp0, interp1: n.interp1, seg_pred: n.seg_pred};
    endfunction
    localparam int NW = $bits(mv_near_t), FW = $bits(mv_far_t);

    // ---------------------------------------------------------------- the area fill
    // At a superblock row's start the fill stands still for as many clocks as the superblock has rows. Until K60-252 they
    // cleared the row's written bits; nothing needs them now. They are kept so that this change moves no clock.
    logic        c_busy, w_busy, b_new;           // b_new: the clock after a block was taken
    logic [5:0]  c_n;
    logic [5:0]  wi, wj;
    logic [MIW-1:0] b_r, b_c;
    logic [5:0]  b_w, b_h;
    mv_near_t    b_d;
    logic [MIW-1:0] w_rr, w_cc;                   // the unit stored in this clock
    assign busy = c_busy || w_busy;
    always_ff @(posedge clk) begin
        if (rst) c_busy <= 1'b0;
        else if (!c_busy) begin
            if (clr) begin c_busy <= 1'b1; c_n <= sb128 ? 6'd32 : 6'd16; end
        end else begin
            if (c_n == 6'd1) c_busy <= 1'b0;
            c_n <= c_n - 6'd1;
        end
    end
    always_ff @(posedge clk) begin
        b_new <= we && !w_busy && !rst;
        if (rst) w_busy <= 1'b0;
        else if (!w_busy) begin
            if (we) begin
                w_busy <= 1'b1; b_r <= w_r; b_c <= w_c; b_w <= w_bw4; b_h <= w_bh4; b_d <= pack(w_data); wi <= 6'd0; wj <= 6'd0;
            end
        end else if (!c_busy) begin
            if (wj + 6'd1 < b_w) wj <= wj + 6'd1;
            else begin
                wj <= 6'd0;
                if (wi + 6'd1 < b_h) wi <= wi + 6'd1;
                else w_busy <= 1'b0;
            end
        end
    end
    assign w_rr = b_r + MIW'(wi); assign w_cc = b_c + MIW'(wj);

    // ---------------------------------------------------------------- the stores (each: one write, one registered read)
    // the low four bits of a row in its superblock's lower half: 15 the last row, 13 and 11 the far ones (bit 2 tells them apart)
    logic        fill, w_low, w_l1, w_lf;
    assign fill  = w_busy && !c_busy && !rst;
    assign w_low = w_rr[4] || !sb128;             // the last 16 rows of the superblock
    assign w_l1  = fill && w_low && w_rr[3:0] == 4'd15;
    assign w_lf  = fill && w_low && (w_rr[3:0] == 4'd13 || w_rr[3:0] == 4'd11) && w_cc[0];
    logic        w_par, r_par;                    // the superblock row's copy of m_l1
    assign w_par = sb128 ? w_rr[5] : w_rr[4];
    assign r_par = sb128 ? rd_row[5] : rd_row[4];
    (* ram_style = "block" *) logic [NW-1:0] m_sb [0:2047];
    (* ram_style = "block" *) logic [NW-1:0] m_l1 [0:(2 << ML2C)-1];
    (* ram_style = "block" *) logic [FW-1:0] m_lf [0:(1 << ML2C)-1];
    logic [NW-1:0] sb_q, l1_q;
    logic [FW-1:0] lf_q, b_far;
    assign b_far = b_d.scan;
    always_ff @(posedge clk) begin
        if (fill) m_sb[{w_rr[4:0], w_cc[5:0]}] <= b_d;
        sb_q <= m_sb[{rd_row[4:0], rd_col[5:0]}];
    end
    always_ff @(posedge clk) begin
        if (w_l1) m_l1[{w_par, w_cc[ML2C-1:0]}] <= b_d;
        l1_q <= m_l1[{r_par, rd_col[ML2C-1:0]}];
    end
    always_ff @(posedge clk) begin
        if (w_lf) m_lf[{w_rr[2], w_cc[ML2C-1:1]}] <= b_far;
        lf_q <= m_lf[{rd_row[2], rd_col[ML2C-1:1]}];
    end

    // ---------------------------------------------------------------- the rows decoded in each column of the superblock
    logic [5:0]  dep [0:31];
    logic [4:0]  m;                               // the superblock's size - 1
    assign m = {sb128, 4'd15};
    always_ff @(posedge clk) begin
        for (int k = 0; k < 32; k++) begin
            if (rst || sb_new) dep[k] <= 6'd0;
            else if (b_new && 6'(k) >= {1'b0, b_c[4:0] & m} && 6'(k) < {1'b0, b_c[4:0] & m} + b_w) dep[k] <= {1'b0, b_r[4:0] & m} + b_h;
        end
    end

    // ---------------------------------------------------------------- the answer
    // Where the position lies is decided in the memories' clock. b_new delays the counts' change by a clock, so a read
    // in the clock of `we` sees them without that block, as it always did.
    logic [MIW-1:0] r1, c1;
    logic        above, left, in_sb;
    always_comb begin
        above  = r1[MIW-1:4] < sb_r[MIW-1:4];
        left   = c1[MIW-1:4] < sb_c[MIW-1:4];
        in_sb  = c1[MIW-1:5] == sb_c[MIW-1:5] && (sb128 || c1[4] == sb_c[4]);
    end
    always_ff @(posedge clk) begin
        r1 <= rd_row; c1 <= rd_col;
        rd_written <= above || left || (in_sb && {1'b0, r1[4:0] & m} < dep[c1[4:0] & m]);
        rd_ent <= unpack(!above ? sb_q : (r1[3:0] == 4'd15) ? l1_q : {lf_q, {(NW - FW){1'b0}}});
    end

`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst) begin
        if (we && (w_data.mv_row[15] != w_data.mv_row[14] || w_data.mv_col[15] != w_data.mv_col[14] || w_data.mv1_row[15] != w_data.mv1_row[14] || w_data.mv1_col[15] != w_data.mv1_col[14]))
            $error("mv_mem %m: a motion vector component of more than 15 bits");
        // the counts belong to the block's own superblock: a block is taken, and its counts are in, before the next one starts
        if (b_new && (sb_new || ((b_r ^ sb_r) & ~MIW'(m)) != '0 || ((b_c ^ sb_c) & ~MIW'(m)) != '0))
            $error("mv_mem %m: block (%0d, %0d) taken outside the superblock (%0d, %0d)", b_r, b_c, sb_r, sb_c);
    end
`endif
endmodule
