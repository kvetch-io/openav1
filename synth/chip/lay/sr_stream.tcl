# sr_stream (luma super-resolution, 28 k cells, 7 memories) in the outline of docs/chip-floorplan.md (ysr in synth/chip/floor/plan-s70.tsv: 316.16 x 764.4 um). Two columns of its
# memories are wider than that, so one at the left. ASSUMED: all pins on the right side
set L(die) {316.16 764.4}; set L(pins) right
set L(drop_buffers) 1
proc place_macros {} { columns left }
# from the netlist of the whole decoder (928c6df, OpenSTA, no wires, flip-flop to flip-flop): the longest path into the block has spent 0.220 ns when it enters; times 1.32. ASSUMED:
# 1.0 ns after its outputs; every path out of it is shorter than 0.786 ns there
set L(in_max) 0.3; set L(out_max) 1.0
