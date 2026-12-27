# Implementation-time constraints (STEPS.OPT_DESIGN.TCL.PRE of impl_1, set by build.tcl): the ones whose cells only
# exist after synthesis. See synth/vivado/impl.tcl for the out-of-context equivalent.
# Every set below must match cells, or the build stops here (build.tcl: IMPL_FAILED). Until 2026-12-27 a renamed register dropped its
# exception without a word (WF-90): the paths are then timed at half the time they have, and the build misses timing or pays for it.
proc must_match {what objs} {
    if {![llength $objs]} { error "PRE_OPT_NO_MATCH: $what: no such object in the netlist, so its two-cycle exception would be lost (fpga/u200/pre_opt.tcl)" }
    puts "PRE_OPT $what: [llength $objs]"
    return $objs
}
# Two-cycle frame-memory read (2026-10-31, rtl/frame_mem_uram.sv): the UltraRAMs' output registers (OREG, clock-enabled at
# the clk-aligned clk2x edge E_b only) and the output-mux select registers (*_sel_q, loaded at E_b only) change once per
# clk cycle, at E_b, and every consumer samples at E_b: URAM / select -> clk paths are a whole clk cycle (two clk2x
# cycles), launched at the E_b before the capture (-start). The write-request registers (wq_*, loaded at E_b) feed the
# RAMs at the next E_b: a whole clk cycle too. The read-request registers (rq_*, loaded at E_b) feed the RAMs at E_a,
# a true half cycle: no exception.
set c1 [must_match "decoder clock" [get_clocks -quiet -of_objects [get_pins -quiet -hier -filter {NAME =~ *clkgen/clk_out1}]]]
set fmram [must_match "frame memory UltraRAMs" [get_cells -quiet -hier -filter {NAME =~ *u_fb*/g_uram[*].u && IS_SEQUENTIAL}]]
set fmsel [must_match "frame memory read selects" [get_cells -quiet -hier -filter {NAME =~ *u_fb*/*_sel_q_reg* && IS_SEQUENTIAL}]]
set fmout [concat $fmram $fmsel]
set_multicycle_path -setup 2 -start -from $fmout -to $c1
set_multicycle_path -hold 1 -start -from $fmout -to $c1
# (the UltraRAM build has a copy of these registers for every group of 16 UltraRAMs, since 2026-12-03, K60-163)
set fmwq [must_match "frame memory write requests" [get_cells -quiet -hier -filter {NAME =~ *u_fb*/g_grp[*].wq_*_reg* && IS_SEQUENTIAL}]]
set_multicycle_path -setup 2 -from $fmwq -to $fmram
set_multicycle_path -hold 1 -from $fmwq -to $fmram
# (the phase generator samples clk on the falling clk2x edge since 2026-10-27: no alignment path to except)
