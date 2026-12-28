// The reading side of a CDF save (K60-264, docs/chip-wires.md): asks a tile engine for its rows in the order of the CDF area in
// DRAM, a group of 64 bits a clock (cdf_pick), and hands them out as the area's beats, four a row. A row of up to four symbols
// is one group and four beats, two of them zero, so the reading runs ahead of the writing: 2,311 groups for 6,004 beats.
// DEPTH groups are on their way or wait here; one is asked for only when it has a place.
// `stop` (level): no request, nothing that is on its way is taken in; `beat` stands still from then on until it is taken,
// so that a write burst can be brought to its end with whatever it shows (dec_host, a soft reset during a save).
module cdf_save
  import cdf_map_pkg::*;
#(
    parameter int DEPTH = 8                    // groups held: a power of two, more than the five clocks from a take to the next group's arrival
) (
    input  logic              clk,
    input  logic              rst,
    input  logic              start,           // one clock: from the first row on, whatever was left here
    input  logic              stop,
    // the engine: a request, its data two clocks later
    output logic              rb_en,
    output logic [CDF_AW-1:0] rb_addr,         // the RTL's row number
    output logic [1:0]        rb_grp,
    input  logic [63:0]       rb_data,
    // the area's next beat
    output logic              beat_v,
    output logic [63:0]       beat,
    input  logic              take             // taken; without beat_v it does nothing
);
    localparam int AW = $clog2(DEPTH);
    // ---- the requests: q_* is the next one
    logic              run, q_v, q_wide, q_last, issue;
    logic [CDF_AW-1:0] drow, q_row;            // the row after q_row, in DRAM's order; q_row in the RTL's
    logic [1:0]        q_grp;
    logic [AW:0]       owed;                   // groups asked for and not yet handed out
    logic              pop, land;
    logic              v1, v2, w1, w2;         // a request one and two clocks ago, and whether its row is a wide one
    assign q_wide = q_row[CDF_AW-1] && q_row[CDF_AW-2];
    assign q_last = !q_wide || (q_grp == 2'd3);
    assign issue  = q_v && !stop && (owed != (AW + 1)'(DEPTH));
    assign land   = v2 && !stop;
    always_ff @(posedge clk) begin
        rb_en <= 1'b0; v1 <= rb_en && !stop; v2 <= v1 && !stop;
        w1 <= rb_addr[CDF_AW-1] && rb_addr[CDF_AW-2]; w2 <= w1;
        if (rst || start) begin
            run <= start && !rst; q_v <= 1'b0; drow <= '0; owed <= '0; v1 <= 1'b0; v2 <= 1'b0;
        end else begin
            if (stop) begin run <= 1'b0; q_v <= 1'b0; end
            else if (!q_v || (issue && q_last)) begin
                q_v <= run && (drow != CDF_AW'(CDF_ROWS));
                q_row <= cdf_row_of(drow); q_grp <= 2'd0;
                if (run && drow != CDF_AW'(CDF_ROWS)) drow <= drow + 1'b1;
            end else if (issue) q_grp <= q_grp + 2'd1;
            if (issue) begin rb_en <= 1'b1; rb_addr <= q_row; rb_grp <= q_wide ? q_grp : 2'd3; end
            owed <= owed + (AW + 1)'(issue) - (AW + 1)'(pop);
        end
    end
    // ---- the groups that arrived, and the beats they make
    logic [64:0]   fq [0:DEPTH-1];             // {a wide row's, the group}
    logic [AW-1:0] wp, rp;
    logic [AW:0]   have;
    logic [1:0]    b;                          // the beat of a short row's group
    logic          h_wide; logic [63:0] h;
    assign {h_wide, h} = fq[rp];
    assign beat_v = (have != '0);
    assign pop    = take && beat_v && (h_wide || (b == 2'd3));
    always_comb
        if (h_wide) beat = h;
        else case (b)
            2'd0:    beat = {16'd0, h[47:0]};
            2'd3:    beat = {h[63:48], 48'd0};
            default: beat = '0;
        endcase
    always_ff @(posedge clk) begin
        if (land) fq[wp] <= {w2, rb_data};
        if (rst || start) begin wp <= '0; rp <= '0; have <= '0; b <= '0; end
        else begin
            if (land) wp <= wp + 1'b1;
            if (pop) rp <= rp + 1'b1;
            if (take && beat_v && !h_wide) b <= b + 2'd1;
            have <= have + (AW + 1)'(land) - (AW + 1)'(pop);
        end
    end
`ifndef SYNTHESIS
    initial if (DEPTH < 6 || (1 << AW) != DEPTH) $fatal(1, "cdf_save: DEPTH %0d", DEPTH);
    always_ff @(posedge clk) if (!rst && !start && land && have == (AW + 1)'(DEPTH)) $fatal(1, "cdf_save %m: a group arrives and has no place");
`endif
endmodule
