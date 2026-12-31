#!/usr/bin/env bash
# size_faults.sh <output dir>: every condition dec_host puts on the picture's size (size_bad, K60-266, docs/picture-flush.md) is watched by a case of its own:
# with it left out (+size_fault=1..6) that frame is not refused and the bench stops there; without a fault all six are refused. The nightly runs it (dec_host_size_faults).
cd "$(dirname "$0")/.." || exit 1; source env.sh >/dev/null 2>&1; out=${1:?output dir}; mkdir -p "$out"; bad=0
export FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_SEEDS=6 BAD_W=128 BAD_H=64 TS_BUILD_TAG=size_faults
case_of=("" hdr:frame_height=72 hdr:upscaled_width=136 hdr:upscaled_width=0/mi_cols=0 hdr:frame_height=0/mi_rows=0 hdr:upscaled_width=520/mi_cols=130 hdr:frame_height=520/mi_rows=130)
TS_BUILD_ONLY=1 python tb/runner.py dec_host test_dec_host_bad > "$out/build.txt" 2>&1 || { tail -30 "$out/build.txt"; echo "%Error: the build fails"; exit 1; }
one() { l=$out/$1.txt; TS_RUN_ONLY=1 TS_TEST_DIR=$out/run_$1 TS_PLUSARGS="+size_fault=$1 ${TS_PLUSARGS:-}" BAD_CASES=$2 timeout 3000 python tb/runner.py dec_host test_dec_host_bad > "$l" 2>&1; r=$?; }
one 0 "$(IFS=,; echo "${case_of[*]:1}")"
if [ $r = 0 ] && grep -a -q "'bad_headers': 6" "$l"; then echo "PASS no fault: six refused"; else echo "FAIL no fault: rc=$r"; tail -20 "$l"; bad=1; fi
for f in 1 2 3 4 5 6; do one $f "${case_of[$f]}"
  if [ $r != 0 ] && grep -a -q "AssertionError: not refused at the start: .*${case_of[$f]} " "$l"; then echo "PASS +size_fault=$f, ${case_of[$f]}: found"; else echo "FAIL +size_fault=$f, ${case_of[$f]}: rc=$r"; tail -5 "$l"; bad=1; fi; done
[ $bad = 0 ] && echo "OK: {'size_faults': 6, 'refused': 6}"; exit $bad
