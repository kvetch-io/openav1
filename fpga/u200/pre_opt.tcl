# Implementation-time constraints (STEPS.OPT_DESIGN.TCL.PRE of impl_1, set by build.tcl): the ones whose cells only
# exist after synthesis. See synth/vivado/impl.tcl for the out-of-context equivalent.
# Every set below must match cells, or the build stops here (build.tcl: IMPL_FAILED). Until 2026-12-27 a renamed register dropped its
# exception without a word (WF-90): the paths are then timed at half the time they have, and the build misses timing or pays for it.
proc must_match {what objs} {
    if {![llength $objs]} { error "PRE_OPT_NO_MATCH: $what: no such object in the netlist, so its two-cycle exception would be lost (fpga/u200/pre_opt.tcl)" }
    puts "PRE_OPT $what: [llength $objs]"
    return $objs
}
# The exceptions of the double-pumped frame memory (UltraRAM outputs, read selects, write requests) went with it on 2026-12-28 (K60-265):
# fb2 is rtl/pic_ring.sv, clocked by clk alone, and needs none.
must_match "decoder clock" [get_clocks -quiet -of_objects [get_pins -quiet -hier -filter {NAME =~ *clkgen/clk_out1}]]
