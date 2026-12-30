# msac (the symbol decoder, 16 k cells, no memory), alone: it stands inside a tile engine in docs/chip-floorplan.md, so the plan has no outline and no pin sides for it.
# ASSUMED: a square at 50 % use, pins on all sides. Its longest path in the decoder does not start inside: it comes from the sequencer's registers (tile_syntax u_sq_c) and is
# 0.626 ns old at msac's input with the wire-load model (sta_paths_wlm.txt of decoder-nangate45-df569ef-rc16). ASSUMED here: 0.85, that is times 1.32, what real wires took over the
# wire-load model on itx2d. For all inputs, also those that come from a register
set L(die) {218.5 218.4}; set L(pins) any
set L(in_max) 0.85
set L(drop_buffers) 1
proc place_macros {} {}
# what the finished run used, so that it can be repeated (~/chip/lay-msac-3.03; the share of the tracks kept back was 0.50 / 0.25 then, placement reads it)
set L(keep23) 0.50; set L(keep456) 0.25
