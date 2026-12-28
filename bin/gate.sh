#!/usr/bin/env bash
# gate.sh (2026-11-18; before: pf_gate_chain.sh and seven per-branch copies of it): the gate rung of a change. The whole
# decoder (dec_host: FBX/FBY 9, TE 1, REF_RING 8, FRAME_WIN 5, FRAME_WIN2 3, and the standing image's feature parameters,
# TPE 2 among them since 2026-12-27, SB128 and part) is synthesised out of context, its funcsim netlist is built under Verilator (vgate), and eight recorded shards (six with TPE=1) of up to
# 450k cycles are replayed against it: every
# output of every cycle must equal what the RTL gave. The shards run as the card does: segment map, CDF rows and the
# motion-field projection read from the areas in DDR.
#   PFW=<detached worktree at the commit> PFTAG=<name> [PFM=<synth tag>] [CHG=CHG-n] nohup setsid bin/gate.sh &
# A decoder that is not the standing image's: PFOPTS="<build.sh options>" after the standing ones, e.g. PFOPTS="--tpe 1"
# (one tile column an engine, without the two shards of two-column rows), with directories of its own so that
# the standing decoder's recordings, netlist and Verilator build stay:
#   PFOPTS="--tpe 1" PFM=tpe1 PFG=~/gate/dec_host9tpe1 BLK=dec_host9tpe1 PFW=... PFTAG=... nohup setsid bin/gate.sh &
# Verdict and steps in ~/measure1080/pf_gate<PFTAG>.txt (last line PF_GATE_DONE, PF_GATE_FAILED or PF_GATE_ABORT; exit status 0 for
# the first only); a ticket on the Builds board and a line in ~/logs/gate-runs.log, however the script ends. How:
#   - the feature parameters (HW8 / RCH2 / PK10 / ITX_UNROLL / TPE) are the standing image's: bin/batch.sh holds its options
#     (STANDING, printed by 'batch.sh standing'), fpga/u200/build.sh --print names the parameters they set; no copy here
#     (WF-45, 2026-12-04: until then the gate replayed the default decoder while the card ran RCH2 + PK10 + ITX_UNROLL).
#     Each recording's ports are counted (tools/gate_vec_census.py): an option that is on must show in at least one
#     shard (RCH2: reads on m_rf2_axi; PK10: reference reads under a packed REF_CFG), ITX_UNROLL by its module in the
#     netlist, else abort;
#   - Synth 8-7032 (part writes of unequal width, which Vivado can wire to the wrong enables): abort, but for itx2d's memory,
#     whose write enables are read in the netlist (tools/ram_we_check.py);
#   - SB128 and the part are the image's too (WF-45, run 26): fpga/u200/build.tcl's 'set sb128' and 'set part' are read
#     here, so the gate synthesises for the image's card (until then the K26, synth.tcl's default) with SB128 as the image has it;
#   - the recordings run against the card-like memory (TS_AXI_LAT=48 TS_AXI_OUT=16): up to 16 reads in flight, which only the
#     new engine issues, so the netlist replay exercises the outstanding logic;
#   - harnesses generated WITH --genphase phase (the 2026-11-01 lesson), the IN list must equal the worktree's tools/gate_in_list.txt (else abort);
#   - every shard cut to 450k vectors (the harness array; a longer recording makes Verilator's $readmemh abort);
#   - the netlist replays under Verilator (vgate): ONE build of the funcsim netlist (VOPT / VTHR: g++ opt and --threads), the
#     shards in parallel. The shards run through ramq (kind vreplay).
set -u
BIN=$(cd "$(dirname "$0")" && pwd)   # bin/ of the worktree this script runs from (gate_record.sh beside it)
L=~/measure1080/pf_gate${PFTAG:?PFTAG=<name of this rung>}.txt; : > $L
W=${PFW:?PFW=<worktree at the commit>}
# However the script ends, by a signal too: the last line of $L is a verdict, the ticket is closed, and ~/logs/gate-runs.log gets one
# line, which the Pi reads every 10 min (claw-nightly-watch.sh; WF-82: the aborts of b23 and b33 lay in $L until somebody looked)
BLD=""; NSH=""
gate_end() {
  local rc=$? last ok st
  case "$(tail -1 $L)" in PF_GATE_DONE) ;; PF_GATE_FAILED|PF_GATE_ABORT) [ $rc != 0 ] || rc=1;; *) echo "ABORT: ended without a verdict (rc=$rc: a signal, or an error of the script itself)" >> $L; echo PF_GATE_ABORT >> $L; [ $rc != 0 ] || rc=1;; esac
  last=$(tail -2 $L | tr "\n" " " | cut -c1-300); ok=$(grep -cE "0 mismatches -> PASS" $L); st=Failed; [ $rc = 0 ] && st=Passed
  echo "$(date -Is) gate-$PFTAG rc=$rc $ok pass $([ -n "$NSH" ] && echo $((NSH - ok)) || echo "?") fail pid=$$ $W $L: $last" >> ~/logs/gate-runs.log
  [ -z "$BLD" ] || $BIN/vk build-close "$BLD" $st "$ok of $NSH shards PASS; last lines: $(tail -3 $L | tr "\n" ";" | cut -c1-300)" > /dev/null
  exit $rc
}
trap gate_end EXIT
echo "$(date -Is) gate-$PFTAG start pid=$$ $W $L" >> ~/logs/gate-runs.log      # SIGKILL and a power cut run no trap: bin/gate_lost.sh writes the result then
G=${PFG:-~/gate/dec_host9fc}; SP=${PFSP:-q2}; PFM=${PFM:-fc1}; BLK=${BLK:-dec_host9fc}; VJ=${VJ:-40}; S=~/openav1-synth/dec_host-$PFM; mkdir -p $G
# VOPT -O1 since WF-22 (Ossipago run 5 on the fl8 netlist, bdf5dc9; files in atium ~/fork/run5): the replay's time is spread
# over the netlist in proportion to its code (no hot block to single out), so a whole-binary level is the lever. The five
# 450k shards side by side at -O1: 11,522 / 10,336 / 12,148 / 11,860 / 11,528 s (ramq), all 0 mismatches, against the
# gate's -O0 16,291 / 13,939 / 16,373 / 16,281 / 16,242 s: the replay step 4 h 33 min -> 3 h 22 min. -O2 was no faster
# than -O1 per cycle (20k cycles side by side: -O0 970 s, -O1 719 s, -O2 736 s) for 21 % more compile CPU (74,828 against
# 61,969 s cold). --threads: no gain at HIER 5000 or 40000 (two cores busy). A 10-LUT mutant fails at -O1 (cycle 40,997).
# Compile cost, the same cold build side by side at -j 4: -O0 75,470 s CPU (wall 19,196 s), -O1 76,687 s (19,463 s): +1.6 %.
VOPT=${VOPT:--O1}; VTHR=${VTHR:-}
source /opt/Xilinx/2025.2.1/Vivado/settings64.sh >/dev/null
cd $W || { echo "no worktree $W" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
echo "worktree $(git log --oneline -1 | cut -c1-60) $(date -u +%H:%M) vgate OPT=$VOPT $VTHR" >> $L
source env.sh
# no identifier used before its declaration (Vivado: implicit 1-bit net, Synth 8-6901; 2026-11-09 v_hold tied to 0)
python3 tools/check_decl_order.py rtl/*.sv >> $L 2>&1 || { echo "ABORT: identifiers used before their declaration" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
echo "decl order clean" >> $L
# the Verilator of the netlist build (vgate_build.sh picks it the same way) has the libexec/verilator its block processes are
# started with. The suite of 2026-12-20 has none: gate b27tpe2b found out 70 minutes in, after the synth and the recordings
VLX=$(dirname "$(readlink -f "${VERILATOR:-$HOME/openav1/toolchain/oss-cad-suite/bin/verilator}")")/../libexec/verilator
[ -x "$VLX" ] || { echo "ABORT: no $VLX for the netlist build: set VERILATOR to a suite that has it (~/toolchains/tc-20260927/oss-cad-suite/bin/verilator)" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
# the decoder's feature parameters: the standing image's (see above). Every one must be a parameter of dec_host here.
GOPTS=$($BIN/batch.sh standing)${PFOPTS:+ $PFOPTS} && GCFG=$(fpga/u200/build.sh --print $GOPTS) && FEAT=$(grep -oE "\b(HW8=[12]|(RCH2|PK10|ITX_UNROLL)=1|TPE=2)\b" <<< "$GCFG" | tr "\n" " " | sed "s/ $//") \
  || { echo "ABORT: cannot read the standing options (bin/batch.sh standing, fpga/u200/build.sh --print)" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
GSYN=""; GPAR=""
NSH=6; case " $FEAT " in *" TPE=2 "*) NSH=8;; esac   # recorded shards (SPECS below)
for kv in $FEAT; do
  grep -qE "parameter int ${kv%=*}\b" rtl/dec_host.sv || { echo "ABORT: standing option $kv is not a parameter of rtl/dec_host.sv at this commit" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
  GSYN="$GSYN -g $kv"; GPAR="$GPAR --param $kv"
done
echo "standing options: $GOPTS" >> $L; echo "the image they build: $GCFG -> decoder parameters here: ${FEAT:-none}" >> $L
# SB128 and the part of the image (fpga/u200/build.tcl sets sb128 for every image, cards.txt names the card's part; read, not copied)
GSB=$(sed -nE "s/.*\bset sb128 ([01])\b.*/\1/p" fpga/u200/build.tcl | head -1); GPART=$(fpga/u200/card.sh "$(grep -oE -- "--card [^ ]+" <<< "$GOPTS" | tail -1 | cut -d" " -f2)" field part)   # the card's line of fpga/u200/cards.txt (build.tcl has had no 'set part' since 2baaac9, AV1-9)
[ -n "$GSB" ] && [ -n "$GPART" ] || { echo "ABORT: cannot read sb128 from fpga/u200/build.tcl or the part from fpga/u200/cards.txt" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
echo "image build: SB128=$GSB part $GPART" >> $L
# its ticket on the Builds board, closed when the script ends, however it ends (CHG=CHG-n links the change under test)
BLD=$($BIN/vk build-open gate "gate $PFTAG $(git rev-parse --short HEAD)" --commit "$(git rev-parse --short HEAD)" --config "FBX/FBY 9, TE 1, REF_RING 8, FRAME_WIN 5, FRAME_WIN2 3, SB128 $GSB, $GPART, ${FEAT:-no feature parameters}; $NSH shards x up to 450000 cycles" --output "atium $L" --changes "${CHG:-}")
# the synth directory and the recorded shards belong to ONE commit (2026-11-09: a relaunch after a fix kept the killed
# synth of the previous commit and waited on it forever, and reused two of its recordings)
# (and to one set of feature parameters: a change of the standing options is a new decoder)
SHA="$(git rev-parse --short HEAD) ${FEAT:-default} SB128=$GSB $GPART"
if [ "$(cat $G/.sha 2>/dev/null)" != "$SHA" ]; then
  pgrep -f "dec_host-$PFM" > /dev/null && { echo "ABORT: a process still runs in $S" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
  rm -rf $S; rm -f $G/*_vec.hex $G/*_vec.hex.out $G/rec_*.log $G/run_*.log; echo $SHA > $G/.sha
  echo "new commit $SHA: synth directory and recorded shards cleared" >> $L
fi
# A. the OOC synth (background)
if [ -f $S/vivado.log ]; then echo "synth pfm already launched/done: keeping $S" >> $L; else
rm -rf $S
$HOME/ramq/bin/ramq run synth-ooc --detach --name gate-synth-$PFM --log ~/openav1-synth/launch-$PFM.log -- env SYNTH_PART=$GPART synth/vivado/run.sh -t dec_host -g FRAME_URAM=1 -g ITX_LANES=2 -g FRAME_WIN=5 -g FRAME_WIN2=3 -g TE=1 -g REF_RING=8 -g SB128=$GSB$GSYN 9 9 $PFM >> $L 2>&1
echo "synth pfm launched $(date -u +%H:%M)" >> $L
fi
# B. the harness at the same parameters (generated clk2x AND phase)
python tools/gen_replay.py rtl/dec_host.sv --param FBX=9 --param FBY=9 --param ITX_LANES=2 --param FRAME_URAM=1 --param FRAME_WIN=5 --param FRAME_WIN2=3 --param TE=1 --param SB128=$GSB --param REF_RING=8$GPAR --maxv 450000 --gen2x clk2x --genphase phase \
  --gate m_axi_awvalid:m_axi_awaddr,m_axi_awlen,m_axi_awsize,m_axi_awburst,m_axi_awcache,m_axi_awprot \
  --gate m_axi_wvalid:m_axi_wdata,m_axi_wstrb,m_axi_wlast \
  --gate m_axi_arvalid:m_axi_araddr,m_axi_arlen,m_axi_arsize,m_axi_arburst,m_axi_arcache,m_axi_arprot \
  --gate m_rf_axi_arvalid:m_rf_axi_araddr,m_rf_axi_arlen,m_rf_axi_arsize,m_rf_axi_arburst,m_rf_axi_arcache,m_rf_axi_arprot \
  --gate m_rf_axi_awvalid:m_rf_axi_awaddr,m_rf_axi_awlen,m_rf_axi_awsize,m_rf_axi_awburst,m_rf_axi_awcache,m_rf_axi_awprot \
  --gate m_rf_axi_wvalid:m_rf_axi_wdata,m_rf_axi_wstrb,m_rf_axi_wlast \
  --gate m_rf2_axi_arvalid:m_rf2_axi_araddr,m_rf2_axi_arlen,m_rf2_axi_arsize,m_rf2_axi_arburst,m_rf2_axi_arcache,m_rf2_axi_arprot \
  > $G/replay_dec_host9fc.sv 2> $G/gen_replay.lists || { echo "gen_replay failed: $(tail -2 $G/gen_replay.lists)" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
sed -i "s/module replay_dec_host;/module replay_dec_host9fc;/" $G/replay_dec_host9fc.sv
IN=$(grep -o -- "--in [^ ]*" $G/gen_replay.lists | head -1 | cut -c6-); OUT=$(grep -o -- "--out [^ ]*" $G/gen_replay.lists | head -1 | cut -c7-)
[ -n "$IN" ] && [ -n "$OUT" ] || { echo "empty port lists" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
echo "$IN" | grep -qw phase && { echo "harness records phase" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
# the recorded inputs are the decoder's input ports, in order: the list the commit under test expects is in its own
# tree (tools/gate_in_list.txt; until 2026-11-22 a directory on the build machine held it, which a change of ports
# could not update). A port change edits that file in the same commit; any other difference is an abort, not a note.
if diff <(tr -d "\n" < $W/tools/gate_in_list.txt) <(echo -n "$IN") >> $L; then echo "IN list == tools/gate_in_list.txt ($(echo $IN | tr "," "\n" | wc -l) ports, generated phase)" >> $L
else echo "IN LIST differs from tools/gate_in_list.txt: abort, not a note" >> $L; echo PF_GATE_ABORT >> $L; exit 1; fi
# C. the recordings, against the card-like memory, side by side (2026-11-19, WF-17: one after another in one build
# directory they were ~68 min of the rung's critical path): ONE RTL build of their own (TS_BUILD_TAG=gate_<PFTAG>,
# TS_BUILD_ONLY), then bin/gate_record.sh per shard through ramq (kind sim), each in a test directory of its own
A=$W/streams/argon/profile0_core/streams
P="REF_RING=8 TE=1 SB128=$GSB FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 WAVES=1 WAVE_FMT=vcd WAVE_DEPTH=1 TS_AXI_LAT=48 TS_AXI_OUT=16 $FEAT"
rm -rf $W/build/dec_host_fb9x9*_gate_* $W/build/dec_host_fb9x9_rec_*   # this script's own only: a nightly of the same worktree has its dec_host_fb9x9* builds beside them
RT=gate_$PFTAG
env $P TS_BUILD_TAG=$RT TS_BUILD_ONLY=1 python tb/runner.py dec_host test_dec_host_inter > $G/rec_build.log 2>&1 || { echo "ABORT: RTL build for the recordings failed: $(tail -2 $G/rec_build.log | tr '\n' ' ' | cut -c1-200)" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
echo "RTL build for the recordings done $(date -u +%H:%M)" >> $L
# a synth that has already ended without SYNTH_DONE (a file it cannot read ends it within a minute) stops the gate here, before the
# recordings' half hour (2026-12-27: batch 33's was dead after 38 s and the gate said so 28 minutes later)
if ! $HOME/ramq/bin/ramq ps | grep -qE " (running|waiting) +gate-synth-$PFM " && ! grep -q SYNTH_DONE $S/vivado.log 2>/dev/null; then
  echo "ABORT: the synth is dead: $(grep -m1 -iE '^ERROR' $S/vivado.log 2>/dev/null | cut -c1-200)" >> $L; echo PF_GATE_ABORT >> $L; exit 1; fi
SPECS=("${SP}a::$W/streams/inter/mf_small_8bit.ivf" "${SP}b::$W/streams/inter/inter2a_8bit.ivf" "${SP}c::$W/streams/inter/inter_obmc_8bit.ivf" "${SP}d::$A/test47.obu" "${SP}e::$A/test7588_6663.obu" "${SP}f::$W/streams/inter/inter_10bit.ivf")   # f: 10-bit inter (PK10's packed reads)
# an engine of two tile columns (K60-228): pictures of one and of two columns, intra and inter, 8 and 10 bit; without TPE=2 their two-column frames are the model's only
case " $FEAT " in *" TPE=2 "*) SPECS+=("${SP}g::$A/test8776_5417_882.obu" "${SP}h::$A/test2514.obu");; esac
for spec in "${SPECS[@]}"; do IVF=${spec#*:}; IVF=${IVF#*:}; [ -f "$IVF" ] || { echo "ABORT: stream $IVF missing for ${spec%%:*}" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }; done   # before any launch
shards=""; recs=""
for spec in "${SPECS[@]}"; do
  T=${spec%%:*}; rest=${spec#*:}; EXTRA=${rest%%:*}; IVF=${rest#*:}
  shards="$shards $T"
  if [ -f $G/${T}_vec.hex ] && [ "$(tail -1 $G/rec_$T.status 2>/dev/null)" = REC_OK ]; then echo "shard $T already recorded ($(wc -l < $G/${T}_vec.hex) vectors)" >> $L; grep "^census" $G/rec_$T.status >> $L 2>/dev/null; continue; fi
  $HOME/ramq/bin/ramq run sim --max-width 1 --detach --name rec-$PFTAG-$T --log $G/rec_$T.launch.log -- $BIN/gate_record.sh $W $G $RT $T "$IN" "$OUT" $P $EXTRA TS_IVF=$IVF >> $L 2>&1
  recs="$recs $T"
done
# every launched shard is waited for before the verdict on any (an abort leaves no recording running unseen)
RBAD=""
for T in $recs; do
  $HOME/ramq/bin/ramq wait rec-$PFTAG-$T > /dev/null 2>&1; RRC=$?
  grep -v "^REC_" $G/rec_$T.status >> $L 2>/dev/null
  [ "$(tail -1 $G/rec_$T.status 2>/dev/null)" = REC_OK ] || { RBAD="$RBAD $T"; echo "recording $T failed (ramq wait rc=$RRC): $(tail -1 $G/rec_$T.status 2>/dev/null) $(grep -E '^ramq: ' $G/rec_$T.launch.log | tail -1 | cut -c1-160)" >> $L; }
done
[ -z "$RBAD" ] || { echo "ABORT: recordings failed:$RBAD" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
echo "recordings done $(date -u +%H:%M)" >> $L
# every option the decoder is built with shows in the ports of at least one recording (the census lines above)
cs() { grep -E "^census ${SP}[a-z]: " $L | sed -E "$1" | awk '{s += $1} END {print s + 0}'; }
RF2=$(cs 's/.*rf2 AR ([0-9]+) .*/\1/'); PKR=$(( $(cs 's/.*rf AR [0-9]+ \(packed ([0-9]+)\).*/\1/') + $(cs 's/.*rf2 AR [0-9]+ \(packed ([0-9]+)\).*/\1/') ))
echo "options in the recordings: rf2 AR handshakes $RF2, packed reference reads $PKR" >> $L
for kv in $FEAT; do case $kv in
  RCH2=1) [ "$RF2" -gt 0 ] || { echo "ABORT: RCH2 is on and no recording reads on m_rf2_axi" >> $L; echo PF_GATE_ABORT >> $L; exit 1; };;
  TPE=2) LN2=$(cs 's/.*lane 1 tile rows ([0-9]+).*/\1/;t;s/.*/0/'); echo "tile rows with a second lane: $LN2" >> $L
         [ "$LN2" -gt 0 ] || { echo "ABORT: TPE is 2 and no recording starts a tile row on lane 1" >> $L; echo PF_GATE_ABORT >> $L; exit 1; };;
  PK10=1) [ "$PKR" -gt 0 ] || { echo "ABORT: PK10 is on and no recording reads a packed reference picture" >> $L; echo PF_GATE_ABORT >> $L; exit 1; };;
