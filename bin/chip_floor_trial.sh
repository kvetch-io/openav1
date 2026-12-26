#!/usr/bin/env bash
# chip_floor_trial.sh <dir>: the empty floorplan of tools/chip_floor.py trial, routed by OpenROAD (K60-236). The container gets 14 GB and
# no more: a job queue sees only the docker client. Needs 12 GB for a die of 90 mm2.
set -euo pipefail
d=$(cd "$1" && pwd)
docker run --rm --memory 14g --memory-swap 14g --user "$(id -u):$(id -g)" -v "$d:/w" -v "$HOME/chiplib/orfs/flow/platforms/nangate45/lef:/t:ro" -e TR_TECH_LEF=/t/NangateOpenCellLibrary.tech.lef \
  ghcr.io/librelane/librelane:3.0.14 openroad -no_init -exit /w/trial.tcl > "$d/trial.log" 2>&1 || { tail -5 "$d/trial.log"; exit 1; }
grep TRIAL "$d/trial.log"
