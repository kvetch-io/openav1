# What difference of the clock's arrival every pair of the floorplan's parts can bear: OpenSTA over the whole decoder before layout, every part with a clock of its own, all at the same
# moment. So a pair's slack is what its two clocks may differ by, for setup (the sender late) and for hold (the receiver late). Run by bin/chip_skew.sh, tools/chip_skew.py made its tables.
#   SK_UNITS   unit path, part          SK_PINS   driving part, part, signal, load pins, ns of the wire for hold, ns for setup
#   SK_INSIDE  the late cells' factor for the wires inside the parts, which this netlist does not have; SK_INSIDE_OF  a file: unit path, a factor of its own (floor/inside.tsv)
foreach l $::env(STA_LIBS) { read_liberty $l }
set_cmd_units -time ns -capacitance pF
read_verilog $::env(STA_NETLIST); link_design dec_host
set p $::env(STA_PERIOD); source /d/derates.tcl
set f [open $::env(SK_UNITS)]; while {[gets $f l] >= 0} { lassign [split $l "\t"] path part; set of($path) $part }; close $f
proc part_of {n} { global of; set n [string map {/ .} $n]
    while {[set i [string last . $n]] >= 0} { set n [string range $n 0 $i-1]; if {[info exists of($n)]} { return $of($n) } }
    return $of(.) }
foreach q [all_registers -clock_pins] { lappend on([part_of [get_full_name $q]]) $q }
foreach k [lsort [array names on]] { create_clock -name c_$k -period $p $on($k); puts "SKEW clock $k: [llength $on($k)] pins" }
set_clock_transition 0.05 [all_clocks]
proc pin {n} { foreach m [list $n [string map {\[ \\\[ \] \\\]} $n]] { set r [get_pins -quiet $m]; if {[llength $r] == 1} { return $r } }; return "" }
proc sdf {n} { set i [string last / $n]; return "[regsub -all {[^A-Za-z0-9_\\]} [string range $n 0 $i-1] {\\&}][string range $n $i end]" }
set f [open $::env(SK_PINS)]; set x [open $::env(SK_OUT).sdf w]; set done 0; set miss 0
puts $x "(DELAYFILE\n (SDFVERSION \"3.0\")\n (DESIGN \"dec_host\")\n (DIVIDER /)\n (TIMESCALE 1ns)\n (CELL\n  (CELLTYPE \"dec_host\")\n  (INSTANCE)\n  (DELAY\n   (ABSOLUTE"
while {[gets $f l] >= 0} { lassign [split $l "\t"] a b sig pins lo hi
    foreach n $pins { set q [pin $n]; if {$q eq ""} { incr miss; continue }
        foreach d [get_pins -quiet -of_objects [get_nets -quiet -of_objects $q]] {
            if {[get_property $d direction] eq "output"} { puts $x "    (INTERCONNECT [sdf [get_full_name $d]] [sdf [get_full_name $q]] (${lo}::${hi}))"; incr done } } } }
puts $x "   )\n  )\n )\n)"; close $x; close $f; read_sdf $::env(SK_OUT).sdf
puts "SKEW $done wires, $miss pins not found"
derates 1; set_timing_derate -late -cell_delay [expr {1.05 * $::env(SK_INSIDE)}]
if {[info exists ::env(SK_INSIDE_OF)] && $::env(SK_INSIDE_OF) ne ""} { set f [open $::env(SK_INSIDE_OF)]
    while {[gets $f l] >= 0} { if {$l eq "" || [string index $l 0] eq "#"} { continue }; lassign [split $l "\t"] path k; set cs {}
        set m ""; foreach q [split $path .] { append m $q [expr {[string match g_* $q] ? "." : "/"}] }        ;# the netlist's names: a generate block's ends with a dot, an instance's with a slash
        foreach m [list $m* [string map {\[ \\[ \] \\]} $m*]] { if {[llength $cs] == 0} { set cs [get_cells -quiet $m] } }
        if {[llength $cs] == 0} { error "no cells in $path" }
        set_timing_derate -late -cell_delay [expr {1.05 * $k}] $cs; puts "SKEW factor $k: $path, [llength $cs] cells" }; close $f }
foreach a [array names on] { foreach b [array names on] { if {$a ne $b} { group_path -name "$a>$b" -from [get_clocks c_$a] -to [get_clocks c_$b] } } }
foreach {d n} {max setup min hold} {
    set o [open $::env(SK_OUT)-$n.tsv w]; set c 0
    foreach q [find_timing_paths -path_delay $d -group_path_count 400000 -endpoint_path_count 1] {
        set s [get_full_name [get_property $q startpoint]]; set e [get_full_name [get_property $q endpoint]]
        if {[catch {set a [part_of $s]; set b [part_of $e]}]} { continue }
        if {$a eq $b} { continue }
        puts $o "$a\t$b\t[get_property $q slack]\t$s\t$e"; incr c
    }
    close $o; puts "SKEW $n: $c ends"
}
