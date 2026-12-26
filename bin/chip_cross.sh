#!/usr/bin/env bash
# chip_cross.sh <decoder run> <cut directory> [<clk to q: ns | shape:ns per mm>]
# Slack of every signal between the units of the cut (tools/chip_cut_wires.py --pins wrote <cut directory>/pins.tsv), by
# OpenSTA on the run's repaired netlist without wires: <cut directory>/cross.tsv. The memories are timed by their shape
# (default shape:0.30, synth/chip/sram_lib.py). Reads the run, writes only into <cut directory>. Through ramq.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
run=$(cd "$1" && pwd); cut=$(cd "$2" && pwd); model=${3:-shape:0.30}
top=${CR_TOP:-$(awk 'NR == 1 { for (i = 1; i < NF; i++) if ($i == "top") print $(i + 1) }' "$run/config.txt")}
nl=netlist_rd.v; [ -f "$run/netlist_rt.v" ] && nl=netlist_rt.v
cells=$(ls "$run"/lib/*.lib | head -1); clibs=; for f in "$run"/lib/*.lib; do clibs="$clibs /r/lib/$(basename "$f")"; done
SRAM_LIKE=$cells python3 "$root/synth/chip/sram_lib.py" "$run/mems.tsv" "$cut/macros.lib" "$model" 0.05
docker run --rm --user "$(id -u):$(id -g)" -v "$run:/r:ro" -v "$cut:/w" -v "$root/synth/chip/floor:/s:ro" -e STA_LIBS="$clibs /w/macros.lib" \
  -e STA_NETLIST=/r/$nl -e STA_TOP="$top" -e STA_PERIOD=1.0 -e STA_EDGE_FLOPS=/r/clk2x_edge_flops.txt -e CR_PINS=/w/pins.tsv -e CR_OUT=/w/cross.tsv \
  ghcr.io/librelane/librelane:3.0.14 sta -no_init -exit /s/cross.tcl > "$cut/cross.log" 2>&1 || { tail -5 "$cut/cross.log" >&2; exit 1; }
tail -1 "$cut/cross.log"
