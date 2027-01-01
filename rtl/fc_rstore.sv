// Row store of the streaming filter chain (docs/filter-chain.md, docs/column-chain.md section 12): the pre-filter samples of the last superblocks
// reconstructed, organised so that the chain reads a whole 4x4 block in a clock. It takes every write of the
// reconstruction stage (frame_mem_w's output: an aligned group of four samples with lane
// enables), as edge_line repeats the last lines. Since K60-256 it is the only memory of the reconstructed picture.
// Places (K60-266 step F2): not rows but superblocks. A superblock lies in the slot of its raster number modulo 16 (128x128) or 64 (64x64), the
// number the mode-info stores use (dec_top g_mih, which also holds reconstruction back: a slot is given to a new superblock only when all
// three planes of the chain have read the old one). The slot's low two bits are the bank, so neighbours in a row lie in different
// banks; the bits above them and the block's place inside its superblock are the address. Until then the store kept whole rows, 256 lines of the widest picture.
// A build without a frame window (simulation only) has a slot for every superblock of the picture.
// Memories: plane (3) x line of a 4x4 block (4) x column phase x[3:2] (4) x bank (4), each a word of four samples with a write enable
// a sample. A group written goes to one of them, a run of 16 to the four phases, a block read takes its four lines.
// Read: block (row0 of the band + bk_row, bk_col) of plane p in slot bk_slot, 16 samples the clock after bk_re unless bk_hold is up with it (reconstruction reads that bank), held until the next
// read of either reader in that bank; sample (line l, column c) at bits (4 l + c) * PW, as lf_feed takes it.
// The write port goes through a register (a write lands in the memory one clock later than frame_mem_w issues it):
// its sources are the reconstruction stage's write logic and its sinks memories all over the store. The chain
// reads a superblock only after its reconstruction is over, so the clock goes unseen.
// Second reader (K60-254, docs/no-fb0.md): reconstruction reads back what it wrote, through a port like a frame
// memory's (rc_*: the answer two clocks after the request; a write of clock t is seen by a read of clock t + 1). One read port a bank:
// where the two readers meet, reconstruction has it and the chain asks again (bk_hold). Only the phases a reader needs are read.
// No word is read in the clock it is written in (sram_1r1w checks it, with the whole word: a mask does not help): the chain is never in
// a superblock still being written, and reconstruction reads a word when all of it that will be written has been.
module fc_rstore
  import px_pkg::*;
  import syn_pkg::*;
