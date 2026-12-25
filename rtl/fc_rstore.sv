// Row store of the streaming filter chain (docs/filter-chain.md): the pre-filter samples of the superblock rows being
// reconstructed, organised so that the chain reads a whole 4x4 block in a clock. It is a mirror: every write of the
// reconstruction stage to the frame memory (frame_mem_w's output: an aligned group of four samples with lane
// enables) is repeated here, as edge_line repeats the last lines. The frame memory stays what reconstruction reads.
// Per plane four memories, one per line of a block (y mod 4), each addressed by {4x4 row, 4x4 column}: a group write
// goes to one of them, a block read takes the same address from all four.
// The 4x4 rows are a ring: a plane keeps its last 1 << RBY (luma) or 1 << RBC (chroma) block rows. A row must be read
// by the chain before reconstruction comes round to its place again (the decoder's sequencer holds reconstruction
// back as it does for the frame memory's ring).
// Read: block (row0 of the band + bk_row, bk_col) of plane p, 192 bits the clock after bk_re, held until the next
// read; sample (line l, column c) at bits (4 l + c) * 12, as lf_feed takes it.
// Each of those memories is four block RAMs of 12-bit words, one per sample lane, each with its lane's write enable
// (until 2026-12-01 one memory of 72-bit words, a sample in the low 12 bits of an 18-bit lane so that the lane enables
// were byte-write enables: a third of every word unused; 768 RAMB36 in image u200-k4bx80-3a22c6e).
// The write port goes through a register (a write lands in the memory one clock later than frame_mem_w issues it):
// its sources are the reconstruction stage's write logic and its sinks block RAM pins all over the store, a net that
// was the longest of the decoder in the routed 100 MHz image (2026-11-17: 9.4 ns of route in a 10 ns path). The chain
// reads a band only after the band's reconstruction is over, so the clock goes unseen.
// Since K60-139 a reconstruction write may be an aligned run of 16 samples (we16): a line's memories are four by
// column phase x[3:2] (address {4x4 row, 4x4 column quad}), as the frame memory's banks are, so the run's four
// groups go to one word of each. Until then they were two by x[2]; the block RAM count is the same.
module fc_rstore
  import syn_pkg::*;
