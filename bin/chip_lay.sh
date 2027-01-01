#!/usr/bin/env bash
# One block to a finished layout in Nangate45: floorplan, power grid, placement, clock tree, global and detailed routing, extraction, timing (K60-297,
# docs/chip-layout-itx.md):
#   bin/chip_lay.sh <block> <synthesis dir> <out dir> [--stages plan,place,cts,grt,drt,final,drc,same,mend,wires,pics,late,time,pins,even,clock] [--period 3.03] [--threads 8] [--netlist FILE] [--gb N] [--drt-end N] [--set 'NAME VALUE ...']
#   <block>          synth/chip/lay/<block>.tcl holds its outline, the places of its memories and its pin sides
#   <synthesis dir>  a run of bin/chip_synth.sh <block>: netlist_rt.v (or --netlist, from there) and mems.tsv are read
#   drc, same        KLayout's design rules on the finished drawing (synth/chip/lay/gds_drc.sh); the netlist is still the same logic: synth/chip/net_same.py, and where that sees a difference the proof by tools/chip_lay_same.py; same.txt says which of them passed it
#   time             a finished layout timed again from its extracted wires, inside and at the pins apart: pins_time.txt
#   pins             each pin's slack with derates, for tools/chip_pin_times.py: pins_slack.tsv
#   mend             after a drc that found something: the repairs OpenROAD's own checks do not ask for (tools/chip_lay_mend.py); then --stages mend,final,drc,same
#   --set            settings of lay.tcl's array L over the block's own, for a trial
#   --gb             the containers' memory limit
# Every stage is a process of its own and leaves <stage>.odb, so a later stage can be run again alone. summary.txt has a line a measurement; <stage>.log the tool's output.
# runs.txt and calls.txt say with which settings, scripts and call each stage ran; what a finished block needs beyond the defaults stands in its .tcl.
# Heavier than a small block: through ramq, a job a stage.
set -euo pipefail
call=$(printf '%q ' "$0" "$@")
root=$(cd "$(dirname "$0")/.." && pwd)
stages=plan,place,cts,grt,drt,final,drc,same; period=3.03; threads=8; netlist=netlist_rt.v; gb=16; drtend=; setting=; args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --stages) stages=$2; shift 2;; --period) period=$2; shift 2;; --threads) threads=$2; shift 2;; --netlist) netlist=$2; shift 2;; --gb) gb=$2; shift 2;; --drt-end) drtend=$2; shift 2;; --set) setting=$2; shift 2;;
    -*) echo "chip_lay.sh: unknown option $1" >&2; exit 2;; *) args+=("$1"); shift;;
  esac
