// One register of the decoder's reset (dec_host.sv, K60-304). The reset has one for each tile engine and one for the rest of dec_top, all with the
// same input, so that each can stand near its part. A module, so that they stay apart: yosys keeps instances of a module and merges equal registers,
// also with a keep attribute; the attributes are Vivado's (as rtl/ipred_sel.sv). No reset of its own: d is known from the first clock with aresetn low.
(* keep_hierarchy = "yes" *) module rst_ff #(
    parameter int ID = 0                       // simulation: +rst_lost=ID + 1 keeps this one at 0
) (
    input  logic clk,
    input  logic d,
    output logic q
);
    (* dont_touch = "yes" *) logic r;
`ifdef SYNTHESIS
    logic unused_id; assign unused_id = &{1'b0, ID[0]};
`else
    int lost;
    initial begin
        if (!$value$plusargs("rst_lost=%d", lost)) lost = 0;
        if (lost == ID + 1) $display("[rst_ff] %m: planted fault, the reset stays at 0");
    end
`endif
    always_ff @(posedge clk) r <= d
`ifndef SYNTHESIS
        && lost != ID + 1
`endif
        ;
    assign q = r;
endmodule
