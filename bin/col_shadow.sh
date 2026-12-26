#!/usr/bin/env bash
# col_shadow.sh <output dir> [case ...]: the filter chain by superblock columns as a shadow beside the decoder (tb/col_shadow.sv, docs/column-chain.md
# step A): its holds stop reconstruction, the pictures must stay exact, and each planted fault must be stopped by the check made for it.
# Run it through ramq (sim, width 1); all cases take about three hours.
# When: after a change of the schedule or of the slot counts; it is in no nightly. It goes, with tb/col_shadow.sv and its hooks in dec_top, when the
# real chain by columns is in (K60-269 takes the super-resolution clip over into that chain's own suite).
cd "$(dirname "$0")/.." || exit 1; source env.sh >/dev/null 2>&1; out=${1:?output dir}; shift; only=" $* "; bad=0
echo "commit $(git rev-parse --short HEAD), changed files $(git status --porcelain -uno | wc -l)"
G="COL_SHADOW=1 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 SB128=1 TE=2 NBQ=4 TS_POOL=10"
one() { n=$1; want=$2; plus=$3; shift 3; [ "$only" = "  " ] || [[ "$only" == *" $n "* ]] || return; d=$out/$n; mkdir -p "$d"; rm -f "$d/log"; s=$(date +%s)
  env $G TS_PLUSARGS="$plus" TS_TEST_DIR="$d" "$@" timeout 7200 python tb/runner.py dec_host test_dec_host_inter > "$d/log" 2>&1; r=$?
  m=$(grep -a -o "col_shadow: .*" "$d/log" | head -1 | cut -c1-230); v=FAIL
  if [ "$want" = ok ]; then [ $r = 0 ] && v=PASS; else [ $r != 0 ] && [[ "$m" == *"$want"* ]] && v=PASS; fi; [ $v = PASS ] || bad=1
  echo "$v $n rc=$r $(( $(date +%s) - s )) s, $(grep -a -c identical "$d/log") identical; $m"; [ "$want" = ok ] && grep -a -o "\[cols\] .*" "$d/log"; }
B="FBX=10 FBY=10"; I=$PWD/streams/inter; V=$PWD/tb/vectors; N="$B TS_FRAMES=0,1,2 TS_IVF=$I/inter_10bit.ivf"; F="+cs_ds=6 +cs_fs=6 +cs_k=128 +cs_kl=64"
one tall64    ok "+cs_ds=4 +cs_fs=4 +cs_k=64 +cs_kl=64" $B TS_FRAMES=0,1 TS_IVF=$I/mf_tall_8bit.ivf
one nat10     ok "$F" $N
one nat10slow ok "$F +cs_slow=3" $N
# tall128: two superblocks wide, its last band higher than a slot, so two slots each there: 4 slots, and 3 must stand still
one tall128   ok "+cs_ds=3 +cs_fs=4 +cs_k=128 +cs_kl=128" $B TS_FRAMES=0,1 TS_IVF=$I/mf_tall128_8bit.ivf
one tall128_three "STANDSTILL" "+cs_ds=3 +cs_fs=3 +cs_k=128 +cs_kl=128" $B TS_FRAMES=0,1 TS_IVF=$I/mf_tall128_8bit.ivf
one ibc128    ok "+cs_slow=1" $B TS_IVF=$V/ibc_b128.ivf
one ibc64     ok "+cs_slow=1" $B TS_IVF=$V/ibc_b64.ivf
one marker_early     "MARKER EARLY"      "$F +cs_slow=3 +cs_fault=1" $N
one one_slot_before  "OVERWRITE BEFORE"  "$F +cs_slow=3 +cs_fault=2" $N
one one_slot_behind  "OVERWRITE BEHIND"  "$F +cs_slow=3 +cs_fault=3" $N
one early_take       "OVERWRITE BEFORE"  "$F +cs_slow=3 +cs_fault=4" $N
one too_few          "STANDSTILL"        "+cs_ds=6 +cs_fs=2 +cs_k=128 +cs_kl=128" $B TS_FRAMES=0 TS_IVF=$I/inter_10bit.ivf
# the last band 19 lines higher than a slot and super-resolution by two (tools/gen_y4m_scene.py, aomenc): two slots a superblock there. 10 slots are
# the paper's bound; the edge in this model is 8 (four superblocks: carry, strip of two, luma ahead of chroma), so 7 must stand still
R="FBX=11 FBY=9 TS_IVF=$V/sr2048x240_b128_10bit.ivf"
one sr128     ok "" $R
one sr128slow ok "+cs_slow=2 +cs_seed=3" $R
one sr128_ten ok "+cs_fs=10" $R TS_FRAMES=0
one sr128_eight ok "+cs_fs=8" $R TS_FRAMES=0
one sr128_seven      "STANDSTILL"        "+cs_fs=7" $R TS_FRAMES=0
echo "COL_SHADOW_DONE rc=$bad"; exit $bad
