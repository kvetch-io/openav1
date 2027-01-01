// Gates on the outputs of a block that may not be seen now: in reset, before the first clock, or without its supply (rtl/openav1_ip.sv, K60-315).
// A module, so that the gates stay together in the netlist: a flow with a power domain puts its isolation cells in their place.
(* keep_hierarchy = "yes" *) module ip_gate #(
    parameter int W = 1
) (
    input  logic         en,
    input  logic [W-1:0] d,
    output logic [W-1:0] q
);
    assign q = d & {W{en}};
endmodule
