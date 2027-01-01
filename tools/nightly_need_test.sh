#!/usr/bin/env bash
# tools/nightly_need_test.sh: does a suite of tools/nightly.sh fail when what it asks for did not happen? No simulator: nightly.sh's own head and tail around
# suites made up here, on a bench that prints counters. Each form of a minimum (OK_NEED, TS_NEED, GATE_NEED; run and runsh; one process at a time and several)
# once met and once not, and the words that words_ok refuses. 20 s.
set -u; root=$(cd "$(dirname "$0")/.." && pwd); unset NIGHTLY_ONLY NIGHTLY_TIMES
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; mkdir "$d/tools" "$d/logs"
for x in "$root"/* ; do case ${x##*/} in tools|logs|build) ;; *) ln -s "$x" "$d/";; esac; done
for x in "$root"/tools/*; do [ "${x##*/}" = nightly.sh ] || ln -s "$x" "$d/tools/"; done
cat > "$d/fake.py" <<'P'
import json, os, sys
sys.path.insert(0, "tb")
import features
if os.environ.get("TS_BUILD_ONLY"):
    sys.exit(0)
n = features.Need()
n.note("s", "late", 5)
if os.environ.get("TS_NEED") and not os.environ.get("TS_NEED_SUM"):
    n.close(print)
else:
    print("[features] " + json.dumps({"s": {"late": 5}}))
print("[idle_gate] x: shut in 9 of 90 clocks, 3 times; rest")
print("OK: {'frames': 1, 'hits': 5, 'never': 0}")
P
B="python $d/fake.py"
cat > "$d/suites" <<S
run g_ok        OK_NEED=hits:5 $B
run b_ok        OK_NEED=hits:6 $B
run b_zero      OK_NEED=hits:5,never:1 $B
run b_absent    OK_NEED=nobody:1 $B
run g_ts        TS_NEED=late:5 $B
run b_ts        TS_NEED=late:6 $B
run g_gate      GATE_NEED=3 $B
run b_gate      GATE_NEED=4 $B
runsh g_shok    SPLIT=TS_IVF TS_NEED=late:10 OK_NEED=hits:10 SHARDS=2 TS_IVF=a,b $B
runsh b_shok    OK_NEED=hits:11 SHARDS=2 TS_IVF=a,b $B
runsh b_shts    TS_NEED=late:11 SHARDS=2 TS_IVF=a,b $B
run w_second    TE=2 OK_NEED=hits:5 $B
run w_unknown   TS_NEEED=late:5 $B
run w_shards    SHARDS=2 $B
run w_empty     OK_NEED= $B
runsh w_shgate  GATE_NEED=3 SHARDS=2 TS_IVF=a,b $B
S
# a stream of these suites is no file
{ sed '/^ARGON=/,$d' "$root/tools/nightly.sh"; echo 'inputs_ok() { return 0; }'; cat "$d/suites"; sed -n '/&& pool_open$/,$p' "$root/tools/nightly.sh"; } > "$d/tools/nightly.sh"
chmod +x "$d/tools/nightly.sh"; bad=0; seen=0
for par in 1 3; do
  NIGHTLY_PAR=$par "$d/tools/nightly.sh" "p$par" > "$d/log" 2>&1; rc=$?; r=$d/logs/nightly-p$par.txt
  [ $rc != 0 ] && grep -q "^DONE rc=1" "$r" || { echo "WRONG $par at a time: rc=$rc"; bad=1; }
  for s in $(awk '{print $2}' "$d/suites"); do
    want=FAIL; [[ $s == g_* ]] && want=PASS
    l=$(grep -E "^(PASS|FAIL) $s " "$r"); ok=1
    [[ "$l" == "$want "* && $(wc -l <<< "$l") = 1 ]] || ok=0
    [[ $s != w_* || "$l" =~ (asked only as the first|nothing reads|does not read|asks for nothing) ]] || ok=0        # by the rule made for it, before it runs
    [[ $s != b_* || "$l" =~ (only:|GATE_NEED=4|late) ]] || ok=0
    if [ $ok = 1 ]; then seen=$((seen + 1)); else echo "WRONG $par at a time, want $want: ${l:-no line for $s}"; bad=1; fi
  done
done
[ $bad = 0 ] && echo "OK: {'nightly_need': $seen}" || { tail -20 "$d/log"; exit 1; }
