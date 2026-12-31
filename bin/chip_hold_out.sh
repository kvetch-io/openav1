#!/usr/bin/env bash
# bin/chip_hold_out.sh <decoder run> <out directory> [macros.lib]: which outputs of the laid-out blocks end where hold is short (tools/chip_hold_out.py). One core, 8 GB, for the whole decoder.
set -euo pipefail
cd "$(dirname "$0")/.."; root=$PWD
run=$(cd "$1" && pwd); mkdir -p "$2"; out=$(cd "$2" && pwd); mlib=${3:-}
python3 tools/chip_hold_out.py units "$run" "$out/blocks.tsv"
python3 tools/chip_cut_wires.py "$run" "$out/blocks.tsv" "$out" --pins > "$out/cut.log" 2>&1 || { tail -3 "$out/cut.log" >&2; exit 1; }
awk -F'\t' '$1 != "rest" && $1 != "die" && $2 != "die"' "$out/pins.tsv" > "$out/out-pins.tsv"; [ -s "$out/out-pins.tsv" ] || { echo "chip_hold_out.sh: no outputs found" >&2; exit 1; }
[ -n "$mlib" ] || mlib=$out/macros.lib
python3 tools/chip_hold_out.py lib "$mlib" "$out/macros-hold.lib"
source bin/dock.sh
libs=; for f in "$run"/lib/*.lib; do libs="$libs /r/lib/$(basename "$f")"; done
nl=netlist_rd.v; [ -f "$run/$nl" ] || nl=netlist_rt.v
dock -v "$run:/r:ro" -v "$out:/w" -v "$root/synth/chip/floor:/s:ro" -e STA_LIBS="$libs /w/macros-hold.lib" -e STA_NETLIST=/r/$nl -e HO_PINS=/w/out-pins.tsv -- sta -no_init -exit /s/hold_out.tcl > "$out/hold.rpt" 2>&1 || { tail -3 "$out/hold.rpt" >&2; exit 1; }
python3 tools/chip_hold_out.py table "$out/hold.rpt" "$out/hold.tsv" | tee "$out/hold.txt"
