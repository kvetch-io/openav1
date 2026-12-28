// CDEF sample filter (spec 7.15.3) for N samples of one line at a time, a pipeline of four stages (B to E) with the lane
// count as a parameter, for the streaming CDEF stage (docs/filter-chain.md): eight
// lanes filter one line of an 8x8 luma block a clock, four a line of a 4:2:0 chroma block.
//   nb   : the line's neighbourhood, 5 lines x (N + 4) columns of deblocked samples, PW bits each: sample (line rr,
//          column cc) at bits (rr * (N + 4) + cc) * PW; output sample l is the one at line 2, column l + 2
//   nbok : the same positions: the sample exists (inside the picture's coded area, CdefAvailable)
//   dr, pri, sec, adjp, adjs, priodd : the block's direction, strengths, the two constrain() shifts
//          (max(0, damping - FloorLog2(strength))) and (priStr >> coeffShift) & 1
//   out  : the N filtered samples, four clocks after v_in (v_out)
// Stages: taps selected by direction; constrain() times the tap weight and the min / max over the present taps;
// three partial sums; the sum, rounding and clamp.
module cdef_row
  import px_pkg::*;
  import cdef_pkg::*;
#(
    parameter int N = 8
) (
    input  logic                    clk,
    input  logic                    rst,
    input  logic                    v_in,
    input  logic [5*(N+4)*PW-1:0]   nb,
    input  logic [5*(N+4)-1:0]      nbok,
    input  logic [2:0]              dr,
    input  logic [5:0]              pri, sec,              // at most 60 and 16 (10 bits a sample)
    input  logic [4:0]              adjp, adjs,
    input  logic                    priodd,
    output logic                    v_out,
    output logic [N*PW-1:0]         out
);
    localparam int NC = N + 4;
    // constrain() as a one's complement number: the value is constrain_s + (its sign bit); the adders of stage D take the
    // sign bits as carries, so no tap has an incrementer of its own
    function automatic logic signed [6:0] constrain_s(input logic signed [PW:0] diff, input logic [5:0] thr, input logic [4:0] adj);
        logic [PW-1:0] ad;                      // |diff| <= 2^PW - 1
        logic signed [PW:0] v;                  // thr - (ad >> adj) >= 1 - 2^PW; what is left of it is at most thr
        if (thr == 6'd0) constrain_s = 7'sd0;
        else begin
            ad = (diff < 0) ? PW'(-diff) : PW'(diff);
            v = (PW+1)'(signed'({1'b0, thr})) - signed'({1'b0, ad >> adj});
            if (v < 0) v = '0;
            if (v > signed'({1'b0, ad})) v = signed'({1'b0, ad});
            constrain_s = (diff < 0) ? ~7'(v) : 7'(v);
        end
    endfunction
    // tap (kind, k, sign) of lane l for direction d: line 2 + dy, column l + 2 + dx.
    // kind 0 primary direction, 1 dir - 2, 2 dir + 2; k 0..1; sg 0 -, 1 +. Tap index: kind * 4 + k * 2 + sg.
    function automatic int tap_dy(input int d, input int kind, input int k, input int sg);
        logic [2:0] tdir;
        tdir = (kind == 0) ? 3'(d) : (kind == 1) ? 3'(d - 2) : 3'(d + 2);
        tap_dy = (sg == 1) ? int'(cdef_dy(tdir, 1'(k))) : -int'(cdef_dy(tdir, 1'(k)));
    endfunction
    function automatic int tap_dx(input int d, input int kind, input int k, input int sg);
        logic [2:0] tdir;
        tdir = (kind == 0) ? 3'(d) : (kind == 1) ? 3'(d - 2) : 3'(d + 2);
        tap_dx = (sg == 1) ? int'(cdef_dx(tdir, 1'(k))) : -int'(cdef_dx(tdir, 1'(k)));
    endfunction
    function automatic int tap_kind(input int ti); tap_kind = ti / 4; endfunction
    function automatic int tap_k(input int ti); tap_k = (ti / 2) % 2; endfunction
    function automatic int tap_sg(input int ti); tap_sg = ti % 2; endfunction

    // where tap ti of lane 0 is in the neighbourhood, for each direction: elaboration constants, so that every mux input below is a
    // fixed slice (a function called with constants inside a case arm is no constant to yosys)
    function automatic logic [7:0][11:0][5:0] tap_table();
        for (int d = 0; d < 8; d++)
            for (int ti = 0; ti < 12; ti++)
                tap_table[d][ti] = 6'((2 + tap_dy(d, tap_kind(ti), tap_k(ti), tap_sg(ti))) * NC + 2 + tap_dx(d, tap_kind(ti), tap_k(ti), tap_sg(ti)));
    endfunction
    localparam logic [7:0][11:0][5:0] TAP = tap_table();

    // ---- stage B: the 12 taps of each lane selected by direction (8-way muxes). A tap that is absent (not
    // CdefAvailable) is replaced by the lane's centre sample: its difference to the centre is then 0, and
    // constrain(0, thr, adj) = 0 for every thr (thr - (0 >> adj) clamped to |0|), so its term is 0 as if it were
    // left out; and the centre is in the min / max already, so it moves neither. One tap value serves the terms and
    // both trees (K60-146 run 18: no presence bits, no separate max / min tap banks).
    logic        vB;
    logic [PW-1:0] tB  [0:N-1][0:11];
    logic [PW-1:0] ctrB [0:N-1];
    logic [5:0] priB, secB; logic [4:0] adjpB, adjsB; logic prioddB;
    logic [PW-1:0] tB_c  [0:N-1][0:11];
    always_comb
        for (int l = 0; l < N; l++)
            for (int ti = 0; ti < 12; ti++) begin
                logic [PW-1:0] t; logic ok;
                t = '0; ok = 1'b0;
                case (dr)                                   // constant offsets in every arm: an 8-way mux per tap
                    3'd0: begin t = nb[(int'(TAP[0][ti]) + l) * PW +: PW]; ok = nbok[int'(TAP[0][ti]) + l]; end
                    3'd1: begin t = nb[(int'(TAP[1][ti]) + l) * PW +: PW]; ok = nbok[int'(TAP[1][ti]) + l]; end
                    3'd2: begin t = nb[(int'(TAP[2][ti]) + l) * PW +: PW]; ok = nbok[int'(TAP[2][ti]) + l]; end
                    3'd3: begin t = nb[(int'(TAP[3][ti]) + l) * PW +: PW]; ok = nbok[int'(TAP[3][ti]) + l]; end
                    3'd4: begin t = nb[(int'(TAP[4][ti]) + l) * PW +: PW]; ok = nbok[int'(TAP[4][ti]) + l]; end
                    3'd5: begin t = nb[(int'(TAP[5][ti]) + l) * PW +: PW]; ok = nbok[int'(TAP[5][ti]) + l]; end
                    3'd6: begin t = nb[(int'(TAP[6][ti]) + l) * PW +: PW]; ok = nbok[int'(TAP[6][ti]) + l]; end
                    default: begin t = nb[(int'(TAP[7][ti]) + l) * PW +: PW]; ok = nbok[int'(TAP[7][ti]) + l]; end
                endcase
                tB_c[l][ti] = ok ? t : nb[(2 * NC + l + 2) * PW +: PW];
            end
    always_ff @(posedge clk) begin
        vB <= v_in && !rst;                                 // (a stage's registers are clocked for a line only: K60-283)
        if (v_in) for (int l = 0; l < N; l++) begin
            ctrB[l] <= nb[(2 * NC + l + 2) * PW +: PW];
            for (int ti = 0; ti < 12; ti++) tB[l][ti] <= tB_c[l][ti];
        end
        if (v_in) begin priB <= pri; secB <= sec; adjpB <= adjp; adjsB <= adjs; prioddB <= priodd; end
`ifdef HELD_JUNK
        if (!v_in) begin
            for (int l = 0; l < N; l++) begin ctrB[l] <= PW'($urandom); for (int ti = 0; ti < 12; ti++) tB[l][ti] <= PW'($urandom); end
            {priB, secB, adjpB, adjsB, prioddB} <= 23'($urandom);
        end
`endif
    end

    // ---- stage C: constrain() of every tap's difference to the centre, times its weight (a secondary tap; the four
    // primary taps go on unweighted, stage D weights their sums); min / max
    logic        vC, prioddC;
    logic signed [6:0] termC [0:N-1][0:11];
    logic [PW-1:0] ctrC [0:N-1], mnC [0:N-1], mxC [0:N-1];
    logic signed [6:0] termC_c [0:N-1][0:11];
    logic [PW-1:0] mnC_c [0:N-1], mxC_c [0:N-1];
    function automatic logic [PW-1:0] max13(input logic [PW-1:0] v [0:11], input logic [PW-1:0] ctr);
        logic [PW-1:0] l1 [0:5]; logic [PW-1:0] l2 [0:2]; logic [PW-1:0] a, b;
        for (int k = 0; k < 6; k++) l1[k] = (v[2 * k] > v[2 * k + 1]) ? v[2 * k] : v[2 * k + 1];
        for (int k = 0; k < 3; k++) l2[k] = (l1[2 * k] > l1[2 * k + 1]) ? l1[2 * k] : l1[2 * k + 1];
        a = (l2[0] > l2[1]) ? l2[0] : l2[1];
        b = (l2[2] > ctr) ? l2[2] : ctr;
        max13 = (a > b) ? a : b;
    endfunction
    function automatic logic [PW-1:0] min13(input logic [PW-1:0] v [0:11], input logic [PW-1:0] ctr);
        logic [PW-1:0] l1 [0:5]; logic [PW-1:0] l2 [0:2]; logic [PW-1:0] a, b;
        for (int k = 0; k < 6; k++) l1[k] = (v[2 * k] < v[2 * k + 1]) ? v[2 * k] : v[2 * k + 1];
        for (int k = 0; k < 3; k++) l2[k] = (l1[2 * k] < l1[2 * k + 1]) ? l1[2 * k] : l1[2 * k + 1];
        a = (l2[0] < l2[1]) ? l2[0] : l2[1];
        b = (l2[2] < ctr) ? l2[2] : ctr;
        min13 = (a < b) ? a : b;
    endfunction
    always_comb
        for (int l = 0; l < N; l++) begin
            for (int ti = 0; ti < 12; ti++) begin
                logic signed [PW:0] d;
                d = signed'({1'b0, tB[l][ti]}) - signed'({1'b0, ctrB[l]});
                termC_c[l][ti] = (tap_kind(ti) == 0) ? constrain_s(d, priB, adjpB) : constrain_s(d, secB, adjsB);
            end
            mxC_c[l] = max13(tB[l], ctrB[l]); mnC_c[l] = min13(tB[l], ctrB[l]);
        end
    always_ff @(posedge clk) begin
        vC <= vB && !rst;
        if (vB) prioddC <= prioddB;
        if (vB) for (int l = 0; l < N; l++) begin
            ctrC[l] <= ctrB[l]; mnC[l] <= mnC_c[l]; mxC[l] <= mxC_c[l];
            for (int ti = 0; ti < 12; ti++) termC[l][ti] <= termC_c[l][ti];
        end
