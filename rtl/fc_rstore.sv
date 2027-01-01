// Row store of the streaming filter chain (docs/filter-chain.md): the pre-filter samples of the superblock rows being
// reconstructed, organised so that the chain reads a whole 4x4 block in a clock. It takes every write of the
// reconstruction stage (frame_mem_w's output: an aligned group of four samples with lane
// enables), as edge_line repeats the last lines. Since K60-256 it is the only memory of the reconstructed picture.
// Per plane four memories, one per line of a block (y mod 4), each addressed by {4x4 row, 4x4 column}: a group write
// goes to one of them, a block read takes the same address from all four.
// The 4x4 rows are a ring: a plane keeps its last 1 << RBY (luma) or 1 << RBC (chroma) block rows. A row must be read
// by the chain before reconstruction comes round to its place again (the decoder's sequencer holds reconstruction
// back: dec_top hold_rs).
// Read: block (row0 of the band + bk_row, bk_col) of plane p, 16 samples the clock after bk_re unless bk_hold is up with it (reconstruction reads that bank), held until the next
// read of either reader in that bank; sample (line l, column c) at bits (4 l + c) * PW, as lf_feed takes it.
// Each of those memories is four block RAMs of one sample a word, one per sample lane, each with its lane's write enable
// (until 2026-12-01 one memory of 72-bit words, a sample in the low 12 bits of an 18-bit lane so that the lane enables
// were byte-write enables: a third of every word unused; 768 RAMB36 in image u200-k4bx80-3a22c6e).
// The write port goes through a register (a write lands in the memory one clock later than frame_mem_w issues it):
// its sources are the reconstruction stage's write logic and its sinks block RAM pins all over the store, a net that
// was the longest of the decoder in the routed 100 MHz image (2026-11-17: 9.4 ns of route in a 10 ns path). The chain
// reads a band only after the band's reconstruction is over, so the clock goes unseen.
// Since K60-139 a reconstruction write may be an aligned run of 16 samples (we16): a line's memories are four by
// column phase x[3:2] (address {4x4 row, 4x4 column quad}), as the frame memory's banks are, so the run's four
// groups go to one word of each. Until then they were two by x[2]; the block RAM count is the same.
// Second reader (K60-254, docs/no-fb0.md): reconstruction reads back what it wrote, through a port like a frame
// memory's (rc_*: the answer two clocks after the request; a write of clock t is seen by a read of clock t + 1). Every
// memory is four banks by the top two bits of the row, 64 luma lines each, one write and one read port a bank. The
// chain filters superblock rows that reconstruction has left, so the two readers are in different banks; where they are
// not, the chain has the bank and reconstruction's read is lost (rc_lost, simulation only: dec_top stops on it).
module fc_rstore
  import px_pkg::*;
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
    input  logic [4*PW-1:0]         wdata,
    // the chroma lane's two 4-wide writes (K60-105; a chroma plane, neighbouring groups of one line; never in a cycle
    // in which the writes above are to a chroma plane)
    input  logic                we_c,
    input  logic [3:0]          be_c,
    input  logic [1:0]          wplane_c,
    input  logic [FBX-1:0]      wx_c,
    input  logic [FBY-1:0]      wy_c,
    input  logic [4*PW-1:0]         wdata_c,
    input  logic                we_d,
    input  logic [FBX-1:0]      wx_d,
    input  logic [4*PW-1:0]         wdata_d,
    // a write of the aligned run of 16 samples at wx16, one enable a sample (never in a cycle with a write above to
    // the same plane)
    input  logic                we16 = 1'b0,
    input  logic [15:0]         be16 = '0,
    input  logic [1:0]          wplane16 = '0,
    input  logic [FBX-1:0]      wx16 = '0,
    input  logic [FBY-1:0]      wy16 = '0,
    input  logic [16*PW-1:0]    wdata16 = '0,
    // the chain's reads, per plane
    input  logic [MIW-1:0]      row0,        // the band's first 4x4 luma row
    input  logic [2:0]          bk_re,
    input  logic [2:0][5:0]     bk_row,
    input  logic [2:0][CW-1:0]  bk_col,
    output logic [2:0][16*PW-1:0]   bk_data,
    output logic [2:0]          bk_hold          // the request of this clock is not taken, reconstruction reads that bank: ask again (K60-257)
    // reconstruction's read. rc_kill comes the clock after the request: edge_line answers it, no bank is read
    ,
    input  logic                rc_re = 1'b0,
    input  logic                rc_r16 = 1'b0,   // the aligned run of 16 samples containing rc_x (rc_rdata16), not only its group of 4
    input  logic                rc_col = 1'b0,   // the four lines of the 4x4 block containing rc_x, rc_y (rc_rcol: their samples in the last column, x[1:0] = 3)
    input  logic [1:0]          rc_plane = '0,
    input  logic [FBX-1:0]      rc_x = '0,
    input  logic [FBY-1:0]      rc_y = '0,
    input  logic                rc_kill = 1'b0,
    output logic [PW-1:0]       rc_rdata,
    output logic [4*PW-1:0]         rc_rdata4,
    output logic [16*PW-1:0]        rc_rdata16,
    output logic [4*PW-1:0]         rc_rcol      // line l at [l*PW +: PW]
