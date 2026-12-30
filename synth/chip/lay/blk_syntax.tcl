# blk_syntax (the block syntax of a tile engine with its motion vector stack u_mvs, 75 k cells, one memory: the palette's colour map, 32,768 x 3), alone: it stands inside a tile
# engine in docs/chip-floorplan.md, so the plan has no outline and no pin sides for it. ASSUMED: 46 % use beside the memory, which stands in the lower left corner with its pins to
# the right; pins on all sides; the block's own wires may cross the memory on metal5 and metal6
set L(die) {720 760.2}; set L(pins) any; set L(over_macros) 0
set L(drop_buffers) 1
proc place_macros {} { set m [lindex [memories] 0]; put [$m getName] 8.4 8.4 MY }