#(
    parameter int FBX = 11,                  // log2 of the frame memory's sample columns / lines
    parameter int FBY = 11,
    parameter int CW = 10,                   // log2 of the most 4x4 columns of a plane (>= FBX - 2)
    parameter int CWC = CW,                  // the same for a chroma plane's memories (CW - 1 when chroma is always subsampled)
    parameter int RBY = 6,                   // log2 of the 4x4 rows kept: luma, chroma
    parameter int RBC = 5
) (
    input  logic                clk,
    input  logic                ssy,         // chroma is vertically subsampled (the band's first chroma row is row0 >> 1)
    // the reconstruction stage's writes (frame_mem_w's output)
    input  logic                we,
    input  logic [3:0]          be,
    input  logic [1:0]          wplane,
    input  logic [FBX-1:0]      wx,
    input  logic [FBY-1:0]      wy,
    input  logic [47:0]         wdata,
    // its second 4-wide write of a cycle (the next group of the row, all four lanes)
    input  logic                we_b,
    input  logic [1:0]          wplane_b,
    input  logic [FBX-1:0]      wx_b,
    input  logic [FBY-1:0]      wy_b,
    input  logic [47:0]         wdata_b,
    // the chroma lane's two 4-wide writes (K60-105; a chroma plane, neighbouring groups of one line; never in a cycle
    // in which the writes above are to a chroma plane)
    input  logic                we_c,
    input  logic [3:0]          be_c,
    input  logic [1:0]          wplane_c,
    input  logic [FBX-1:0]      wx_c,
    input  logic [FBY-1:0]      wy_c,
    input  logic [47:0]         wdata_c,
    input  logic                we_d,
    input  logic [FBX-1:0]      wx_d,
    input  logic [47:0]         wdata_d,
    // a write of the aligned run of 16 samples at wx16, one enable a sample (never in a cycle with a write above to
    // the same plane)
    input  logic                we16 = 1'b0,
    input  logic [15:0]         be16 = '0,
    input  logic [1:0]          wplane16 = '0,
    input  logic [FBX-1:0]      wx16 = '0,
    input  logic [FBY-1:0]      wy16 = '0,
    input  logic [16*12-1:0]    wdata16 = '0,
    // the chain's reads, per plane
    input  logic [MIW-1:0]      row0,        // the band's first 4x4 luma row
    input  logic [2:0]          bk_re,
    input  logic [2:0][5:0]     bk_row,
    input  logic [2:0][CW-1:0]  bk_col,
    output logic [2:0][191:0]   bk_data
`ifndef SYNTHESIS
    // K60-245 shadow (simulation only): reconstruction's read of the frame memory answered from these memories, two
    // clocks after the request as the frame memory answers: the request through a register, like the writes, so that a
    // write of clock t is seen by a read of clock t + 1 and not by one of clock t
    ,
    input  logic                sh_clr = 1'b0,   // a new frame
    input  logic                sh_sb128 = 1'b0,
    input  logic                sh_re = 1'b0,
    input  logic [15:0]         sh_be = '0,  // the samples of the run the reader uses
    input  logic [1:0]          sh_plane = '0,
    input  logic [FBX-1:0]      sh_x = '0,
    input  logic [FBY-1:0]      sh_y = '0,
    output logic [15:0]         sh_stale,    // a sample of it was not written in this frame, or not at this line: overwritten, or not there yet
    output logic [191:0]        sh_data,     // the aligned run of 16 samples containing sh_x
    output logic                sh_conf,     // the clock after the request: the chain reads the same bank (64 luma lines) of the plane
    output logic                sh_coll,     // ... and: a write lands at the very address read
    output logic                sh_late      // a write landed in a block the chain has read already in its present band, or in an older one
`endif
);
`ifndef SYNTHESIS
    logic            sh_re_r; logic [1:0] sh_pl_r, sh_pl_q, sh_l_q; logic [15:0] sh_be_r; logic [FBX-1:0] sh_x_r; logic [FBY-1:0] sh_y_r, sh_y_q;
    logic [2:0]      cf_p, lt_p; logic [47:0] cl_p;
    logic [2:0][3:0][191:0] sh_all; logic [2:0][3:0][15:0] sh_st;
    logic [7:0]      sh_fr;                  // frames started: part of every sample's tag
    int sh_fault; initial if (!$value$plusargs("sh_fault=%d", sh_fault)) sh_fault = 0;   // 1: the read a clock too early (the checks must fire)
    always_ff @(posedge clk) if (sh_clr) sh_fr <= sh_fr + 8'd1;
    assign sh_stale = sh_st[sh_pl_q][sh_l_q];
    always_ff @(posedge clk) begin
        sh_re_r <= sh_re; sh_be_r <= sh_be; sh_pl_r <= sh_plane; sh_x_r <= sh_x; sh_y_r <= sh_y; sh_pl_q <= sh_pl_r; sh_l_q <= sh_y_r[1:0]; sh_y_q <= sh_y_r;
    end
    assign sh_data = sh_all[sh_pl_q][sh_l_q];
    assign sh_conf = |cf_p; assign sh_coll = |cl_p; assign sh_late = |lt_p;
`endif
    logic            we_r, we_b_r;
    logic [3:0]      be_r;
    logic [1:0]      wplane_r, wplane_b_r;
    logic [FBX-1:0]  wx_r, wx_b_r;
    logic [FBY-1:0]  wy_r, wy_b_r;
    logic [47:0]     wd_a, wd_b;
    logic            we_c_r, we_d_r;
    logic [3:0]      be_c_r;
    logic [1:0]      wplane_c_r;
    logic [FBX-1:0]  wx_c_r, wx_d_r;
    logic [FBY-1:0]  wy_c_r;
    logic [47:0]     wd_c, wd_d;
    always_ff @(posedge clk) begin
        we_c_r <= we_c; be_c_r <= be_c; wplane_c_r <= wplane_c; wx_c_r <= wx_c; wy_c_r <= wy_c; we_d_r <= we_d; wx_d_r <= wx_d;
        wd_c <= wdata_c; wd_d <= wdata_d;
    end
    always_ff @(posedge clk) begin
        we_r <= we; be_r <= be; wplane_r <= wplane; wx_r <= wx; wy_r <= wy;
        we_b_r <= we_b; wplane_b_r <= wplane_b; wx_b_r <= wx_b; wy_b_r <= wy_b;
        wd_a <= wdata; wd_b <= wdata_b;
    end
    logic            we16_r;
    logic [15:0]     be16_r;
    logic [1:0]      wplane16_r;
    logic [FBX-1:0]  wx16_r;
    logic [FBY-1:0]  wy16_r;
    logic [16*12-1:0] wd_w;
    always_ff @(posedge clk) begin
        we16_r <= we16; be16_r <= be16; wplane16_r <= wplane16; wx16_r <= wx16; wy16_r <= wy16; wd_w <= wdata16;
    end
    generate for (genvar p = 0; p < 3; p++) begin : g_p
        localparam int RB = (p == 0) ? RBY : RBC;
        localparam int CWP = (p == 0) ? CW : CWC;
        localparam int AW = RB + CWP - 2;                    // {4x4 row, 4x4 column quad}
        logic [AW-1:0]  wa_a, wa_b, wa_c, wa_d, wa_w, ra;
        logic [MIW-1:0] rrow;
        logic [1:0]     rpar_q;                              // column phase of the block last read
        always_comb begin
            wa_a = {RB'(wy_r >> 2), (CWP-2)'(wx_r >> 4)};
            wa_b = {RB'(wy_b_r >> 2), (CWP-2)'(wx_b_r >> 4)};
            wa_c = {RB'(wy_c_r >> 2), (CWP-2)'(wx_c_r >> 4)};
            wa_d = {RB'(wy_c_r >> 2), (CWP-2)'(wx_d_r >> 4)};
            wa_w = {RB'(wy16_r >> 2), (CWP-2)'(wx16_r >> 4)};
            rrow = ((p != 0 && ssy) ? (row0 >> 1) : row0) + MIW'(bk_row[p]);
            ra = {RB'(rrow), (CWP-2)'(bk_col[p] >> 2)};
        end
        always_ff @(posedge clk) if (bk_re[p]) rpar_q <= bk_col[p][1:0];