`ifndef SYNTHESIS
    // simulation only, for dec_top's comparison
    ,
    input  logic                sh_clr = 1'b0,   // a new frame
    input  logic                sh_sb128 = 1'b0,
    input  logic [2:0]          sh_took = '0,    // the chain counts its request of this clock as taken
    input  logic [15:0]         sh_be = '0,      // with the request: the samples of the run the reader uses
    output logic                rc_lost,         // the clock after the request: the chain takes the same bank's data for its own
    output logic [15:0]         sh_stale,        // with the data: a sample of the run was not written in this frame, or not at this line
    output logic                sh_coll,         // the clock after the request: a write lands at the very address read
    output logic                sh_late          // a write landed in a block the chain has read already in its present band, or in an older one
`endif
);
    logic            rq_v, rq_16, rq_c;              // the request, registered as the writes are
    logic [1:0]      rq_pl;
    logic [FBX-1:0]  rq_x;
    logic [FBY-1:0]  rq_y;
    logic [2:0][1:0] rq_bk;                      // its bank, had it been a read of plane p
    logic [1:0]      o_x;                        // the answer: the sample of its group
    // ... and which memories it comes from, one-hot, registered with the request's second clock: [plane][bank][line], for the
    // group of 4 also the column phase. A copy for each 12 (the group of 4: the blend's multiplier and the edges follow in
    // the same clock) or 4 PW bits (the run of 16) selected: one encoded select drove every output through 0.55 ns of buffers.
    // The four copies are four different functions, or synthesis makes one of them again (yosys does, whatever the
    // attribute): copies 1 and 3 are stored inverted, 2 and 3 are set only for a request (without one nobody takes the data)
    logic [3:0][2:0][3:0][3:0][3:0] o_s4;     // [sample lane][plane][bank][line][phase]
    logic [3:0][2:0][3:0][3:0]      o_s16;    // [phase][plane][bank][line]
    logic [2:0][3:0][3:0]           o_sc;     // the column read's: [plane][bank][phase]
    logic [1:0]      n_l;                        // the line, for the select
    logic [2:0][3:0][3:0]      n_s;
    logic [2:0][3:0][3:0][3:0] n_s4;
    logic [2:0][3:0][3:0][16*PW-1:0] rc_q;           // [plane][bank][line]
    logic [2:0]      lost_p;
    always_ff @(posedge clk) begin
        rq_v <= rc_re; rq_16 <= rc_r16; rq_c <= rc_col; rq_pl <= rc_plane; rq_x <= rc_x; rq_y <= rc_y;
        o_x <= rq_x[1:0];
        for (int p = 0; p < 3; p++) for (int b = 0; b < 4; b++) for (int c = 0; c < 4; c++) o_sc[p][b][c] <= rq_v && rq_c && rq_pl == 2'(p) && rq_bk[p] == 2'(b) && rq_x[3:2] == 2'(c);
        for (int i = 0; i < 4; i++) begin
            o_s4[i]  <= (n_s4 & {192{i < 2 || rq_v}}) ^ {192{i[0]}};
            o_s16[i] <= (n_s & {48{i < 2 || rq_v}}) ^ {48{i[0]}};
        end
    end
    always_comb
        for (int p = 0; p < 3; p++) for (int b = 0; b < 4; b++) for (int l = 0; l < 4; l++) begin
            n_s[p][b][l] = rq_pl == 2'(p) && rq_bk[p] == 2'(b) && n_l == 2'(l);
            for (int c = 0; c < 4; c++) n_s4[p][b][l][c] = n_s[p][b][l] && rq_x[3:2] == 2'(c);
        end
