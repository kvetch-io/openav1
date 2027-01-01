# mc_filt (the motion compensation filter, luma) in the outline of docs/chip-floorplan.md (mc in plan-s70.tsv, commit 4f100e2f: 831.82 x 2087.4 um), its memories at the left and
# right edge. ASSUMED: pins on every stretch of the edges that no memory covers. All of them on the upper side made a neck between the memories at 900 to 1,060 um that did not route
set L(die) {831.82 2087.4}; set L(pins) any
set L(drop_buffers) 1
proc place_macros {} { columns {left right} }
# from the netlist of the whole decoder (928c6df, OpenSTA, no wires; flip-flop to flip-flop): the longest path into the block has spent 0.102 ns when it enters, the longest out of it
# needs 1.492 ns after it has left. Times 1.32, what real wires took over the wire-load model on itx2d, and rounded up
set L(in_max) 0.2; set L(out_max) 2.0
# recon_top leaves out_pix4_b open: 40 pins without a reader. Behind h_buf_busy and h_seq there are gates in reconstruction before the first register: the shortest way there
# is at least 0.027 and 0.044 ns longer than that register's or memory's hold time (every reader of every bit, bin/chip_hold_out.sh, no wires: 0.027 and 0.092 on e73c0fad, 197b5aae, eb990c1c and
# 55fb240b of the old synthesis flow, 0.044 and 0.044 on 55fb240b of the new one: the smaller of each). Same clock arrival on
# both sides: skew between the blocks and the wire between them are the top's
set L(unread) {out_pix4_b[*]}; set L(out_min_of) {h_buf_busy[*] 0.027 h_seq[*] 0.044}
# planned with 0.03 on estimated wires the block ended at +0.001 ns once they were real, with 0.05 (2399be2d, the run of 2026-12-31) at +0.005. 0.07 on 55fb240b-rc16-rep gave +0.038
# (~/chip/lay-mcr, without derates; with them -0.083 at 1,426 ends: made before lay.tcl had them, so the next run repairs for them as well)
set L(margin_hold) 0.07
