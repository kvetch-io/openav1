#!/usr/bin/env bash
# chip_wire_trial.sh <dir> [<threads>]: the wires that tools/chip_wire_trial.py plan put into <dir>, routed, extracted and timed in Nangate45
# (synth/chip/floor/wire.tcl, K60-297). Then: tools/chip_wire_trial.py report. Through ramq.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); d=$(cd "$1" && pwd); threads=${2:-8}; gb=${WT_GB:-24}
P=$HOME/chiplib/orfs/flow/platforms/nangate45; Q=$HOME/chiplib/nangate45-lay
python3 "$root/tools/chip_lay_antenna.py" "$P/lef/NangateOpenCellLibrary".{tech,macro.mod,macro}.lef "$d/tech.lef" "$d/cells.lef"
cp "$root/synth/chip/floor/wire.tcl" "$d/wire-run.tcl"
source "$root/bin/dock.sh"
dock --memory "${gb}g" --memory-swap "${gb}g" -v "$d:/w" -v "$root/synth/chip:/d:ro" -v "$P:/n:ro" -v "$Q:/p:ro" -e WT_THREADS="$threads" -- openroad -no_init -no_splash -exit /w/wire-run.tcl > "$d/wire.log" 2>&1 || { tail -8 "$d/wire.log" >&2; exit 1; }
grep "^WIRE" "$d/wire.log"
{ grep -E "WARNING|ERROR" "$d/wire.log" || true; } | sed -E 's/[0-9]+(\.[0-9]+)?/N/2g' | cut -c1-110 | sort | uniq -c | sort -rn | head -12