`ifdef SYNTHESIS
    assign n_l = rq_y[1:0];
`else
    int sh_fault; initial if (!$value$plusargs("sh_fault=%d", sh_fault)) sh_fault = 0;   // dec_top lists them
    assign n_l = (sh_fault == 1) ? rc_y[1:0] : rq_y[1:0];
    logic [2:0]      cl_p, lt_p;
    logic [2:0][3:0][15:0] sh_st;                // [plane][line]
    logic [7:0]      sh_fr;                      // frames started: part of every sample's tag
    logic [15:0]     sh_be_r;
    logic [7:0]      sh_yq;
    logic [1:0]      sh_lq, sh_pq;
    always_ff @(posedge clk) begin
        if (sh_clr) sh_fr <= sh_fr + 8'd1;
        sh_be_r <= sh_be; sh_yq <= 8'(rq_y >> 4); sh_lq <= rq_y[1:0]; sh_pq <= rq_pl;
    end
    logic sh_cq; always_ff @(posedge clk) begin
        sh_cq <= rq_c;
        if (rc_re && rc_col && (rc_r16 || rc_x[1:0] != 2'd3 || rc_y[1:0] != 2'd0)) $fatal(1, "fc_rstore: a column read at x %0d y %0d", rc_x, rc_y);
    end
    assign sh_stale = sh_cq ? (sh_st[sh_pq][0] | sh_st[sh_pq][1] | sh_st[sh_pq][2] | sh_st[sh_pq][3]) : sh_st[sh_pq][sh_lq];
    assign rc_lost = |lost_p; assign sh_coll = |cl_p; assign sh_late = |lt_p;
