# standin.tcl <name> <DIV> <AUX> <root>: the stand-in as a project with the hooks of fpga/u200/build.tcl, run as build.tcl runs an image
lassign $argv name div aux root
set part [lindex [get_parts -filter {FAMILY =~ zynquplus* && SPEED =~ -1*}] 0]
foreach p {xczu2cg-sbva484-1-e xczu3eg-sbva484-1-e xck26-sfvc784-2LV-c} { if {[llength [get_parts -quiet $p]]} { set part $p; break } }
puts "part $part"
create_project -force u200 proj -part $part
add_files $root/tb/slack_gate/standin.sv
set x [open c.xdc w]
puts $x "create_clock -period 6 -name dec \[get_ports clk_in\]\ncreate_clock -period 6 -name aux \[get_ports aux\]\nset_clock_groups -asynchronous -group dec -group aux"; close $x
add_files -fileset constrs_1 c.xdc
set_property top standin [current_fileset]; set_property generic "DIV=$div AUX=$aux" [current_fileset]
add_files -fileset utils_1 -norecurse [list $root/fpga/u200/slack_gate.tcl $root/fpga/u200/slack_opt.tcl $root/fpga/u200/slack_place.tcl]
set_property STEPS.OPT_DESIGN.TCL.POST $root/fpga/u200/slack_opt.tcl [get_runs impl_1]
set_property STEPS.PLACE_DESIGN.TCL.POST $root/fpga/u200/slack_place.tcl [get_runs impl_1]
launch_runs synth_1; wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} { puts "SYNTH_FAILED"; exit 1 }
launch_runs impl_1 -to_step route_design
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} { puts "IMPL_FAILED"; exit 1 }
puts "BUILD_DONE"
