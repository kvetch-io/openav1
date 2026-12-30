# cdef_dir (the direction search of CDEF, 107 k cells, no memory), alone: it stands inside a plane's CDEF in docs/chip-floorplan.md, so the plan has no outline and no pin sides for
# it. ASSUMED: a square at 50 % use, pins on all sides. Its longest path starts and ends inside
set L(die) {532 532}; set L(pins) any
set L(drop_buffers) 1
proc place_macros {} {}
