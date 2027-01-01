// A copy of a register whose readers stand in several places, so that each group of them has one near by (itx2d's `col`, K60-305). d is what the
// register takes at the same edge. A module, so that it stays apart: yosys merges equal registers, also with a keep attribute, but keeps instances
// of a module (as rtl/rst_ff.sv); the attributes are Vivado's.
(* keep_hierarchy = "yes" *) module copy_ff #(
    parameter int ID = 0                       // simulation: +copy_lost=ID + 1 keeps this one at 0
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
        if (!$value$plusargs("copy_lost=%d", lost)) lost = 0;
        if (lost == ID + 1) $display("[copy_ff] %m: planted fault, the copy stays at 0");
    end
`endif
    always_ff @(posedge clk) r <= d
`ifndef SYNTHESIS
        && lost != ID + 1
`endif
        ;
    assign q = r;
endmodule