`ifndef SYNTHESIS
        logic [AW-1:0] sh_ra, sh_ra0;
        assign sh_ra0 = {RB'(sh_y >> 2), (CWP-2)'(sh_x >> 4)};
        assign sh_ra = {RB'(sh_y_r >> 2), (CWP-2)'(sh_x_r >> 4)};
        assign cf_p[p] = sh_re_r && sh_pl_r == 2'(p) && bk_re[p] && (sh_ra[AW-1 -: 2] == ra[AW-1 -: 2]);
        // the last block the chain has read in its present band, and any write at or before it (column order)
        logic           ch_on; logic [MIW-1:0] ch_r0, ch_row; logic [CW-1:0] ch_col;
        always_ff @(posedge clk) if (sh_clr) ch_on <= 1'b0; else if (bk_re[p]) begin ch_on <= 1'b1; ch_r0 <= row0; ch_row <= rrow; ch_col <= bk_col[p]; end
                                 else if (ch_r0 != row0) ch_on <= 1'b0;
        function automatic logic late(input logic we_i, input logic [1:0] pl, input logic [FBX-1:0] x, input logic [FBY-1:0] y);
            logic [MIW-1:0] r, b0, n; logic [CW-1:0] c;
            r = MIW'(y >> 2); c = CW'(x >> 2); b0 = (p != 0 && ssy) ? (row0 >> 1) : row0;
            n = MIW'(sh_sb128 ? 32 : 16) >> ((p != 0 && ssy) ? 1 : 0);
            late = we_i && pl == 2'(p) && ch_on && (ch_r0 == row0) && (r < b0 || (r < b0 + n && (c < ch_col || (c == ch_col && r <= ch_row))));
        endfunction
        assign lt_p[p] = late(we_r, wplane_r, wx_r, wy_r) || late(we_b_r, wplane_b_r, wx_b_r, wy_b_r) || late(we_c_r, wplane_c_r, wx_c_r, wy_c_r)
                         || late(we_d_r, wplane_c_r, wx_d_r, wy_c_r) || late(we16_r, wplane16_r, wx16_r, wy16_r);
`endif
        for (genvar l = 0; l < 4; l++) begin : g_l
            logic [11:0] q [0:3][0:3];                       // [column phase][lane]
            // one memory per column phase: the two 4-wide writes of a cycle are neighbouring groups of one line, so each
            // memory sees at most one of them (2026-11-23, K60-92), and a 16-wide write puts one group in each
            for (genvar c = 0; c < 4; c++) begin : g_c
                logic hit_a, hit_b, hit_c, hit_d, hit_w;
                logic [AW-1:0] wa;
                logic [47:0] wd;
                logic [3:0]  wbe;
                always_comb begin
                    hit_a = we_r && wplane_r == 2'(p) && wy_r[1:0] == 2'(l) && wx_r[3:2] == 2'(c);
                    hit_b = we_b_r && wplane_b_r == 2'(p) && wy_b_r[1:0] == 2'(l) && wx_b_r[3:2] == 2'(c);
                    hit_c = (p != 0) && we_c_r && wplane_c_r == 2'(p) && wy_c_r[1:0] == 2'(l) && wx_c_r[3:2] == 2'(c);
                    hit_d = (p != 0) && we_d_r && wplane_c_r == 2'(p) && wy_c_r[1:0] == 2'(l) && wx_d_r[3:2] == 2'(c);
                    hit_w = we16_r && wplane16_r == 2'(p) && wy16_r[1:0] == 2'(l);
                    wa  = hit_w ? wa_w : hit_a ? wa_a : hit_b ? wa_b : hit_c ? wa_c : wa_d;
                    wd  = hit_w ? wd_w[48 * c +: 48] : hit_a ? wd_a : hit_b ? wd_b : hit_c ? wd_c : wd_d;
                    wbe = hit_w ? be16_r[4 * c +: 4] : hit_a ? be_r : hit_b ? 4'hF : hit_c ? be_c_r : {4{hit_d}};
                end
                for (genvar i = 0; i < 4; i++) begin : g_s     // one memory per sample lane
                    (* ram_style = "block" *) logic [11:0] mem [1 << AW];
                    always_ff @(posedge clk) begin
                        if (wbe[i]) mem[wa] <= wd[12 * i +: 12];
                        if (bk_re[p]) q[c][i] <= mem[ra];
                    end
                end
