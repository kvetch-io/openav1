# blk_syntax (the block syntax of a tile engine with its motion vector stack u_mvs, 75 k cells, one memory: the palette's colour map, 32,768 x 3), alone: it stands inside a tile
# engine in docs/chip-floorplan.md, so the plan has no outline and no pin sides for it. ASSUMED: 46 % use beside the memory, which stands in the lower left corner, against the edge (cells had no room in a strip of 5 um), with its pins to
# the right; pins on all sides; the block's own wires may cross the memory on metal5 and metal6
set L(die) {720 760.2}; set L(pins) any; set L(over_macros) 0
set L(drop_buffers) 1
proc place_macros {} { set m [lindex [memories] 0]; put [$m getName] 2.85 2.8 MY }
# ASSUMED: the logic of the tile engine around it takes 0.3 ns before its inputs and 0.5 ns after its outputs. With 1.0 and 1.0 the paths through the block from input to output
# (to sq_addr) miss 3.03 ns by 0.32 ns before any wire, although no path of the decoder through this block needs more than 2.09 ns there: those budgets were invented.
# What this layout can show is the paths inside; the ones across its border need the tile engine around it
set L(in_max) 0.3; set L(out_max) 0.5
# what the finished run used, so that it can be repeated (~/chip/lay-blk2-3.03; the share of the tracks kept back was 0.50 / 0.25 then, placement reads it)
set L(margin_hold) 0.06; set L(keep23) 0.50; set L(keep456) 0.25
