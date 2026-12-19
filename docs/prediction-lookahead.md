# Prediction lookahead: more than two blocks in flight (K60-208, under K60-94)

Status 2026-12-19: a design note. Nothing of it is built. Figures are measurements of main a9ccca1 (and of the two
candidates tried on the way).

## Why

After the residual path moved beside the prediction (K60-206), the AOM test set's worst clock need at k = 4 is
294 MHz against a reach of 370 (margin 1.26). One of the two streams that set it, FoodMarket2 at libaom's
low-delay setting, spends 64 % of its clocks with the transform side waiting for an inter prediction; on the card
counters of 48 streams the wait halved leaves a worst need of 252 MHz, gone 234 (atium `~/ctc/grid-130-bfa90.txt`).

## What was measured on one frame

FoodMarket2-aom-rt-ld frame 3 (3,977,381 clocks on the card, 39,359 blocks, 38,698 luma runs), simulated in card
form with a clock-by-clock timeline (`TD_MCTL`, `tools/mc_timeline.py`; simulation within 15 % of the card on 56 of
71 counters, the fetch counters among them):

| | clocks |
|---|---:|
| block taken -> its fetch requested (block states) | 22 |
| request accepted -> patch complete | 71.5 |
| run start -> run done | 97.7 |
| run start -> next run start | 102.6 |
| block taken -> block ready (one window read) | about 125 |

The runs go one after the other: a patch waits behind a busy horizontal side 8.8 % of the frame, the horizontal side
is idle with nothing queued 34.3 %, and the memory read channel carries a beat in 35 % of the clocks.

Two cheap candidates, both measured on that frame, both bit-exact:

| candidate | frame clocks | |
|---|---:|---|
| main a9ccca1 | 3,980,718 | |
| the wide patch path, `HW8=1` (K60-153) | 3,980,200 | no change: the width is not the limit |
| the fetch asks for a row a clock, not every second clock (`k60-94a`) | 3,866,499 | -2.9 %; rows then wait for data |

So neither the datapath width nor the address pace is the limit. A block's prediction takes about 125 clocks from
its take, most of it latency (block states, the memory's answer, the vertical pass, the output drain), and too few
blocks are in that pipeline at once.

## Why only two blocks are in flight

- `rtl/recon_top.sv` keeps two block records, `bq[0]` and `bq[1]`, chosen by a parity bit. 55 lines of the module
  carry a `_par` signal (`tx_par`, `cur_par`, `nb_par`, `rq_par`, `pq_par`, the chroma lane's), and the trackers
  `runs_started`, `runs_done`, `blk_last_started`, `blk_ready_q`, `pred_done` are arrays of two.
- `rtl/rec_fifo.sv` offers the next block record (`nb_*`) by a scan from the head that stops at a block record
  already taken early: "the transform events before it belong to the block whose parity the next record would reuse
  (bq[par]), so that record may be taken only once the head has passed them (one block ahead of event consumption
  at most)".
- So block N + 1 is taken while block N's transform events wait for N's prediction, and N + 2 only when N's
  events are gone. Two predictions overlap at best; with about 125 clocks each and the transform work between, the
  period is about 100 clocks a block.

## The change

Slots instead of parities: `NBQ` block records (4 first; a parameter), a slot index where the parity bit is today.

1. `rec_fifo`: the scan passes block records already taken and offers the first untaken one while fewer than
   `NBQ - 1` taken records lie between the head and it. The stop at a superblock start stays as it is (one start of
   the row being decoded may be passed).
2. `recon_top`, block side: `bq[NBQ]`; a record is taken into the slot after the last taken one (slots in take
   order, so the transform side walks them in the same order); `blk_take` needs that slot free, i.e. its block's
   transform events all acknowledged.
3. Trackers per slot: runs started / done, last run started, ready. A run's record carries its slot (`rq_par`,
   `pq_par` and the chroma lane's tags become slot indices: 1 bit -> 2 bits).
4. Transform side: `tx_par` becomes the slot of the block whose events are at the head; nothing else changes, the
   events are still consumed in stream order, so every write to the picture by the transform side keeps its order.
5. The inter block's residual under its prediction wait (left over from K60-206): the residual FSM may start on
   the head event before `tx_take`. Separate step, same branch.

## What must stay in order (the hazards, to be turned into tests)

- An intra block inside an inter frame is predicted by the transform side from the picture: it must see every
  earlier block's final samples. It does: the transform side still goes in stream order, and an inter block's
  prediction is written before its own transform events are taken. But a LATER inter block's prediction now lands in
  the picture up to three blocks early. Its area is its own (blocks do not overlap), so an earlier intra block's
  edge reads must not reach into it: above-right and bottom-left availability already forbid samples of blocks
  later in decode order; to be proven with a test that fills not-yet-decoded areas with a marker.
- Intra block copy and palette blocks are predicted on the transform side too: same argument.
- Inter-intra, wedge and difference masks: the mask fill of the next block started under a queued run of the block
  before and overwrote its mask (Argon test6641 frame 1, 2026-11-09). One mask store today; with four blocks in
  flight a mask per slot, or mask blocks hold the take until the block before has started its last run.
- OBMC reads the neighbours' motion from the mode-info store, which the block side writes at take (B_FT / B_WR):
  writes stay in take order, which is stream order.
- The mode-info writes per 4x4 unit and the cdef / loop-filter records written at take run up to three blocks
  ahead of the transform side: the superblock-row holds (frame window, row store, fb2 ring) act on superblock
  starts, which the scan still does not pass more than one of.
- The frame-state tap sees pops in the same order (taken records are popped as no-ops when they reach the head).

## The bound, and what it rests on

With `NBQ` blocks in flight the period can fall until something else saturates. On the measured frame the
horizontal side is busy 64 % of the clocks, part of that only following a patch as it arrives; the transform side
is busy 20.6 %; the read channel 35 %. So this frame can lose at most about a third of its clocks before the
horizontal side is the limit, unless complete patches (which a deeper pipeline delivers) shorten its runs. That is
a ceiling read from one frame, not an estimate: the figure comes from a whole-frame simulation of the built change,
then the card.

## Proof plan

1. `rec_fifo` unit bench with the new scan; `NBQ = 2` must reproduce today's offers exactly.
2. `dec_top` / `dec_host` suites at `NBQ = 2` (no behaviour change, clock for clock) and at `NBQ = 4` (pictures).
3. The marker test for early prediction writes; Argon inter-intra / wedge / OBMC / intrabc streams.
4. Whole frame FoodMarket2-aom-rt-ld 3 and 4thTTlsnjFo 3 with the timeline; chip check of rec_fifo and recon_top
   (the scan was a 35-level path once, K60-163); nightly, gate, image, the 197 test-set streams on the card.
