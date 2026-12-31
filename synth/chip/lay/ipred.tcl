# ipred (intra prediction, 214 k cells) in the outline of docs/chip-floorplan.md (ip in plan-s70.tsv, commit 4f100e2f: 793.25 x 799.4 um). ASSUMED: pins on all sides
set L(die) {793.25 799.4}; set L(pins) any
set L(drop_buffers) 1
proc place_macros {} { columns {left right} }
# from the netlist of the whole decoder (928c6df, OpenSTA, no wires, flip-flop to flip-flop): the longest path into the block has spent 1.177 ns when it enters; times 1.32, what real
# wires took over the wire-load model on itx2d. ASSUMED: 1.0 ns after its outputs; every path out of it is shorter than 1.746 ns there
set L(in_max) 1.55; set L(out_max) 1.0
# the finished run (~/chip/lay-ip) was placed before the rule that keeps pins off the memories at the edge; it routed all the same. A new layout of this block should drop this line
set L(pins_clear) 0
