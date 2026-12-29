// A restoration unit's record on its way from a tile engine to the merge, 8 bits a clock (K60-277, docs/chip-engine-wires.md).
// The bytes, first the upper ones: {lr_type, plane, unit_row, unit_col} and the unit's own values:
//   RESTORE_NONE     3 bytes, with a clock's rest before the third
//   RESTORE_SGRPROJ  6 bytes   {sgr_set, xqd} and zeros
//   RESTORE_WIENER   8 bytes   wiener
// So every record ends in its last clock, and records end at least four clocks apart, which is what lr_merge needs. (With the rest
// behind the third byte they did not: such a record ended three clocks after a longer one.) The first byte goes in the clock of `v`. `rec` is not
// kept here: it stands still while `hold` is up, and `v` never follows a clock with `hold` (lr_syntax waits before it writes the
// next record). Records without a filter four clocks apart, the closest there are, never wait.
module lr_send
  import syn_pkg::*;
(
    input  logic       clk,
    input  logic       rst,
    input  logic       v,              // a record, one clock
    input  lr_rec_t    rec,
    output logic       hold,
    output logic       lr_v,
    output logic [7:0] lr_d
);
    logic [2:0]  n, last;              // the byte's number; the number of the record's last clock
    logic [63:0] all;                  // by the number of the clock: a record without a filter has its third byte in the fourth
    logic [41:0] own;
    assign last = (rec.lr_type == 2'd1) ? 3'd7 : (rec.lr_type == 2'd2) ? 3'd5 : 3'd3;
    always_comb
        if (rec.lr_type == 2'd1) own = rec.wiener;
        else if (rec.lr_type == 2'd2) own = {rec.sgr_set, rec.xqd, 22'd0};
        else own = {2'd0, rec.unit_col[5:0], 34'd0};
    assign all  = {rec.lr_type, rec.plane, rec.unit_row, rec.unit_col, own};
    assign hold = v || (n != 3'd0 && n != last);
    assign lr_v = v || (n != 3'd0 && !(n == 3'd2 && last == 3'd3));
`ifdef HELD_JUNK
    logic [7:0] junk; always_ff @(posedge clk) junk <= 8'($urandom);
    assign lr_d = lr_v ? all[6'd63 - {n, 3'd0} -: 8] : junk;
`else
    assign lr_d = all[6'd63 - {n, 3'd0} -: 8];
`endif
    always_ff @(posedge clk)
        if (rst) n <= 3'd0;
        else if (v || n != 3'd0) n <= (n == last) ? 3'd0 : n + 3'd1;
`ifndef SYNTHESIS
    initial if ($bits(lr_rec_t) != 84) $fatal(1, "lr_send: the record has %0d bits, not 84: its bytes are laid out by hand", $bits(lr_rec_t));
    logic was; lr_rec_t rec_q;
    always_ff @(posedge clk) begin
        was <= hold && !rst; rec_q <= rec;
        if (!rst && was && v) $fatal(1, "lr_send %m: a record while the one before is being sent");
        if (!rst && was && rec != rec_q) $fatal(1, "lr_send %m: the record changed while it was being sent");
    end
`endif
endmodule