`ifdef HELD_JUNK
        if (!vB) begin
            prioddC <= 1'($urandom);
            for (int l = 0; l < N; l++) begin
                {ctrC[l], mnC[l], mxC[l]} <= (3*PW)'({2{$urandom}});
                for (int ti = 0; ti < 12; ti++) termC[l][ti] <= 7'($urandom);
            end
        end
`endif
    end

    // (Widths: a term is at most the strength, 60 or 16; a primary sum at most 2 (4 + 2) 60 = 720, a secondary one
    // 2 (2 + 1) 16 = 96, all three 912: 11 bits signed.)
    // ---- stage D: three partial sums of four terms each per lane. The primary one weights the sums of its two tap
    // pairs (Cdef_Pri_Taps: k = 0 weight 4 or 3, k = 1 weight 2 or 3 by priodd): with a0, a1 the sums of the k = 0
    // and k = 1 pairs and s = a0 + a1, 4 a0 + 2 a1 = 2 s + 2 a0 and 3 a0 + 3 a1 = 2 s + s (K60-146 run 18: three
    // adders and the four per-tap weight muxes of stage C fewer, the same sum)
    logic        vD;
    logic signed [10:0] partD [0:N-1][0:2];
    logic [PW-1:0] ctrD [0:N-1], mnD [0:N-1], mxD [0:N-1];
    logic signed [10:0] priD_c [0:N-1];
    function automatic logic signed [10:0] pairsum(input logic signed [6:0] x, y);     // of two one's complement terms
        pairsum = 11'(x) + 11'(y) + 11'(signed'({1'b0, x[6]})) + 11'(signed'({1'b0, y[6]}));
    endfunction
    always_comb
        for (int l = 0; l < N; l++) begin
            logic signed [10:0] a0, a1, s;
            a0 = pairsum(termC[l][0], termC[l][1]);
            a1 = pairsum(termC[l][2], termC[l][3]);
            s = a0 + a1;
            priD_c[l] = (s <<< 1) + (prioddC ? s : (a0 <<< 1));
        end
    always_ff @(posedge clk) begin
        vD <= vC && !rst;
        if (vC) for (int l = 0; l < N; l++) begin
            partD[l][0] <= priD_c[l];
            for (int g = 1; g < 3; g++)
                partD[l][g] <= (pairsum(termC[l][4 * g], termC[l][4 * g + 1]) <<< 1) + pairsum(termC[l][4 * g + 2], termC[l][4 * g + 3]);   // Cdef_Sec_Taps: 2, 1
            ctrD[l] <= ctrC[l]; mnD[l] <= mnC[l]; mxD[l] <= mxC[l];
        end
