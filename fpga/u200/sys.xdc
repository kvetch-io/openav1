# Alveo U200: bitstream / configuration bank settings (UG1289; the config bank is 1.8 V). The pin locations come from
# the board interfaces (AMD's au200 board files through the XDMA, util_ds_buf and DDR4 IP constraints), not from here;
# build.tcl prints the chosen pins at the end for checking. No timing exceptions: the decoder has one clock (K60-284).
set_property CFGBVS GND [current_design]
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS true [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN PULLUP [current_design]
set_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN Enable [current_design]
