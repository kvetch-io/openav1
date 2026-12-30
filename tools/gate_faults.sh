#!/usr/bin/env bash
# gate_faults.sh "<name> <plusargs>" ...   (K60-289, docs/chip-idle.md): does the gate's bench notice a wrong gate? The bench once as it is, then once
# for every fault (rtl/idle_gate.sv lists the plusargs), which must stop it with a word of the twin's or of dec_host's own checks. The environment is that of
# tb/runner.py and BENCH the test module; one build. (The fault comes first: of two +gate_hold the simulator takes the first)
set -u
B=${BENCH:-test_dec_host_gate}; L=logs/gate-faults-$B; mkdir -p logs; n=0
GATE_TWIN=1 python tb/runner.py dec_host "$B" > "$L.txt" 2>&1 || { tail -30 "$L.txt"; echo "%Error: the bench fails without a fault"; exit 1; }
grep -E "^ *[0-9.]+ns.*OK: |^\[idle_gate\]|^\[gate_twin\]" "$L.txt"
for f in "$@"; do
  k=${f%% *}; args=${f#* }
  if TS_RUN_ONLY=1 GATE_TWIN=1 TS_PLUSARGS="$args ${TS_PLUSARGS:-}" python tb/runner.py dec_host "$B" > "$L-$k.txt" 2>&1; then echo "%Error: fault $k ($args) was not caught"; exit 1; fi
  w=$(grep -m1 -oE "gate_twin: t=.*|dec_host: .*(stands still|not what dec_host has|dec_top's resets are).*" "$L-$k.txt") || { tail -20 "$L-$k.txt"; echo "%Error: fault $k ($args) ended the run, but not by the twin or a check"; exit 1; }
  echo "$k: ${w:0:200}"; n=$((n + 1))
done
echo "OK: {'gate_faults': $n}"