done
[ ${#args[@]} = 3 ] || { sed -n '2,11p' "$0" >&2; exit 2; }
block=${args[0]}; syn=$(cd "${args[1]}" && pwd); mkdir -p "${args[2]}"; out=$(cd "${args[2]}" && pwd)
P=$HOME/chiplib/orfs/flow/platforms/nangate45; Q=$HOME/chiplib/nangate45-lay      # the second: the platform's routing, extraction and drawing files, of the same commit (Q/COMMIT)
for f in "$root/synth/chip/lay/$block.tcl" "$syn/$netlist" "$Q/rcx_patterns.rules"; do [ -f "$f" ] || { echo "chip_lay.sh: no $f" >&2; exit 1; }; done
source "$root/bin/dock.sh"
mkdir -p "$out"
echo "$(date -u +%F\ %T) stages $stages commit $(git -C "$root" rev-parse --short HEAD) set: $setting" >> "$out/runs.txt"      # config.txt is the first run's; a figure without its settings cannot be repeated
# calls.txt: a line a stage with the whole call; used/ keeps the scripts each stage ran with, by the start of their sha1
kept() { local h; h=$(sha1sum < "$1" | cut -c1-8); mkdir -p "$out/used"; [ -f "$out/used/$h-$(basename "$1")" ] || cp "$1" "$out/used/$h-$(basename "$1")"; echo "$h-$(basename "$1")"; }
if [[ ,$stages, = *,plan,* ]]; then
  # OpenROAD takes nets called one_ and zero_ for its own constants and gives them a second driver beside the tie cell that chip_synth.sh put back
  sed -E 's/\b(one|zero)_\b/tied_\1/g' "$syn/$netlist" > "$out/netlist_in.v"; cp "$syn/mems.tsv" "$out/mems.tsv"
  { echo "block $block commit $(git -C "$root" rev-parse --short HEAD)$(git -C "$root" diff --quiet HEAD || echo -dirty) netlist $syn/$netlist $(sha1sum < "$syn/$netlist" | cut -c1-12) period $period"; head -2 "$syn/config.txt"; } > "$out/config.txt"
  sed '/^[[:space:]]*default_wire_load[[:space:]]*:/d' "$P/lib/NangateOpenCellLibrary_typical.lib" > "$out/cells.lib"
  SRAM_LIKE=$out/cells.lib python3 "$root/tools/chip_lay_macros.py" "$syn/mems.tsv" "$out/netlist_in.v" "$out/macros.lef" "$out/macros.lib" | tee "$out/macros.txt"
  python3 "$root/tools/chip_lay_antenna.py" "$P/lef/NangateOpenCellLibrary".{tech,macro.mod,macro}.lef "$out/tech.lef" "$out/cells.lef" | tee -a "$out/macros.txt"
fi
# the scripts as they are now: OpenROAD reads its script line by line while it runs, and a job must not see an edit
sha1sum "$root"/synth/chip/lay/{lay,$block}.tcl | sed "s|$root/||" > "$out/scripts.txt"; run=$out/scripts-$$; mkdir -p "$run"; trap 'rm -rf "$run"' EXIT; cp "$root"/synth/chip/lay/{lay,$block,even}.tcl "$root"/synth/chip/{clock_again,derates}.tcl "$run/"
for s in ${stages//,/ }; do
  echo "$(date +%T) $s"
  echo "$(date -u +%F\ %T) $s commit $(git -C "$root" rev-parse --short HEAD)$(git -C "$root" diff --quiet HEAD || echo -dirty) scripts $(kept "$run/lay.tcl") $(kept "$run/$block.tcl") call $call" >> "$out/calls.txt"
  if [ "$s" = drc ]; then
    python3 "$root/synth/chip/lay/drc_deck.py" "$Q/drc/FreePDK45_drc.py" "$out/drc_deck.py" "$threads" ${LAY_FEOL:+feol}
    dock --memory "${gb}g" --memory-swap "${gb}g" -v "$out:/w" -v "$root/synth/chip/lay:/s:ro" -v "$P:/n:ro" -v "$Q:/p:ro" -- sh /s/gds_drc.sh "$block" > "$out/drc_klayout.log" 2>&1 || { tail -5 "$out/drc_klayout.log" >&2; exit 1; }
    grep -E "^LAY|ERROR" "$out/drc_klayout.log"; continue
  fi
  if [ "$s" = mend ]; then python3 "$root/tools/chip_lay_mend.py" "$out" "$block"; fi       # the list of repairs, from the drc before; the stage itself follows below
  if [ "$s" = pics ]; then
    for from in place grt final; do
      dock --memory "${gb}g" --memory-swap "${gb}g" -v "$out:/w" -v "$root/synth/chip/lay:/s:ro" -e QT_QPA_PLATFORM=offscreen -e HOME=/tmp -e XDG_RUNTIME_DIR=/tmp -e LAY_OUT=/w -e LAY_FROM=$from -e LAY_LIBS="/w/cells.lib /w/macros.lib" \
        -- openroad -no_init -no_splash -exit /s/pics.tcl > "$out/pics_$from.log" 2>&1 || { tail -5 "$out/pics_$from.log" >&2; exit 1; }
    done; ls "$out"/pic_*.png; continue
  fi
  if [ "$s" = same ]; then       # net_same.py takes sizes, buffers, copies and nothing else; what it calls different may still be the same function: chip_lay_same.py proves or refutes that
    ml=; [ -s "$out/macros.lib" ] && ml=$out/macros.lib; rc=0
    python3 "$root/synth/chip/net_same.py" check "$block" "$out/netlist_in.v" "$out/$block.v" "$out/net_same.tsv" "$out/cells.lib" $ml > "$out/net_same.txt" 2>&1 || rc=$?
    tail -n 1 "$out/net_same.txt"
    case $rc in
      0) echo "LAY same logic: by net_same.py" | tee "$out/same.txt";;
      1) python3 "$root/tools/chip_lay_same.py" "$out/netlist_in.v" "$out/$block.v" "$block" "$out/cells.lib" "$out/same" | tee "$out/same.txt"; echo "LAY same logic: by chip_lay_same.py, net_same.py says DIFFERENT (net_same.tsv)" | tee -a "$out/same.txt";;
      *) echo "chip_lay.sh: net_same.py ended with $rc: $out/net_same.txt" >&2; exit 1;;
    esac; continue
  fi
  dock --memory "${gb}g" --memory-swap "${gb}g" -v "$out:/w" -v "$run:/s:ro" -v "$P:/n:ro" -v "$Q:/p:ro" -e LAY_STAGE="$s" -e LAY_OUT=/w -e LAY_BLOCK="/s/$block.tcl" -e LAY_TOP="$block" -e LAY_PERIOD="$period" \
    -e LAY_THREADS="$threads" -e LAY_DRT_END="$drtend" -e "LAY_SET=$setting" -e LAY_NETLIST=/w/netlist_in.v -e LAY_TECH=/w/tech.lef -e LAY_LEFS="/w/cells.lef /w/macros.lef" -e LAY_LIBS="/w/cells.lib /w/macros.lib" \
    -- openroad -no_init -no_splash -exit /s/lay.tcl > "$out/$s.log" 2>&1 || { echo "chip_lay.sh: $s failed, end of $out/$s.log:" >&2; tail -8 "$out/$s.log" >&2; exit 1; }
  grep -E "^LAY" "$out/$s.log" || true
  { grep -E "WARNING|ERROR" "$out/$s.log" || true; } | sed -E 's/[0-9]+(\.[0-9]+)?/N/2g' | cut -c1-110 | sort | uniq -c | sort -rn | head -12
done
