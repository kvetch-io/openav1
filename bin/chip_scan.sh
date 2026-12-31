#!/bin/bash
# a block's netlist with scan chains ordered by place, ready to be laid out (docs/chip-test.md, "What the layouts need")
#   bin/chip_scan.sh <block> <synthesis dir> <work dir> <chains> [--threads 8] [--gb 16] [--set '...']      the options go to bin/chip_lay.sh, which places the block once
# reads <synthesis dir>/netlist_rt.v, leaves <synthesis dir>/netlist_scan.v; ends with an error unless that one is proven to do the same with scan_en low.
# Then: bin/chip_lay.sh <block> <synthesis dir> <out dir> --netlist netlist_scan.v
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); block=$1; syn=$(realpath "$2"); mkdir -p "$3"; w=$(realpath "$3"); n=$4; shift 4; . "$root/bin/dock.sh"
s="$root/tools/chip_scan.py"; trap 'rm -f "$syn/netlist_scan0.v"' EXIT; rm -f "$syn/netlist_scan.v"
python3 "$s" insert "$syn/netlist_rt.v" "$syn/netlist_scan0.v" "$block" --chains "$n"
"$root/bin/chip_lay.sh" "$block" "$syn" "$w" --netlist netlist_scan0.v --stages plan,place "$@"
dock --memory 8g -v "$w:/w" -v "$root/synth/chip/lay:/s:ro" -- openroad -no_init -no_splash -exit /s/places.tcl > "$w/places.log" 2>&1 || { tail -5 "$w/places.log" >&2; exit 1; }
python3 "$s" order "$w/places.txt" "$w/order.txt" --chains "$n"
python3 "$s" insert "$syn/netlist_rt.v" "$w/netlist_scan.v" "$block" --order "$w/order.txt"
python3 "$root/tools/chip_scan_same.py" "$syn/netlist_rt.v" "$w/netlist_scan.v" "$block" "$w/cells.lib" "$w/same"
mv "$w/netlist_scan.v" "$syn/netlist_scan.v"; echo "chip_scan: $syn/netlist_scan.v"
