#!/usr/bin/env bash
# check_faults.sh <part> <output dir> [name ...]: does a check of the RTL stop the run when what it watches for happens? One planted fault a run, and the run must
# end with that check's own words; another message, or a pass, is a failure. Each build runs once without a fault first, and must pass.
#   host      the whole decoder: a read beat with the clock stopped, the copies of the frame registers, a host that writes the lanes in mid-row or does not
#             wait for the frame state, and reconstruction's order of residuals and edges
#   rcache    the reference cache that forgets nothing at a frame start (tools/ref_cache_faults.sh noclear), in the decoder
#   tile      the parser's end of a tile
#   cache     the cache alone: a frame start with reads on their way
# The pic_slots check has its fault in bin/slot_ring.sh (slot_taken). When: nightly (check_faults_<part>); after a change of a check or of what it watches.
set -u
part=${1:?part}; out=${2:?output dir}; shift 2; only=" $* "; cd "$(dirname "$0")/.." || exit 1; mkdir -p "$out"; out=$(cd "$out" && pwd); bad=0; n=0
export TS_BUILD_TAG=check_faults_$part
one() {  # name, the check's words ("ok": must pass), top, bench, VAR=value ...
  [ "$only" = "  " ] || [ "$1" = plain ] || [[ "$only" == *" $1 "* ]] || return 0
  local k=$1 want=$2 top=$3 bench=$4 l=$out/$1.txt r w; shift 4
  env TS_TEST_DIR="$out/run_$k" "$@" timeout 5400 python tb/runner.py "$top" $bench > "$l" 2>&1 < /dev/null; r=$?
  if [ "$want" = ok ]; then
    [ $r = 0 ] && grep -a -q "OK: {" "$l" && { echo "PASS $k: no fault, passes"; return; }
    echo "FAIL $k: no fault, rc=$r"; tail -20 "$l"; echo "%Error: $k fails without a fault"; exit 1
  fi
  w=$(grep -a -m1 "%Fatal" "$l" | sed 's/.*%Fatal: //; s/Assertion failed in [^:]*: //' | cut -c1-230)
  [ -n "$w" ] || w=$(grep -a -o "AssertionError: .*" "$l" | head -1 | cut -c1-230)
  if [ $r != 0 ] && [[ "$w" == *"$want"* ]]; then n=$((n + 1)); echo "PASS $k: $w"; else bad=1; echo "FAIL $k: rc=$r, wanted '$want', its stop was: $w"; fi
}
H="REG_COPIES=1 TE=2 TPE=2 SB128=1 HW8=2 RCH2=1 REF_RING=8 PK10=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3"
I="$H TS_POOL=10 TS_IVF=$PWD/streams/inter/inter_obmc_8bit.ivf TS_FRAMES=0,1"
B="$H BAD_SEEDS=6 BAD_W=128 BAD_H=64"
case $part in
  host)
    one plain         ok dec_host test_dec_host_inter $I
    R="TS_RUN_ONLY=1"
    one read_shut     "a read beat for the decoder while its clock stands still" dec_host test_dec_host_inter $I $R TS_AXI_LAT=400 TS_PLUSARGS="+gate_drop=6 +gate_hold=2"
    one copy_rec      "reconstruction's copy is not"      dec_host test_dec_host_inter $I $R TS_PLUSARGS=+tap_fault=1
    one copy_lanes    "the lanes' copy is not"            dec_host test_dec_host_inter $I $R TS_PLUSARGS=+tap_fault=2
    one copy_chain    "the copy of filter chain 1 is not" dec_host test_dec_host_inter $I $R TS_PLUSARGS=+tap_fault=3
    one copy_luma     "luma's copy of the header is not"  dec_host test_dec_host_inter $I $R TS_PLUSARGS=+tap_fault=4
    one state_owed    "rows of the finished frame not written yet" dec_host test_dec_host_bad $B $R BAD_CASES=random:1 TS_AXI_HOLD=m_axi_:w=1/2000 BAD_FS_BLIND=1
    one edge_row      "overwritten or not yet written"    dec_host test_dec_host_inter $I $R TS_PLUSARGS=+rc_fault=1
    one edge_early    "was read before it was written"    dec_host test_dec_host_inter $I $R TS_PLUSARGS="+rc_fault=1 +sh_nofatal"
    one residual_lost "a transform writes the residual"   dec_host test_dec_host_inter $I $R TS_PLUSARGS=+rc_fault=2
    one residual_of   "the add starts on another block's residual"          dec_host test_dec_host_inter $I $R TS_PLUSARGS=+rc_fault=3
    one lanes_midrow  "while a tile row runs"             dec_host test_dec_host_bad   $B $R BAD_CASES=lanewrite ;;
  rcache)
    C="TS_NO_RST=1 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 TS_AXI_STALL=0 TS_AXI_LAT=32 TS_AXI_OUT=32 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF=${ARGON:?}/test5439.obu"
    bash tools/ref_cache_faults.sh "$out/copies" > /dev/null || exit 1
    one noclear "ref_cache: stale line at" dec_host test_dec_host_inter $C TS_NETLIST="ref_cache=$out/copies/noclear.sv" ;;      # without a fault: the suite dec_host_rcache
  tile)
    T="MVW=1 TS_FAST_START=1 TS_IVF=$PWD/streams/inter/te4_tall_8bit.ivf"
    one plain      ok tile_syntax "" $T
    one tile_end   "a tile starts with the contexts of the one before still being written" tile_syntax "" $T TS_RUN_ONLY=1 TS_PLUSARGS=+ts_fault=1
    one tile_clear "an above context written or read by the tile before" tile_syntax "" $T TS_RUN_ONLY=1 TS_PLUSARGS=+ts_fault=2 ;;
  cache)
    one plain     ok ref_cache test_ref_cache
    one reads_out "a frame starts with reads on their way" ref_cache test_ref_cache TS_RUN_ONLY=1 RC_EARLY=1 ;;
  *) echo "%Error: no part $part"; exit 1 ;;
esac
[ $bad = 0 ] && echo "OK: {'check_faults': $n}"; exit $bad
