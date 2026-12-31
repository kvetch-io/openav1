#!/usr/bin/env bash
# chip_floor_trial.sh <dir>: the empty floorplan of tools/chip_floor.py trial, routed by OpenROAD (K60-236). The container gets 14 GB and
# no more. Needs 12 GB for a die of 90 mm2.
set -euo pipefail
d=$(cd "$1" && pwd)
source "$(dirname "$0")/dock.sh"
passes=rest; grep -q '^set HIGH {n' "$d/trial.tcl" && passes="first rest"          # signals that must stay on metal7 and 8 go first
: > "$d/trial.log"
for p in $passes; do
  dock --memory 14g --memory-swap 14g -v "$d:/w" -v "$HOME/chiplib/orfs/flow/platforms/nangate45/lef:/t:ro" -e TR_TECH_LEF=/t/NangateOpenCellLibrary.tech.lef -e TR_PASS=$p \
    -- openroad -no_init -exit /w/trial.tcl >> "$d/trial.log" 2>&1 || { tail -5 "$d/trial.log"; exit 1; }
done
grep TRIAL "$d/trial.log"
