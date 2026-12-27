// A copy of ipred's read select: a module, so that the copies stay apart (yosys keeps instances of a module and merges equal
// registers, also with a keep attribute; the attributes are Vivado's)
(* keep_hierarchy = "yes" *) module ipred_sel (
    input  logic       clk,
    input  logic [2:0] d,
    output logic [2:0] q
);
    (* dont_touch = "yes" *) logic [2:0] r;
    always_ff @(posedge clk) r <= d;
    assign q = r;
endmodule
