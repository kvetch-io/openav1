#!/usr/bin/env bash
# gate_record.sh <worktree> <gate dir> <build tag> <shard> <in list> <out list> [VAR=value ...]: one recorded shard of the
# gate rung (bin/gate.sh step C). Runs the RTL twin (tb/runner.py dec_host test_dec_host_inter) on the RTL build that
# gate.sh made beforehand (TS_BUILD_TAG=<build tag>, TS_BUILD_ONLY=1), in a test directory of its own
# (build/dec_host_fb9x9_rec_<shard>), so the five shards run side by side; the VAR=value arguments are the twin's
# environment (parameters, TS_IVF, TS_FSTATE_B ...). Then the port VCD -> per-cycle vectors (tools/vcd2vec.py), cut to the
# harness's 450,000. Writes <gate dir>/rec_<shard>.log (the twin), <shard>_vec.hex / .out, and <gate dir>/rec_<shard>.status:
# the "twin ...", "vectors ..." and "census ..." lines for the gate's verdict file and a last line REC_OK or REC_FAIL <why>.
set -u
export SRAM_OLD=1     # the recording is for a netlist whose memories give the old word (tb/runner.py)
W=$1; G=$2; RT=$3; T=$4; IN=$5; OUT=$6; shift 6
S=$G/rec_$T.status; : > $S
here=$(cd "$(dirname "$0")" && pwd)   # the worktree of this script, which may not be <worktree>
fail() { echo "REC_FAIL $*" >> $S; exit 1; }
cd "$W" || fail "no worktree $W"
source env.sh
TD=$W/build/dec_host_fb9x9_rec_$T; rm -rf $TD
t0=$(date +%s)
env "$@" TS_BUILD_TAG=$RT TS_TEST_DIR=$TD python tb/runner.py dec_host test_dec_host_inter > $G/rec_$T.log 2>&1
TRC=$?
echo "twin $T rc=$TRC $(( $(date +%s) - t0 ))s $(grep -oE "OK: \{.*|AssertionError.*" $G/rec_$T.log | tail -1 | cut -c1-160) $(date -u +%H:%M)" >> $S
V=$TD/sim/run/dump.vcd
[ -f $V ] || fail "no dump.vcd in $TD/sim/run for $T"
python tools/vcd2vec.py $V TOP.dec_host clk --in $IN --out $OUT > $G/${T}_raw.hex 2> $G/${T}_vec.err
cut -d" " -f1 $G/${T}_raw.hex | head -n 450000 > $G/${T}_vec.hex; cut -d" " -f2 $G/${T}_raw.hex | head -n 450000 > $G/${T}_vec.hex.out
NV=$(wc -l < $G/${T}_vec.hex); NR=$(wc -l < $G/${T}_raw.hex)
echo "vectors $T: $NV of $NR recorded cycles ($(tail -1 $G/${T}_vec.err | cut -c1-80))" >> $S
# the whole run must be in the recording: its length is the simulation's own (cocotb's summary line, a 10 ns clock, + 1),
# to the cycle. Until 2026-12-23 this was "at least 100000 cycles", which a decoder that got faster fell below (98,330 of
# 98,330 cycles recorded of inter2a_8bit) and which a long recording cut short would have passed.
NS=$(python $here/../tools/gate_rec_len.py $G/rec_$T.log)
[ "$TRC" = 0 ] && grep -q "OK: {" $G/rec_$T.log && ! grep -q "AssertionError" $G/rec_$T.log && [ -n "$NS" ] && [ "$NR" = "$NS" ] && [ "$NV" -ge 10000 ] \
  || fail "twin $T rc=$TRC, $NR cycles recorded, the simulation ran ${NS:-?} (need rc 0, an OK line, no AssertionError, the same count, >= 10000)"
# what the replayed vectors exercise, read from the ports (RCH2: the second channel's reads; PK10: reads of packed
# pictures): gate.sh requires every option the decoder is built with to show here in at least one shard (WF-45)
C=$(python tools/gate_vec_census.py $T $G/${T}_vec.err $G/${T}_vec.hex $G/${T}_vec.hex.out --in $IN --out $OUT 2>&1) || fail "census: $C"
echo "$C" >> $S
rm -f $V $G/${T}_raw.hex
echo REC_OK >> $S