`ifdef HELD_JUNK
        if (!vC) for (int l = 0; l < N; l++) begin
            {ctrD[l], mnD[l], mxD[l]} <= (3*PW)'({2{$urandom}});
            for (int g = 0; g < 3; g++) partD[l][g] <= 11'($urandom);
        end
`endif
    end

    // ---- stage E: the sum, rounding and the clamp to the taps' range
    function automatic logic [PW-1:0] cdef_out(input int l);
        logic signed [10:0] total;
        logic signed [PW+1:0] v;
        total = partD[l][0] + partD[l][1] + partD[l][2];
        v = signed'({2'b0, ctrD[l]}) + (((PW+2)'(8) + (PW+2)'(total) - (total < 0 ? (PW+2)'(1) : (PW+2)'(0))) >>> 4);
        if (v < signed'({2'b0, mnD[l]})) cdef_out = mnD[l];
        else if (v > signed'({2'b0, mxD[l]})) cdef_out = mxD[l];
        else cdef_out = PW'(v);
    endfunction
    always_ff @(posedge clk) begin
        v_out <= vD && !rst;
        if (vD) for (int l = 0; l < N; l++) out[l * PW +: PW] <= cdef_out(l);
`ifdef HELD_JUNK
        if (!vD) for (int l = 0; l < N; l++) out[l * PW +: PW] <= PW'($urandom);
`endif
    end
endmodule
