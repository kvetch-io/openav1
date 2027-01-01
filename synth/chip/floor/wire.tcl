# A few crossings of the floorplan as real wires (tools/chip_wire_trial.py, bin/chip_wire_trial.sh, K60-297): place the repeaters, route,
# extract, time each from the input of its first buffer to its receiver. Reads trial.lef, wires.v, wires.tcl; writes measured.tsv.
# The clock is ideal: its net is not routed.
set P /p; source /w/wires.tcl; set t0 [clock seconds]
read_lef /w/tech.lef; read_lef /w/cells.lef; read_lef /w/trial.lef
read_liberty /n/lib/NangateOpenCellLibrary_typical.lib
if {[file exists /w/trial.lib]} { read_liberty /w/trial.lib }
read_verilog /w/wires.v; link_design wires
set_thread_count $::env(WT_THREADS)
create_clock -name clk -period 3.03 [get_ports clk]
set_cmd_units -time ns -capacitance fF -resistance kOhm -distance um
lassign $DIE W H e
initialize_floorplan -die_area "0 0 $W $H" -core_area "$e $e [expr {$W - $e}] [expr {$H - $e}]" -site FreePDK45_38x28_10R_NP_162NW_34O
source $P/make_tracks.tcl
set b [ord::get_db_block]; set um {{v} { ord::microns_to_dbu $v }}
foreach l $BLOCKS { lassign $l i x y; set d [$b findInst $i]; $d setLocation [apply $um [expr {round($x / 0.19) * 0.19}]] [apply $um [expr {round($y / 1.4) * 1.4}]]; $d setPlacementStatus FIRM }
cut_rows -halo_width_x 2 -halo_width_y 2
foreach l $CELLS { lassign $l i x y; set d [$b findInst $i]; $d setLocation [apply $um $x] [apply $um $y]; $d setPlacementStatus PLACED }
place_pin -pin_name clk -layer metal5 -location "0 [expr {$H / 2}]"
# the chip's power bars: metal7 as OpenROAD-flow-scripts' grid for this process has them (1.4 um wide, VDD and VSS every 30 um), metal8 the same across (ASSUMED)
source $P/global_connect.tcl; global_connect
set_voltage_domain -name CORE -power VDD -ground VSS
define_pdn_grid -name grid -voltage_domains CORE -pins metal8
add_pdn_stripe -grid grid -layer metal7 -width 1.4 -pitch 30 -offset 2
add_pdn_stripe -grid grid -layer metal8 -width 1.4 -pitch 30 -offset 2
add_pdn_connect -grid grid -layers {metal7 metal8}
pdngen
set_placement_padding -global -left 0 -right 1
detailed_placement -max_displacement {400 80}
check_placement -verbose
set far 0; foreach l $CELLS { lassign $l i x y; set c [[$b findInst $i] getBBox]; set m [expr {abs([ord::dbu_to_microns [$c xMin]] - $x) + abs([ord::dbu_to_microns [$c yMin]] - $y)}]; if {$m > $far} { set far $m; set who $i } }
puts "WIRE cells placed; farthest from where it was wanted: $who, [format %.1f $far] um"
source $P/setRC.tcl
# every wire of the trial on metal7 and metal8, or the global router takes the lower layers as far as they are free. metal5 and 6 stay open for the few um a pin under a power
# bar has to step aside (without them 1,500 of 2,950 violations were such pins): no capacity in the global route, so that no wire runs there (at 0.98 half of the wire did). report counts what did
set_routing_layers -signal metal5-metal8 -clock metal5-metal8
set_global_routing_layer_adjustment metal5-metal6 1.0
set_global_routing_layer_adjustment metal7-metal8 0.2
[$b findNet clk] setSpecial
# nor the few um from the launching register to the first buffer: not measured, and they would take metal7 from the wires
foreach n [$b getNets] { if {[regexp {__n\d+_(t|0)$} [$n getName]]} { $n setSpecial } }
global_route -verbose -congestion_iterations 3 -allow_congestion -congestion_report_file /w/congestion.rpt
puts "WIRE global route done after [expr {[clock seconds] - $t0}] s"
write_db /w/grt.odb
detailed_route -output_drc /w/drc.rpt -output_maze /w/maze.log -verbose 1 -drc_report_iter_step 3
set f [open /w/drc.rpt]; puts "WIRE detailed route: [regexp -all {violation type} [read $f]] violations, after [expr {[clock seconds] - $t0}] s"; close $f
write_db /w/drt.odb
define_process_corner -ext_model_index 0 X
extract_parasitics -ext_model_file $P/rcx_patterns.rules
write_spef /w/wires.spef; read_spef /w/wires.spef
if {[file exists /w/measure.tcl]} { source /w/measure.tcl; exit }          ;# another trial's own figures (tools/chip_trunk.py)
report_check_types -max_slew -max_capacitance -max_fanout -violators > /w/limits.txt
report_wire_length -net * -detailed_route -file /w/wire.csv
proc at {pin} { set m 0; foreach k {arrival_max_rise arrival_max_fall} { catch { set v [get_property $pin $k]; if {$v > $m} { set m $v } } }; return $m }
set o [open /w/measured.tsv w]
foreach d [$b getInsts] { set n [$d getName]; if {![string match *__to $n]} { continue }; set k [string range $n 0 end-4]
    set q [lindex [find_timing_paths -from [get_pins ${k}__from/CK] -to [get_pins ${k}__to/D] -path_delay max] 0]
    if {$q eq ""} { error "no path to $n" }
    set a {}; foreach t [get_property $q points] { lappend a [list [get_full_name [get_property $t pin]] [get_property $t arrival]] }
    set first ""; foreach t $a { if {[lindex $t 0] eq "${k}__b0/A"} { set first [lindex $t 1] } }
    puts $o "$k\t[format %.4f [expr {([lindex $a end 1] - $first)}]]"
}
close $o
report_checks -path_delay max -fields {slew cap input net} -digits 3 > /w/path.txt
puts "WIRE done after [expr {[clock seconds] - $t0}] s"
