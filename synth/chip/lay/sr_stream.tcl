# sr_stream (luma super-resolution, 28 k cells, 7 memories) in the outline of docs/chip-floorplan.md (ysr in synth/chip/floor/plan-s70.tsv: 316.16 x 764.4 um). Two columns of its
# memories are wider than that, so one at the left. ASSUMED: all pins on the right side
set L(die) {316.16 764.4}; set L(pins) right
set L(drop_buffers) 1
proc place_macros {} { columns left }
