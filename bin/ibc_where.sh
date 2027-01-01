#!/usr/bin/env bash
# ibc_where.sh <output dir> [case ...]: where a block copy finds its source (rtl/ibc_here.sv, the wait in rtl/recon_top.sv, K60-266 step E, docs/column-chain.md
# section 11): wide desktop frames (tb/vectors/ibcw_*: 1900 x 436, drawn from this repository's text) with strips of 512, 256 and 128 and with a slow
# write channel; every planted fault is stopped. Through ramq (sim, width 1, 4 GB). When: after a change of either file, of pic_flush or of the holds in dec_top.
cd "$(dirname "$0")/.." || exit 1; source env.sh >/dev/null 2>&1; out=${1:?output dir}; mkdir -p "$out"; out=$(realpath "$out"); shift; only=" $* "; bad=0
G="HW8=2 RCH2=1 PK10=1 ITX_LANES=2 ITX_UNROLL=1 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 SB128=1 TE=2 NBQ=4 REF_RING=8 TS_POOL=10 FBX=11 FBY=9"
one() { n=$1; want=$2; shift 2; [ "$only" = "  " ] || [[ "$only" == *" $n "* ]] || return; d=$out/$n; mkdir -p "$d"; rm -f "$d/log"; s=$(date +%s); b=$(echo "$*" | grep -o "FL_STRIP=[0-9]*\|REG_COPIES=1\|SB_HOLD=12" | tr -dc '0-9\n' | tr '\n' '_')
  env $G TS_TEST_DIR="$d" TS_BUILD_TAG=ibc_where_$b "$@" timeout 7200 python tb/runner.py dec_host test_dec_host_inter > "$d/log" 2>&1 < /dev/null; r=$?
  m=$(grep -a -o "\(pic_slots\|pic_ring\|pic_flush\|dec_top\|recon_top\|ref_cache[a-z_]*\): .*\|AssertionError: .*" "$d/log" | head -1 | cut -c1-200); v=FAIL
  # with the slow channel the copies must wait for their source: more clocks than the one that every request to DRAM takes
  w=$(grep -a -o "\[ibc\] .*" "$d/log" | sed -n 's/.* chip, \([0-9]*\) DRAM, \([0-9]*\) both.*in DRAM yet \([0-9]*\).*/\3 \1 \2/p' | awk '{n += $1 - $2 - $3} END {print n + 0}')
  [[ "$want" = ok && "$*" == *TS_AXI_HOLD* && $w -lt 1000 ]] && { m="copies waited $w clocks for DRAM only"; r=1; }
  # the worst places must occur: a source in the oldest superblock the store has, and one in the superblock before it, in every frame
  [ "$n" = s512 ] && [ "$(grep -a -c "strips from the oldest superblock in the store [1-9][0-9]*, from DRAM though one older [1-9]" "$d/log")" -lt 3 ] && { m="no source at the store's very end"; r=1; }
  if [ "$want" = ok ]; then [ $r = 0 ] && v=PASS; else [ $r != 0 ] && [[ "$m" =~ $want ]] && v=PASS; fi; [ $v = PASS ] || bad=1
  echo "$v $n rc=$r $(( $(date +%s) - s )) s, $(grep -a -c identical "$d/log") identical; waited $w; $m"; [ "$want" = ok ] && grep -a -o "\[ibcwait\] .*\|\[nofb0\] frame.*\|\[ibc\] .*" "$d/log" | cut -c1-420; }
V=$PWD/tb/vectors; ALL="TS_IVF=$V/ibcw_b128_10bit.ivf,$V/ibcw_b64_10bit.ivf,$V/ibcw_b128_8bit.ivf"; SLOW="TS_AXI_HOLD=m_rf_axi_:w=0.5/${IBC_SLOW:-300}"
one s512      ok $ALL
one s512_cp   ok $ALL REG_COPIES=1 TPE=2                 # with the chip's copies of the headers' registers (BUG-108)
# the slow cases take half an hour a frame, so they do not run all three
one s512_slow ok TS_IVF=$V/ibcw_b128_10bit.ivf,$V/ibcw_b128_8bit.ivf $SLOW
one hold12    ok TS_IVF=$V/ibcw_b128_10bit.ivf,$V/ibcw_b64_10bit.ivf $SLOW SB_HOLD=12                   # the fewest superblocks allowed: no standstill
one s256      ok $ALL FL_STRIP=256
one s128      ok TS_IVF=$V/ibcw_b64_10bit.ivf FL_STRIP=128 $SLOW
one no_columns   "samples differ" TS_IVF=$V/ibcw_b128_10bit.ivf FL_STRIP=128 $SLOW TS_PLUSARGS=+ib_fault=1   # the wait looks at the row alone
one carry_lost   "samples differ" TS_IVF=$V/ibcw_b128_10bit.ivf FL_STRIP=128 $SLOW TS_PLUSARGS=+ib_fault=2   # the samples a strip leaves to the next counted as there
one columns_kept "samples differ" TS_IVF=$V/ibcw_b128_10bit.ivf FL_STRIP=128 $SLOW TS_PLUSARGS=+ib_fault=3   # the columns of a finished row counted for the next
one one_deeper   "from the row store" TS_IVF=$V/ibcw_b128_10bit.ivf TS_PLUSARGS=+sh_fault=4                  # the row store taken for one superblock deeper
[ $bad = 0 ] && echo "OK: {ibc_where: all}"; exit $bad
