#!/usr/bin/env bash
# strip_faults.sh <output dir>: pic_flush's strips (K60-266, docs/column-chain.md section 10): every planted fault (+pf_fault=n, +cd_fault=n) is stopped by the
# unit bench, by the check made for it, and nothing else is. Through ramq (sim-small, width 1). When: after a change of pic_flush or its bench.
cd "$(dirname "$0")/.." || exit 1; source env.sh >/dev/null 2>&1; out=${1:?output dir}; mkdir -p "$out"; bad=0
A=+pf_fault
one() { f=$1; test=$2; want=$3; for st in 512 256; do l=$out/${A:1:2}$f-$test-$st.log
  PF_STRIP=$st PF_SB128=1 PF_N=40 TS_BUILD_TAG=sf$st TS_PLUSARGS="$A=$f" COCOTB_TEST_FILTER="$test" TS_TEST_DIR=$out/${A:1:2}$f-$test-$st timeout 1800 python tb/runner.py pic_flush test_pic_flush > "$l" 2>&1; r=$?
  m=$(grep -a -o "AssertionError: .*" "$l" | head -1 | cut -c1-150); v=FAIL
  if [ "$want" = ok ]; then [ $r = 0 ] && v=PASS; else [ $r != 0 ] && [[ "$m" == *$want* ]] && v=PASS; fi
  [ $v = PASS ] || bad=1; echo "$v $A=$f, $test, strips of $st: rc=$r $m"; done; }
one 0 strips ok
one 1 strips "was next"                   # the last beat left of an edge sent by both strips
one 2 strips "was next"                   # the beat across an edge goes with the left strip
PF_FLAT=1 one 3 pictures "rows end with the strips"   # a row counted with its first strip: block-copy pictures see it at the strip ...
PF_FLAT=0 one 3 pictures "rows done,"       # ... and the others by the count of rows
one 4 strips "bytes missing"              # a strip's first samples not dropped
one 5 pictures "said to be in DRAM"        # a strip called written when its last address is taken, not when its beats are answered
A=+cd_fault
one 4 pictures "are given back"            # the slot of the samples left for the next strip given back with this one
one 5 corners "was next"                   # the second slot of a high last band's units forgotten
[ $bad = 0 ] && echo "OK: {strip_faults: 8 of 8 found}"; exit $bad
