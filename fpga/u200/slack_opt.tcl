# the hook after opt_design (build.tcl): slack_gate.tcl says what it does
source [file join [file dirname [file normalize [info script]]] slack_gate.tcl]
slack_gate opt_design -3.0 *clkgen/clk_out1
