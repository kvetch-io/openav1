# How much of the clock every signal between two units of the cut has left (docs/chip-floorplan.md, K60-236): OpenSTA over a
# whole-decoder run of bin/chip_synth.sh, before layout, with pins.tsv of tools/chip_cut_wires.py. Run by bin/chip_cross.sh.
# Writes CR_OUT: from, to, signal, worst slack (ns) over the signal's load pins in the receiving unit, at the period of
# STA_PERIOD; the clock a crossing needs without any wire is the period less that slack. "none" where a pin is not timed.
foreach l $::env(STA_LIBS) { read_liberty $l }
set_cmd_units -time ns -capacitance pF
read_verilog $::env(STA_NETLIST)
link_design $::env(STA_TOP)
set p $::env(STA_PERIOD)
create_clock -name clk -period $p [get_ports clk]
set has2x [expr {[llength [get_ports -quiet clk2x]] > 0}]
if {$has2x} { create_clock -name clk2x -period [expr {$p / 2.0}] [get_ports clk2x] }
set_clock_transition 0.05 [all_clocks]
if {$has2x} {                                 ;# as synth/chip/sta.tcl: registers that load at the clk-aligned edge only
    set f [open $::env(STA_EDGE_FLOPS)]; foreach n [split [read $f] "\n"] { if {$n ne ""} { set edge($n) 1 } }; close $f
    set sel [list]
    foreach c [all_registers -cells -clock clk2x] { if {[info exists edge([string map {\\ {}} [get_full_name $c]])]} { lappend sel $c } }
    puts "clk-aligned clk2x flip-flops: [llength $sel] of [array size edge] found"
    if {[llength $sel]} { set_multicycle_path -setup 2 -start -from $sel -to [get_clocks clk] }
}
# a name with [ ] is a pattern to get_pins: escaped once or twice, whichever this OpenSTA takes
proc pin {n} {
    foreach m [list $n [string map {\[ \\\[ \] \\\]} $n] [string map {\[ \\\\\\\[ \] \\\\\\\]} $n]] {
        set r [get_pins -quiet $m]
        if {[llength $r] == 1} { return $r }
    }
    return ""
}
set in [open $::env(CR_PINS)]; set o [open $::env(CR_OUT) w]
set miss 0; set found 0
while {[gets $in l] >= 0} {
    lassign [split $l "\t"] from to sig pins
    set w none
    foreach n $pins {
        set q [pin $n]
        if {$q eq ""} { incr miss; if {$miss <= 10} { puts "not found: $n" }; continue }
        incr found
        set s [get_property $q slack_max]
        if {![string is double -strict $s] || abs($s) > 1e6} { continue }
        if {$w eq "none" || $s < $w} { set w $s }
    }
    puts $o "$from\t$to\t$sig\t$w"
}
close $o
puts "cross.tcl: $found pins timed, $miss not found"
