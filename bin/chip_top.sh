#!/usr/bin/env bash
# bin/chip_top.sh <decoder run> <out directory> [--stages cut,floor,groups,all,hold,sum] [--data DIR] [--state NAME] [--tree FILE] [--threads N]
# What the top level asks of a finished netlist, in one go (docs/chip-layout-itx.md, K60-297):
#   cut      the signals between the units, and the clock each needs without wires
#   floor    a floorplan for them and every whole path with its wires, slow (around the blocks) and fast (metal7 and 8). With --tree no search, that plan
#   groups   the crossings of synth/chip/floor/groups.tsv routed in detail, extracted, timed
#   all      every signal of the plan in the global router, beside a power grid; those that are late on the lower layers stay on metal7 and 8
#   hold     the outputs of the finished blocks that end where hold is short
#   sum      top.txt: the figures of all of them
# --data: the plan's tables (default synth/chip/floor), --state: a state of its changes.tsv, or now (default): the netlist as it is. Through ramq: 14 GB for all but groups (22).
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); cd "$root"
[ $# -ge 2 ] || { sed -n 2,11p "$0"; exit 1; }
run=$(cd "$1" && pwd); mkdir -p "$2"; out=$(cd "$2" && pwd); call=$(printf '%q ' "$0" "$@"); shift 2
stages=cut,floor,groups,all,hold,sum; data=synth/chip/floor; state=now; tree=; threads=4; period=3.03; skew=0.10
while [ $# -gt 0 ]; do case $1 in
  --stages) stages=$2;; --data) data=$2;; --state) state=$2;; --tree) tree=$2;; --threads) threads=$2;; *) echo "chip_top.sh: what is $1?" >&2; exit 1;; esac; shift 2; done
F=$out/floor; C=$out/cut; echo "$(date -u +%F\ %T) commit $(git rev-parse --short HEAD) $call" >> "$out/calls.txt"
floor() { python3 tools/chip_floor.py "$1" --state "$state" --floor "$F" "${@:2}"; }
for s in ${stages//,/ }; do echo "$(date -u +%T) $s"; case $s in
  cut) mkdir -p "$F/measured" "$C"; for t in units cut params changes needs logic; do cp "$data/$t.tsv" "$F/"; done; cp "$data/measured/hard.tsv" "$F/measured/"; cp "$data"/fixed.tsv "$data"/fixed_pins.tsv.gz "$F/"; rm -f "$F/measured/chains.tsv"
    python3 tools/chip_cut_wires.py "$run" "$F/units.tsv" "$C" --pins | cut -c1-300
    bin/chip_cross.sh "$run" "$C"
    cp "$C"/{units,macros,bundles}.tsv "$F/measured/"; gzip -c "$C/cross.tsv" > "$F/measured/cross.tsv.gz";;
  floor)                            # twice: the first plan shows which paths run through several parts, the second is searched with them
    for r in 1 2; do
      if [ -n "$tree" ]; then cp "$tree" "$F/tree-$state.txt"; else floor search --starts 8; fi
      floor plan > "$F/plan.txt"; bin/chip_cross.sh "$run" "$C" shape:0.30 "$F/plan-$state-slow.tsv" $period $skew slow
      python3 tools/chip_cross_chains.py "$F" "$C" slow --add > "$F/chains-slow.txt"
      [ -z "$tree" ] || break
      sed -i '/\trcg rs [yuv]/d' "$F/measured/chains.tsv"          # these start in dec_top's rs_row0, a register that stands beside the row store and not in the middle of rcg
    done
    bin/chip_cross.sh "$run" "$C" shape:0.30 "$F/plan-$state-fast.tsv" $period $skew fast; python3 tools/chip_cross_chains.py "$F" "$C" fast > "$F/chains-fast.txt";;
  groups) G=$out/groups; mkdir -p "$G"; cp synth/chip/floor/groups.tsv "$G/sel.tsv"
    python3 tools/chip_wire_trial.py plan "$F" "$state" "$C" "$G/sel.tsv" "$G"; WT_GB=22 bin/chip_wire_trial.sh "$G" "$threads"
    python3 tools/chip_wire_trial.py report "$F" "$state" "$C" fast "$G/sel.tsv" "$G" > "$G/report.txt";;
  all) python3 tools/chip_floor.py trial "$out/all" --state "$state" --floor "$F" --cut "$C" --late "$C/slow.tsv"; bin/chip_floor_trial.sh "$out/all"; python3 tools/chip_top_room.py "$out/all" > "$out/all/room.txt";;
  hold) bin/chip_hold_out.sh "$run" "$out/hold" "$C/macros.lib" > /dev/null;;
  sum) { echo "netlist $run"; cat "$out/calls.txt"; for t in "$F/chains-slow.txt" "$F/chains-fast.txt"; do echo; echo "== $(basename "$t" .txt): the worst whole paths"; head -14 "$t"; done
      for t in groups/report.txt all/room.txt hold/hold.txt; do echo; echo "== $t"; cat "$out/$t"; done; } > "$out/top.txt"; echo "$out/top.txt";;
  *) echo "chip_top.sh: no stage $s" >&2; exit 1;; esac; done
