# What each reader of a laid-out block's outputs has in front of it: for every load pin of HO_PINS (pins.tsv of tools/chip_cut_wires.py) the worst
# hold path through it, no wires. Run by bin/chip_hold_out.sh; tools/chip_hold_out.py reads the reports.
foreach l $::env(STA_LIBS) { read_liberty $l }
set_cmd_units -time ns -capacitance pF
read_verilog $::env(STA_NETLIST); link_design dec_host
create_clock -name clk -period 3.03 [get_ports clk]; set_clock_transition 0.05 [all_clocks]
set f [open $::env(HO_PINS)]
while {[gets $f l] >= 0} { lassign [split $l "\t"] d u s pins
    foreach n [split $pins " "] { if {$n eq ""} { continue }
        set q ""; foreach m [list $n [string map {\[ \\\[ \] \\\]} $n]] { set r [get_pins -quiet $m]; if {[llength $r] == 1} { set q $r } }
        puts "PIN $d $u $s $n"
        if {$q eq ""} { puts "MISSING"; continue }
        report_checks -path_delay min -through $q -digits 4
    }
}
puts "END"