esac; done
# D. the synth, the funcsim netlist, one Verilator build, the shards in parallel
# ramq says how the synth ended (2026-11-17: this was a loop that looked for ^ERROR in vivado.log, and waited nine
# hours on a synth that had been killed). A kept directory of an earlier launch has no live job: wait then
# answers from the ledger, or 3 for a synth ramq never ran, and SYNTH_DONE in the log decides.
$HOME/ramq/bin/ramq wait gate-synth-$PFM >> $L 2>&1; SRC=$?
grep -q SYNTH_DONE $S/vivado.log 2>/dev/null || { echo "synth ended (ramq wait rc=$SRC) without SYNTH_DONE: $(grep -m1 -iE '^ERROR' $S/vivado.log 2>/dev/null | cut -c1-200) $(grep -E '^ramq: ' ~/openav1-synth/launch-$PFM.log | tail -1 | cut -c1-200)" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
# a memory whose part writes Vivado may have wired to the wrong enables (WF-83: 32 such warnings stood unread in gate b23's log, and
# the netlist was wrong): stop before the netlist build; itx2d's own are checked in the netlist below
$BIN/../tools/ram_we_check.py --log $S/vivado.log >> $L 2>&1 || { echo "ABORT: Synth 8-7032 on a memory whose write enables no check reads (tools/ram_we_check.py)" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
echo "synth pfm done $(date -u +%H:%M): $(grep -E '^\| CLB LUTs' $S/util.rpt | awk -F'|' '{print $3}' | tr -d ' ') LUT, URAM $(grep -E '^\| URAM' $S/util.rpt | awk -F'|' '{print $3}' | tr -d ' '); synth 8-6014/6901/8895/4767: $(grep -cE "Synth 8-(6014|6901|8895|4767)" $S/vivado.log)" >> $L
cd $G
printf "open_checkpoint %s\nwrite_verilog -force -mode funcsim %s/$BLK.v\nexit\n" "$S/post_synth.dcp" "$G" > fs_pf.tcl
vivado -mode batch -nojournal -nolog -source fs_pf.tcl > fs_pf.log 2>&1 || { echo "funcsim failed" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
echo "funcsim $(wc -l < $BLK.v) lines $(date -u +%H:%M)" >> $L
$BIN/../tools/ram_we_check.py $BLK.v >> $L 2>&1 || { echo "ABORT: itx2d's transpose memory has wrong write enables in the netlist" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
NUNR=$(grep -cE "^module itx_unr(__\w+)?\b" $BLK.v)
case " $FEAT " in *" ITX_UNROLL=1 "*) [ "$NUNR" -gt 0 ] || { echo "ABORT: ITX_UNROLL is on and the netlist has no itx_unr module" >> $L; echo PF_GATE_ABORT >> $L; exit 1; };;
  *) [ "$NUNR" = 0 ] || { echo "ABORT: ITX_UNROLL is off and the netlist has an itx_unr module" >> $L; echo PF_GATE_ABORT >> $L; exit 1; };; esac
echo "netlist: itx_unr modules $NUNR" >> $L
TIED=$(grep -c "\.v_hold(1'b[01])" $BLK.v); [ "$TIED" = 0 ] || { echo "ABORT: mc_filt v_hold is tied to a constant in the netlist ($TIED)" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
echo "netlist: v_hold driven; constant-tied input pins of u_mc: $(awk '/^  mc_filt /{f=1} f&&/\);/{f=0} f' $BLK.v | grep -c "(1'b[01])")" >> $L
OPT=$VOPT J=$VJ ~/vgate/vgate_build.sh $BLK $G/$BLK.v $G/replay_dec_host9fc.sv $VTHR > $G/vg_build.out 2>&1
grep -q BUILD_RC=0 ~/vgate/$BLK/build.log || { echo "verilator build failed: $(grep -m1 '%Error' ~/vgate/$BLK/build.log | cut -c1-160)" >> $L; echo PF_GATE_ABORT >> $L; exit 1; }
echo "verilator build done $(date -u +%H:%M): $(grep -E '^real' ~/vgate/$BLK/build.log | tr '\n' ' ')" >> $L
# (both writers append: tee opens the log a second time, and without -a ramq's last line lands on the verdict, batch 34's gate 2026-12-28)
for T in $shards; do : > run_$T.log; done
for T in $shards; do ( $HOME/ramq/bin/ramq run vreplay --name vr-$T -- bash -c 'set -o pipefail; ~/vgate/vgate_run.sh "$@" | tee -a /dev/stderr | grep -c ", 0 mismatches -> PASS" > /dev/null' _ $BLK $G ${T}_vec.hex +fminit=zero >> run_$T.log 2>&1 ) & sleep 2; done
wait
echo "replays done $(date -u +%H:%M)" >> $L
for T in $shards; do echo "$T: $(grep -E '^REPLAY|^wall' run_$T.log | tr '\n' ' ' | cut -c1-200)" >> $L; done
if [ "$(grep -cE "^${SP}[a-z]: .*0 mismatches -> PASS" $L)" = "$(echo $shards | wc -w)" ]; then echo PF_GATE_DONE >> $L; else echo "NOT ALL PASS: read the lines above" >> $L; echo PF_GATE_FAILED >> $L; exit 1; fi
