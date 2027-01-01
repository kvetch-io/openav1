# OpenSTA over a finished layout (bin/chip_lay.sh) with the libraries of any corner: its final netlist, its extracted wires, its clock tree
# (docs/chip-corners.md). The constraints are those of lay/lay.tcl's `constrain`, said again here because OpenSTA has no database to begin from.
# Environment: STA_LIBS, STA_NETLIST, STA_SPEF, STA_TOP, STA_PERIOD, STA_OUT, STA_SFX (end of the report's name),
#   STA_IN "max min", STA_OUTD "max min": what the neighbours take of the period at inputs and outputs, ns; STA_IN_MAX_OF {pin ns ...}
# The neighbours' clock is as late as this tree on average, in the corner of the run (lay.tcl `neighbours`).
foreach l $::env(STA_LIBS) { read_liberty $l }
set_cmd_units -time ns -capacitance fF
read_verilog $::env(STA_NETLIST); link_design $::env(STA_TOP)
set p $::env(STA_PERIOD); set out $::env(STA_OUT); set sfx $::env(STA_SFX)
lassign $::env(STA_IN) imax imin; lassign $::env(STA_OUTD) omax omin
create_clock -name clk -period $p [get_ports clk]; create_clock -name io -period $p
set_clock_transition 0.05 [get_clocks clk]
set ins [list]; foreach q [all_inputs] { if {[get_full_name $q] ne "clk"} { lappend ins $q } }
set_input_delay -max $imax -clock io $ins; set_input_delay -min $imin -clock io $ins
set_output_delay -max $omax -clock io [all_outputs]; set_output_delay -min $omin -clock io [all_outputs]
foreach {q v} $::env(STA_IN_MAX_OF) { set_input_delay -max $v -clock io [get_ports $q] }
set_input_transition 0.05 [all_inputs]; set_load 10 [all_outputs]
read_spef $::env(STA_SPEF)
set_propagated_clock [get_clocks clk]
set all [list]; set n 0
foreach q [all_registers -edge_triggered -clock_pins] {
    if {[incr n] % 20} { continue }
    sta::redirect_string_begin; report_arrival $q; set text [sta::redirect_string_end]
    if {[regexp {\(clk \^\) r [-0-9.]+:([-0-9.]+)} $text -> v]} { lappend all $v }
}
if {![llength $all]} { error "no clock arrivals" }
set lat [format %.3f [expr {[tcl::mathop::+ {*}$all] / [llength $all]}]]
set_clock_latency $lat [get_clocks io]
set f [open $out/layout_$sfx.txt w]
puts $f "period $p tree_mean $lat registers_sampled [llength $all]"
puts $f "paths\tsetup ns\tlate ends\thold ns\tearly ends"
foreach {k from to} {inside clk clk inputs io clk outputs clk io} {
    set row [list $k]
    foreach d {max min} {
        set w [find_timing_paths -path_delay $d -from [get_clocks $from] -to [get_clocks $to] -group_path_count 1]
        lappend row [expr {[llength $w] ? [format %.3f [get_property [lindex $w 0] slack]] : "-"}]
        lappend row [llength [find_timing_paths -path_delay $d -from [get_clocks $from] -to [get_clocks $to] -group_path_count 1000000 -endpoint_path_count 1 -slack_max 0]]
    }
    puts $f [join $row "\t"]
}
close $f
foreach d {max min} { report_checks -path_delay $d -from [get_clocks clk] -to [get_clocks clk] -group_path_count 3 -fields {slew cap fanout net} -digits 3 > $out/layout_${sfx}_$d.txt }
report_check_types -max_capacitance -max_slew -violators > $out/layout_${sfx}_limits.txt
report_parasitic_annotation > $out/layout_${sfx}_annotation.txt
