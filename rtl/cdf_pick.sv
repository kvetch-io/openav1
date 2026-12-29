// The engine's end of the CDF read-back over 64 wires (K60-264, docs/chip-wires.md): of the row the store shows one clock after
// the request, the group asked for, in a register. A request stands on its own: row and group in every one, nothing kept from
// one to the next, so a save that is given up leaves nothing behind. The data is there two clocks after the request.
//   a row of up to 16 symbols: groups 0, 1, 2 = entries 4g .. 4g + 3; group 3 = entries 12 .. 14 and the counter
//   a row of up to 4 symbols:  one group, asked for as group 3: entries 0 .. 2 and the counter
// Group 3 is laid out as the last beat of a row in DRAM: entries at [47:0], the counter at [53:48], zeros above.
module cdf_pick
  import cdf_map_pkg::*;
(
    input  logic              clk,
    input  logic              en,             // the request, in the clock the store takes it
    input  logic [CDF_AW-1:0] addr,
    input  logic [1:0]        grp,
    input  logic [245:0]      row,            // the store's word, a clock later
    output logic [63:0]       q,              // two clocks later, in that clock
    output logic              qv              // that clock
);
    logic       v, wide;
    logic [1:0] g;
    always_ff @(posedge clk) begin
        v <= en; qv <= v; g <= grp; wide <= addr[CDF_AW-1] && addr[CDF_AW-2];
        if (v)
            case (g)
                2'd0: q <= row[63:0];
                2'd1: q <= row[127:64];
                2'd2: q <= row[191:128];
                default: q <= {10'd0, row[245:240], wide ? row[239:192] : row[47:0]};
            endcase
    end
`ifndef SYNTHESIS
    // exactly one branch of the case, always (two of them at once are what two faults of docs/chip-wires.md make)
    always_ff @(posedge clk)
        if (v && !$onehot({g == 2'd0, g == 2'd1, g == 2'd2, g == 2'd3})) $fatal(1, "cdf_pick %m: group %0d selects more or less than one word", g);
`endif
endmodule
