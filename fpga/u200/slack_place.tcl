# the hook after place_design (build.tcl): slack_gate.tcl says what it does
source [file join [file dirname [file normalize [info script]]] slack_gate.tcl]
slack_gate place_design -2.0 ""
