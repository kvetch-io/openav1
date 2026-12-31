#!/usr/bin/env bash
# test_slack_gate.sh [outdir]: fpga/u200/slack_gate.tcl in Vivado's own flow, on a stand-in of a few hundred cells (tb/slack_gate): a design that meets its clock must
# go through, a divider in the decoder's clock must stop after opt_design, one in another clock after place_design, and bin/image_line.sh must say so.
# By hand, after a change to the gate, the hooks in build.tcl or Vivado's version: about ten minutes, one core.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); out=${1:-$root/build/test_slack_gate}; rm -rf "$out"; mkdir -p "$out"; cd "$out"; out=$PWD
command -v vivado > /dev/null || { set +u; source /opt/Xilinx/2025.2.1/Vivado/settings64.sh > /dev/null; set -u; }
run() {      # <name> <DIV> <AUX> <what the line must say>
  mkdir -p "$1"; rc=0; (cd "$1"; vivado -mode batch -nojournal -log vivado.log -source "$root/tb/slack_gate/standin.tcl" -tclargs "$1" "$2" "$3" "$root") > "$1/out.txt" 2>&1 || rc=$?
  line=$("$root/bin/image_line.sh" "$out/$1" $rc); echo "$1: $line"; grep -h "^SLACK_GATE" "$1/proj/u200.runs/impl_1/runme.log" | sort -u | sed 's/^/    /' || true
  [[ "$line" =~ $4 ]] || { echo "%Error: $1: expected $4"; exit 1; }
}
run good 0 0 '^rc=0 '
[ "$(grep -h '^SLACK_GATE ok' good/proj/u200.runs/impl_1/runme.log | sort -u | wc -l)" = 2 ] || { echo "%Error: good: not both gates passed"; exit 1; }
run opt 1 0 '^rc=[1-9][0-9]* STOPPED after opt_design: WNS -.*, limit -3.0 NOT-MET$'
run place 0 1 '^rc=[1-9][0-9]* STOPPED after place_design: WNS -.*, limit -2.0 NOT-MET$'
echo "OK: {'passed': 1, 'stopped': 2}"
