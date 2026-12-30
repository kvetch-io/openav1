# mc_filt (the motion compensation filter, luma) in the outline of docs/chip-floorplan.md (mc in synth/chip/floor/plan-s70.tsv: 831.82 x 2087.4 um), its memories at the left and
# right edge. ASSUMED: pins on every stretch of the edges that no memory covers. All of them on the upper side made a neck between the memories at 900 to 1,060 um that did not route
set L(die) {831.82 2087.4}; set L(pins) any
set L(drop_buffers) 1
proc place_macros {} { columns {left right} }
# from the netlist of the whole decoder (928c6df, OpenSTA, no wires; flip-flop to flip-flop): the longest path into the block has spent 0.102 ns when it enters, the longest out of it
# needs 1.492 ns after it has left. Times 1.32, what real wires took over the wire-load model on itx2d, and rounded up
set L(in_max) 0.2; set L(out_max) 2.0
# recon_top leaves out_pix4_b open: 40 pins without a reader. Behind h_buf_busy and h_seq there are gates in reconstruction before the first register: the shortest way there
# is 0.058 and 0.102 ns longer than that register's hold time (OpenSTA, netlist of e73c0fad, no wires; tools' run ~/chip/lay-rs). Same clock arrival on both sides: skew between the
# blocks and the wire between them are the top's
# (the finished run got both after global routing; placement times the pins too, so earlier they would give another layout)
if {$stage ni {plan place cts grt}} { set L(unread) {out_pix4_b[*]}; set L(out_min_of) {h_buf_busy[*] 0.058 h_seq[*] 0.102} }
