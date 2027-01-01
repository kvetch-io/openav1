# variation on the chip: the late path slower, the early one faster, setup and hold times longer. NOLO (UCSD, 28 nm FD-SOI), table II, for want of a figure of Nangate45's; docs/chip-corners.md.
proc derates {on} {
    if {!$on} { unset_timing_derate; return }
    set_timing_derate -late -cell_delay 1.05; set_timing_derate -late -net_delay 1.19
    set_timing_derate -early -cell_delay 0.90; set_timing_derate -early -net_delay 0.90
    set_timing_derate -late -cell_check 1.10; set_timing_derate -early -cell_check 1.10
}
