#!/usr/bin/env bash
# chip_cross.sh <decoder run> <cut directory> [<clk to q: ns | shape:ns per mm>] [<wires.tsv> <period ns> <skew ns> <name>]
# Slack of every signal between the units of the cut (tools/chip_cut_wires.py --pins wrote <cut directory>/pins.tsv), by
# OpenSTA on the run's repaired netlist without wires: <cut directory>/cross.tsv. The memories are timed by their shape
# (default shape:0.30, synth/chip/sram_lib.py). With <wires.tsv>, which tools/chip_floor.py plan wrote, every crossing has its wire of
# the floorplan: <cut directory>/<name>.tsv is the slack at <period>, <name>-paths.txt the worst paths. Reads the run, writes only into <cut directory>. Through ramq.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
run=$(cd "$1" && pwd); cut=$(cd "$2" && pwd); model=${3:-shape:0.30}
wires=${4:-} period=${5:-1.0} skew=${6:-0} name=${7:-cross}
[ -z "$wires" ] || cp "$wires" "$cut/$name-wires.tsv"
top=${CR_TOP:-$(awk 'NR == 1 { for (i = 1; i < NF; i++) if ($i == "top") print $(i + 1) }' "$run/config.txt")}
nl=netlist_rd.v; [ -f "$run/netlist_rt.v" ] && nl=netlist_rt.v
cells=("$run"/lib/*.lib); clibs=; for f in "$run"/lib/*.lib; do clibs="$clibs /r/lib/$(basename "$f")"; done
SRAM_LIKE=$cells python3 "$root/synth/chip/sram_lib.py" "$run/mems.tsv" "$cut/macros.lib" "$model" 0.05
source "$root/bin/dock.sh"
dock -v "$run:/r:ro" -v "$cut:/w" -v "$root/synth/chip/floor:/s:ro" -e STA_LIBS="$clibs /w/macros.lib" \
  -e STA_NETLIST=/r/$nl -e STA_TOP="$top" -e STA_PERIOD="$period" -e CR_PINS=/w/pins.tsv -e CR_OUT="/w/$name.tsv" \
  ${wires:+-e "CR_WIRES=/w/$name-wires.tsv" -e "CR_SKEW=$skew" -e "CR_PATHS=/w/$name-paths.txt"} \
  -- sta -no_init -exit /s/cross.tcl > "$cut/$name.log" 2>&1 || { tail -5 "$cut/$name.log" >&2; exit 1; }
grep "^cross.tcl" "$cut/$name.log"; grep -i "warning\|error" "$cut/$name.log" | sort | uniq -c | head -5 || true