#(
    parameter int FBX = 11,                  // log2 of the frame memory's sample columns / lines
    parameter int FBY = 11,
    parameter int CW = 10,                   // log2 of the most 4x4 columns of a plane (>= FBX - 2)
    parameter int SLW = 6,                   // log2 of the slots, counted in superblocks of 64 (one of 128 takes four)
    parameter bit WHOLE = 1'b0,              // 1: a slot for every superblock of the picture, {row, column} (simulation builds without a frame window)
    parameter bit SUB = 1'b1                 // chroma is always 4:2:0: a quarter of luma's words
) (
    input  logic                clk,
    input  logic                sb128, ssx, ssy,     // the frame's; they hold still while it is decoded
    input  logic [3:0][SLW-1:0] wbase,       // the slot column 0 of a superblock row has or would have, by the row modulo 4: reconstruction's rows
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
    input  logic [2:0]          bk_re,
    input  logic [2:0][5:0]     bk_row,
    input  logic [2:0][CW-1:0]  bk_col,
    input  logic [2:0][SLW-1:0] bk_slot,     // the block's superblock's slot
    output logic [2:0][16*PW-1:0]   bk_data,
    output logic [2:0]          bk_hold          // the request of this clock is not taken, reconstruction reads that bank: ask again (K60-257)
    // reconstruction's read. rc_kill comes the clock after the request: edge_line answers it, no bank is read
    ,
    input  logic                rc_re = 1'b0,
    input  logic                rc_r16 = 1'b0,   // the aligned run of 16 samples containing rc_x (rc_rdata16), not only its group of 4
    input  logic [3:0]          rc_ph = 4'hF,    // with rc_r16: the groups of the run the reader uses; the others are not read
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
    input  logic [MIW-1:0]      row0 = '0,       // the band's first 4x4 luma row
    input  logic [2:0]          sh_took = '0,    // the chain counts its request of this clock as taken
    output logic                rc_lost,         // the clock after the request: the chain takes the same bank's data for its own
    output logic [15:0]         sh_stale,        // with the data: a sample of the run was not written in this frame, or not at this line
    output logic                sh_late          // a write landed in a block the chain has read already in its present band, or in an older one
`endif
);
    logic [3:0]      rq_ph;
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
        rq_v <= rc_re; rq_16 <= rc_r16; rq_c <= rc_col; rq_ph <= rc_ph; rq_pl <= rc_plane; rq_x <= rc_x; rq_y <= rc_y;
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
    int chk_off;  initial if (!$value$plusargs("chk_off=%d", chk_off)) chk_off = 0;      // checks switched off, to see what else finds a fault: bit 1 the tags, bit 2 a word still in the write register (bit 0: dec_top, bit 2 also sram_1r1w)
    logic [2:0]      lt_p, bt_p;
    logic [2:0][3:0][15:0] sh_st;                // [plane][line]
    logic [7:0]      sh_fr;                      // frames started: part of every sample's tag
    logic [7:0]      sh_xq;                      // the superblock column and the 4x4 row read
    logic [15:0]     sh_yq;
    logic [1:0]      sh_lq, sh_pq;
    always_ff @(posedge clk) begin
        if (sh_clr) sh_fr <= sh_fr + 8'd1;
        sh_xq <= 8'(rq_x >> (((rq_pl != 2'd0) && ssx) ? 5 : 6)); sh_yq <= 16'(rq_y >> 2); sh_lq <= rq_y[1:0]; sh_pq <= rq_pl;
    end
    logic sh_cq; always_ff @(posedge clk) begin
        sh_cq <= rq_c;
        if (rc_re && rc_col && (rc_r16 || rc_x[1:0] != 2'd3 || rc_y[1:0] != 2'd0)) $fatal(1, "fc_rstore: a column read at x %0d y %0d", rc_x, rc_y);
    end
    assign sh_stale = chk_off[1] ? '0 : sh_cq ? (sh_st[sh_pq][0] | sh_st[sh_pq][1] | sh_st[sh_pq][2] | sh_st[sh_pq][3]) : sh_st[sh_pq][sh_lq];
    assign rc_lost = |lost_p; assign sh_late = |lt_p;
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
    // ---- the slots. The chain's comes ready from its request's registers (lf_feed); those of the writes and of reconstruction's reads are added up here,
    // behind their registers: a superblock row's first slot and the column. In front of the registers there is no time left (docs/column-chain.md section 12)
    logic sb128_q, ssx_q, ssy_q;
    logic sb64_h; always_ff @(posedge clk) sb64_h <= !sb128;      // for bk_hold alone: sb128_q has the addresses of every memory to drive (inverted, or synthesis makes them one)
    always_ff @(posedge clk) begin sb128_q <= sb128; ssx_q <= SUB || ssx; ssy_q <= SUB || ssy; end
    // ch is a constant where this is used: a plane's memories need no choice between luma's and chroma's superblock size
    function automatic logic [SLW-1:0] slot(input logic ch, input logic [FBX-1:0] x, input logic [FBY-1:0] y);
        logic [FBX-7:0] xc; logic [FBY-7:0] yr;                  // superblock column and row
        logic hx, hy; hx = ch && (SUB || ssx_q); hy = ch && (SUB || ssy_q);
        xc = (FBX-6)'((sb128_q ? x >> 1 : x) >> (hx ? 5 : 6)); yr = (FBY-6)'((sb128_q ? y >> 1 : y) >> (hy ? 5 : 6));
        if (WHOLE) slot = sb128_q ? SLW'({(FBY-7)'(yr), (FBX-7)'(xc)}) : SLW'({yr, xc});
        else       slot = wbase[yr[1:0]] + SLW'(xc);
    endfunction
    logic [2:0][SLW-1:0] sl_b;
    always_comb begin
        sl_b = bk_slot;
`ifndef SYNTHESIS
        if (sh_fault == 10) for (int p = 0; p < 3; p++) sl_b[p] = sl_b[p] + SLW'(1);     // a planted fault: the chain's reads one slot off
`endif
    end
    generate for (genvar p = 0; p < 3; p++) begin : g_p
        localparam bit HALF = SUB && p != 0;
        localparam int WA = (SLW > 4 ? SLW + 4 : 8) - (HALF ? 2 : 0);      // a memory's address (fewer than 4 superblocks of 128, in tests only: some banks stay empty)
        localparam int AW = WA + 2;                              // the bank in front of it
        // slot, 4x4 row, run of 16. The row is the one inside the superblock (the writes and reconstruction's reads bring the picture's: the bits above are cut off). A subsampled chroma plane in memories of luma's size: the same, half as high
        function automatic logic [AW-1:0] place(input logic [SLW-1:0] sl, input logic [4:0] r, input logic [2:0] q);
            logic [SLW-1:0] s; logic [WA-1:0] w;
            s = sb128_q ? SLW'(sl[SLW-3:0]) : sl;                // a superblock of 128 has one of a quarter as many slots
            if (HALF)                 w = sb128_q ? WA'({s[SLW-1:2], r[3:0], q[1:0]}) : WA'({s[SLW-1:2], r[2:0], q[0]});
            else if (p != 0 && ssy_q) w = sb128_q ? WA'({s[SLW-1:2], 1'b0, r[3:0], q[2:0]}) : WA'({s[SLW-1:2], 1'b0, r[2:0], q[1:0]});
            else                      w = sb128_q ? WA'({s[SLW-1:2], r[4:0], q[2:0]}) : WA'({s[SLW-1:2], r[3:0], q[1:0]});
            place = {s[1:0], w};
        endfunction
        logic [AW-1:0]  wa_a, wa_c, wa_d, wa_w, ra, rra;
        logic [1:0]     rpar_q;                              // column phase of the block last read
        logic [SLW-1:0] sl_a, sl_c, sl_d, sl_w, sl_r;
        always_comb begin
            sl_a = slot(p != 0, wx_r, wy_r);     sl_w = slot(p != 0, wx16_r, wy16_r);
            sl_c = slot(p != 0, wx_c_r, wy_c_r); sl_d = slot(p != 0, wx_d_r, wy_c_r);
            sl_r = slot(p != 0, rq_x, rq_y);
`ifndef SYNTHESIS
            if (sh_fault == 2) sl_r = sl_r + SLW'(1);        // a planted fault: reconstruction's reads one slot off
`endif
            wa_a = place(sl_a, 5'(wy_r >> 2), 3'(wx_r >> 4));
            wa_c = place(sl_c, 5'(wy_c_r >> 2), 3'(wx_c_r >> 4));
            wa_d = place(sl_d, 5'(wy_c_r >> 2), 3'(wx_d_r >> 4));
            wa_w = place(sl_w, 5'(wy16_r >> 2), 3'(wx16_r >> 4));
            ra = place(sl_b[p], 5'(bk_row[p]), 3'(bk_col[p] >> 2));       // a band begins with a superblock row: bk_row is the row inside it
            rra = place(sl_r, 5'(rq_y >> 2), 3'(rq_x >> 4));
        end
        logic [1:0] rbk_q;                                   // and its bank
        always_ff @(posedge clk) if (bk_re[p]) begin rpar_q <= bk_col[p][1:0]; rbk_q <= ra[AW-1 -: 2]; end
        assign rq_bk[p] = rra[AW-1 -: 2];
        // Does reconstruction read the chain's bank? The answer goes back to the chain in the same clock, across the chip, so the addition is not in it:
        // need[i] is the superblock column, modulo 4, that lies in the chain's bank in the superblock row whose line bits are i; registers, a clock behind the
        // chain's slot. In the first clock of a new slot (its low bits tell) the chain gives way to any read of its plane. (The slot of a row's first
        // superblock is also seen a clock late: nothing of the row is read that early.)
        logic same_bank;
        if (WHOLE || SLW < 4 || (p != 0 && !SUB)) begin : g_any
            assign same_bank = rra[AW-1 -: 2] == ra[AW-1 -: 2];
        end else begin : g_need
            logic [7:0][1:0] need; logic [1:0] slot_q, xlo; logic [2:0] yi;
            always_ff @(posedge clk) begin
                slot_q <= sl_b[p][1:0];
                for (int i = 0; i < 8; i++) need[i] <= sl_b[p][1:0] - wbase[sb128_q ? i[2:1] : i[1:0]][1:0];      // (bits of i: 2'(i) is signed, and 2 and 3 would be -2 and -1, BUG-121)
            end
            assign yi = 3'(rq_y >> ((p != 0) ? 5 : 6)); assign xlo = sb64_h ? 2'(rq_x >> ((p != 0) ? 5 : 6)) : 2'(rq_x >> ((p != 0) ? 6 : 7));
            assign same_bank = (need[yi] == xlo) || (slot_q != sl_b[p][1:0]);
`ifndef SYNTHESIS
            always_ff @(posedge clk) if (rq_v && rq_pl == 2'(p) && !rc_kill && sh_fault == 0 && !same_bank && rra[AW-1 -: 2] == ra[AW-1 -: 2])
                $fatal(1, "fc_rstore: plane %0d: reconstruction reads line %0d, sample %0d in the chain's bank and the chain is not told", p, rq_y, rq_x);
`endif
        end
        assign bk_hold[p] = rq_v && !rc_kill && rq_pl == 2'(p) && same_bank;
        // who reads bank b: the chain, or reconstruction
        logic [3:0] ch_en, rc_en;
        always_comb for (int b = 0; b < 4; b++) begin
            rc_en[b] = rq_v && !rc_kill && rq_pl == 2'(p) && rra[AW-1 -: 2] == 2'(b);
            ch_en[b] = bk_re[p] && ra[AW-1 -: 2] == 2'(b);        // both: reconstruction has it, and bk_hold tells the chain
        end
`ifndef SYNTHESIS
        assign lost_p[p] = sh_took[p] && bk_hold[p];
        logic [3:0][3:0] bt_s;                                   // [line][sample] of the chain's block last read: not what it asked for
        logic [MIW-1:0] rrow; assign rrow = ((p != 0 && ssy_q) ? (row0 >> 1) : row0) + MIW'(bk_row[p]);      // the picture's row
        logic bt_v; always_ff @(posedge clk) bt_v <= !sh_clr && bk_re[p] && !bk_hold[p];
        assign bt_p[p] = bt_v && |bt_s;
        logic [7:0] bt_x; logic [15:0] bt_y;
        always_ff @(posedge clk) begin
            if (bk_re[p]) begin bt_x <= 8'(bk_col[p] >> ((p != 0 && ssx_q) ? 3 : 4)); bt_y <= 16'(rrow); end
            if (bt_p[p] && !chk_off[1]) $fatal(1, "fc_rstore: the filter chain reads plane %0d 4x4 row %0d in superblock column %0d (of 64): samples %h are another superblock's or frame's", p, bt_y, bt_x, bt_s);
        end
        // the last block the chain has read in its present band, and any write at or before it (column order)
        logic           ch_on; logic [MIW-1:0] ch_r0, ch_row; logic [CW-1:0] ch_col;
        always_ff @(posedge clk) if (sh_clr) ch_on <= 1'b0; else if (bk_re[p] && !bk_hold[p]) begin ch_on <= 1'b1; ch_r0 <= row0; ch_row <= rrow; ch_col <= bk_col[p]; end
                                 else if (ch_r0 != row0) ch_on <= 1'b0;
        function automatic logic late(input logic we_i, input logic [1:0] pl, input logic [FBX-1:0] x, input logic [FBY-1:0] y);
            logic [MIW-1:0] r, b0, n; logic [CW-1:0] c;
            r = MIW'(y >> 2); c = CW'(x >> 2); b0 = (p != 0 && ssy_q) ? (row0 >> 1) : row0;
            n = MIW'(sb128_q ? 32 : 16) >> ((p != 0 && ssy_q) ? 1 : 0);
            late = we_i && pl == 2'(p) && ch_on && (ch_r0 == row0) && (r < b0 || (r < b0 + n && (c < ch_col || (c == ch_col && r <= ch_row))));
        endfunction
        assign lt_p[p] = late(we_r, wplane_r, wx_r, wy_r) || late(we_c_r, wplane_c_r, wx_c_r, wy_c_r)
                         || late(we_d_r, wplane_c_r, wx_d_r, wy_c_r) || late(we16_r, wplane16_r, wx16_r, wy16_r);
`endif
        for (genvar l = 0; l < 4; l++) begin : g_l
`ifndef SYNTHESIS
            logic [3:0][3:0] bt_c; assign bt_s[l] = bt_c[rpar_q];
`endif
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
                    logic re_b;                              // the chain reads the four lines of its phase, reconstruction what it asks for
                    assign re_b = rc_en[b] ? (rq_c || rq_y[1:0] == 2'(l)) && (rq_16 ? rq_ph[c] : rq_x[3:2] == 2'(c)) : ch_en[b] && bk_col[p][1:0] == 2'(c);
                    sram_1r1w #(.DW(4*PW), .AW(WA), .BLOCK(1'b1), .LANES(4)) u_m (.clk, .we(wbe & {4{wa[AW-1 -: 2] == 2'(b)}}), .wa(wa[WA-1:0]), .wd,
                        .re(re_b), .ra(rc_en[b] ? rra[WA-1:0] : ra[WA-1:0]), .rd(q[b][4*PW * c +: 4*PW]));
                end
`ifndef SYNTHESIS
                // every sample's tag: the frame, the superblock column (of 64) and the 4x4 row it was written for. With `l` that is the superblock and the line
                logic [7:0] wcol; logic [15:0] wrow;
                assign wcol = 8'((hit_w ? wx16_r : hit_a ? wx_r : hit_c ? wx_c_r : wx_d_r) >> ((p != 0 && ssx_q) ? 5 : 6));
                assign wrow = 16'((hit_w ? wy16_r : hit_a ? wy_r : wy_c_r) >> 2);
                for (genvar i = 0; i < 4; i++) begin : g_sh
                    logic [31:0] tag [1 << AW]; logic [31:0] tq, bq;
                    always_ff @(posedge clk) begin
                        if (wbe[i]) tag[wa] <= {sh_fr, wcol, wrow};
                        if (rq_v && rq_pl == 2'(p) && (rq_c || rq_y[1:0] == 2'(l))) tq <= tag[rra];
                        if (bk_re[p] && bk_col[p][1:0] == 2'(c)) bq <= tag[ra];
                    end
                    assign sh_st[p][l][4 * c + i] = tq != {sh_fr, sh_xq, sh_yq};
                    assign bt_c[c][i] = bq != {sh_fr, bt_x, bt_y};
                end
                always_ff @(posedge clk) begin
                    if (32'(hit_a) + 32'(hit_c) + 32'(hit_d) + 32'(hit_w) > 1) $fatal(1, "fc_rstore: plane %0d line %0d: two writes of a cycle in column phase %0d", p, l, c);
                    // the write register is unseen only if no read asks for a word whose write is still in it
                    if (!chk_off[2] && bk_re[p] && !bk_hold[p] && (hit_a || hit_c || hit_d || hit_w) && bk_col[p][1:0] == 2'(c) && ra == wa)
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
