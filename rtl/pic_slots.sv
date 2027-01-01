// Who has which slot of the final picture's ring (fb2, K60-266, docs/column-chain.md): the books of rtl/pic_ring.sv.
//
//   unit    128 output columns of one band of the filter chain (64 in a 4:2:0 chroma plane), all planes
//   slot    the place of a unit, NS of them in a ring, given out in the order of the units. The last band of a picture with superblocks of
//           128 can have up to 19 lines more than a slot: there a unit has two slots (`twos`), the second for the lines from 128 (64) on
//   strip   what the flush takes at a time: STRIP columns of a band (half as many with `twos`)
//
// Writing: a plane sends a band column by column, so its slot moves on by one unit when a segment of the next unit comes.
// To the flush: a strip is given (`strip`, a clock each) when every plane is past its last unit, or the band is done.
// Holding: `hold` keeps luma's CDEF from starting a block column whose output may need a slot not yet free. Chroma's CDEF starts a block column only
// when luma's is past the same place (rtl/fc_top.sv), and nothing behind CDEF sends a column before it came in: so one hold is enough.
// No standstill: what the flush needs to go on is a whole strip, so the strips in hand must fit (tb/formal/strip_slots.py).
// The counts are modulo 128: a band has at most 64 slots, and the flush is at most a band ahead of `base` and NS slots behind it.
module pic_slots #(
    parameter int NS = 11,
    parameter int STRIP = 512,                               // luma columns: 128, 256 or 512
    parameter int CW = 10                                    // log2 of the most 4x4 columns of the luma plane
) (
    input  logic                clk,
    input  logic                rst,                         // also at a frame's start: every slot is free
    // the picture, stable
    input  logic                mono,
    input  logic [5:0]          n_unit,                      // units of a band: 1 .. 32
    input  logic                use_sr,
    input  logic [4:0]          sr_denom,
    // the band
    input  logic                band_go,                     // it starts
    input  logic                band_end,                    // its last segment has been written
    input  logic                band_twos,                   // taken at its start: its units have two slots each
    input  logic [CW:0]         cd_col,                      // luma's CDEF: first 4x4 column of the block column it filters next
    output logic                hold,                        // it must not start that one
    // the chain's segments; in_slot: the slot of the segment's unit, in the same clock
    input  logic [2:0]          in_valid,
    input  logic [2:0][CW-1:0]  in_col,
    output logic [2:0][3:0]     in_slot,
    // the flush
    output logic                strip,                       // one more strip may be read
    output logic                closed,                      // every strip of the bands done has been given
    input  logic [2:0]          free                         // slots read for the last time, in this clock
);
    localparam int SU = STRIP / 128;                         // units of a strip
    initial if (NS < 2 || NS > 15 || !(STRIP == 128 || STRIP == 256 || STRIP == 512)) $fatal(1, "pic_slots: NS %0d, STRIP %0d", NS, STRIP);
    function automatic logic [3:0] next_slot(input logic [3:0] s, input logic two);
        logic [4:0] n;
        n = {1'b0, s} + (two ? 5'd2 : 5'd1);
        return (n >= 5'(NS)) ? 4'(n - 5'(NS)) : 4'(n);
    endfunction
`ifndef SYNTHESIS
    int fault;                                               // +cd_fault=n: errors planted for the tests
    initial if (!$value$plusargs("cd_fault=%d", fault)) fault = 0;
`endif

    logic               twos;
    logic [2:0]         on;                                  // the planes there are
    logic [2:0][5:0]    u;                                   // the unit a plane is in
    logic [2:0][3:0]    s;                                   // its slot
    logic [2:0]         step;                                // the segment is the first of the next unit
    logic [6:0]         base, freed;                         // slots given to the bands before this one; slots free again
    assign on = mono ? 3'b001 : 3'b111;
    always_comb for (int p = 0; p < 3; p++) begin
        step[p] = in_valid[p] && ((p == 0) ? in_col[p][5] : in_col[p][4]) != u[p][0];
        in_slot[p] = step[p] ? next_slot(s[p], twos) : s[p];
    end
    // ---- strips
    logic [5:0]         st_u, st_n;                          // the first unit of the next strip; of the one after it
    logic               fin, st_go;                          // the band is done, the rest of its strips follow
    logic [2:0]         past;
    assign st_n = st_u + ((twos && SU > 1) ? 6'(SU / 2) : 6'(SU));
    always_comb begin
        for (int p = 0; p < 3; p++) past[p] = !on[p] || u[p] >= st_n;
`ifndef SYNTHESIS
        if (fault == 1) past[2:1] = '1;                      // 1: chroma is not waited for
`endif
        st_go = fin || (&past);
    end
    assign closed = !fin;
    // ---- the hold: two clocks behind cd_col, which moves by two columns at a time and not twice in two clocks. The block column that may start
    // then ends at cd_col + 3; with super-resolution its samples end at (cd_col + 4) * denom / 8, one more for rounding
    logic [CW+1:0]      c_up;
    logic [6:0]         k_c, k_end;                          // units up to and with the one that column lies in
    logic [6:0]         need;
    always_comb begin
        c_up = use_sr ? (CW+2)'((((CW+6)'(cd_col) + (CW+6)'(4)) * (CW+6)'(sr_denom) + (CW+6)'(15)) >> 3) : (CW+2)'(cd_col) + (CW+2)'(3);
        k_c = 7'(c_up >> 5) + 7'd1;
        need = base + (twos ? {k_end[5:0], 1'b0} : k_end) - freed;
    end
    always_ff @(posedge clk) begin
        k_end <= (k_c > 7'(n_unit)) ? 7'(n_unit) : k_c;
`ifdef SYNTHESIS
        hold <= need > 7'(NS);
`else
        hold <= need > 7'((fault == 2 || fault == 6) ? NS + 1 : NS);       // 2: a slot is given out that is not free; 6: the same, and the check below is not quiet
`endif
        strip <= 1'b0;
        if (rst) begin
            twos <= 1'b0; u <= '0; s <= '0; base <= '0; freed <= '0; st_u <= '0; fin <= 1'b0; k_end <= '0; hold <= 1'b0;
        end else begin
            freed <= freed + 7'(free);
            if (band_go) twos <= band_twos;
            for (int p = 0; p < 3; p++)
                if (band_end) begin if (on[p]) begin u[p] <= '0; s[p] <= next_slot(s[p], twos); end end
                else if (step[p]) begin u[p] <= u[p] + 6'd1; s[p] <= in_slot[p]; end
            if (band_end) base <= base + (twos ? {n_unit, 1'b0} : 7'(n_unit));
            if (band_end) fin <= 1'b1;
            if (st_go) begin
                strip <= 1'b1; st_u <= st_n;
                if (fin && st_n >= n_unit) begin st_u <= '0; fin <= 1'b0; end
            end
        end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst) begin
        automatic logic [6:0] lead = base - freed;
        for (int p = 0; p < 3; p++) if (in_valid[p]) begin
            automatic logic [5:0] iu = 6'((p == 0) ? in_col[p] >> 5 : in_col[p] >> 4);
            automatic logic [6:0] ed = base + 7'((7'(iu) + 7'd1) << twos) - freed;
            if (!on[p]) $fatal(1, "pic_slots: a segment of plane %0d in a picture without colour", p);
            if (iu != u[p] + 6'(step[p])) $fatal(1, "pic_slots: plane %0d goes from unit %0d to %0d", p, u[p], iu);
            if (iu >= n_unit) $fatal(1, "pic_slots: plane %0d writes unit %0d of %0d", p, iu, n_unit);
            if (ed > 7'(NS) && fault != 2) $fatal(1, "pic_slots: plane %0d writes unit %0d, whose slot is not free (%0d in use with it)", p, iu, ed);
            if (fin || band_end) $fatal(1, "pic_slots: a segment of plane %0d behind the band's end", p);
        end
        if (free != '0 && 7'(free) > base + 7'((7'(u[0]) + 7'd1) << twos) - freed) $fatal(1, "pic_slots: %0d slots freed, fewer were in use", free);
        if (band_end) for (int p = 0; p < 3; p++) if (on[p] && u[p] != n_unit - 6'd1) $fatal(1, "pic_slots: the band ends with plane %0d in unit %0d of %0d", p, u[p], n_unit);
        if (band_go && (fin || band_end)) $fatal(1, "pic_slots: a band starts before the last one's strips are out");
        if (lead > 7'(NS) && lead < 7'd64) $fatal(1, "pic_slots: the counts are too far apart (%0d given, %0d free again)", base, freed);
    end
    // the ring stands still: the hold is up, no strip is left to be read and nothing has moved for 50,000 clocks (tb/formal/strip_slots.py: never)
    logic [6:0] owed; int still;
    always_ff @(posedge clk) if (rst) begin owed <= '0; still <= 0; end else begin
        owed <= owed + (st_go ? 7'(((st_n >= n_unit) ? n_unit - st_u : st_n - st_u)) << twos : 7'd0) - 7'(free);
        still <= (hold && in_valid == '0 && free == '0 && !strip && owed <= (7'd1 << twos)) ? still + 1 : 0;
        if (still == 50000) $fatal(1, "pic_slots: STANDSTILL: the bands before have %0d slots, %0d are free again, luma is in unit %0d", base, freed, u[0]);
    end
    // [slots]: how full the ring was, and how long luma's CDEF was held
    int n_hold, most;
    always_ff @(posedge clk) if (rst) begin n_hold <= 0; most <= 0; end else begin
        if (hold) n_hold <= n_hold + 1;
        if (in_valid[0]) begin automatic int ed = int'(7'(base + 7'((7'(u[0]) + 7'(step[0]) + 7'd1) << twos) - freed)); if (ed > most) most <= ed; end
    end
`endif
endmodule
