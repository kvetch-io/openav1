# When the signals of laid-out blocks really arrive at their pins and how long what is behind them takes, from the whole decoder before layout with the plan's wires and the derates:
# the real times for the blocks' assumed ones. After bin/chip_skew.sh, in its folder (its SDF file). For every line of PT_PINS (block, in or out, port, one pin of the net):
# block, in or out, port, earliest and latest arrival, slack for hold and setup at that pin, clocks all at the same moment
foreach l $::env(STA_LIBS) { read_liberty $l }
set_cmd_units -time ns -capacitance pF
read_verilog $::env(STA_NETLIST); link_design dec_host; source /d/derates.tcl
create_clock -name clk -period 3.03 [get_ports clk]; set_clock_transition 0.05 [all_clocks]
read_sdf $::env(SK_OUT).sdf
derates 1; set_timing_derate -late -cell_delay [expr {1.05 * $::env(SK_INSIDE)}]
set f [open $::env(PT_PINS)]; set o [open $::env(PT_OUT) w]; set miss 0
while {[gets $f l] >= 0} { lassign [split $l "\t"] b d port n; set q ""
    foreach m [list $n [string map {\[ \\\[ \] \\\]} $n]] { set r [get_pins -quiet $m]; if {[llength $r] == 1} { set q $r; break } }
    if {$q eq ""} { incr miss; continue }
    sta::redirect_string_begin; report_arrival $q; set t [sta::redirect_string_end]
    set lo 1e9; set hi -1e9; foreach {- a z} [regexp -all -inline {[rf] ([-0-9.]+):([-0-9.]+)} $t] { set lo [expr {min($lo, $a)}]; set hi [expr {max($hi, $z)}] }
    puts $o "$b\t$d\t$port\t$lo\t$hi\t[get_property $q slack_min]\t[get_property $q slack_max]"
}
close $o; puts "PINTIMES done, $miss pins not found"
