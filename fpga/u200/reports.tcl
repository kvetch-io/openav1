# The reports of a routed design (sourced by build.tcl, memtest.tcl and postroute.tcl, which
# set $out and have the design open).
report_timing_summary -max_paths 10 -file $out/impl_timing.rpt
report_methodology -file $out/impl_methodology.rpt
# every asynchronous crossing and the skew of the FIFO pointers that cross (Vivado asks for both: TIMING-9, Timing 38-436);
# tools/warn_census.py reads them
report_cdc -details -file $out/impl_cdc.rpt
report_bus_skew -file $out/impl_bus_skew.rpt
report_utilization -file $out/impl_util.rpt
report_utilization -hierarchical -hierarchical_depth 3 -file $out/impl_util_hier.rpt
report_utilization -slr -file $out/impl_util_slr.rpt
report_route_status -file $out/impl_route_status.rpt
# the board pins the IP constraints chose, for checking against the board file / UG1289
foreach p [get_ports -filter {NAME =~ *refclk* || NAME =~ *perstn* || NAME =~ *300mhz* || NAME =~ *ddr4*_act_n || NAME =~ *ddr4*_reset_n || NAME =~ satellite*}] {
    # a transceiver pin has no IOSTANDARD, and asking for it is a warning (Vivado 12-1815)
    puts "PIN $p [get_property PACKAGE_PIN $p] [expr {[string match *refclk* $p] ? "GT" : [get_property IOSTANDARD $p]}]"
}
puts "PCIE block: [get_property LOC [get_cells -hier -filter {REF_NAME =~ PCIE40E4* || REF_NAME =~ PCIE4CE4*}]]"
