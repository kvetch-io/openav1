#!/usr/bin/env bash
# slot_ring.sh <output dir> [case ...]: the final picture's ring of slots (rtl/pic_slots.sv, rtl/pic_flush.sv, K60-266, docs/column-chain.md section 10) in the
# whole decoder: the fewest slots a strip's width needs still decode, one less stands still; every planted fault (+cd_fault=n) is stopped by a check made
# for it, and nothing else is. Through ramq (sim, width 1, 8 GB). When: after a change of either file, of the hold in fc_top, or of the number of slots.
cd "$(dirname "$0")/.." || exit 1; source env.sh >/dev/null 2>&1; out=${1:?output dir}; mkdir -p "$out"; out=$(realpath "$out"); shift; only=" $* "; bad=0
G="HW8=2 RCH2=1 PK10=1 ITX_LANES=2 ITX_UNROLL=1 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 SB128=1 TE=2 NBQ=4 REF_RING=8 TS_POOL=10"
one() { n=$1; want=$2; shift 2; [ "$only" = "  " ] || [[ "$only" == *" $n "* ]] || return; d=$out/$n; mkdir -p "$d"; rm -f "$d/log"; s=$(date +%s); b="$*"
  b=$(echo "$b" | grep -o "FB2_SLOTS=[0-9]*\|FL_STRIP=[0-9]*" | tr -dc '0-9\n' | tr '\n' '_')
  env $G TS_TEST_DIR="$d" TS_BUILD_TAG=slot_ring_$b "$@" timeout 7200 python tb/runner.py dec_host test_dec_host_inter > "$d/log" 2>&1 < /dev/null; r=$?
  m=$(grep -a -o "\(pic_slots\|pic_ring\|pic_flush\|dec_top\): .*" "$d/log" | head -1 | cut -c1-200); v=FAIL
  if [ "$want" = ok ]; then [ $r = 0 ] && v=PASS; else [ $r != 0 ] && [[ "$m" =~ $want ]] && v=PASS; fi; [ $v = PASS ] || bad=1
  echo "$v $n rc=$r $(( $(date +%s) - s )) s, $(grep -a -c identical "$d/log") identical; $m"; [ "$want" = ok ] && grep -a -o "\[slots\] .*" "$d/log" | tail -1; }
V=$PWD/tb/vectors; SLOW="TS_AXI_HOLD=m_rf_axi_:w=0.5/100"        # a beat waits 50 clocks on average: the flush takes twice the chain's time
# 2048 x 240, packed, superblocks of 128, super-resolution by two: the last band has 131 lines, so two slots a unit
S="FBX=11 FBY=9 TS_IVF=$V/sr2048x240_b128_10bit.ivf TS_FRAMES=0"
one sr        ok $S
one sr_slow   ok $S $SLOW
one sr_eight  ok $S FB2_SLOTS=8
one sr_seven  "STANDSTILL" $S FB2_SLOTS=7
one sr256_six ok $S FL_STRIP=256 FB2_SLOTS=6
one sr256_five "STANDSTILL" $S FL_STRIP=256 FB2_SLOTS=5
one chroma_early "the flush reads plane [12]|one port is not enough" $S FL_STRIP=128 TS_PLUSARGS=+cd_fault=1   # a strip given when luma has written it; 128 wide, or its luma takes the flush so long that chroma is there
one slot_early   "the flush reads plane|one port is not enough" $S FB2_SLOTS=8 $SLOW TS_PLUSARGS=+cd_fault=2  # a slot given out one too early
one carry_freed  "the flush reads plane|one port is not enough" $S FB2_SLOTS=8 $SLOW TS_PLUSARGS=+cd_fault=4  # the slot of samples left for the next strip freed at once
one low_slot     "the flush reads plane" $S TS_PLUSARGS=+cd_fault=5                                           # the second slot of the last band's units forgotten
[ $bad = 0 ] && echo "OK: {slot_ring: all}"; exit $bad
