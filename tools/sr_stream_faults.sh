#!/usr/bin/env bash
# sr_stream_faults.sh [outdir]: what rtl/sr_stream.sv must stop by itself (K60-311): a line whose tag changes from column to column, and a word of its memories
# that is used though it was written in the clock of its read. One mistake a copy; the unit bench must end with the check's own message, and pass without one.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); o=${1:-$root/build/sr_stream_faults}; src=$root/rtl/sr_stream.sv; rm -rf "$o"; mkdir -p "$o"; o=$(cd "$o" && pwd); cd "$root"; seen=0; bad=0
f() {  # name, sed script, message; the bench's own settings behind them
  local n=$1 s=$2 m=$3; shift 3; sed "$s" "$src" > "$o/$n.sv"
  [ -z "$s" ] || [ "$(diff "$src" "$o/$n.sv" | grep -c '^>')" = 1 ] || { echo "sr_stream_faults.sh: $n does not change one line of $src"; bad=1; return; }
  env "$@" SR_NL=2 SR_BANDS=${SR_BANDS:-60} SR_GEOM=40 TS_NETLIST=sr_stream=$o/$n.sv TS_BUILD_TAG=srf$n python tb/runner.py sr_stream > "$o/$n.log" 2>&1; local rc=$?
  if [ -z "$m" ]; then [ $rc = 0 ] || { echo "sr_stream_faults.sh: fails without a fault, see $o/$n.log"; bad=1; }
  elif [ $rc != 0 ] && grep -q "$m" "$o/$n.log"; then seen=$((seen + 1)); echo "$n: $(grep -ohm 1 "sr_stream: .*" "$o/$n.log" | cut -c1-140)"
  else echo "sr_stream_faults.sh: '$n' was not stopped by its check (rc $rc), see $o/$n.log"; bad=1; fi
}
f none   "" "" A=1
f tagcol "" "has the tag .* in the first" SR_BAD_TAG=1                                                         # the sender gives one line of a later column another tag
f tagwr  "s/assign tg_we = a_step \&\& (a_col == '0);/assign tg_we = a_step;/" "the tag of line .* is read and written in one clock" A=1     # every column writes the tags, as until K60-311
f early  "s/P_WAIT: if ((a_col > w_hi)/P_WAIT: if ((a_col >= w_hi)/" "is used from a word that was written while it was read" A=1         # a column is read while it arrives
[ $bad = 0 ] && echo "OK: {'faults_seen': $seen}"; exit $bad
