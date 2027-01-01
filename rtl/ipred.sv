// openav1 — intra predictor (AV1 spec 7.11.2), NL pixels per clock (docs/intra-throughput.md, K60-172).
//
// The caller sets edge_log2w / edge_log2h, loads the prepared edges (AboveRow[0..w+h-1], LeftCol[0..w+h-1], top-left) through
// the edge write port, each side from index 0 upwards, sets the other parameters and pulses start (writes and start
// are taken one cycle late, see the port register). The block then
//   1. runs the spec's edge preparation passes in place for directional modes
//      (filter corner, intra edge filter per side, 2x upsampling per side),
//   2. for DC, divides the edge sums in one cycle (the sums of AboveRow[0..w-1] and LeftCol[0..h-1] are formed while
//      the edges are written: that is why edge_log2w / edge_log2h must hold from the first edge write on),
//   3. emits pred[i][j] in raster order, a group of columns per clock, positioned in the picture's aligned run of 16
//      samples (out_pix16 / out_be16; run_off = the block's x within its run, in groups of 4), with (x, y) of the
//      group's first pixel alongside. A group is NL pixels (NL = 4 or 8 interpolating lanes); 16 for the modes that
//      are constant along a row (DC, H_PRED at 180 degrees); 2 NL for V_PRED at 90 degrees in blocks at least that
//      wide (a lane's two above-row reads); a row, up to 16, for filter-intra (one 4x2 patch computed a clock, K60-212).
// R_IP_W of recon_top = 5 + setup + rows * ceil(w / group) (filter-intra: see S_FI): start seen, start register, S_SETUP, the pixels,
// S_DRAIN (done is raised with the last group). setup: DC with an edge 1; a directional mode's edge passes as before.
// With dc_only (a CfL block's DC) there are no pixels: the value is on dc_out when done is raised.
//
// Two sets of edges (K60-274): the next block's are loaded while this one is predicted. edge_set names the set the port
// writes, start_set at start the set the block is in; the block keeps it. Set 0 takes every size, set 1 blocks up to 16x16
// (above or left entries to 33). The caller never writes the set of the block being predicted, nor starts a block before its
// set is loaded; a set's edges are written in one go. The DC sums and the corner are kept a set, so a loaded block can wait
// while the other set is loaded.
//
// Edge storage: A[] = AboveRow, L[] = LeftCol, indexed -2 .. 257 (index -1 holds the top-left
// sample of that side, exactly like the spec's two arrays; upsampling may rewrite it).
// Filter-intra keeps the predicted pixels (max 32x32) for the recursion and is emitted from that store.
module ipred
  import px_pkg::*;
