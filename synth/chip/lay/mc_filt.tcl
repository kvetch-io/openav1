# mc_filt (the motion compensation filter, luma) in the outline of docs/chip-floorplan.md (mc in synth/chip/floor/plan-s70.tsv: 831.82 x 2087.4 um), its memories at the left and
# right edge. ASSUMED: pins on every stretch of the edges that no memory covers. All of them on the upper side made a neck between the memories at 900 to 1,060 um that did not route
set L(die) {831.82 2087.4}; set L(pins) any
set L(drop_buffers) 1
proc place_macros {} { columns {left right} }
# from the netlist of the whole decoder (928c6df, OpenSTA, no wires; flip-flop to flip-flop): the longest path into the block has spent 0.102 ns when it enters, the longest out of it
# needs 1.492 ns after it has left. Times 1.32, what real wires took over the wire-load model on itx2d, and rounded up
set L(in_max) 0.2; set L(out_max) 2.0