`endif
    always_comb begin
        rc_rdata16 = '0; rc_rdata4 = '0; rc_rcol = '0;
        for (int p = 0; p < 3; p++) for (int b = 0; b < 4; b++) for (int l = 0; l < 4; l++) for (int c = 0; c < 4; c++)
            rc_rcol[PW * l +: PW] |= rc_q[p][b][l][PW * (4 * c + 3) +: PW] & {PW{o_sc[p][b][c]}};
        for (int p = 0; p < 3; p++) for (int b = 0; b < 4; b++) for (int l = 0; l < 4; l++)
            for (int c = 0; c < 4; c++) for (int i = 0; i < 4; i++) begin
                rc_rdata16[PW * (4 * c + i) +: PW] |= rc_q[p][b][l][PW * (4 * c + i) +: PW] & {PW{o_s16[c][p][b][l] ^ c[0]}};
                rc_rdata4[PW * i +: PW]            |= rc_q[p][b][l][PW * (4 * c + i) +: PW] & {PW{o_s4[i][p][b][l][c] ^ i[0]}};
            end
    end
    assign rc_rdata = rc_rdata4[PW * o_x +: PW];
    logic            we_r;
    logic [3:0]      be_r;
    logic [1:0]      wplane_r;
    logic [FBX-1:0]  wx_r;
    logic [FBY-1:0]  wy_r;
    logic [4*PW-1:0]     wd_a;
    logic            we_c_r, we_d_r;
    logic [3:0]      be_c_r;
    logic [1:0]      wplane_c_r;
    logic [FBX-1:0]  wx_c_r, wx_d_r;
    logic [FBY-1:0]  wy_c_r;
    logic [4*PW-1:0]     wd_c, wd_d;
    always_ff @(posedge clk) begin
        we_c_r <= we_c; be_c_r <= be_c; wplane_c_r <= wplane_c; wx_c_r <= wx_c; wy_c_r <= wy_c; we_d_r <= we_d; wx_d_r <= wx_d;
        wd_c <= wdata_c; wd_d <= wdata_d;
    end
    always_ff @(posedge clk) begin
        we_r <= we; be_r <= be; wplane_r <= wplane; wx_r <= wx; wy_r <= wy;
        wd_a <= wdata;
    end
    logic            we16_r;
    logic [15:0]     be16_r;
    logic [1:0]      wplane16_r;
    logic [FBX-1:0]  wx16_r;
    logic [FBY-1:0]  wy16_r;
    logic [16*PW-1:0] wd_w;
    always_ff @(posedge clk) begin
        we16_r <= we16; be16_r <= be16; wplane16_r <= wplane16; wx16_r <= wx16; wy16_r <= wy16; wd_w <= wdata16;
    end
    generate for (genvar p = 0; p < 3; p++) begin : g_p
        localparam int RB = (p == 0) ? RBY : RBC;
        localparam int CWP = (p == 0) ? CW : CWC;
        localparam int AW = RB + CWP - 2;                    // {4x4 row, 4x4 column quad}
        logic [AW-1:0]  wa_a, wa_c, wa_d, wa_w, ra, rra;
        logic [MIW-1:0] rrow;
        // a 4x4 row's place, its bank in the top two bits: 64 luma lines a bank. A chroma store of 64 block rows (the builds
        // without a frame window) has room for 4:4:4, where that is the top two bits too; subsampled, 64 luma lines are 8 of
        // its rows, and the bank is the next two bits (with the top two, two superblock rows of 64 shared one)
        function automatic logic [RB-1:0] place(input logic [RB-1:0] r);
            logic [5:0] w;
            w = 6'(r);
            place = (p != 0 && RB == 6 && ssy) ? RB'({w[4:3], w[5], w[2:0]}) : r;
        endfunction
        logic [1:0]     rpar_q;                              // column phase of the block last read
        always_comb begin
            wa_a = {place(RB'(wy_r >> 2)), (CWP-2)'(wx_r >> 4)};
            wa_c = {place(RB'(wy_c_r >> 2)), (CWP-2)'(wx_c_r >> 4)};
            wa_d = {place(RB'(wy_c_r >> 2)), (CWP-2)'(wx_d_r >> 4)};
            wa_w = {place(RB'(wy16_r >> 2)), (CWP-2)'(wx16_r >> 4)};
            rrow = ((p != 0 && ssy) ? (row0 >> 1) : row0) + MIW'(bk_row[p]);
            ra = {place(RB'(rrow)), (CWP-2)'(bk_col[p] >> 2)};
            rra = {place(RB'(rq_y >> 2)), (CWP-2)'(rq_x >> 4)};
        end
        logic [1:0] rbk_q;                                   // and its bank
        always_ff @(posedge clk) if (bk_re[p]) begin rpar_q <= bk_col[p][1:0]; rbk_q <= ra[AW-1 -: 2]; end
        assign rq_bk[p] = rra[AW-1 -: 2];
        assign bk_hold[p] = rq_v && !rc_kill && rq_pl == 2'(p) && rra[AW-1 -: 2] == ra[AW-1 -: 2];
        // who reads bank b: the chain, or reconstruction
        logic [3:0] ch_en, rc_en;
        always_comb for (int b = 0; b < 4; b++) begin
            rc_en[b] = rq_v && !rc_kill && rq_pl == 2'(p) && rra[AW-1 -: 2] == 2'(b);
            ch_en[b] = bk_re[p] && ra[AW-1 -: 2] == 2'(b);        // both: reconstruction has it, and bk_hold tells the chain
        end
`ifndef SYNTHESIS
        assign lost_p[p] = sh_took[p] && bk_hold[p];
        logic [15:0] cl_b;
        assign cl_p[p] = |cl_b;
        // the last block the chain has read in its present band, and any write at or before it (column order)
        logic           ch_on; logic [MIW-1:0] ch_r0, ch_row; logic [CW-1:0] ch_col;
        always_ff @(posedge clk) if (sh_clr) ch_on <= 1'b0; else if (bk_re[p] && !bk_hold[p]) begin ch_on <= 1'b1; ch_r0 <= row0; ch_row <= rrow; ch_col <= bk_col[p]; end
                                 else if (ch_r0 != row0) ch_on <= 1'b0;
        function automatic logic late(input logic we_i, input logic [1:0] pl, input logic [FBX-1:0] x, input logic [FBY-1:0] y);
            logic [MIW-1:0] r, b0, n; logic [CW-1:0] c;
            r = MIW'(y >> 2); c = CW'(x >> 2); b0 = (p != 0 && ssy) ? (row0 >> 1) : row0;
            n = MIW'(sh_sb128 ? 32 : 16) >> ((p != 0 && ssy) ? 1 : 0);
            late = we_i && pl == 2'(p) && ch_on && (ch_r0 == row0) && (r < b0 || (r < b0 + n && (c < ch_col || (c == ch_col && r <= ch_row))));
        endfunction
        assign lt_p[p] = late(we_r, wplane_r, wx_r, wy_r) || late(we_c_r, wplane_c_r, wx_c_r, wy_c_r)
                         || late(we_d_r, wplane_c_r, wx_d_r, wy_c_r) || late(we16_r, wplane16_r, wx16_r, wy16_r);
