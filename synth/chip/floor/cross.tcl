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
set_clock_transition 0.05 [all_clocks]
# With CR_WIRES (from unit, to unit, ns; tools/chip_floor.py plan writes it from the floorplan's distances) every signal of the pair
# gets that delay on its wire, so a path through three parts pays for both its wires. The slack is then the floorplan's own, and
# CR_PATHS gets the worst path of each of the 300 worst ends. CR_SKEW is taken off every path.
if {[info exists ::env(CR_WIRES)]} {
    set f [open $::env(CR_WIRES)]
    while {[gets $f l] >= 0} { lassign [split $l "\t"] a b ns; set wire($a,$b) $ns }
    close $f
    set_clock_uncertainty -setup $::env(CR_SKEW) [get_clocks clk]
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
if {[array exists wire]} {
    # this OpenSTA has no set_annotated_delay: the delays go through an SDF file, whose names want a backslash before every sign
    # (the slashes too: the netlist is flat, they are part of the cells' names)
    proc sdf {n} {
        set i [string last / $n]
        return "[regsub -all {[^A-Za-z0-9_\\]} [string range $n 0 $i-1] {\\&}][string range $n $i end]"
    }
    set f [open $::env(CR_PINS)]; set x [open $::env(CR_OUT).sdf w]; set done 0; set none 0
    puts $x "(DELAYFILE\n (SDFVERSION \"3.0\")\n (DESIGN \"$::env(STA_TOP)\")\n (DIVIDER /)\n (TIMESCALE 1ns)\n (CELL\n  (CELLTYPE \"$::env(STA_TOP)\")\n  (INSTANCE)\n  (DELAY\n   (ABSOLUTE"
    while {[gets $f l] >= 0} {
        lassign [split $l "\t"] from to sig pins
        if {![info exists wire($from,$to)]} { incr none; continue }
        foreach n $pins {
            set q [pin $n]
            if {$q eq ""} { continue }
            foreach d [get_pins -quiet -of_objects [get_nets -quiet -of_objects $q]] {
                if {[get_property $d direction] eq "output"} {
                    set v $wire($from,$to)
                    puts $x "    (INTERCONNECT [sdf [get_full_name $d]] [sdf [get_full_name $q]] (${v}::${v}))"; incr done
                }
            }
        }
    }
    puts $x "   )\n  )\n )\n)"; close $x; close $f
    read_sdf $::env(CR_OUT).sdf
    puts "cross.tcl: $done wires with the floorplan's delay; $none signals of pairs it has no distance for"
}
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
if {[array exists wire]} {
    report_checks -path_delay max -group_path_count 300 -format full -fields {net slew} -digits 3 > $::env(CR_PATHS)
}
puts "cross.tcl: $found pins timed, $miss not found"
