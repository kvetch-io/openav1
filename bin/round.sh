#!/usr/bin/env bash
# round.sh: the full round of one batch, on atium: every check in its own worktree, side by side (until 2026-12-31 copied by hand for each batch).
#
#   round.sh launch <n> <CHG-n> [<ref>]   lint of the integration worktree (its record committed), then the worktrees ~/openav1-wt-b<n>{n,i,g,c} at
#                                 <ref> (default: the tip of the worktree this script is in), and in them the nightly, the card image, the gate and the chip
#                                 synthesis; then 'chip' and 'card' below, waiting for what they need. Refuses if one of the worktrees exists
#   round.sh chip <n>             once the chip synthesis has written its files: the lockstep, and after its end the power-up check
#   round.sh card <n>             once the image is there and MET: bin/card_measure.sh, a smoke clip, super-resolution, the 165, resets in the middle of a
#                                 frame, coverage, UVG, Argon. Stops with a line "ALL ABORT" at the first thing that makes the rest worthless
#
# Logs: ~/runs/b<n>/{chip,card}.log, each with a last line CHIP or ALL. The image's options are batch.sh's (batch.sh standing).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd); verb=${1:-}; n=${2:-}; [[ "$n" =~ ^[0-9]+[a-z]?$ ]] || { sed -n 2,13p "$0"; exit 2; }
W=$HOME/openav1-wt-b$n; R=$HOME/runs/b$n; ramq="python3 $HOME/ramq/bin/ramq"; mkdir -p "$R"
sha() { git -C "$W$1" rev-parse --short HEAD; }
chipdir() { echo "$HOME/chip/decoder-nangate45-$(sha c)-rc16"; }
env_() { source venv/bin/activate; set +u; source env.sh > /dev/null 2>&1; set -u; }
case "$verb" in
  launch)
    chg=${3:?the change ticket, CHG-n}; root=$(dirname "$here"); cd "$root" || exit 1
    for x in n i g c; do [ -e "$W$x" ] && { echo "round.sh: $W$x exists"; exit 1; }; done
    if [ -z "${4:-}" ]; then
      [ -z "$(git status --short | grep -v '^??')" ] || { echo "round.sh: $root has uncommitted changes"; exit 1; }
      ( env_; bash tools/lint_all.sh ) > "$R/lint.out" 2>&1 || { echo "round.sh: lint failed: $R/lint.out"; exit 1; }
      git add docs/warnings/lint; git diff --cached --quiet || git -c user.name=Claw -c user.email=claw@concilliator.local commit -q -m "docs/warnings/lint: batch $n"
    fi
    S=$(git rev-parse --short "${4:-HEAD}") || exit 1; echo "batch $n at $S"
    for x in n i g c; do bash bin/wt_setup.sh "$W$x" "$S" > "$R/setup-$x.out" 2>&1 & done; wait
    for x in n i g c; do [ "$(sha $x)" = "$S" ] && [ -e "$W$x/venv" ] || { echo "round.sh: $W$x is not set up: $R/setup-$x.out"; exit 1; }; done
    cd "${W}n" && CHG=$chg $ramq run sim --name "b$n-night" --min-width 6 --max-width 30 --base-gb 5 --per-worker-gb 1.8 --detach --log "$HOME/logs/b$n-night.log" -- env NIGHTLY_PAR={J} bin/nightly_run.sh "$PWD" "b$n-$S"
    # each subshell's own output goes to its log: one that kept the caller's would hold a pipe behind this script open until the image is built (WF-52)
    (cd "${W}i" && CHG=$chg exec setsid nohup bash bin/image.sh "$PWD" "b$n" $("$here/batch.sh" standing)) > "$HOME/logs/image-b$n.out" 2>&1 < /dev/null &
    (cd "${W}g" && PFW=$PWD PFTAG=b$n PFM=b$n PFG=$HOME/gate/dec_host9b$n BLK=dec_host9b$n CHG=$chg VERILATOR=$HOME/toolchains/tc-20260927/oss-cad-suite/bin/verilator \
      exec setsid nohup bash bin/gate.sh) > "$HOME/logs/gate-b$n.out" 2>&1 < /dev/null &
    cd "${W}c" && $ramq run - --label chip-synth --base-gb 18 --per-worker-gb 0 --min-width 2 --max-width 6 --name "chip-b$n" --detach --log "$HOME/chip/chip-b$n.log" -- \
      bin/chip_synth.sh decoder --lib nangate45 --no-repair-timing -G REF_CACHE=16 --jobs {J} --out "$(chipdir)"
    for v in chip card; do setsid nohup bash "${W}i/bin/round.sh" $v "$n" > "$R/$v.log" 2>&1 < /dev/null & done
    sleep 30; tail -n 2 "$HOME/logs/image-b$n.out" "$HOME/logs/gate-b$n.out" | cut -c1-200; $ramq ps | grep -E "b$n|available" | cut -c1-130;;
  chip)
    D=$(chipdir); L=$HOME/chip/chip-b$n.log; cd "${W}c" || exit 1; env_
    ended() { grep -qE "ramq: chip-b$n: rc=" "$L" 2>/dev/null; }
    until [ -s "$D/words.il" ] && [ -s "$D/netlist.v" ]; do ended && { echo "CHIP ABORT: the synthesis ended without words.il or netlist.v"; exit 1; }; sleep 20; done
    $ramq run sim --name "lock-b$n" --width 3 --base-gb 14 --per-worker-gb 0 -- python3 tools/chip_lockstep.py "$D" --jobs 3; a=$?; echo "lockstep rc=$a$(case $a in 0) ;; 1) echo ": THE NETLIST DIFFERS FROM THE RTL";; *) echo ": nothing judged, the netlist is not shown to be wrong nor right";; esac)"
    until ended; do sleep 20; done; grep -q "ramq: chip-b$n: rc=0" "$L" || { echo "CHIP ABORT: the synthesis failed"; exit 1; }
    $ramq run sim --name "pup-b$n" --width 2 --base-gb 34 --per-worker-gb 0 -- python3 tools/gate_powerup_net.py "$D"; b=$?
    echo "CHIP DONE lockstep rc=$a power-up rc=$b $(grep orders_not_chosen "$D/config.txt") $(date -u +%FT%TZ)"; [ $a = 0 ] && [ $b = 0 ];;
  card)
    I=u250-b$n-$(sha i); B=$HOME/logs/u200-builds.log; C=$HOME/ctc; M=$HOME/measure1080; cd "${W}i" || exit 1
    until grep -q " $I " "$B"; do sleep 20; done
    l=$(grep " $I " "$B" | tail -1); echo "$l" | cut -c1-260
    grep -q " rc=0 .* MET " <<< "$l" || { echo "ALL ABORT: the image is not MET"; exit 1; }
    env_; bash tools/host/build_hostlib.sh > "$R/hostlib.out" 2>&1; [ -f tools/host/libhostregs.so ] || { echo "ALL ABORT: no host library"; exit 1; }
    bash bin/card_measure.sh "$HOME/openav1-synth/$I/proj/u200.runs/impl_1/sys_wrapper.bit" "b$n"; echo "CARDRUN rc=$?"
    grep -q PF_CARD_DONE "$M/pf_card_b$n.txt" && grep -qE "^kept $I" "$M/pf_card_b$n.txt" || { echo "ALL ABORT: not kept"; exit 1; }
    grep -qx "$I" "$M/card_image_u250.txt" || { echo "ALL ABORT: another image is on the card"; exit 1; }
    clips() { local k=$1 o=$2; shift 2; bash bin/ctc_card.sh --card u250 --host "${W}i" --out "$o" "$@" > "$R/$k.out" 2>&1; echo "$k rc=$? $(tail -1 "$o/table.txt") $(date -u +%H:%MZ)"
              grep -E "^(inside|over all|worst)" "$o/need.txt" | cut -c1-170; grep -iE "whole pictures" "$o/need.txt" | head -2 | cut -c1-200; }
    clips SMOKE "$R/smoke" "$C/ivf-links/TimeLapse-aom-ra-1t.ivf"; grep -q "1 of 1 bit-exact" "$R/smoke/table.txt" || { echo "ALL ABORT: smoke"; exit 1; }
    clips SUPERRES "$C/sr-$I" "$C"/superres/*.ivf
    clips FULL "$C/all-$I" "$C"/ivf-links/*.ivf
    x=$(fpga/u200/card.sh u250 xdma decoder); m=$(find -L streams "$HOME/openav1/streams" -name mf_small_8bit.ivf | head -1)
    resets() { echo "== resets $*"; PYTHONPATH=$PWD/tools/host:$PWD/tb:$PWD/tools timeout 1200 python tools/host/reset_mid.py "$1" "$2" --card "$x" "${@:3}" 2>&1 | tail -6; echo "resets rc=${PIPESTATUS[0]}"; }
    resets "$m" "$C/resets/mf_small_8bit.yuv" --trials 1500
    resets "$m" "$C/resets/mf_small_8bit.yuv" --trials 12000 --seed 3
    resets "$C/ivf-links/BoxingPractice-svt-p8-crf35.ivf" "$C/resets/BoxingPractice-svt-p8-crf35.yuv" --trials 300 --seed 2
    clips COVERAGE "$C/cov-$I" "$C"/coverage/*.ivf
    clips UVG "$C/uvg-$I" "$C"/uvg/ivf/*.ivf
    clips ARGON "$C/argon/$I" $(cat "$C/argon/fit-4k.txt")
    echo "ALL DONE $(date -u +%FT%TZ)";;
  *) sed -n 2,13p "$0"; exit 2;;
esac