`endif
        for (genvar l = 0; l < 4; l++) begin : g_l
            logic [3:0][16*PW-1:0] q;                            // [bank]: the four column phases' words
            // one memory per column phase: the chroma lane's two 4-wide writes of a cycle are neighbouring groups of one line, so each
            // memory sees at most one of them (2026-11-23, K60-92), and a 16-wide write puts one group in each
            for (genvar c = 0; c < 4; c++) begin : g_c
                logic hit_a, hit_c, hit_d, hit_w;
                logic [AW-1:0] wa;
                logic [4*PW-1:0] wd;
                logic [3:0]  wbe;
                always_comb begin
                    hit_a = we_r && wplane_r == 2'(p) && wy_r[1:0] == 2'(l) && wx_r[3:2] == 2'(c);
                    hit_c = (p != 0) && we_c_r && wplane_c_r == 2'(p) && wy_c_r[1:0] == 2'(l) && wx_c_r[3:2] == 2'(c);
                    hit_d = (p != 0) && we_d_r && wplane_c_r == 2'(p) && wy_c_r[1:0] == 2'(l) && wx_d_r[3:2] == 2'(c);
                    hit_w = we16_r && wplane16_r == 2'(p) && wy16_r[1:0] == 2'(l);
                    wa  = hit_w ? wa_w : hit_a ? wa_a : hit_c ? wa_c : wa_d;
                    wd  = hit_w ? wd_w[4*PW * c +: 4*PW] : hit_a ? wd_a : hit_c ? wd_c : wd_d;
                    wbe = hit_w ? be16_r[4 * c +: 4] : hit_a ? be_r : hit_c ? be_c_r : {4{hit_d}};
                end
                for (genvar b = 0; b < 4; b++) begin : g_b
                    logic re_b;                              // the chain reads all four phases and lines, as ever; reconstruction what it asks for
                    assign re_b = ch_en[b] || (rc_en[b] && (rq_c || rq_y[1:0] == 2'(l)) && (rq_16 || rq_x[3:2] == 2'(c)));
                    for (genvar i = 0; i < 4; i++) begin : g_s     // one memory per sample lane
                        (* ram_style = "block" *) logic [PW-1:0] mem [1 << (AW - 2)];
                        logic [PW-1:0] mq;
                        always_ff @(posedge clk) begin
                            if (wbe[i] && wa[AW-1 -: 2] == 2'(b)) mem[wa[AW-3:0]] <= wd[PW * i +: PW];
                            if (re_b) mq <= mem[rc_en[b] ? rra[AW-3:0] : ra[AW-3:0]];
`ifndef SYNTHESIS
                            if (px_pkg::sram_clash(re_b && wbe[i] && wa[AW-1 -: 2] == 2'(b) && wa[AW-3:0] == (rc_en[b] ? rra[AW-3:0] : ra[AW-3:0]))) mq <= ~mem[wa[AW-3:0]];
`endif
                        end
                        assign q[b][(4 * c + i) * PW +: PW] = mq;
                    end
                end
`ifndef SYNTHESIS
                // every sample's tag: the frame and the picture's 4x4 row it was written for
                logic [FBY-1:0] wrow;                             // the line written
                assign wrow = hit_w ? wy16_r : hit_a ? wy_r : wy_c_r;
                for (genvar i = 0; i < 4; i++) begin : g_sh
                    logic [15:0] tag [1 << AW]; logic [15:0] tq;
                    always_ff @(posedge clk) begin
                        if (wbe[i]) tag[wa] <= {sh_fr, 8'(wrow >> 4)};
                        if (rq_v && rq_pl == 2'(p) && (rq_c || rq_y[1:0] == 2'(l))) tq <= tag[rra];
                    end
                    assign sh_st[p][l][4 * c + i] = tq != {sh_fr, sh_yq};
                end
                assign cl_b[4 * l + c] = rq_v && rq_pl == 2'(p) && (rq_c || rq_y[1:0] == 2'(l)) && |(wbe & sh_be_r[4 * c +: 4]) && (wa == rra);
                always_ff @(posedge clk) begin
                    if (32'(hit_a) + 32'(hit_c) + 32'(hit_d) + 32'(hit_w) > 1) $fatal(1, "fc_rstore: plane %0d line %0d: two writes of a cycle in column phase %0d", p, l, c);
                    // the write register is unseen only if no read asks for a word whose write is still in it
                    if (bk_re[p] && !bk_hold[p] && (hit_a || hit_c || hit_d || hit_w) && bk_col[p][1:0] == 2'(c) && ra == wa)
                        $fatal(1, "fc_rstore: plane %0d line %0d read of a word still in the write register", p, l);
                end
`endif
            end
            for (genvar b = 0; b < 4; b++) begin : g_o
                assign rc_q[p][b][l] = q[b];
            end
            for (genvar i = 0; i < 4; i++) begin : g_i
                assign bk_data[p][(4 * l + i) * PW +: PW] = q[rbk_q][(4 * rpar_q + i) * PW +: PW];
            end
        end
    end endgenerate
endmodule
