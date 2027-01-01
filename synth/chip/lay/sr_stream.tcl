# sr_stream (luma super-resolution, 28 k cells, 7 memories) in the outline of docs/chip-floorplan.md (ysr in plan-s70.tsv, commit 4f100e2f: 316.16 x 764.4 um). Two columns of its
# memories are wider than that, so one at the left. ASSUMED: all pins on the right side
set L(die) {316.16 764.4}; set L(pins) right
set L(drop_buffers) 1
proc place_macros {} { columns left }
# from the netlist of the whole decoder (928c6df, OpenSTA, no wires, flip-flop to flip-flop): the longest path into the block has spent 0.220 ns when it enters; times 1.32. ASSUMED:
# 1.0 ns after its outputs; every path out of it is shorter than 0.786 ns there
set L(in_max) 0.3; set L(out_max) 1.0
# Times at the pins for the next layout (the finished ones were made with others): from the decoder's netlist 55fb240b with the wires of plan b41t, derates and the gates' factor 1.32, the worst bit of
# each bus, 0.175 ns added for the difference to the neighbours' clocks (half of the 0.35 the crossings are made for, ASSUMED). tools/chip_pin_times.py layout; to be made again from the frozen netlist
set L(in_max_of) {band_start 0.46 bit_depth[*] 0.46 down_w[*] 0.60 in_last 1.00 in_line[*] 0.42 in_tag[*] 0.41 in_valid 0.41 max_x[*] 1.11 n_seg_in[*] 0.94 out_ready 1.99 rst 0.69 up_w[*] 0.61 use_sr 0.38}
set L(in_min_of) {band_start -0.03 bit_depth[*] -0.06 down_w[*] -0.03 in_last -0.04 in_line[*] -0.06 in_tag[*] -0.06 in_valid -0.06 max_x[*] -0.03 n_seg_in[*] -0.02 out_ready -0.02 rst 0.02 up_w[*] -0.01 use_sr -0.09}
set L(out_max_of) {busy 0.38 in_ready 0.49 n_seg_out[*] 1.91 out_line[*] 0.37 out_tag[*] 0.45 out_valid 0.43}
set L(out_min_of) {busy -0.14 in_ready -0.15 n_seg_out[*] 0.01 out_line[*] -0.17 out_tag[*] -0.21 out_valid -0.15}
# hold at the crossings: what comes in too early is delayed right behind the pin (pin_buffers in lay.tcl; docs/chip-floorplan.md)
set L(pin_hold) 1
