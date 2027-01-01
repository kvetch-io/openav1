#!/usr/bin/env bash
# bin/chip_skew.sh <decoder run> <top directory> <out directory> [<factor> [<factors of parts>]]: what arrival difference of the clock the crossings between the parts of a plan bear, setup and hold, with derates
# (synth/chip/floor/skew.tcl). <top directory>: a run of bin/chip_top.sh with its groups. <factor>: late cells by that much slower for the wires inside the parts (1.32, docs/chip-layout-itx.md);
# <factors of parts>: synth/chip/floor/inside.tsv, the finished blocks each with its own.
# One core, 24 GB. Through ramq.
set -euo pipefail
cd "$(dirname "$0")/.."; root=$PWD
run=$(cd "$1" && pwd); top=$(cd "$2" && pwd); mkdir -p "$3"; out=$(cd "$3" && pwd); k=${4:-1.32}; of=${5:-}
state=$(basename "$(ls "$top"/floor/tree-*.txt | head -1)" .txt); state=${state#tree-}
python3 tools/chip_skew.py units "$top/floor" "$state" "$out/units.tsv"; python3 tools/chip_skew.py pins "$top/floor" "$state" "$top/cut" "$top/groups" "$out/pins.tsv"
python3 tools/chip_hold_out.py lib "$top/cut/macros.lib" "$out/macros-hold.lib"
source bin/dock.sh
libs=; for f in "$run"/lib/*.lib; do libs="$libs /r/lib/$(basename "$f")"; done
nl=netlist_rd.v; [ -f "$run/$nl" ] || nl=netlist_rt.v
dock --memory 30g --memory-swap 30g -v "$run:/r:ro" -v "$out:/w" -v "$root/synth/chip/floor:/s:ro" -v "$root/synth/chip:/d:ro" -e STA_LIBS="$libs /w/macros-hold.lib" -e STA_NETLIST=/r/$nl -e STA_PERIOD=3.03 \
  -e SK_UNITS=/w/units.tsv -e SK_PINS=/w/pins.tsv -e SK_INSIDE="$k" -e SK_INSIDE_OF="${of:+/d/floor/$(basename "$of")}" -e SK_OUT=/w/ends -- sta -no_init -exit /s/skew.tcl > "$out/skew.log" 2>&1 || { tail -5 "$out/skew.log" >&2; exit 1; }
grep "^SKEW" "$out/skew.log"; { grep -i "warning\|error" "$out/skew.log" || true; } | cut -c1-70 | sort | uniq -c | head -8
python3 tools/chip_skew.py table "$out/ends" > "$out/skew.tsv"; echo "$out/skew.tsv"
