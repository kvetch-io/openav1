#!/usr/bin/env bash
# sb_hold.sh <output dir> [case ...]: the hold by superblock and the mode-info stores' places (docs/column-chain.md section 9, K60-266):
# pictures exact with the fewest places that can work, and every planted fault (+f1_fault=n) stopped by the check made for it.
# Run it through ramq (sim-small, width 1). When: after a change of mi_store, cdef_info, lf_feed's walk or the holds in dec_top.
cd "$(dirname "$0")/.." || exit 1; source env.sh >/dev/null 2>&1; out=${1:?output dir}; shift; only=" $* "; bad=0
echo "commit $(git rev-parse --short HEAD), changed files $(git status --porcelain -uno | wc -l)"
G="FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 SB128=1 TE=2 TPE=2 NBQ=4 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_RING=8 TS_POOL=10"
one() { n=$1; want=$2; plus=$3; shift 3; [ "$only" = "  " ] || [[ "$only" == *" $n "* ]] || return; d=$out/$n; mkdir -p "$d"; rm -f "$d/log"; s=$(date +%s)
  env $G TS_PLUSARGS="${SLOW:-+bk_slow=13} $plus" TS_TEST_DIR="$d" "$@" timeout 7200 python tb/runner.py dec_host test_dec_host_inter > "$d/log" 2>&1; r=$?
  m=$(grep -a "Fatal" "$d/log" | head -1 | grep -o "\(mi_store\|cdef_info: CDEF\).*" | cut -c1-200); v=FAIL
  if [ "$want" = free ]; then [ $r = 0 ] && v=PASS; elif [ "$want" = ok ]; then [ $r = 0 ] && grep -a "\[mi_store\] .*frame:" "$d/log" | grep -qv "start 0, before an early block 0" && v=PASS; else [ $r != 0 ] && [[ "$m" == *"$want"* ]] && v=PASS; fi; [ $v = PASS ] || bad=1
  echo "$v $n rc=$r $(( $(date +%s) - s )) s, $(grep -a -c identical "$d/log") identical; $m"; [[ "$want" == ok || "$want" == free ]] && grep -a -o "\[mi_store\] .*" "$d/log" | tail -3; }
I=$PWD/streams/inter; V=$PWD/tb/vectors
# the chain's reads pause (+bk_slow=n of 16 stretches of 64 clocks), so that superblocks wait for a place; without that it keeps up here and nothing is held
N="SB_HOLD=2 TS_BUILD_TAG=sbh2 TS_FRAMES=0,1 TS_IVF=$I/inter_10bit.ivf"
T="SB_HOLD=2 TS_BUILD_TAG=sbh2 TS_FRAMES=0,1"
one nat10    ok "" $N
one wide128  ok "" $T TS_IVF=$PWD/streams/synth2/big_sb128_tiles_8bit.ivf
# at most two superblocks wide: the row store holds first ("free" asks for no hold here)
one tall64   free "" $T TS_IVF=$I/mf_tall_8bit.ivf
one tall128  free "" $T TS_IVF=$I/mf_tall128_8bit.ivf
# block copy needs its source out of the chip before the copy that reads it: 12 superblocks is the least for strips of 512 (docs/column-chain.md section 11;
# these two never fill the places; with a slow write channel, where copies wait, it is case hold12 of bin/ibc_where.sh)
one ibc128   free "" SB_HOLD=12 TS_BUILD_TAG=sbh12 TS_IVF=$V/ibc_b128.ivf
one ibc64    free "" SB_HOLD=12 TS_BUILD_TAG=sbh12 TS_IVF=$V/ibc_b64.ivf
one nat10_3  ok "" SB_HOLD=3 TS_BUILD_TAG=sbh3 TS_FRAMES=0,1 TS_IVF=$I/inter_10bit.ivf
one one_too_many  "takes the place of"        "+f1_fault=1" $N
SLOW="+bk_slow_c=15"
one chroma_slow ok "" $N
one luma_only     "takes the place of"        "+f1_fault=2" $N
SLOW=
one short_ring    "CDEF asks for 8x8 column"  "+f1_fault=3" $N
one one_line      "CDEF asks for the line"    "+f1_fault=4" $N
one early_block   "takes the place of"        "+f1_fault=5" $N
one held_twice    "STANDSTILL"                "+f1_fault=6" $T TS_IVF=$PWD/streams/synth2/big_sb128_tiles_8bit.ivf   # (needs N = 2 to the letter: superblocks of 128)
one band_late     "its place holds"           "+f1_fault=7" $N
echo "SB_HOLD_DONE rc=$bad"; exit $bad
