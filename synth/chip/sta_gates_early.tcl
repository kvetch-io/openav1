# The clock gates' enables when a gate's clock comes ahead of the flip-flops', as it does in a clock tree (the gate drives the last stage).
# On a finished bin/chip_synth.sh --clock-gates run <out>, in the flow's container (bin/dock.sh):
#   dock -v <out>:/w -v <repo>/synth/chip:/s:ro -e STA_LIBS="/w/lib/<lib> /w/macros.lib" -e STA_NETLIST=/w/netlist_rd.v -e STA_TOP=<top>
#     -e STA_CLK_SLEW=0.05 -e STA_WLM=5K_hvratio_1_1 -e PERIODS=3.03 -e EARLY="0 0.2 0.4" -- sta -no_init -exit /s/sta_gates_early.tcl
# A line each: period, how early (ns), wires or not, the worst enable's slack and pin, enables that miss. (The clock is ideal: "early" is an uncertainty of the
# setup check at the gates' clock pins alone, those on clk2x included.)
foreach l $::env(STA_LIBS) { read_liberty $l }
set_cmd_units -time ns -capacitance pF
read_verilog $::env(STA_NETLIST)
link_design $::env(STA_TOP)
set ge [list]; set gk [list]
foreach c [get_cells -hierarchical -filter "ref_name =~ CLKGATE*"] { set n [get_full_name $c]; lappend ge [get_pins $n/E]; lappend gk [get_pins $n/CK] }
puts "gates [llength $ge]"
foreach wires [expr {[info exists ::env(WIRES)] ? $::env(WIRES) : "no yes"}] {
    if {$wires} { set_wire_load_mode top; set_wire_load_model -name $::env(STA_WLM) }
    foreach p $::env(PERIODS) {
        create_clock -name clk -period $p [get_ports clk]
        if {[llength [get_ports -quiet clk2x]]} { create_clock -name clk2x -period [expr {$p / 2.0}] [get_ports clk2x] }
        set_clock_transition $::env(STA_CLK_SLEW) [all_clocks]
        set ins [list]
        foreach port [all_inputs] { set n [get_full_name $port]; if {$n ne "clk" && $n ne "clk2x"} { lappend ins $port } }
        set_input_delay 0 -clock clk $ins
        foreach e $::env(EARLY) {
            set_clock_uncertainty -setup $e $gk
            set w 1e9; set miss 0; set seen 0; set at -
            # (the report, not find_timing_paths: that took an hour a figure on the decoder's 10,431 gates)
            report_checks -path_delay max -to $ge -group_path_count 1000000 -endpoint_path_count 1 -format end -digits 3 > /tmp/ends.txt
            set f [open /tmp/ends.txt]; set rep [read $f]; close $f
            foreach l [split $rep "\n"] {
                # <gate>/E (CLKGATE_X1) required actual slack (MET or VIOLATED)
                if {![string match "(CLKGATE*)" [lindex [split [regsub -all {\s+} [string trim $l] " "]] 1]]} continue
                lassign [split [regsub -all {\s+} [string trim $l] " "]] n cell req act s; incr seen
                if {$s < 0} { incr miss }
                if {$s < $w} { set w $s; set at $n }
            }
            if {$seen < 0.95 * [llength $ge]} { puts "only $seen of the gates in the report"; exit 1 }
            puts [format "GATES period %s early %s wires %s: worst slack %.3f at %s, %d of %d miss" $p $e $wires $w $at $miss $seen]; flush stdout
        }
    }
}
