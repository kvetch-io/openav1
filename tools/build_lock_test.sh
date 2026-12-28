#!/usr/bin/env bash
# tools/build_lock_test.sh: the lock on a build folder (tb/build_lock.py, WF-109), on the smallest block (pal_ctx), in a build directory of its own.
# About 15 s.
set -u; cd "$(dirname "$0")/.."; source env.sh; unset NIGHTLY_ONLY TS_TEST_DIR TS_BUILD_ONLY TS_RUN_ONLY
d=$(mktemp -d); T=lock_test_$$; export PYTHONPATH="$d${PYTHONPATH:+:$PYTHONPATH}" TS_BUILD_TAG=$T bad=0 n=0
B=$PWD/build/pal_ctx_$T
trap 'touch "$d/go"; wait; rm -rf "$d" "$B" "build/.locks/pal_ctx_$T" "build/.locks/pal_ctx_$T.build"' EXIT
cat > "$d/lk_wait.py" <<'P'
import cocotb, os, time
from cocotb.triggers import Timer
@cocotb.test()
async def a(dut):
    await Timer(1, "ns")
    d = os.path.dirname(__file__)
    open(f"{d}/up.{os.environ['WHO']}", "w").write(str(os.getpid()))
    while not os.path.exists(f"{d}/go"):
        time.sleep(0.1)
P
R() { WHO=$1 python tb/runner.py pal_ctx lk_wait > "$d/$1.log" 2>&1; }                   # the simulation ends when $d/go is there
up() { for ((i = 0; i < 600; i++)); do [[ -e "$d/up.$1" ]] && return; sleep 0.1; done; echo "WRONG $1 never ran"; tail -5 "$d/$1.log"; bad=1; }
is() { n=$((n + 1)); if [[ "$2" == "$3" ]]; then echo "ok    $1"; else echo "WRONG $1: $2, not $3"; bad=1; fi; }
refused() {  # <who> <what> <a pid that must be named>: R's log says so, within seconds
  local t0=$SECONDS; timeout 60 bash -c 'WHO=$0 exec python tb/runner.py pal_ctx lk_wait' "$1" > "$d/$1.log" 2>&1; local rc=$?
  is "$2: stops" "$rc $((SECONDS - t0 < 20)) $(grep -c "build folder $B .*pid $3 " "$d/$1.log") $([[ -e "$d/up.$1" ]] && echo ran)" "1 1 1 "
}
R one & one=$!; up one; pid=$(pgrep -P $one | head -1)
refused two "a second run in the folder of a running one" "$pid"
TS_BUILD_ONLY=1 refused three "a build in it" "$pid"
TS_TEST_DIR=$d/s0 refused four "a shard in it" "$pid"
TS_BUILD_TAG=${T}_b TS_BUILD_ONLY=1 R other; is "another folder" $? 0; rm -rf "${B}_b" build/.locks/pal_ctx_${T}_b*
kill -KILL "$pid"; wait $one 2> /dev/null
sim=$(cat "$d/up.one"); is "the runner is dead, its simulation is not" "$(kill -0 "$sim" 2>&1 && echo alive)" alive
refused five "a run while an orphan has the folder" "$sim"
kill -KILL "$sim"; sleep 0.5
TS_BUILD_ONLY=1 R six; is "after everything was killed the lock is free" $? 0
for s in 1 2 3; do TS_TEST_DIR=$d/s$s R s$s & done; up s1; up s2; up s3
is "three shards run beside each other" "$(kill -0 $(cat "$d/up.s1") $(cat "$d/up.s2") $(cat "$d/up.s3") && echo yes)" yes
refused seven "a run beside shards" "$(cat "$d/up.s1")"
cp -p "$B/pal_ctx" "$d/exe"; touch -d "2000-01-01" "$B/pal_ctx"               # as if a source were newer
TS_TEST_DIR=$d/s4 refused eight "a shard that would build under running ones" "$(cat "$d/up.s1")"
cp -p "$d/exe" "$B/pal_ctx" 2> /dev/null || touch -r "$d/exe" "$B/pal_ctx"
touch "$d/go"; wait; is "the shards passed" "$(grep -c 'PASS=1 FAIL=0' "$d"/s1.log "$d"/s2.log "$d"/s3.log | cut -d: -f2 | tr -d '\n')" 111
[[ $bad -eq 0 ]] && echo "OK: {'build_lock': $n}" || exit 1
