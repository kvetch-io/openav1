#!/bin/bash
# a block's netlist with the self-test of its memories and with scan chains ordered by place, ready to be laid out (docs/chip-test.md, "What the layouts need")
#   bin/chip_scan.sh <block> <synthesis dir> <work dir> <chains> [--threads 8] [--gb 16] [--set '...']      the options go to bin/chip_lay.sh, which places the block once
# reads <synthesis dir>/netlist_rt.v and mems.tsv, leaves <synthesis dir>/netlist_scan.v; ends with an error unless that one is proven to do the same with the test pins low.
# MBIST_TABLE: another table of the memories (tools/chip_mbist.py) than the one made of mems.tsv. A block without memories gets the chains alone.
# Then: bin/chip_lay.sh <block> <synthesis dir> <out dir> --netlist netlist_scan.v
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); block=$1; syn=$(realpath "$2"); mkdir -p "$3"; w=$(realpath "$3"); n=$4; shift 4; . "$root/bin/dock.sh"
s="$root/tools/chip_scan.py"; in="$syn/netlist_rt.v"; trap 'rm -f "$syn/netlist_scan0.v"' EXIT; rm -f "$syn/netlist_scan.v"
lib=$(sed -nE 's/^liberty +//p' "$syn/config.txt"); same=()
t=${MBIST_TABLE:-}; [ -n "$t" ] || { t="$w/memories.tsv"; python3 "$root/tools/chip_mbist.py" table "$syn/mems.tsv" "$t"; for h in "$syn"/crom_*.hex; do [ -f "$h" ] && cp "$h" "$w/"; done; }
if [ "$(wc -l < "$t")" -gt 1 ]; then
    python3 "$root/tools/chip_mbist.py" insert "$in" "$w/netlist_mbist.v" "$block" --table "$t" --cells "$lib" --work "$w/mbist"; in="$w/netlist_mbist.v"; same=(--table "$t")
fi
python3 "$s" insert "$in" "$syn/netlist_scan0.v" "$block" --chains "$n"
"$root/bin/chip_lay.sh" "$block" "$syn" "$w" --netlist netlist_scan0.v --stages plan,place "$@"
dock --memory 8g -v "$w:/w" -v "$root/synth/chip/lay:/s:ro" -- openroad -no_init -no_splash -exit /s/places.tcl > "$w/places.log" 2>&1 || { tail -5 "$w/places.log" >&2; exit 1; }
python3 "$s" order "$w/places.txt" "$w/order.txt" --chains "$n"
python3 "$s" insert "$in" "$w/netlist_scan.v" "$block" --order "$w/order.txt"
python3 "$s" gates "$w/netlist_scan.v"          # every clock gate has a pin that opens it in test
python3 "$root/tools/chip_scan_same.py" "$syn/netlist_rt.v" "$w/netlist_scan.v" "$block" "$w/cells.lib" "$w/same" "${same[@]}"
mv "$w/netlist_scan.v" "$syn/netlist_scan.v"; echo "chip_scan: $syn/netlist_scan.v"