#(
    parameter int NL = 4                     // pixel lanes of S_PIX: 4 or 8 (each: two edge reads per side, the products)
) (
    input  logic          clk,
    input  logic          rst,

    // ---- edge write port (any time, into the set that is not being predicted). side 0 = AboveRow[idx], 1 = LeftCol[idx], 2 = top-left ----
    input  logic          edge_we,          // the top-left sample (edge_side 2)
    input  logic [1:0]    edge_side,
    input  logic [7:0]    edge_idx,
    input  logic [PW-1:0] edge_data,
    input  logic          edge_we4,          // AboveRow or LeftCol [edge_idx .. edge_idx+3] <= edge_data4 lanes (edge_idx a multiple of 4)
    input  logic [4*PW-1:0] edge_data4,
    input  logic          edge_set = 1'b0,   // the set written
    input  logic [2:0]    edge_log2w,       // the size of the block whose edges are written (the DC sums), held to the clock after the last write
    input  logic [2:0]    edge_log2h,

    // ---- parameters (sampled at start) ----
    input  logic          start,
    input  logic          start_set = 1'b0,  // the set of the block started
    input  logic [3:0]    mode,             // DC_PRED=0 .. PAETH_PRED=12 (spec order)
    input  logic          dc_only,          // with DC_PRED: form the DC value (dc_out) and emit no pixels (a CfL block's DC, K60-174)
    input  logic          use_filter_intra,
    input  logic [2:0]    filter_intra_mode,
    input  logic signed [2:0] angle_delta,  // -3..3
    input  logic [2:0]    log2w,            // 
    input  logic [2:0]    log2h,
    input  logic [1:0]    run_off,          // the block's x within its aligned run of 16 samples, / 4 (0 for w >= 16)
    input  logic [3:0]    bit_depth,
    input  logic          have_left,
    input  logic          have_above,
    input  logic          filter_type,      // smooth neighbour (intra filter type process)
    input  logic          edge_filter_en,   // enable_intra_edge_filter
    input  logic [6:0]    above_px,         // Min(w, maxX - x + 1)
    input  logic [6:0]    left_px,          // Min(h, maxY - y + 1)
    output logic          busy,
    output logic          done,
    output logic          rd_end,           // one clock a block, with done at the latest: at most 6 clocks later its edges have been read for the last time
    output logic          near_end,         // high from 3 clocks before done at the earliest until done (not for dc_only): a start may come 2 clocks after it rises (K60-274 n)
    output logic          rd_set,           // the set of the block being predicted: the one rd_end frees
    output logic [PW-1:0] dc_out,           // the DC value of the last DC_PRED block (valid from its done)

    // ---- prediction output stream ----
    output logic          out_valid,
    output logic [5:0]    out_x,
    output logic [5:0]    out_y,
    output logic [16*PW-1:0] out_pix16,     // the run of 16 samples that holds the group: sample m at [m*PW +: PW],
    output logic [15:0]   out_be16          // valid where out_be16[m]: pixels (out_x .., out_y) from m = 4 run_off + (out_x & 15)
);
    localparam int EOFF = 2;                 // edge index k is stored at k + EOFF
    localparam int ESZ  = 260;               // -2 .. 257

    localparam logic [3:0] DC_PRED = 0, SMOOTH_PRED = 9, SMOOTH_V_PRED = 10, SMOOTH_H_PRED = 11, PAETH_PRED = 12;

    // Idle-time port register (2026-10-31): the edge write port and start are taken one cycle late. The frame memory's
    // read data reached this port from the double-pumped memory's mid-cycle register (frame_mem_uram a_q_r, gone since K60-256), so the
    // logic between that register and the first clk register here has half a clk cycle; the U200 image at 100 MHz
    // missed by 0.21 ns on a_q_r -> the request merge below -> bwdA_r (11 LUT levels, 83 % routing). Registered, the
    // half cycle holds only the pixel selects of frame_mem_uram and recon_top and the merge has a full cycle. The
    // block's internal timing is unchanged (every input shifts together); the caller sees busy / done one cycle later
    // and already waits for done (recon_top R_IP_W).
    logic            edge_we_q, edge_we4_q, start_q;
    logic [1:0]      edge_side_q;
    logic [7:0]      edge_idx_q;
    logic [PW-1:0]   edge_data_q;
    logic [4*PW-1:0] edge_data4_q;
    logic            edge_set_q, start_set_q; // the set the port writes, the set started
    logic            pset;                   // the set of the block being predicted
    always_ff @(posedge clk) begin
        edge_we_q <= edge_we && !rst; edge_we4_q <= edge_we4 && !rst; start_q <= start && !rst;
        edge_side_q <= edge_side; edge_idx_q <= edge_idx; edge_data_q <= edge_data; edge_data4_q <= edge_data4;
        edge_set_q <= edge_set; start_set_q <= start_set; if (rst) pset <= 1'b0; else if (start_q) pset <= start_set_q;
    end

    // Edge storage in four banks each (entry e at bank e & 3, address e >> 2), as distributed RAM: every read site
    // is then a small asynchronous RAM port instead of a 260:1 mux. All writes come from the sequencer below and
    // never hit one bank twice in a clock (the 4-wide group write is aligned, the upsampler's pairs are adjacent).
    localparam int BKD = (ESZ + 3) / 4;
    (* ram_style = "distributed" *) logic [PW-1:0] A0 [0:BKD-1];
    (* ram_style = "distributed" *) logic [PW-1:0] A1 [0:BKD-1];
    (* ram_style = "distributed" *) logic [PW-1:0] A2 [0:BKD-1];
    (* ram_style = "distributed" *) logic [PW-1:0] A3 [0:BKD-1];
    (* ram_style = "distributed" *) logic [PW-1:0] L0 [0:BKD-1];
    (* ram_style = "distributed" *) logic [PW-1:0] L1 [0:BKD-1];
    (* ram_style = "distributed" *) logic [PW-1:0] L2 [0:BKD-1];
    (* ram_style = "distributed" *) logic [PW-1:0] L3 [0:BKD-1];
    // set 1: the same four banks a side, for blocks up to 16x16: entries -2 .. 33
    localparam int BKS = 9;
    (* ram_style = "distributed" *) logic [PW-1:0] sA0 [0:BKS-1];
    (* ram_style = "distributed" *) logic [PW-1:0] sA1 [0:BKS-1];
    (* ram_style = "distributed" *) logic [PW-1:0] sA2 [0:BKS-1];
    (* ram_style = "distributed" *) logic [PW-1:0] sA3 [0:BKS-1];
    (* ram_style = "distributed" *) logic [PW-1:0] sL0 [0:BKS-1];
    (* ram_style = "distributed" *) logic [PW-1:0] sL1 [0:BKS-1];
    (* ram_style = "distributed" *) logic [PW-1:0] sL2 [0:BKS-1];
    (* ram_style = "distributed" *) logic [PW-1:0] sL3 [0:BKS-1];
    // Edge read ports: NRP per side. Every port is read every clock at the address the sequencer state puts on it
    // (rp_addr, below); each consumer takes its values from its own ports. Reading the banks through a function
    // from many sites let Vivado merge the reads onto shared ports, and the netlist read zeros (LESSONS 2026-10-11).
    localparam int NRP = 2 * NL;
    // The addresses are edge indices (-2 .. 257) + EOFF: bank = [1:0], bank address = [8:2]. Whoever forms an address adds
    // EOFF to it, ahead of its lookahead register (K60-221: the addition stood here, between the state's select and the
    // banks' read multiplexers, at the head of the block's slowest paths, into fi_m_r and s_prep).
    // Every bank has its own copy of the addresses, formed with its own copy of the select (rsel, below): an address bit drives a
    // read multiplexer level of all the banks of its side, 1,369 loads, and the chain of buffers behind it was the slowest path of
    // recon_top (state to fi_m_r, 2.50 ns in Nangate45; K60-247). The bank select [1:0] is copy 0's.
    logic [8:0]        rp_eA [4][NRP], rp_eL [4][NRP];      // [bank][port]
    logic [PW-1:0]     rpA_d [NRP], rpL_d [NRP];
    always_comb begin
        for (int q = 0; q < NRP; q++) begin
            case (rp_eA[0][q][1:0])
                2'd0: rpA_d[q] = pset ? sA0[rp_eA[0][q][5:2]] : A0[rp_eA[0][q][8:2]];
                2'd1: rpA_d[q] = pset ? sA1[rp_eA[1][q][5:2]] : A1[rp_eA[1][q][8:2]];
                2'd2: rpA_d[q] = pset ? sA2[rp_eA[2][q][5:2]] : A2[rp_eA[2][q][8:2]];
                default: rpA_d[q] = pset ? sA3[rp_eA[3][q][5:2]] : A3[rp_eA[3][q][8:2]];
            endcase
            case (rp_eL[0][q][1:0])
                2'd0: rpL_d[q] = pset ? sL0[rp_eL[0][q][5:2]] : L0[rp_eL[0][q][8:2]];
                2'd1: rpL_d[q] = pset ? sL1[rp_eL[1][q][5:2]] : L1[rp_eL[1][q][8:2]];
                2'd2: rpL_d[q] = pset ? sL2[rp_eL[2][q][5:2]] : L2[rp_eL[2][q][8:2]];
                default: rpL_d[q] = pset ? sL3[rp_eL[3][q][5:2]] : L3[rp_eL[3][q][8:2]];
            endcase
        end
    end
    // Edge writes: each write site of the sequencer posts a request (side, edge index, value) into its own slot
    // for the current clock, and a bank takes the request addressed to it. So every bank has exactly one write
    // port (the LUT-RAM template) while the sequencer keeps its natural "write edge[k]" form. A later slot wins
    // over an earlier one, matching the statement order the sites had in the sequencer.
    localparam int NRQ = 6;
    logic                 rq_v    [NRQ];   // request valid
    logic                 rq_side [NRQ];   // 0 = above, 1 = left
    logic                 rq_set  [NRQ];   // the set written: the port's, or the predicted block's
    logic signed [9:0]    rq_idx  [NRQ];   // edge index -2 .. 257
    logic [PW-1:0]        rq_d    [NRQ];
    logic [9:0]           rq_e    [NRQ];   // idx + EOFF (0 .. 259): bank = rq_e[1:0], address = rq_e[8:2]
    logic          bweA [2][4], bweL [2][4];
    logic [6:0]    bwaA [4], bwaL [4];       // set 0's bank address
    logic [3:0]    bwsA [4], bwsL [4];       // set 1's: 9 entries a bank
    logic [PW-1:0] bwdA [2][4], bwdL [2][4];
    always_comb
        for (int g = 0; g < 2; g++) for (int b = 0; b < 4; b++) begin
            bweA[g][b] = 1'b0; bwdA[g][b] = '0;
            bweL[g][b] = 1'b0; bwdL[g][b] = '0;
            for (int r = 0; r < NRQ; r++)
                if (rq_v[r] && rq_e[r][1:0] == 2'(b) && rq_set[r] == 1'(g)) begin
                    if (!rq_side[r]) begin bweA[g][b] = 1'b1; bwdA[g][b] = rq_d[r]; end
                    else             begin bweL[g][b] = 1'b1; bwdL[g][b] = rq_d[r]; end
                end
        end
    always_comb
        for (int b = 0; b < 4; b++) begin
            bwaA[b] = '0; bwaL[b] = '0; bwsA[b] = '0; bwsL[b] = '0;
            for (int r = 0; r < NRQ; r++)
                if (rq_v[r] && rq_e[r][1:0] == 2'(b)) begin
                    if (!rq_set[r]) begin if (!rq_side[r]) bwaA[b] = rq_e[r][8:2]; else bwaL[b] = rq_e[r][8:2]; end
                    else            begin if (!rq_side[r]) bwsA[b] = rq_e[r][5:2]; else bwsL[b] = rq_e[r][5:2]; end
                end
        end
    // The resolved bank writes are registered and land one cycle after they are posted: the filter / upsample
    // arithmetic behind a bank read and the routing to the replicated banks (one copy per read port) were one path
    // (-1.09 ns at 80 MHz with the read addresses already registered, 2026-10-18). A value read the cycle after it
    // was posted therefore reads the old entry; the passes never do that: the edge filter reads from its group on only and
    // keeps the two samples before it (o0, o1), the upsampler reads only positions it has not yet written, and every other
    // write precedes its first read by two cycles, which costs a bubble in two places (S_EF_PRE behind the corner's write,
    // S_UP_DONE behind the last upsample step).
    logic          bweA_r [2][4], bweL_r [2][4];
    logic [6:0]    bwaA_r [4], bwaL_r [4];
    logic [3:0]    bwsA_r [4], bwsL_r [4];
    logic [PW-1:0] bwdA_r [2][4], bwdL_r [2][4];
    always_ff @(posedge clk) for (int g = 0; g < 2; g++) for (int b = 0; b < 4; b++) begin
        bweA_r[g][b] <= bweA[g][b] && !rst; bwdA_r[g][b] <= bwdA[g][b];
        bweL_r[g][b] <= bweL[g][b] && !rst; bwdL_r[g][b] <= bwdL[g][b];
    end
    always_ff @(posedge clk) for (int b = 0; b < 4; b++) begin
        bwaA_r[b] <= bwaA[b]; bwaL_r[b] <= bwaL[b]; bwsA_r[b] <= bwsA[b]; bwsL_r[b] <= bwsL[b];
    end
    // The values that are computed from edge reads (the edge filter's, the upsampler's, the smoothed corner) are not
    // posted as requests (K60-183): their operands are registered (aw_*, below, with the sequencer) and the value is
    // formed in the clock the write lands in, in front of the bank's write data. It lands in the same clock as when
    // it was a request, so the sequencer and its bubbles are unchanged; the edge read and the filter arithmetic are
    // no longer one path (address select, 65-entry read, five-term sum, clip and the request merge into bwdA_r /
    // bwdL_r: 2.78 ns in Nangate45, the block's longest). A request to the same bank wins, as a later slot did.
    // Four samples a clock, one a bank (K60-274 step f); which bank takes which sample is fixed for each kind of pass (aw_d, below).
    logic          aw_both_r, aw_side_r;              // an arithmetic write: to both sides (the corner), else to side
    logic [3:0]    aw_en_r;                           // the banks written
    logic [6:0]    aw_x_r [4];                        // their addresses
    logic [PW-1:0] aw_d [4];                          // their values, formed from the registered operands
    logic          bwwA [2][4], bwwL [2][4];
    logic [6:0]    bwxA [4], bwxL [4];
    logic [3:0]    bwzA [4], bwzL [4];       // set 1's
    logic [PW-1:0] bwyA [2][4], bwyL [2][4];
    always_comb for (int g = 0; g < 2; g++) for (int b = 0; b < 4; b++) begin
        logic hit;
        hit = aw_en_r[b] && (pset == 1'(g));
        bwwA[g][b] = bweA_r[g][b] || (hit && (aw_both_r || !aw_side_r));
        bwyA[g][b] = bweA_r[g][b] ? bwdA_r[g][b] : aw_d[b];
        bwwL[g][b] = bweL_r[g][b] || (hit && (aw_both_r || aw_side_r));
        bwyL[g][b] = bweL_r[g][b] ? bwdL_r[g][b] : aw_d[b];
    end
    always_comb for (int b = 0; b < 4; b++) begin
        bwxA[b] = bweA_r[0][b] ? bwaA_r[b] : aw_x_r[b]; bwxL[b] = bweL_r[0][b] ? bwaL_r[b] : aw_x_r[b];
        bwzA[b] = bweA_r[1][b] ? bwsA_r[b] : aw_x_r[b][3:0]; bwzL[b] = bweL_r[1][b] ? bwsL_r[b] : aw_x_r[b][3:0];
    end
    always_ff @(posedge clk) begin
        if (bwwA[0][0]) A0[bwxA[0]] <= bwyA[0][0];
        if (bwwA[1][0]) sA0[bwzA[0]] <= bwyA[1][0];
        if (bwwA[0][1]) A1[bwxA[1]] <= bwyA[0][1];
        if (bwwA[1][1]) sA1[bwzA[1]] <= bwyA[1][1];
        if (bwwA[0][2]) A2[bwxA[2]] <= bwyA[0][2];
        if (bwwA[1][2]) sA2[bwzA[2]] <= bwyA[1][2];
        if (bwwA[0][3]) A3[bwxA[3]] <= bwyA[0][3];
        if (bwwA[1][3]) sA3[bwzA[3]] <= bwyA[1][3];
        if (bwwL[0][0]) L0[bwxL[0]] <= bwyL[0][0];
        if (bwwL[1][0]) sL0[bwzL[0]] <= bwyL[1][0];
        if (bwwL[0][1]) L1[bwxL[1]] <= bwyL[0][1];
        if (bwwL[1][1]) sL1[bwzL[1]] <= bwyL[1][1];
        if (bwwL[0][2]) L2[bwxL[2]] <= bwyL[0][2];
        if (bwwL[1][2]) sL2[bwzL[2]] <= bwyL[1][2];
        if (bwwL[0][3]) L3[bwxL[3]] <= bwyL[0][3];
        if (bwwL[1][3]) sL3[bwzL[3]] <= bwyL[1][3];
    end
    logic [PW-1:0] TL_in [2];                // top-left as written through the port, a set; the block's own once smoothed

    // ------------------------------------------------------------------ latched parameters
    logic [3:0]  l_mode;
    logic        l_fi, l_dconly;
    logic [2:0]  l_fimode;
    logic [2:0]  l_log2w, l_log2h;
    logic [6:0]  w, h;
    logic [7:0]  wh;
    logic [3:0]  l_bd;
    logic        l_hl, l_ha, l_ft, l_efe;
    logic [6:0]  l_apx, l_lpx;
    logic [8:0]  p_angle;
    logic        up_a, up_l;
    logic [10:0] dx, dy;
    // The directional index products (i+1)*dx (per row) and (j+1)*dy (per lane) are kept in registers and
    // stepped as the position advances (+dx per row, +4*dy per lane step), instead of multiplied every cycle in
    // front of the edge-RAM address (a DSP into the read address was the block's worst path, -2.9 ns at 100 MHz).
    // dx/dy are derived as the block starts (S_IDLE) and the registers loaded in S_SETUP, so they are valid from
    // the first S_PIX cycle with no bypass mux in the address path.
    logic [16:0] idx_i_r;
    logic [16:0] idx_j_r [NL];
    logic [5:0]    px, py;
    logic [1:0]  l_roff;
    // The group of a clock, from the latched parameters (valid from S_SETUP on) and registered in S_SETUP for the
    // stepping: its size as a shift (4, 8 or 16 pixels), whether it is V_PRED's double group (lanes NL .. 2 NL - 1
    // from each lane's second above-row read), the lane index mask (lanes beyond a 4-wide
    // row repeat lanes 0..3, so that every sample of the run of 16 is one lane's output whatever the block's offset),
    // and the samples a group holds (the row's width if that is less).
    logic [2:0]  gl_c, gl_r;
    logic        vw_c, vw_r;
    logic [2:0]  lm_c, lm_r;
    logic [4:0]  gn_c, gn_r;
    // The position after this one (the S_PIX stepping: four lanes along the row, then the next row), used
    // both for the register updates and for the edge-read address lookahead below.
    logic        nx_row_end;
    logic [5:0]  nx_px, nx_py;
    logic [16:0] nx_idx_i;
    logic [16:0] nx_idx_j [NL];
    function automatic int lj(input int l, input logic [2:0] lm);       // the column (within the group) lane l computes
        lj = l & int'(lm);
    endfunction
    always_comb begin
        nx_row_end = (7'(px) + (7'd1 << gl_r) >= w);
        nx_px = nx_row_end ? 6'd0 : 6'(px + (6'd1 << gl_r));
        nx_py = nx_row_end ? py + 6'd1 : py;
        nx_idx_i = nx_row_end ? idx_i_r + 17'(dx) : idx_i_r;
        for (int l = 0; l < NL; l++) nx_idx_j[l] = nx_row_end ? 17'((lj(l, lm_r) + 1) * int'(dy)) : idx_j_r[l] + (17'(dy) << gl_r);
    end
    // Edge-read address lookahead: the S_PIX read addresses of a position are computed the cycle before, from
    // the next-position values (in S_PIX) or from the current position (any other state, so the first S_PIX
    // cycle finds its addresses ready), into registers. The index -> address arithmetic (shifts, the Z1 limit
    // compare, the mode mux) then no longer sits in front of the edge RAMs' high-fanout address pins, which
    // was 8 ns of routing at 100 MHz in the placed core build.
    logic signed [9:0] la_a0 [NL], la_a1 [NL], la_l0 [NL], la_l1 [NL];
    // Z1's edge limit (w+h-1) << up_a is constant over a block: registered (it was computed in front of the
    // edge-RAM address compare every cycle; w, h, up_a are stable at least a cycle before the first S_PIX).
    logic [9:0]  maxb_r;
    always_ff @(posedge clk) maxb_r <= 10'((int'(w) + int'(h) - 1) << int'(up_a));
    logic [PW-1:0] pix_max;
    assign pix_max = PW'((1 << l_bd) - 1);
    wire is_dir = !l_fi && (l_mode >= 4'd1) && (l_mode <= 4'd8);
    always_comb begin
        vw_c = is_dir && (p_angle == 9'd90) && (w >= 7'(2 * NL));
        if (l_mode == DC_PRED || (is_dir && p_angle == 9'd180)) gl_c = 3'd4;
        else if (vw_c) gl_c = 3'($clog2(2 * NL));
        else gl_c = 3'($clog2(NL));
        lm_c = (w == 7'd4) ? 3'd3 : 3'(NL - 1);
        gn_c = (w < (7'd1 << gl_c)) ? 5'(w) : 5'd1 << gl_c;
    end

    // ------------------------------------------------------------------ tables (spec)
    function automatic logic [8:0] mode_to_angle(input logic [3:0] m);
        case (m)
            4'd1: mode_to_angle = 90;  4'd2: mode_to_angle = 180; 4'd3: mode_to_angle = 45;  4'd4: mode_to_angle = 135;
            4'd5: mode_to_angle = 113; 4'd6: mode_to_angle = 157; 4'd7: mode_to_angle = 203; 4'd8: mode_to_angle = 67;
            default: mode_to_angle = 0;
        endcase
    endfunction

    function automatic logic [10:0] dr_intra_derivative(input logic [8:0] a);
        case (a)
            9'd3: dr_intra_derivative = 1023; 9'd6: dr_intra_derivative = 547; 9'd9: dr_intra_derivative = 372;
            9'd14: dr_intra_derivative = 273; 9'd17: dr_intra_derivative = 215; 9'd20: dr_intra_derivative = 178;
            9'd23: dr_intra_derivative = 151; 9'd26: dr_intra_derivative = 132; 9'd29: dr_intra_derivative = 116;
            9'd32: dr_intra_derivative = 102; 9'd36: dr_intra_derivative = 90;  9'd39: dr_intra_derivative = 80;
            9'd42: dr_intra_derivative = 71;  9'd45: dr_intra_derivative = 64;  9'd48: dr_intra_derivative = 57;
            9'd51: dr_intra_derivative = 51;  9'd54: dr_intra_derivative = 45;  9'd58: dr_intra_derivative = 40;
            9'd61: dr_intra_derivative = 35;  9'd64: dr_intra_derivative = 31;  9'd67: dr_intra_derivative = 27;
            9'd70: dr_intra_derivative = 23;  9'd73: dr_intra_derivative = 19;  9'd76: dr_intra_derivative = 15;
            9'd81: dr_intra_derivative = 11;  9'd84: dr_intra_derivative = 7;   9'd87: dr_intra_derivative = 3;
            default: dr_intra_derivative = 0;
        endcase
    endfunction

    function automatic logic [1:0] edge_strength(input logic [7:0] blk, input logic ft, input logic [8:0] d);
        logic [1:0] s;
        s = 0;
        if (!ft) begin
            if (blk <= 8)       begin if (d >= 56) s = 1; end
            else if (blk <= 12) begin if (d >= 40) s = 1; end
            else if (blk <= 16) begin if (d >= 40) s = 1; end
            else if (blk <= 24) begin if (d >= 8) s = 1; if (d >= 16) s = 2; if (d >= 32) s = 3; end
            else if (blk <= 32) begin s = 1; if (d >= 4) s = 2; if (d >= 32) s = 3; end
            else s = 3;
        end else begin
            if (blk <= 8)       begin if (d >= 40) s = 1; if (d >= 64) s = 2; end
            else if (blk <= 16) begin if (d >= 20) s = 1; if (d >= 48) s = 2; end
            else if (blk <= 24) begin if (d >= 4) s = 3; end
            else s = 3;
        end
        edge_strength = s;
    endfunction

    function automatic logic use_upsample(input logic [7:0] blk, input logic ft, input logic [8:0] d);
        if (d == 0 || d >= 40) use_upsample = 0;
        else if (!ft)          use_upsample = (blk <= 16);
        else                   use_upsample = (blk <= 8);
    endfunction

    function automatic logic [8:0] abs_diff(input logic [8:0] a, input logic [8:0] b);
        abs_diff = (a >= b) ? a - b : b - a;
    endfunction

    // smooth-prediction weights (spec 7.11.2.6 Sm_Weights_Tx_*), module-level constants (see FI_TAB below)
    localparam logic [7:0] SMW4 [4] = '{255, 149, 85, 64};
    localparam logic [7:0] SMW8 [8] = '{255, 197, 146, 105, 73, 50, 37, 32};
    localparam logic [7:0] SMW16 [16] = '{255, 225, 196, 170, 145, 123, 102, 84, 68, 54, 43, 33, 26, 20, 17, 16};
    localparam logic [7:0] SMW32 [32] = '{255, 240, 225, 210, 196, 182, 169, 157, 145, 133, 122, 111, 101, 92, 83, 74,
                66, 59, 52, 45, 39, 34, 29, 25, 21, 17, 14, 12, 10, 9, 8, 8};
    localparam logic [7:0] SMW64 [64] = '{255, 248, 240, 233, 225, 218, 210, 203, 196, 189, 182, 176, 169, 163, 156,
                150, 144, 138, 133, 127, 121, 116, 111, 106, 101, 96, 91, 86, 82, 77, 73, 69,
                65, 61, 57, 54, 50, 47, 44, 41, 38, 35, 32, 29, 27, 25, 22, 20, 18, 16, 15,
                13, 12, 10, 9, 8, 7, 6, 6, 5, 5, 4, 4, 4};
    function automatic logic [7:0] sm_weight(input logic [2:0] lg, input logic [5:0] i);
        case (lg)
            3'd2:    sm_weight = SMW4[i[1:0]];
            3'd3:    sm_weight = SMW8[i[2:0]];
            3'd4:    sm_weight = SMW16[i[3:0]];
            3'd5:    sm_weight = SMW32[i[4:0]];
            default: sm_weight = SMW64[i];
        endcase
    endfunction

    function automatic logic [8:0] sm_w9(input logic [2:0] lg, input logic [5:0] i);      // weight, 9 bits
        sm_w9 = {1'b0, sm_weight(lg, i)};
    endfunction
    function automatic logic [8:0] sm_w9c(input logic [2:0] lg, input logic [5:0] i);     // 256 - weight
        sm_w9c = 9'd256 - {1'b0, sm_weight(lg, i)};
    endfunction

    // filter-intra taps (spec 7.11.2.3 Intra_Filter_Taps), a module-level constant: as a function-local array
    // initialised inside the function, Vivado folded the whole filter to zero (and dropped the patch buffer as
    // "unused"), while simulation was fine.
    localparam logic signed [5:0] FI_TAB [5][8][7] = '{
            '{'{-6,10,0,0,0,12,0}, '{-5,2,10,0,0,9,0}, '{-3,1,1,10,0,7,0}, '{-3,1,1,2,10,5,0},
              '{-4,6,0,0,0,2,12}, '{-3,2,6,0,0,2,9}, '{-3,2,2,6,0,2,7}, '{-3,1,2,2,6,3,5}},
            '{'{-10,16,0,0,0,10,0}, '{-6,0,16,0,0,6,0}, '{-4,0,0,16,0,4,0}, '{-2,0,0,0,16,2,0},
              '{-10,16,0,0,0,0,10}, '{-6,0,16,0,0,0,6}, '{-4,0,0,16,0,0,4}, '{-2,0,0,0,16,0,2}},
            '{'{-8,8,0,0,0,16,0}, '{-8,0,8,0,0,16,0}, '{-8,0,0,8,0,16,0}, '{-8,0,0,0,8,16,0},
              '{-4,4,0,0,0,0,16}, '{-4,0,4,0,0,0,16}, '{-4,0,0,4,0,0,16}, '{-4,0,0,0,4,0,16}},
            '{'{-2,8,0,0,0,10,0}, '{-1,3,8,0,0,6,0}, '{-1,2,3,8,0,4,0}, '{0,1,2,3,8,2,0},
              '{-1,4,0,0,0,3,10}, '{-1,3,4,0,0,4,6}, '{-1,2,3,4,0,4,4}, '{-1,2,2,3,4,3,3}},
            '{'{-12,14,0,0,0,14,0}, '{-10,0,14,0,0,12,0}, '{-9,0,0,14,0,11,0}, '{-8,0,0,0,14,10,0},
              '{-10,12,0,0,0,0,14}, '{-9,1,12,0,0,0,12}, '{-8,0,0,12,0,1,11}, '{-7,0,0,1,12,1,9}}
        };
    function automatic logic signed [5:0] fi_tap(input logic [2:0] m, input logic [2:0] pos, input logic [2:0] t);
        fi_tap = (m < 3'd5 && t < 3'd7) ? FI_TAB[m][pos][t] : 6'sd0;
    endfunction

    function automatic int ai(input int idx); ai = idx + EOFF; endfunction

    function automatic logic [PW-1:0] clip1i(input int v, input logic [PW-1:0] mx);
        if (v < 0) clip1i = '0;
        else if (v > int'(mx)) clip1i = mx;
        else clip1i = PW'(v);
    endfunction

    // ------------------------------------------------------------------ control state
    typedef enum logic [3:0] {
        S_IDLE, S_SETUP, S_CORNER, S_EF_PRE, S_EF, S_UP_A, S_UP_L, S_UP_DONE, S_DC, S_PIX, S_FI, S_DRAIN
    } state_t;
    state_t state, state_n;

    logic [8:0]    k;                 // pass counter
    logic          ef_side;           // 0 above, 1 left (edge filter pass)
    logic [1:0]    ef_str;
    logic [8:0]    ef_sz;             // edge filter sz / upsample numPx
    logic [PW-1:0] o0, o1;            // originals of edge[k-2], edge[k-1] during the edge filter (from its second group on)
    // Edge-filter / upsample read-address lookahead. The loop states read the banks at positions derived from k and
    // the pass size with clamps; computed in front of the LUT-RAM address every cycle, the state decode, the clamp
    // compares, the RAM read, the filter arithmetic and the write-request mux formed one path (26 levels, -0.56 ns at
    // 80 MHz, 2026-10-17). The six indices the next cycle reads (ports 0..5, both sides) are computed where the
    // sequencer sets the next k / pass size / state, into this register: 6 x 10-bit edge indices + EOFF.
    logic [59:0]   la_v;
    logic          up_go_a, up_go_l;  // the side is upsampled
    assign up_go_a = is_dir && l_efe && use_upsample(wh, l_ft, abs_diff(p_angle, 9'd90));
    assign up_go_l = is_dir && l_efe && use_upsample(wh, l_ft, abs_diff(p_angle, 9'd180));
    // the pass sizes (spec: numPx + 1 for the filter, numPx for the upsampler), from values latched at start
    logic [8:0]    ef_sz_a, ef_sz_l, up_n_a, up_n_l;
    assign ef_sz_a = 9'(l_apx) + (p_angle < 90 ? 9'(h) : 9'd0) + 9'd1;
    assign ef_sz_l = 9'(l_lpx) + (p_angle > 180 ? 9'(w) : 9'd0) + 9'd1;
    assign up_n_a  = 9'(w) + (p_angle < 90 ? 9'(h) : 9'd0);
    assign up_n_l  = 9'(h) + (p_angle > 180 ? 9'(w) : 9'd0);
    // S_EF, group kk (1, 5, 9 ..) of a pass of sz: edge[m] = side[m-1] for m = kk .. kk+5 (limited to sz-1) on ports 0..5;
    // edge[kk-2] and edge[kk-1] are o0 and o1, or the corner twice
    function automatic logic [59:0] ef_la(input int kk, input int sz);
        logic [59:0] r;
        for (int q = 0; q < 6; q++) r[q*10 +: 10] = 10'(((kk + q > sz - 1) ? sz - 1 : kk + q) - 1 + EOFF);
        return r;
    endfunction
    // S_UP_*, steps i = kk-2 and i+1 of numPx n: buf[i-2 .. i+2] (limited to -1 .. n-1) on ports 0..4, buf[-1] on port 5 (kk = 0)
    function automatic logic [59:0] up_la(input int kk, input int n);
        int m;
        logic [59:0] r;
        for (int q = 0; q < 5; q++) begin
            m = kk - 4 + q;
            if (m > n - 1) m = n - 1;
            if (m < -1) m = -1;
            r[q*10 +: 10] = 10'(m + EOFF);
        end
        r[5*10 +: 10] = 10'(EOFF - 1);
        return r;
    endfunction

    // DC: the sums of the edge samples the mode averages, LeftCol[0..h-1] and AboveRow[0..w-1], are formed while the
    // caller writes the edges (a side's sum restarts at its index 0, so no state survives from one block to the
    // next and none needs a reset); S_SETUP adds the sides that exist, S_DC divides. (Until K60-172 the block read
    // the stored edges back eight a clock, ceil(n / 8) + 1 clocks a DC block, through eight read ports a side.)
    logic [PW+5:0] sum_a [2], sum_l [2];   // up to 64 samples a side, a set
    logic [PW+5:0] sum_4;             // the group write's samples inside the side
    always_comb begin
        sum_4 = '0;
        for (int l = 0; l < 4; l++)
            sum_4 += (PW+6)'(edge_data4_q[l * PW +: PW]);
    end
    always_ff @(posedge clk) begin
        // a side is 4 samples or more, so a group lies inside it or past it
        if (edge_we4_q && !edge_side_q[0] && 9'(edge_idx_q) < (9'd1 << edge_log2w)) sum_a[edge_set_q] <= (edge_idx_q == 8'd0 ? '0 : sum_a[edge_set_q]) + sum_4;
        if (edge_we4_q &&  edge_side_q[0] && 9'(edge_idx_q) < (9'd1 << edge_log2h)) sum_l[edge_set_q] <= (edge_idx_q == 8'd0 ? '0 : sum_l[edge_set_q]) + sum_4;
    end
    logic [PW+6:0] dc_sum;                                    // of at most 128 samples
    logic [PW-1:0] dc_val;
    assign dc_out = dc_val;
    // Both edges: (sum + (w+h)/2) / (w+h). With m = min(w, h), w+h = m * {2, 3, 5} (ratios 1:1, 2:1, 4:1), so
    // the division is a shift by log2 m followed by an exact division by 2, 3 or 5, done as a multiply by a
    // scaled reciprocal (exact for all x < 8192, checked one by one). The general 20-bit division by one of the
    // twelve possible sizes was 41 CARRY8 levels, the block's worst path.
    logic [2:0]    dc_lmin, dc_ratio;
    logic [PW+2:0] dc_x;                                      // at most 5 (2^PW - 1) + 2 < 8192
    logic [PW+14:0] dc_q3, dc_q5;
    logic [PW-1:0] dc_both;
    always_comb begin
        dc_lmin  = (l_log2w < l_log2h) ? l_log2w : l_log2h;
        dc_ratio = (l_log2w < l_log2h) ? l_log2h - l_log2w : l_log2w - l_log2h;   // 0, 1, 2 -> divisor 2, 3, 5
        dc_x     = (PW+3)'(((PW+7)'(dc_sum) + (PW+7)'(wh >> 1)) >> dc_lmin);
        dc_q3    = ((PW+15)'(dc_x) * (PW+15)'(2731)) >> 13;                         // x / 3
        dc_q5    = ((PW+15)'(dc_x) * (PW+15)'(3277)) >> 14;                         // x / 5
        dc_both  = (dc_ratio == 3'd0) ? PW'(dc_x >> 1) : (dc_ratio == 3'd1) ? PW'(dc_q3) : PW'(dc_q5);
    end


    // Filter-intra: a 4x2 patch a clock (K60-212). A patch takes two clocks, S_FI's issue (its operands read, the 56 tap
    // products formed into fi_m_r) and the sum (rounded, clipped, stored), so one that uses it can be issued two clocks after
    // it. Its operands are the patch to its left, the one above and the one above-left: the patches of an anti-diagonal
    // (row pair + column constant) do not use each other, and taken from the lower left to the upper right each finds what
    // it needs stored, but where a diagonal is so short that its successor's first patch uses the patch just issued: there
    // one clock is left out (fi_hold). A block one patch wide has only such diagonals and takes two clocks a patch.
    // Until then the patches were taken in raster order, three clocks each: products, sum and top row out, bottom row out.
    // The rows leave from the store, up to 16 samples a clock in raster order, once their row pair is complete.
    // The store: patch (row pair, column) as 8 pixels, four banks by the patch's place in the picture's run of 16
    // ((column + run_off) mod 4), so that a row's samples of a run are one read of each bank with no rotation behind it.
    (* ram_style = "distributed" *) logic [8*PW-1:0] fi_b0 [0:31];
    (* ram_style = "distributed" *) logic [8*PW-1:0] fi_b1 [0:31];
    (* ram_style = "distributed" *) logic [8*PW-1:0] fi_b2 [0:31];
    (* ram_style = "distributed" *) logic [8*PW-1:0] fi_b3 [0:31];
    logic [8*PW-1:0] fi_next_packed;
    logic [3:0]      fi_r, fi_sr;            // the patch to issue: row pair; that of its diagonal's first patch
    logic [2:0]      fi_c, fi_sc;            // ... column
    logic            fi_iss, fi_hold;        // patches are left to issue; this clock issues none
    logic            fq_v;                   // the sum stage holds patch (fq_r, fq_c)
    logic [3:0]      fq_r;
    logic [2:0]      fq_c;
    logic [4:0]      fi_done;                // row pairs complete in the store
    logic [3:0]      fe_r;                   // the row leaving: pair fe_r, its lower row (fe_b), run fe_u of 16 samples
    logic            fe_b, fe_u;
    logic            fe_v, fe_lastu, fe_last;
    logic [3:0]      fi_rm1;                 // the block's row pairs and patch columns, less one
    logic [2:0]      fi_cm1;
    assign fi_rm1 = 4'((h >> 1) - 7'd1);
    assign fi_cm1 = 3'((w >> 2) - 7'd1);
    // the next patch: up and to the right, or the next diagonal's first one
    logic            fi_dend;
    logic [3:0]      fi_nr;
    logic [2:0]      fi_nc;
    logic            fi_nhold;
    always_comb begin
        fi_dend = (fi_r == 4'd0) || (fi_c == fi_cm1);
        if (!fi_dend)              begin fi_nr = fi_r - 4'd1;  fi_nc = fi_c + 3'd1; end
        else if (fi_sr != fi_rm1)  begin fi_nr = fi_sr + 4'd1; fi_nc = fi_sc; end
        else                       begin fi_nr = fi_sr;        fi_nc = fi_sc + 3'd1; end
        // it uses the patch issued in this clock (to its left, above it or above-left): only at a diagonal's start
        fi_nhold = fi_dend && (((fi_nr == fi_r) && (fi_nc == fi_c + 3'd1)) || ((fi_nr == fi_r + 4'd1) && ((fi_nc == fi_c) || (fi_nc == fi_c + 3'd1))));
    end
    // What a patch needs of its neighbours is kept in registers by place, not read from the store (K60-292): nb_up, the lower row of the
    // column's last patch; nb_ul, the last sample of the lower row before that one, for the patch up and to the left once the patch below it is
    // stored; nb_lf, the right column of the row pair's last patch. A place is written again only by the patch that has read it, or, nb_ul, by
    // the one issued a clock before its reader, which stores a clock later.
    logic [4*PW-1:0] nb_up [0:7];
    logic [PW-1:0]   nb_ul [0:7];
    logic [2*PW-1:0] nb_lf [0:15];
    // fi_c - 1, fi_c + 1 and fi_r + 1: registers beside fi_c and fi_r. They head the reads in ipred's slowest path (K60-274), which begins without a sum
    logic [2:0]      fi_cl;
    logic [3:0]      fi_c1;
    logic [4:0]      fi_r1;
    logic [1:0]      fq_bk;
    assign fq_bk = fq_c[1:0] + l_roff;
    always_ff @(posedge clk) if (fq_v) begin
        nb_up[fq_c] <= fi_next_packed[4*PW +: 4*PW]; nb_ul[fq_c] <= nb_up[fq_c][3*PW +: PW];
        nb_lf[fq_r] <= {fi_next_packed[7*PW +: PW], fi_next_packed[3*PW +: PW]};
    end
    // The store's registered read, a word of each bank for the row leaving, with the address of the next clock (fe_rn, fe_un). A row pair may leave in
    // the clock after its last patch is stored, so a word written while it is read comes from fe_byp.
    logic [3:0]      fe_rn;
    logic            fe_un;
    logic [8*PW-1:0] fe_q0, fe_q1, fe_q2, fe_q3, fe_byp;
    logic [3:0]      fe_hit;
    logic [8*PW-1:0] fe_w [4];
    always_comb begin
        fe_rn = fe_r; fe_un = fe_u;
        if (state != S_FI) begin fe_rn = '0; fe_un = 1'b0; end
        else if (fe_v) begin fe_un = !fe_lastu; if (fe_lastu && fe_b) fe_rn = fe_r + 4'd1; end
    end
    always_ff @(posedge clk) begin
        if (fq_v && fq_bk == 2'd0) fi_b0[{fq_r, fq_c[2]}] <= fi_next_packed;
        if (fq_v && fq_bk == 2'd1) fi_b1[{fq_r, fq_c[2]}] <= fi_next_packed;
        if (fq_v && fq_bk == 2'd2) fi_b2[{fq_r, fq_c[2]}] <= fi_next_packed;
        if (fq_v && fq_bk == 2'd3) fi_b3[{fq_r, fq_c[2]}] <= fi_next_packed;
        fe_q0 <= fi_b0[{fe_rn, fe_un}]; fe_q1 <= fi_b1[{fe_rn, fe_un}]; fe_q2 <= fi_b2[{fe_rn, fe_un}]; fe_q3 <= fi_b3[{fe_rn, fe_un}];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(fq_v && fq_bk == 2'd0 && {fq_r, fq_c[2]} == {fe_rn, fe_un})) fe_q0 <= ~fi_b0[{fe_rn, fe_un}];
        if (px_pkg::sram_clash(fq_v && fq_bk == 2'd1 && {fq_r, fq_c[2]} == {fe_rn, fe_un})) fe_q1 <= ~fi_b1[{fe_rn, fe_un}];
        if (px_pkg::sram_clash(fq_v && fq_bk == 2'd2 && {fq_r, fq_c[2]} == {fe_rn, fe_un})) fe_q2 <= ~fi_b2[{fe_rn, fe_un}];
        if (px_pkg::sram_clash(fq_v && fq_bk == 2'd3 && {fq_r, fq_c[2]} == {fe_rn, fe_un})) fe_q3 <= ~fi_b3[{fe_rn, fe_un}];
`endif
        if (fq_v) fe_byp <= fi_next_packed;
        for (int b = 0; b < 4; b++) fe_hit[b] <= fq_v && fq_bk == 2'(b) && fq_r == fe_rn && fq_c[2] == fe_un;
    end
    assign fe_w[0] = fe_hit[0] ? fe_byp : fe_q0; assign fe_w[1] = fe_hit[1] ? fe_byp : fe_q1;
    assign fe_w[2] = fe_hit[2] ? fe_byp : fe_q2; assign fe_w[3] = fe_hit[3] ? fe_byp : fe_q3;
    assign fe_v     = (state == S_FI) && (5'(fe_r) < fi_done);
    assign fe_lastu = (w != 7'd32) || fe_u;
    assign fe_last  = fe_v && fe_lastu && fe_b && (fe_r == fi_rm1);

    // ------------------------------------------------------------------ pixel datapath: pred[i][j]
    // Address half: the (up to) two above and two left reads a lane needs for pred[i][j], as {a0, a1, l0, l1};
    // value half: the pixel from the fetched values. Split so that every bank read is an explicit port.
    function automatic logic [39:0] pred_addr(input int i, input int j, input int idx_i, input int idx_j, input int maxb_in);
        int base, idx, maxb, idx2, base2, a0, a1, l0, l1;
        base = 0; idx = 0; maxb = 0; idx2 = 0; base2 = 0; a0 = 0; a1 = 0; l0 = 0; l1 = 0;
        if (l_mode == DC_PRED) begin
        end else if (l_mode == PAETH_PRED) begin
            a0 = j; l0 = i; a1 = -1;
        end else if (l_mode == SMOOTH_PRED) begin
            a0 = j; l0 = i; a1 = int'(w) - 1; l1 = int'(h) - 1;
        end else if (l_mode == SMOOTH_V_PRED) begin
            a0 = j; l1 = int'(h) - 1;
        end else if (l_mode == SMOOTH_H_PRED) begin
            l0 = i; a1 = int'(w) - 1;
        end else if (p_angle == 9'd90) begin
            a0 = j; a1 = j + NL;                                              // (a1: the double group's upper half)
        end else if (p_angle == 9'd180) begin
            l0 = i;
        end else if (p_angle < 9'd90) begin                                   // Z1
            idx   = idx_i;
            base  = (idx >> (6 - int'(up_a))) + (j << int'(up_a));
            maxb  = maxb_in;
            if (base < maxb) begin a0 = base; a1 = base + 1; end
            else a0 = maxb;
        end else if (p_angle < 9'd180) begin                                  // Z2
            idx  = (j << 6) - idx_i;
            base = idx >>> (6 - int'(up_a));
            if (base >= -(1 << int'(up_a))) begin
                a0 = base; a1 = base + 1;
            end else begin
                idx2  = (i << 6) - idx_j;
                base2 = idx2 >>> (6 - int'(up_l));
                l0 = base2; l1 = base2 + 1;
            end
        end else begin                                                        // Z3
            idx   = idx_j;
            base  = (idx >> (6 - int'(up_l))) + (i << int'(up_l));
            l0 = base; l1 = base + 1;
        end
        return {10'(a0 + EOFF), 10'(a1 + EOFF), 10'(l0 + EOFF), 10'(l1 + EOFF)};
    endfunction
    // The lookahead sees every block constant live: the Z1 limit combinationally (maxb_r lags a cycle, which the
    // S_PIX read tolerated), and in S_SETUP the position / index values being loaded, since S_SETUP may enter
    // S_PIX directly.
    logic [9:0] maxb_c;
    assign maxb_c = 10'((int'(w) + int'(h) - 1) << int'(up_a));
    always_ff @(posedge clk) begin
        for (int l = 0; l < NL; l++) begin
            if (state == S_PIX)                               // addresses for the position after this one
                {la_a0[l], la_a1[l], la_l0[l], la_l1[l]} <= pred_addr(int'(nx_py), int'(nx_px) + lj(l, lm_r), int'(nx_idx_i), int'(nx_idx_j[l]), int'(maxb_c));
            else if (state == S_SETUP)                        // the first position, from the values S_SETUP loads
                {la_a0[l], la_a1[l], la_l0[l], la_l1[l]} <= pred_addr(0, lj(l, lm_c), int'(dx), (lj(l, lm_c) + 1) * int'(dy), int'(maxb_c));
            else
                {la_a0[l], la_a1[l], la_l0[l], la_l1[l]} <= pred_addr(int'(py), int'(px) + lj(l, lm_r), int'(idx_i_r), int'(idx_j_r[l]), int'(maxb_c));
        end
    end
    // The pixel datapath is two stages. Stage 1 (the S_PIX cycle) fetches a lane's edge values and forms its
    // products: the smooth weights times the four values, or the directional interpolation's two products.
    // Stage 2 sums, rounds and selects, into the output register. In one cycle (edge read, mode mux, products,
    // sums, clip) the lanes were a four-deep DSP cascade into out_pix4, the block's worst path (-3.6 ns at 100 MHz).
    // Outputs therefore land one cycle after S_PIX, and S_DRAIN lets the last one out before done.
    localparam int PREPW = 4 * (PW + 8) + 3 * PW + 1;
    function automatic logic [PREPW-1:0] pred_prep(input int i, input int j, input int idx_i, input int idx_j,
                                                   input logic [PW-1:0] vA0, input logic [PW-1:0] vA1,
                                                   input logic [PW-1:0] vL0, input logic [PW-1:0] vL1);
        int base, idx, shift, maxb, idx2, shift2;
        logic [PW+7:0] p0, p1, p2, p3;
        logic        inr;                       // Z1: base < maxb (interpolate; otherwise the pixel is A[maxb] = vA0)
        base = 0; idx = 0; shift = 0; maxb = 0; idx2 = 0; shift2 = 0;
        p0 = '0; p1 = '0; p2 = '0; p3 = '0; inr = 1'b0;
        if (l_mode == SMOOTH_PRED || l_mode == SMOOTH_V_PRED || l_mode == SMOOTH_H_PRED) begin
            // explicitly sized unsigned products (a weight of at most 256 times a sample: PW + 8 bits): as int arithmetic, the synthesised sum came out
            // off by one in scattered lanes while simulation was exact (gate-level replay, 2026-10-11)
            p0 = (PW+8)'(sm_w9(l_log2h, 6'(i)) * vA0);  p1 = (PW+8)'(sm_w9c(l_log2h, 6'(i)) * vL1);     // vL1 = L[h-1]
            p2 = (PW+8)'(sm_w9(l_log2w, 6'(j)) * vL0);  p3 = (PW+8)'(sm_w9c(l_log2w, 6'(j)) * vA1);     // vA1 = A[w-1]
        end else if (l_mode != DC_PRED && l_mode != PAETH_PRED && p_angle != 9'd90 && p_angle != 9'd180) begin
            if (p_angle < 9'd90) begin                                        // Z1: vA0 = A[base] (or A[maxb]), vA1 = A[base+1]
                idx   = idx_i;
                base  = (idx >> (6 - int'(up_a))) + (j << int'(up_a));
                shift = ((idx << int'(up_a)) >> 1) & 31;
                maxb  = int'(maxb_r);
                inr   = base < maxb;
                p0 = (PW+8)'(int'(vA0) * (32 - shift)); p1 = (PW+8)'(int'(vA1) * shift);
            end else if (p_angle < 9'd180) begin                              // Z2
                idx  = (j << 6) - idx_i;
                base = idx >>> (6 - int'(up_a));
                if (base >= -(1 << int'(up_a))) begin
                    shift = ((idx << int'(up_a)) >> 1) & 31;
                    p0 = (PW+8)'(int'(vA0) * (32 - shift)); p1 = (PW+8)'(int'(vA1) * shift);
                end else begin
                    idx2   = (i << 6) - idx_j;
                    shift2 = ((idx2 << int'(up_l)) >> 1) & 31;
                    p0 = (PW+8)'(int'(vL0) * (32 - shift2)); p1 = (PW+8)'(int'(vL1) * shift2);
                end
            end else begin                                                    // Z3
                idx   = idx_j;
                shift = ((idx << int'(up_l)) >> 1) & 31;
                p0 = (PW+8)'(int'(vL0) * (32 - shift)); p1 = (PW+8)'(int'(vL1) * shift);
            end
        end
        return {p0, p1, p2, p3, vA0, vL0, vA1, inr};
    endfunction
    function automatic logic [PW-1:0] pred_fin(input logic [PREPW-1:0] r);
        logic [PW+7:0] p0, p1, p2, p3;
        logic [PW-1:0] a0, l0, a1, pix_val;
        logic inr;
        int tl, base, pl, pt, ptl;
        {p0, p1, p2, p3, a0, l0, a1, inr} = r;
        tl = 0; base = 0; pl = 0; pt = 0; ptl = 0; pix_val = '0;
        if (l_mode == DC_PRED) begin
            pix_val = dc_val;
        end else if (l_mode == PAETH_PRED) begin                             // a0 = A[j], l0 = L[i], a1 = A[-1]
            tl   = int'(a1);
            base = int'(a0) + int'(l0) - tl;
            pl  = base - int'(l0);  if (pl < 0) pl = -pl;
            pt  = base - int'(a0);  if (pt < 0) pt = -pt;
            ptl = base - tl;        if (ptl < 0) ptl = -ptl;
            if (pl <= pt && pl <= ptl) pix_val = l0;
            else if (pt <= ptl)        pix_val = a0;
            else                       pix_val = PW'(tl);
        end else if (l_mode == SMOOTH_PRED) begin
            pix_val = PW'(((PW+9)'(p0) + (PW+9)'(p1) + (PW+9)'(p2) + (PW+9)'(p3) + (PW+9)'(256)) >> 9);
        end else if (l_mode == SMOOTH_V_PRED) begin
            pix_val = PW'(((PW+9)'(p0) + (PW+9)'(p1) + (PW+9)'(128)) >> 8);
        end else if (l_mode == SMOOTH_H_PRED) begin
            pix_val = PW'(((PW+9)'(p2) + (PW+9)'(p3) + (PW+9)'(128)) >> 8);
        end else if (p_angle == 9'd90) begin
            pix_val = a0;
        end else if (p_angle == 9'd180) begin
            pix_val = l0;
        end else if (p_angle < 9'd90 && !inr) begin                          // Z1 beyond the edge: A[maxb]
            pix_val = a0;
        end else begin
            pix_val = PW'(((PW+9)'(p0) + (PW+9)'(p1) + (PW+9)'(16)) >> 5);
        end
        return pix_val;
    endfunction
    logic [PREPW-1:0] prep4 [NL];                // stage 1, this cycle
    always_comb for (int l = 0; l < NL; l++)
        prep4[l] = pred_prep(int'(py), int'(px) + lj(l, lm_r), int'(idx_i_r), int'(idx_j_r[l]),
                             rpA_d[2 * l], rpA_d[2 * l + 1], rpL_d[2 * l], rpL_d[2 * l + 1]);
    // stage-1 registers: a lane's prepared operands, and where the group lies in its run of 16
    logic             s_valid;
    logic [5:0]       s_x, s_y;
    logic [PREPW-1:0] s_prep [NL];
    logic [15:0]      s_be, be_c, be_fi;
    assign be_fi = ((w >= 7'd16) ? 16'hFFFF : (w == 7'd8) ? 16'h00FF : 16'h000F) << {l_roff, 2'b00};
    always_comb begin                             // the group at px: gn_r samples from 4 run_off + (px & 15)
        logic [3:0] lo;
        lo = {l_roff, 2'b00} + px[3:0];
        be_c = 16'((32'd1 << gn_r) - 32'd1) << lo;
    end
    logic [PW-1:0]    fin [NL];
    always_comb for (int l = 0; l < NL; l++) fin[l] = pred_fin(s_prep[l]);
    always_ff @(posedge clk) begin                // stage 2: sample m of the run is lane m mod NL (a group never
        out_valid <= (s_valid || fe_v) && !rst;   // straddles a run, and lanes repeat below the group's size), or for
                                                  // V_PRED's double group the lane's second above-row value (vA1);
        out_x <= l_fi ? {1'b0, fe_u, 4'd0} : s_x; // filter-intra: a row of the store
        out_y <= l_fi ? {1'b0, fe_r, fe_b} : s_y;
        out_be16 <= l_fi ? be_fi : s_be;
        for (int m = 0; m < 16; m++)
            out_pix16[m*PW +: PW] <= l_fi ? fe_w[m / 4][(4 * int'(fe_b) + m % 4) * PW +: PW]
                                   : (vw_r && ((m % (2 * NL)) >= NL)) ? s_prep[m % NL][PW:1] : fin[m % NL];
    end

    // filter-intra: the 4x2 patch at (i2 = fi_r, j4 = fi_c), from edges and already-predicted pixels
    logic [PW-1:0] fi_next [2][4];
    // (the taps p[], i2, j4 and pr live at module scope: declared inside this block, Vivado folded the whole
    // filter to a constant and dropped the patch buffer, while simulation matched dav1d)
    // A filter-intra patch takes two cycles: its issue forms the 56 tap products (buffer read, tap mux, one
    // multiply) into fi_m_r, the next sums, rounds and clips them and writes the patch.
    // Done in one cycle the products-and-sum were a seven-deep DSP cascade into fi_buf, the block's worst path
    // (-7 ns at 100 MHz, balanced tree or not: Vivado chains the adders through the DSP post-adders).
    int p [7];
    int fi_m [2][4][7];                 // the taps' products, per output (this cycle)
    logic signed [PW+6:0] fi_m_r [2][4][7];   // ... registered (|tap| < 32, so PW+6 bits hold the product)
    int i2, j4, pr;
    assign i2 = int'(fi_r);             // (own assigns: in the block below they would look to Verilator like a loop
    assign j4 = int'(fi_c);             //  through the read ports)
    always_comb begin
        pr = 0;
        for (int t = 0; t < 7; t++) begin
            p[t] = 0;
            if (t < 5) begin
                if (i2 == 0)                p[t] = int'(rpA_d[t]);                        // A[4*j4+t-1] (t=0: top-left)
                else if (j4 == 0 && t == 0) p[t] = int'(rpL_d[0]);                        // L[2*i2-1]
                else if (t == 0)            p[t] = int'(nb_ul[fi_cl]);                       // row 2*i2-1, col 4*j4-1
                else                        p[t] = int'(nb_up[fi_c][(t - 1) * PW +: PW]);  // row 2*i2-1, col 4*j4+t-1
            end else begin
                if (j4 == 0) p[t] = int'(rpL_d[t - 4]);                                  // L[2*i2 + t-5]
                else if (t == 5) p[t] = int'(nb_lf[fi_r][0 +: PW]);                    // row 2*i2,   col 4*j4-1
                else             p[t] = int'(nb_lf[fi_r][PW +: PW]);                   // row 2*i2+1, col 4*j4-1
            end
        end
        for (int i1 = 0; i1 < 2; i1++)
            for (int j1 = 0; j1 < 4; j1++) begin
                for (int t = 0; t < 7; t++) fi_m[i1][j1][t] = int'(fi_tap(l_fimode, 3'((i1 << 2) + j1), 3'(t))) * p[t];
                // second cycle: the registered products summed
                pr = 0;
                for (int t = 0; t < 7; t++) pr += int'(fi_m_r[i1][j1][t]);
                if (pr >= 0) pr = (pr + 8) >> 4; else pr = -((-pr + 8) >> 4);   // Round2Signed(pr, 4)
                fi_next[i1][j1] = clip1i(pr, pix_max);
            end
        for (int i1 = 0; i1 < 2; i1++)
            for (int j1 = 0; j1 < 4; j1++)
                fi_next_packed[(i1 * 4 + j1) * PW +: PW] = fi_next[i1][j1];
    end

    // ------------------------------------------------------------------ edge filter step
    // edge[m] = side[m-1] for m = 0..sz-1 (edge[0] = top-left at index -1). Output side[k-1] for k = 1..sz-1
    // from ORIGINAL edge values at clip(k-2..k+2), k .. k+3 in one clock: k-2, k-1 come from o0/o1 (already overwritten), k.. from the array.
    function automatic logic [PW-1:0] ef_calc(input logic [PW-1:0] e0, e1, e2, e3, e4, input logic [1:0] str);
        int s;
        case (str)
            2'd1:    s = 4 * int'(e1) + 8 * int'(e2) + 4 * int'(e3);
            2'd2:    s = 5 * int'(e1) + 6 * int'(e2) + 5 * int'(e3);
            default: s = 2 * int'(e0) + 4 * int'(e1) + 4 * int'(e2) + 4 * int'(e3) + 2 * int'(e4);
        endcase
        ef_calc = PW'((s + 8) >> 4);
    endfunction

    logic [PW-1:0] ef_e [8];                          // edge[k-2 .. k+5], the originals: the operands of the group's four samples
    always_comb begin
        ef_e[0] = (k == 9'd1) ? TL_in[pset] : o0;     // before the first group: edge[0], the corner
        ef_e[1] = (k == 9'd1) ? TL_in[pset] : o1;
        for (int q = 0; q < 6; q++) ef_e[2 + q] = ef_side ? rpL_d[q] : rpA_d[q];
    end

    // ------------------------------------------------------------------ upsample steps i = k-2 and i+1 (descending)
    // dup[i]=buf[i-2] (i==0 -> buf[-1]), dup[i+1]=buf[i-1], dup[i+2]=buf[i], dup[i+3]=buf[i+1] (clamped to numPx-1).
    // A step writes buf[2i-1] and buf[2i]. Descending, two at a time, every value read (up to buf[i+2]) is original: written are buf[2i+3] on.
    function automatic logic [PW-1:0] up_calc(input logic [PW-1:0] d0, d1, d2, d3, input logic [PW-1:0] pmax);
        int s;
        s = -int'(d0) + 9 * int'(d1) + 9 * int'(d2) - int'(d3);
        s = (s + 8) >>> 4;                 // arithmetic: s may be negative (then Clip1 -> 0)
        up_calc = clip1i(s, pmax);
    endfunction

    // ---- read-port addresses by state (+ EOFF). A port a state does not name reads S_PIX's lookahead address, harmlessly, so
    // S_PIX itself needs no decoding; filter-intra goes by the block's flag (its only state that reads edges is S_FI)
    // The select {filter-intra, the lookahead, the corner} is registered, a copy a bank, each formed from what the state and l_fi
    // become (state_n, l_fi_n). The copies are instances of a module: a synthesis tool merges equal registers, not instances.
    logic          l_fi_n;
    assign l_fi_n = (!rst && state == S_IDLE && start_q) ? use_filter_intra : l_fi;
    // Four copies a bank: above and left, ports 0 .. 3 and the others (one a bank drove 150 multiplexers, ten buffers in a row: 2.33 ns, K60-274)
    logic [2:0]    rsel_n, rsel [4][4];
    assign rsel_n = {l_fi_n, state_n == S_EF || state_n == S_UP_A || state_n == S_UP_L, state_n == S_CORNER};
    generate for (genvar b = 0; b < 4; b++) begin : g_rsel
        for (genvar c = 0; c < 4; c++) begin : g_c ipred_sel u_sel (.clk, .d(rsel_n), .q(rsel[b][c])); end
    end endgenerate
    always_comb begin
        for (int b = 0; b < 4; b++) begin
            for (int l = 0; l < NL; l++)
                {rp_eA[b][2 * l], rp_eA[b][2 * l + 1], rp_eL[b][2 * l], rp_eL[b][2 * l + 1]} = {9'(la_a0[l]), 9'(la_a1[l]), 9'(la_l0[l]), 9'(la_l1[l])};
            for (int q = 0; q < 6; q++) begin
                // filter-intra: taps from the edges; S_EF, S_UP_A, S_UP_L: the lookahead (ef_la / up_la), set with k; S_CORNER: L[0], A[-1], A[0]
                if (rsel[b][q / 4][2]) begin if (q < 5) rp_eA[b][q] = (q < 3) ? 9'({fi_c, 2'(q + 1)}) : 9'({fi_c1, 2'(q - 3)}); end      // 4 j4 + q - 1 + EOFF
                else if (rsel[b][q / 4][1]) rp_eA[b][q] = la_v[q * 10 +: 9];
                else if (rsel[b][q / 4][0] && q < 2) rp_eA[b][q] = 9'(EOFF - 1 + q);
                if (rsel[b][2 + q / 4][2]) begin if (q < 3) rp_eL[b][q] = (q == 0) ? 9'({fi_r, 1'b1}) : 9'({fi_r1, 1'(q - 1)}); end      // 2 i2 - 1 + q + EOFF
                else if (rsel[b][2 + q / 4][1]) rp_eL[b][q] = la_v[q * 10 +: 9];
                else if (rsel[b][2 + q / 4][0] && q == 0) rp_eL[b][q] = 9'(EOFF);
            end
        end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst) for (int b = 0; b < 4; b++) for (int c = 0; c < 4; c++)
        if (rsel[b][c] != {l_fi, state == S_EF || state == S_UP_A || state == S_UP_L, state == S_CORNER}) $fatal(1, "ipred: copy %0d of bank %0d of the read select is %b in state %0d (filter-intra %b)", c, b, rsel[b][c], state, l_fi);
`endif

    // ------------------------------------------------------------------ sequencer
    // ------------------------------------------------------------------ edge-write requests (one slot per site)
    // The arithmetic write of this clock (registered below; the value is formed in the next, where the write lands):
    // the smoothed top-left of the directional corner case, (5 L[0] + 6 A[-1] + 5 A[0] + 8) >> 4, which is the edge
    // filter at strength 2 on those three, to both sides; the edge filter's group; the upsampler's two pairs.
    // The filter's group begins at edge index k-1, bank 2 (k = 1, 5 ..); the upsampler's at 2i-1, bank 1 (i even). So a bank takes the same
    // sample of the group in every step; bank 0 always, bank 1 with the filter lies in the next address. The corner is bank 1's sample of
    // the filter, side[k+2], with its operands in its place.
    logic          aw_v, aw_both, aw_side, aw_up;
    logic [6:0]    aw_lo;
    logic [1:0]    aw_str;
    logic [PW-1:0] aw_e [8];
    always_comb begin
        aw_v = 1'b0; aw_both = 1'b0; aw_side = 1'b0; aw_up = 1'b0; aw_str = ef_str; aw_lo = 7'((k + 9'd1) >> 2);
        for (int t = 0; t < 8; t++) aw_e[t] = ef_e[t];
        if (!rst) case (state)
            S_CORNER: if (p_angle > 90 && p_angle < 180 && wh >= 24) begin
                aw_both = 1'b1; aw_str = 2'd2;
                aw_e[4] = rpL_d[0]; aw_e[5] = rpA_d[0]; aw_e[6] = rpA_d[1];                     // L[0], A[-1], A[0]
            end
            S_EF: if (ef_str != 0) begin                    // side[k-1 .. k+2] (= edge[k .. k+3]) <- filtered
                aw_v = 1'b1; aw_side = ef_side;
            end
            S_UP_A, S_UP_L: if (k != 0) begin               // buf[2i-1 .. 2i+2] for i = k-2
                aw_v = 1'b1; aw_side = (state == S_UP_L); aw_up = 1'b1; aw_lo = 7'((10'(k) << 1) - 10'd3 >> 2);
                for (int t = 0; t < 5; t++) aw_e[t] = (state == S_UP_L) ? rpL_d[t] : rpA_d[t];
            end
            default: ;
        endcase
    end
    logic          aw_up_r;
    logic [1:0]    aw_str_r;
    logic [PW-1:0] aw_e_q [8];
    always_ff @(posedge clk) begin
        aw_en_r <= rst ? 4'b0000 : {aw_v, aw_v, aw_v || aw_both, aw_v}; aw_both_r <= aw_both; aw_side_r <= aw_side;
        aw_x_r[0] <= aw_lo + 7'd1; aw_x_r[1] <= aw_both ? 7'd0 : aw_up ? aw_lo : aw_lo + 7'd1; aw_x_r[2] <= aw_lo; aw_x_r[3] <= aw_lo;
        aw_up_r <= aw_up; aw_str_r <= aw_str;
        for (int t = 0; t < 8; t++) aw_e_q[t] <= aw_e[t];
    end
    logic [PW-1:0] aw_f [4];                                // the filter's side[k-1 .. k+2]
    always_comb begin
        for (int l = 0; l < 4; l++) aw_f[l] = ef_calc(aw_e_q[l], aw_e_q[l + 1], aw_e_q[l + 2], aw_e_q[l + 3], aw_e_q[l + 4], aw_str_r);
        aw_d[1] = aw_up_r ? up_calc(aw_e_q[0], aw_e_q[1], aw_e_q[2], aw_e_q[3], pix_max) : aw_f[3];      // buf[2i-1]
        aw_d[2] = aw_up_r ? aw_e_q[2] : aw_f[0];                                                           // buf[2i]   <- buf[i]
        aw_d[3] = aw_up_r ? up_calc(aw_e_q[1], aw_e_q[2], aw_e_q[3], aw_e_q[4], pix_max) : aw_f[1];      // buf[2i+1]
        aw_d[0] = aw_up_r ? aw_e_q[3] : aw_f[2];                                                           // buf[2i+2] <- buf[i+1]
    end
    task automatic post(input int slot, input logic set, input logic side, input int idx, input logic [PW-1:0] d);
        rq_v[slot] = 1'b1; rq_set[slot] = set; rq_side[slot] = side; rq_idx[slot] = 10'(idx); rq_d[slot] = d;
    endtask
    always_comb begin
        for (int r = 0; r < NRQ; r++) begin rq_v[r] = 1'b0; rq_set[r] = 1'b0; rq_side[r] = 1'b0; rq_idx[r] = '0; rq_d[r] = '0; end
        // slots 0 .. 3: the port, whatever the sequencer does (it writes the other set); 4, 5: the sequencer
        if (!rst && edge_we4_q)                            // edge_idx_q is a multiple of 4: entries idx .. idx+3
            for (int l = 0; l < 4; l++) post(l, edge_set_q, edge_side_q[0], int'(edge_idx_q) + l, edge_data4_q[l * PW +: PW]);
        if (!rst) case (state)
            S_IDLE: if (start_q) begin post(4, start_set_q, 1'b0, -1, TL_in[start_set_q]); post(5, start_set_q, 1'b1, -1, TL_in[start_set_q]); end
            // (the corner's, the edge filter's and the upsampler's values go as the arithmetic write, aw_*)
            S_UP_A: if (k == 0 && up_go_a) post(4, pset, 1'b0, -2, rpA_d[5]);     // buf[-2] <- buf[-1] (port 5), before the first step: in the last it would meet buf[2]
            S_UP_L: if (k == 0 && up_go_l) post(4, pset, 1'b1, -2, rpL_d[5]);
            default: ;
        endcase
        for (int r = 0; r < NRQ; r++) rq_e[r] = 10'(rq_idx[r] + 10'sd2);
    end

    logic       ef_end;                      // the filter pass ends with this clock's group
    assign ef_end = (ef_str == 0) || (k + 9'd4 >= ef_sz);
    logic [8:0] pa_c;                        // the block's prediction angle, from the inputs at start
    assign pa_c = mode_to_angle(mode) + 9'(signed'({{6{angle_delta[2]}}, angle_delta}) * 3);
    always_ff @(posedge clk)
        for (int i1 = 0; i1 < 2; i1++)
            for (int j1 = 0; j1 < 4; j1++)
                for (int t = 0; t < 7; t++) fi_m_r[i1][j1][t] <= (PW + 7)'(fi_m[i1][j1][t]);
    // the next state, by itself: the copies of the read select are formed from it too (rsel, above)
    always_comb begin
        state_n = state;
        case (state)
        S_IDLE:    if (start_q) state_n = S_SETUP;
        S_SETUP:   if (is_dir) state_n = (l_efe && p_angle != 90 && p_angle != 180) ? S_CORNER : S_PIX;
                   else if (l_fi) state_n = S_FI;
                   else if (l_mode == DC_PRED) state_n = (l_hl || l_ha) ? S_DC : l_dconly ? S_DRAIN : S_PIX;
                   else state_n = S_PIX;
        S_CORNER:  state_n = (l_ha || l_hl) ? S_EF_PRE : S_UP_A;    // the corner write lands during S_EF_PRE
        S_EF_PRE:  state_n = S_EF;
        S_EF:      if (ef_end && (ef_side || !l_hl)) state_n = S_UP_A;
        S_UP_A:    if ((k == 0) ? !up_go_a : (k == 9'd2)) state_n = S_UP_L;
        S_UP_L:    if (k == 9'd2) state_n = S_UP_DONE;              // this step's writes land during S_UP_DONE
                   else if (k == 0 && !up_go_l) state_n = S_PIX;
        S_UP_DONE: state_n = S_PIX;
        S_DC:      state_n = l_dconly ? S_DRAIN : S_PIX;
        S_PIX:     if (nx_row_end && py + 7'd1 == h) state_n = S_DRAIN;
        S_FI:      if (fe_last) state_n = S_IDLE;
        default:   state_n = S_IDLE;                                // S_DRAIN, and the codes there are none of
        endcase
        if (rst) state_n = S_IDLE;
    end
    // The end of the prediction, ahead of time (K60-274 step n): the next block is taken beside the last clocks of this one, and its
    // start arrives in the clock of done, in S_IDLE, at the earliest. en_near: 3 groups or fewer are left with this one. Filter-intra
    // knows its last two runs (32 wide: its last four) no sooner than their patches are stored.
    logic en_near;
    always_comb begin
        case (state)
        S_PIX:   en_near = (l_log2w <= gl_r) ? (py + 7'd3 >= h) : (4'(l_log2w) == 4'(gl_r) + 4'd1) ? (py + 7'd2 >= h) && (nx_row_end || (py + 7'd1 >= h))
                                             : (py + 7'd1 >= h) && (9'(px) + (9'd3 << gl_r) >= 9'(w));
        S_FI:    en_near = (w == 7'd32) ? fe_v && (fe_r == fi_rm1)
                                        : ((fi_done > 5'(fi_rm1)) || (fq_v && (fq_c == fi_cm1) && (fq_r == fi_rm1)))
                                          && ((fe_r == fi_rm1) || (fe_v && fe_b && (5'(fe_r) + 5'd1 == 5'(fi_rm1))));
        S_DRAIN: en_near = !l_dconly;
        default: en_near = 1'b0;
        endcase
    end
    always_ff @(posedge clk) near_end <= en_near && !rst;
    assign rd_set = pset;
    // The end of the edge reads, ahead of time, so that the next load into this set can begin (its first write comes 6 clocks after
    // rd_end at the earliest: recon_top s_busy, L_SETUP, the two-cycle read, the port register). A DC block reads none after its
    // set-up (the sums are taken there); the others one group a clock in S_PIX, 7 or fewer left here; filter-intra to its last patch.
    logic rd_near, rd_seen;
    always_comb begin
        case (state)
        S_SETUP: rd_near = !is_dir && !l_fi && (l_mode == DC_PRED);
        S_PIX:   rd_near = (l_log2w <= gl_r) ? (py + 7'd7 >= h) : (4'(l_log2w) == 4'(gl_r) + 4'd1) ? (py + 7'd3 >= h) : (4'(l_log2w) == 4'(gl_r) + 4'd2) && (py + 7'd1 >= h);
        S_FI:    rd_near = !fi_iss;
        S_DRAIN: rd_near = 1'b1;
        default: rd_near = 1'b0;
        endcase
    end
    always_ff @(posedge clk) begin
        rd_end <= rd_near && !rd_seen && !rst;
        rd_seen <= !rst && !start_q && (rd_seen || rd_near);
    end
    always_ff @(posedge clk) begin
        done      <= 1'b0;
        s_valid   <= 1'b0;
        fq_v      <= 1'b0;
        if (edge_we_q && edge_side_q[1]) TL_in[edge_set_q] <= edge_data_q;
        if (aw_both_r && !rst) TL_in[pset] <= aw_d[1];        // the smoothed corner: the first group of each filter pass takes it from here
        state <= state_n;
        fe_r <= fe_rn; fe_u <= fe_un;
        if (rst) begin
            busy  <= 1'b0;
        end else begin
            case (state)
            S_IDLE: begin
                if (start_q) begin
                    l_mode <= mode; l_fi <= use_filter_intra; l_dconly <= dc_only; l_fimode <= filter_intra_mode;
                    l_log2w <= log2w; l_log2h <= log2h;
                    w <= 7'd1 << log2w; h <= 7'd1 << log2h;
                    wh <= 8'(7'd1 << log2w) + 8'(7'd1 << log2h);
                    l_bd <= bit_depth;
                    l_hl <= have_left; l_ha <= have_above; l_ft <= filter_type; l_efe <= edge_filter_en;
                    l_apx <= above_px; l_lpx <= left_px; l_roff <= run_off;
                    p_angle <= pa_c;
                    dx <= (pa_c < 90) ? dr_intra_derivative(pa_c) :
                          (pa_c < 180) ? dr_intra_derivative(9'd180 - pa_c) : 11'd0;
                    dy <= (pa_c > 90 && pa_c < 180) ? dr_intra_derivative(pa_c - 9'd90) :
                          (pa_c > 180) ? dr_intra_derivative(9'd270 - pa_c) : 11'd0;
                    up_a <= 1'b0; up_l <= 1'b0;
                    busy  <= 1'b1;
                end
            end
            S_SETUP: begin
                px <= 0; py <= 0; k <= 0;
                dc_sum <= (l_hl ? (PW+7)'(sum_l[pset]) : '0) + (l_ha ? (PW+7)'(sum_a[pset]) : '0);
                gl_r <= gl_c; vw_r <= vw_c; lm_r <= lm_c; gn_r <= gn_c;
                idx_i_r <= 17'(dx);                                     // (0+1)*dx, (j+1)*dy for the first row
                for (int l = 0; l < NL; l++) idx_j_r[l] <= 17'((lj(l, lm_c) + 1) * int'(dy));
                if (!is_dir && !l_fi && l_mode == DC_PRED && !l_hl && !l_ha) dc_val <= PW'(1 << (l_bd - 1));
                fi_r <= '0; fi_c <= '0; fi_cl <= '1; fi_c1 <= 4'd1; fi_r1 <= 5'd1; fi_sr <= '0; fi_sc <= '0; fi_iss <= 1'b1; fi_hold <= 1'b0; fi_done <= '0;
                fe_b <= 1'b0;
            end
            S_CORNER: begin
                // set up the above-edge filter pass (or the left one if there is no above)
                if (l_ha) begin
                    ef_side <= 1'b0;
                    ef_str  <= edge_strength(wh, l_ft, abs_diff(p_angle, 9'd90));
                    ef_sz   <= ef_sz_a;
                end else begin
                    ef_side <= 1'b1;
                    ef_str  <= edge_strength(wh, l_ft, abs_diff(p_angle, 9'd180));
                    ef_sz   <= ef_sz_l;
                end
                k <= (l_ha || l_hl) ? 9'd1 : 9'd0;      // S_UP_A expects k == 0 on entry
                la_v <= (l_ha || l_hl) ? ef_la(1, l_ha ? int'(ef_sz_a) : int'(ef_sz_l)) : up_la(0, 1);
            end
            S_EF: begin
                o0 <= ef_e[4]; o1 <= ef_e[5];                      // edge[k+2], edge[k+3] for the next group
                k  <= k + 9'd4;
                la_v <= ef_la(int'(k) + 4, int'(ef_sz));
                if (ef_end) begin
                    if (!ef_side && l_hl) begin
                        ef_side <= 1'b1;
                        ef_str  <= edge_strength(wh, l_ft, abs_diff(p_angle, 9'd180));
                        ef_sz   <= ef_sz_l;
                        k <= 9'd1;
                        la_v <= ef_la(1, int'(ef_sz_l));
                    end else begin
                        k <= 0;
                        la_v <= up_la(0, 1);
                    end
                end
            end
            S_UP_A: begin
                if (k == 0) begin
                    if (up_go_a) begin
                        up_a  <= 1'b1;
                        ef_sz <= up_n_a;
                        k     <= up_n_a;
                        la_v <= up_la(int'(up_n_a), int'(up_n_a));
                    end
                end else begin
                    k    <= k - 9'd2;
                    la_v <= up_la(int'(k) - 2, int'(ef_sz));
                end
            end
            S_UP_L: begin
                if (k == 0) begin
                    if (up_go_l) begin
                        up_l  <= 1'b1;
                        ef_sz <= up_n_l;
                        k     <= up_n_l;
                        la_v <= up_la(int'(up_n_l), int'(up_n_l));
                    end
                end else begin
                    k    <= k - 9'd2;
                    la_v <= up_la(int'(k) - 2, int'(ef_sz));
                end
            end
            S_DC: begin
                // both edges: (sum + (w+h)/2) / (w+h), an exact integer division by one of 12 possible sizes
                if (l_hl && l_ha) dc_val <= dc_both;
                else if (l_hl)    dc_val <= PW'((dc_sum + (PW+7)'(h >> 1)) >> l_log2h);
                else              dc_val <= PW'((dc_sum + (PW+7)'(w >> 1)) >> l_log2w);
            end
            S_PIX: begin
                for (int l = 0; l < NL; l++) s_prep[l] <= prep4[l];
                s_valid <= 1'b1;
                s_x <= px; s_y <= py; s_be <= be_c;
                px <= nx_px; idx_i_r <= nx_idx_i;
                for (int l = 0; l < NL; l++) idx_j_r[l] <= nx_idx_j[l];
                if (nx_row_end) begin
                    if (py + 7'd1 != h) py <= nx_py;
                end
            end
            S_FI: begin                                             // filter-intra, a patch a clock by anti-diagonals
                fi_hold <= 1'b0;
                if (fi_iss && !fi_hold) begin                       // the products of patch (fi_r, fi_c)
                    fq_v <= 1'b1; fq_r <= fi_r; fq_c <= fi_c;
                    fi_r <= fi_nr; fi_c <= fi_nc; fi_hold <= fi_nhold;
                    fi_cl <= fi_nc - 3'd1; fi_c1 <= 4'(fi_nc) + 4'd1; fi_r1 <= 5'(fi_nr) + 5'd1;
                    if (fi_dend) begin fi_sr <= fi_nr; fi_sc <= fi_nc; end
                    if (fi_r == fi_rm1 && fi_c == fi_cm1) fi_iss <= 1'b0;
                end
                if (fq_v && fq_c == fi_cm1) fi_done <= fi_done + 5'd1;   // the pair's last patch is stored (pairs end in order)
                if (fe_v) begin                                     // a row (32 wide: half of one) goes to the output register
                    if (fe_lastu) fe_b <= !fe_b;
                end
                if (fe_last) begin done <= 1'b1; busy <= 1'b0; end   // done is seen with the last row
            end
            S_DRAIN: begin                                          // the last group leaves stage 2 this cycle: done is
                done  <= 1'b1;                                      // seen in the cycle its pixels are (until K60-172 a
                busy  <= 1'b0;                                      // cycle later, through a state S_DONE)
            end
            default: ;
            endcase
        end
    end
`ifndef SYNTHESIS
    int ck_ne;                                                // clocks near_end has been high
    // the two sets (K60-274)
    logic [5:0] ck_z [2]; logic [8:0] ck_a [2], ck_l [2];     // the size a set was written with; the entries written of each side, in order from 0 (511: not in order)
    always_ff @(posedge clk) if (!rst) begin
        if ((edge_we_q || edge_we4_q) && edge_set_q == pset && !(state == S_IDLE || state == S_DRAIN || (state == S_FI && !fi_iss) || ((state == S_DC || state == S_PIX) && !is_dir && !l_fi && l_mode == DC_PRED))) $fatal(1, "ipred: an edge written into the set of the block being predicted (set %b, state %0d)", pset, state);
        if ((edge_we_q || edge_we4_q) && start_q && edge_set_q == start_set_q) $fatal(1, "ipred: an edge written into the set of the block that starts (set %b)", start_set_q);
        if ((edge_we_q || edge_we4_q) && edge_set_q && !edge_side_q[1] && 32'(edge_idx_q) + (edge_we4_q ? 32'd3 : 32'd0) > 32'd33) $fatal(1, "ipred: edge entry %0d does not fit set 1", edge_idx_q);
        if (edge_we_q || edge_we4_q) begin
            ck_z[edge_set_q] <= {edge_log2w, edge_log2h};
            if (edge_we4_q && !edge_side_q[0]) ck_a[edge_set_q] <= (edge_idx_q != 8'd0 && 9'(edge_idx_q) != ck_a[edge_set_q]) ? 9'd511 : 9'(edge_idx_q) + 9'd4;
            else if (edge_we4_q) ck_l[edge_set_q] <= (edge_idx_q != 8'd0 && 9'(edge_idx_q) != ck_l[edge_set_q]) ? 9'd511 : 9'(edge_idx_q) + 9'd4;
        end
        if (start_q && ck_z[start_set_q] != {log2w, log2h}) $fatal(1, "ipred: a block of 2^%0d x 2^%0d starts on edges written for 2^%0d x 2^%0d", log2w, log2h, ck_z[start_set_q][5:3], ck_z[start_set_q][2:0]);
        // the DC sums have no reset: they are right because each side comes in order from index 0 and whole, w and h samples (w + h where an angle reads past)
        if (start_q && !((ck_a[start_set_q] == (9'd1 << log2w) || (pa_c != 0 && pa_c < 90 && ck_a[start_set_q] == (9'd1 << log2w) + (9'd1 << log2h)))
                      && (ck_l[start_set_q] == (9'd1 << log2h) || (pa_c > 180 && ck_l[start_set_q] == (9'd1 << log2w) + (9'd1 << log2h)))))
            $fatal(1, "ipred: a block of 2^%0d x 2^%0d, mode %0d, starts on %0d samples above and %0d to the left", log2w, log2h, mode, ck_a[start_set_q], ck_l[start_set_q]);
        ck_ne <= (near_end && !done) ? ck_ne + 1 : 0;
        if (state == S_FI && fi_iss && (fi_cl != fi_c - 3'd1 || fi_c1 != 4'(fi_c) + 4'd1 || fi_r1 != 5'(fi_r) + 5'd1)) $fatal(1, "ipred: filter-intra reads the neighbours of another patch");
        // filter-intra: the neighbours' registers hold what the store has of those patches, and the row leaving what the store holds now (K60-292)
        if (state == S_FI && fi_iss && !fi_hold && ((fi_r != 0 && nb_up[fi_c] != ck_fi(fi_r - 4'd1, fi_c)[4*PW +: 4*PW]) || (fi_r != 0 && fi_c != 0 && nb_ul[fi_cl] != ck_fi(fi_r - 4'd1, fi_c - 3'd1)[7*PW +: PW])
            || (fi_c != 0 && {nb_lf[fi_r][PW +: PW], nb_lf[fi_r][0 +: PW]} != {ck_fi(fi_r, fi_c - 3'd1)[7*PW +: PW], ck_fi(fi_r, fi_c - 3'd1)[3*PW +: PW]})))
            $fatal(1, "ipred: FI NEIGHBOURS of patch (%0d, %0d) are another patch's", fi_r, fi_c);
        if (fe_v && {fe_w[3], fe_w[2], fe_w[1], fe_w[0]} != {fi_b3[{fe_r, fe_u}], fi_b2[{fe_r, fe_u}], fi_b1[{fe_r, fe_u}], fi_b0[{fe_r, fe_u}]}) $fatal(1, "ipred: FI ROW of pair %0d is not the store's", fe_r);
        if (near_end && !done && ck_ne > 2) $fatal(1, "ipred: near_end comes more than 3 clocks before done");
        if (done && !l_dconly && !near_end) $fatal(1, "ipred: a block ends without near_end");
        if (done && !rd_seen) $fatal(1, "ipred: a block ends without rd_end");
        // the edge passes (K60-274 step f): whole groups, each sample of the group in its bank, and no side both filtered and upsampled
        if (state == S_EF && ef_str != 0 && (ef_sz[1:0] != 2'd1 || k[1:0] != 2'd1 || k >= ef_sz)) $fatal(1, "ipred: a filter pass over %0d samples at group %0d", ef_sz - 9'd1, k);
        if ((state == S_UP_A || state == S_UP_L) && k != 0 && (k[0] || k > ef_sz || ef_sz[1:0] != 2'd0)) $fatal(1, "ipred: an upsampling pass over %0d samples at %0d", ef_sz, k);
        if (state == S_CORNER && ((up_go_a && l_ha && edge_strength(wh, l_ft, abs_diff(p_angle, 9'd90)) != 0) || (up_go_l && l_hl && edge_strength(wh, l_ft, abs_diff(p_angle, 9'd180)) != 0)))
            $fatal(1, "ipred: a side is filtered and upsampled (angle %0d, w + h %0d)", p_angle, wh);
        for (int b = 0; b < 4; b++) if (aw_en_r[b] && ((bweA_r[pset][b] && (aw_both_r || !aw_side_r)) || (bweL_r[pset][b] && (aw_both_r || aw_side_r)))) $fatal(1, "ipred: two writes meet in bank %0d", b);
        if (start_q && state != S_IDLE) $fatal(1, "ipred: started while busy (state %0d)", state);
        if (start_q && start_set_q && (log2w > 3'd4 || log2h > 3'd4)) $fatal(1, "ipred: a block over 16x16 in set 1");
    end
    function automatic logic [8*PW-1:0] ck_fi(input logic [3:0] r, input logic [2:0] c);      // patch (r, c) in the store
        case (2'(c[1:0] + l_roff)) 2'd0: ck_fi = fi_b0[{r, c[2]}]; 2'd1: ck_fi = fi_b1[{r, c[2]}]; 2'd2: ck_fi = fi_b2[{r, c[2]}]; default: ck_fi = fi_b3[{r, c[2]}]; endcase
    endfunction
    function automatic logic ck_past(input logic [6:0] a);          // a read port's bank address outside the bank of the block's set
        ck_past = 32'(a) >= (pset ? BKS : BKD);
    endfunction
    // What the values are that arrive here (docs/fault-runs.md, "ipred, the run on the RTL of K60-274": faults no bench can show rest on it)
    // The reads of a lane its pixel depends on, {a0, a1, l0, l1}: with the others inverted the pixel must be the same.
    function automatic logic [3:0] ck_used(input int j, input int idx_i);
        int base;
        if (l_mode == DC_PRED) return 4'b0000;
        if (l_mode == PAETH_PRED) return 4'b1110;
        if (l_mode == SMOOTH_PRED) return 4'b1111;
        if (l_mode == SMOOTH_V_PRED) return 4'b1001;
        if (l_mode == SMOOTH_H_PRED) return 4'b0110;
        if (p_angle == 9'd90) return 4'b1100;                 // a1: the double group's upper half
        if (p_angle == 9'd180) return 4'b0010;
        if (p_angle > 9'd180) return 4'b0011;
        if (p_angle < 9'd90) return ((idx_i >> (6 - int'(up_a))) + (j << int'(up_a)) < int'(maxb_r)) ? 4'b1100 : 4'b1000;
        base = ((j << 6) - idx_i) >>> (6 - int'(up_a));
        return (base >= -(1 << int'(up_a))) ? 4'b1100 : 4'b0011;
    endfunction
    always_ff @(posedge clk) if (!rst) begin
        // set 1's write addresses have four bits: 9 entries a bank
        for (int r = 0; r < NRQ; r++) if (rq_v[r] && rq_set[r] && rq_e[r] > 10'd35) $fatal(1, "ipred: entry %0d of set 1 is written", int'(rq_idx[r]));
        for (int b = 0; b < 4; b++) if (aw_en_r[b] && pset && aw_x_r[b] > 7'd8) $fatal(1, "ipred: address %0d of bank %0d in set 1 is written behind the filter", aw_x_r[b], b);
        // no edge bank is written or read past its end: 65 entries in set 0, 9 in set 1 (K60-303)
        for (int r = 0; r < NRQ; r++) if (rq_v[r] && 32'(rq_e[r][9:2]) >= (rq_set[r] ? BKS : BKD)) $fatal(1, "ipred: edge entry %0d of set %0d is written, past its bank's end", rq_idx[r], rq_set[r]);
        for (int b = 0; b < 4; b++) if (aw_en_r[b] && 32'(aw_x_r[b]) >= BKD) $fatal(1, "ipred: address %0d of bank %0d is written behind the filter, past its end", aw_x_r[b], b);
        for (int q = 0; q < 6; q++) begin
            if ((state == S_UP_A || (state == S_EF && ef_str != 0 && !ef_side) || (state == S_FI && fi_iss && q < 5)) && ck_past(rp_eA[0][q][8:2])) $fatal(1, "ipred: above entry %0d is read in state %0d, past its bank's end", int'(rp_eA[0][q]) - 2, state);
            if ((state == S_UP_L || (state == S_EF && ef_str != 0 && ef_side) || (state == S_FI && fi_iss && q < 3)) && ck_past(rp_eL[0][q][8:2])) $fatal(1, "ipred: left entry %0d is read in state %0d, past its bank's end", int'(rp_eL[0][q]) - 2, state);
        end
        if ((edge_we_q && edge_side_q != 2'd2) || (edge_we4_q && edge_side_q[1])) $fatal(1, "ipred: a write to side %0d as a %s", edge_side_q, edge_we4_q ? "group" : "single sample");
        if (edge_we4_q && edge_idx_q[1:0] != 2'd0) $fatal(1, "ipred: a group of edge samples at index %0d", edge_idx_q);
        if (start_q && (log2w < 3'd2 || log2w > 3'd6 || log2h < 3'd2 || log2h > 3'd6 || 4'(log2w) > 4'(log2h) + 4'd2 || 4'(log2h) > 4'(log2w) + 4'd2)) $fatal(1, "ipred: a block of 2^%0d x 2^%0d", log2w, log2h);
        if (start_q && (mode > 4'd12 || angle_delta == 3'b100 || (use_filter_intra && (filter_intra_mode > 3'd4 || mode != DC_PRED || log2w > 3'd5 || log2h > 3'd5))))
            $fatal(1, "ipred: mode %0d, angle delta %0d, filter-intra %b mode %0d, 2^%0d x 2^%0d", mode, angle_delta, use_filter_intra, filter_intra_mode, log2w, log2h);
        if ((state == S_CORNER || state == S_EF || state == S_UP_A || state == S_UP_L) && (!is_dir || p_angle == 9'd90 || p_angle == 9'd180)) $fatal(1, "ipred: an edge is filtered or upsampled at %0d degrees", p_angle);
        if (state == S_SETUP && state_n == S_PIX && (up_a || up_l)) $fatal(1, "ipred: a block without the edge passes on upsampled edges");
        if (state == S_EF && ef_sz > 9'd129) $fatal(1, "ipred: an edge of %0d samples to filter", ef_sz);
        if (state == S_PIX) begin
            if (px[1:0] != 2'd0 || wh[1:0] != 2'd0 || !(gn_r inside {5'd4, 5'd8, 5'd16})) $fatal(1, "ipred: a group of %0d samples at x %0d, w + h %0d", gn_r, px, wh);
            for (int l = 0; l < NL; l++) begin
                logic [3:0] u; logic skew; int e1, el0, el1;
                u = ck_used(int'(px) + lj(l, lm_r), int'(idx_i_r));
                skew = is_dir && p_angle != 9'd90 && p_angle != 9'd180;
                e1 = int'(signed'(la_a1[l])) - EOFF; el0 = int'(signed'(la_l0[l])) - EOFF; el1 = int'(signed'(la_l1[l])) - EOFF;
                if (pred_fin(pred_prep(int'(py), int'(px) + lj(l, lm_r), int'(idx_i_r), int'(idx_j_r[l]), rpA_d[2 * l] ^ {PW{!u[3]}}, rpA_d[2 * l + 1] ^ {PW{!u[2]}},
                                       rpL_d[2 * l] ^ {PW{!u[1]}}, rpL_d[2 * l + 1] ^ {PW{!u[0]}})) != pred_fin(prep4[l]))
                    $fatal(1, "ipred: a pixel depends on a read its mode does not name (mode %0d, %0d degrees, x %0d y %0d lane %0d, reads %b)", l_mode, p_angle, px, py, l, u);
                if ((u[3] && ck_past(rp_eA[0][2 * l][8:2])) || (u[2] && ck_past(rp_eA[0][2 * l + 1][8:2])) || (u[1] && ck_past(rp_eL[0][2 * l][8:2])) || (u[0] && ck_past(rp_eL[0][2 * l + 1][8:2])))
                    $fatal(1, "ipred: lane %0d reads past an edge bank's end (set %0d, x %0d y %0d, reads %b)", l, pset, px, py, u);
                if (skew && u[2] && e1 < (up_a ? -1 : 0)) $fatal(1, "ipred: the second above sample of lane %0d is entry %0d", l, e1);
                if (px == 0 && py == 0) begin                 // the first position has a copy of pred_addr of its own
                    if ((u[1] && el0 > 63) || (u[0] && el1 > 63)) $fatal(1, "ipred: the first position reads left entries %0d, %0d", el0, el1);
                    if (skew && p_angle < 9'd90 && !u[2]) $fatal(1, "ipred: the first position is past the above edge (lane %0d)", l);
                end
            end
        end
    end
`endif
endmodule