`ifndef SYNTHESIS
                logic [FBY-1:0] wrow;                             // the line written (>> 2 below: with >> 2 here its block row / 4)
                assign wrow = (hit_w ? wy16_r : hit_a ? wy_r : hit_b ? wy_b_r : wy_c_r) >> 2;
                for (genvar i = 0; i < 4; i++) begin : g_sh
                    logic [11:0] sq, sq0, sq1;
                    always_ff @(posedge clk) if (sh_re_r && sh_pl_r == 2'(p) && sh_y_r[1:0] == 2'(l)) sq <= g_s[i].mem[sh_ra];
                    assign sh_all[p][l][(4 * c + i) * 12 +: 12] = (sh_fault == 1) ? sq1 : sq;
                    // every sample's tag: the frame and the picture's 4x4 row it was written for
                    logic [15:0] tag [1 << AW]; logic [15:0] tq, tq0, tq1; 
                    always_ff @(posedge clk) begin
                        if (wbe[i]) tag[wa] <= {sh_fr, 8'(wrow >> 2)};
                        if (sh_re_r && sh_pl_r == 2'(p) && sh_y_r[1:0] == 2'(l)) tq <= tag[sh_ra];
                        if (sh_fault == 1) begin sq0 <= g_s[i].mem[sh_ra0]; sq1 <= sq0; tq0 <= tag[sh_ra0]; tq1 <= tq0; end
                    end
                    assign sh_st[p][l][4 * c + i] = ((sh_fault == 1) ? tq1 : tq) != {sh_fr, 8'(sh_y_q >> 4)};
                end
                assign cl_p[16 * p + 4 * l + c] = sh_re_r && sh_pl_r == 2'(p) && sh_y_r[1:0] == 2'(l) && |(wbe & sh_be_r[4 * c +: 4]) && (wa == sh_ra);
                always_ff @(posedge clk) begin
                    if (32'(hit_a) + 32'(hit_b) + 32'(hit_c) + 32'(hit_d) + 32'(hit_w) > 1) $fatal(1, "fc_rstore: plane %0d line %0d: two writes of a cycle in column phase %0d", p, l, c);
                    // the write register is unseen only if no read asks for a word whose write is still in it
                    if (bk_re[p] && (hit_a || hit_b || hit_c || hit_d || hit_w) && bk_col[p][1:0] == 2'(c) && ra == wa)
                        $fatal(1, "fc_rstore: plane %0d line %0d read of a word still in the write register", p, l);
                end
`endif
            end
            for (genvar i = 0; i < 4; i++) begin : g_i
                assign bk_data[p][(4 * l + i) * 12 +: 12] = q[rpar_q][i];
            end
        end
    end endgenerate
endmodule
