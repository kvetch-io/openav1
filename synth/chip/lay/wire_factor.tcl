# The time every register-to-register end of a block needs, ideal clock, no derates: once from the netlist before layout (no wires), once from the finished one with its extracted wires.
# WF_LIBS, WF_TOP, WF_NETLIST, WF_SPEF (empty: none), WF_OUT, WF_SKIP (clock pins whose paths are left out). tools/chip_wire_factor.py compares the two
foreach l $::env(WF_LIBS) { read_liberty $l }
read_verilog $::env(WF_NETLIST); link_design $::env(WF_TOP)
create_clock -name clk -period 10 [get_ports clk]; set_clock_transition 0.05 [all_clocks]
if {$::env(WF_SPEF) ne ""} { read_spef $::env(WF_SPEF) }
foreach q $::env(WF_SKIP) { set_false_path -from [get_pins $q] }
set f [open $::env(WF_OUT) w]; set n 0
foreach p [find_timing_paths -from [all_registers -clock_pins] -to [all_registers -data_pins] -path_delay max -group_path_count 400000 -endpoint_path_count 1] {
    puts $f "[get_full_name [get_property $p endpoint]] [expr {10 - [get_property $p slack]}]"; incr n }
close $f; puts "WF $::env(WF_TOP) $n ends"
