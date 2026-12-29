// The restoration units' records of all tile engines, from bytes (lr_send) to one record a clock for mi_store (K60-277).
// An engine's bytes are gathered; a whole record waits in one register until it is its engine's turn, lowest number first. One is
// enough: an engine's records end at least four clocks apart (lr_send), and up to four engines are served in four clocks.
// tb/formal/lr_queue.py proves it for every stream. What a record does not carry reads 0.
module lr_merge
  import syn_pkg::*;
#(
    parameter int TE = 4                       // 1 to 4
) (
    input  logic          clk,
    input  logic          rst,
    input  logic [TE-1:0] lr_v,
    input  logic [7:0]    lr_d [TE],
    output logic          lr_done,
    output lr_rec_t       lr_rec,
    output logic [TE-1:0] idle                 // nothing of an engine's records is on its way here
);
    if (TE > 4) begin : g_te
        $error("lr_merge: one waiting record an engine is proved for at most 4 engines");
    end
    logic [TE-1:0] have, last, turn;
    logic [63:0]   w [TE];
    for (genvar e = 0; e < TE; e++) begin : g_e
        logic [2:0]  n;
        logic [55:0] g;                        // the bytes so far, each in its place
        logic [1:0]  t;
        logic [63:0] full;                     // with the byte that ends the record
        assign t       = g[55:54];             // lr_type: in the first byte
        assign last[e] = lr_v[e] && (n == ((t == 2'd1) ? 3'd7 : (t == 2'd2) ? 3'd5 : 3'd2));
        assign idle[e] = (n == 3'd0) && !lr_v[e] && !have[e];
        always_comb begin
            full = {g, lr_d[e]};
            if (t == 2'd2) full[23:16] = lr_d[e]; else if (t != 2'd1) full[47:40] = lr_d[e];
        end
        always_ff @(posedge clk) begin
            if (lr_v[e]) for (int i = 0; i < 7; i++) if (n == 3'(i)) g[55 - 8 * i -: 8] <= lr_d[e];
            if (last[e]) w[e] <= full;         // bytes a short record does not have are left from another one: blanked below
            if (rst) begin n <= 3'd0; have[e] <= 1'b0; end
            else begin
                if (lr_v[e]) n <= last[e] ? 3'd0 : n + 3'd1;
                have[e] <= last[e] || (have[e] && !turn[e]);
            end
        end
    end
    logic [63:0] s;
    always_comb begin
        turn = '0; s = w[0];
        for (int e = TE - 1; e >= 0; e--) if (have[e]) begin turn = TE'(1) << e; s = w[e]; end
    end
    always_ff @(posedge clk) begin
        lr_done <= !rst && |have;
        if (|have) begin
            {lr_rec.lr_type, lr_rec.plane, lr_rec.unit_row, lr_rec.unit_col} <= s[63:42];
            lr_rec.wiener <= (s[63:62] == 2'd1) ? s[41:0] : 42'd0;
            {lr_rec.sgr_set, lr_rec.xqd} <= (s[63:62] == 2'd2) ? s[41:22] : 20'd0;
        end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst)
        for (int e = 0; e < TE; e++)
            if (last[e] && have[e] && !turn[e]) $fatal(1, "lr_merge: engine %0d: a record ends while the one before still waits", e);
`endif
endmodule
