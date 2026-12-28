#!/usr/bin/env bash
# lockstep.sh <module> <git ref> [--seed N] [--clocks N] [--src FILE]: rtl/<module>.sv of this checkout
# (or FILE: a variant to try) beside the same module as it was at <git ref> (renamed <module>_ref, taken from git, never
# kept in the tree), both driven by the random stimulus of tb/lockstep/ls_<module>.sv, every output compared every clock
# (K60-184: the evidence that moving an array to a registered read changed neither a bit nor a clock at the module's
# ports). What the two and the bench need of rtl/ is found by tools/rtl_files.py; the reference uses this checkout's.
# LOCKSTEP_DEFS="+define+X" reaches the bench, LOCKSTEP_TAG names the build directory (several at once).
# Prints the bench's summary line; exits non-zero on the first difference.
#   tools/lockstep.sh lf_feed 36f8a3d
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/.." && pwd)
[ $# -ge 2 ] || { echo "usage: lockstep.sh <module> <git ref> [--seed N] [--clocks N] [--src FILE]" >&2; exit 2; }
top=$1; ref=$2; shift 2
seed=1; clocks=2000000; src=$root/rtl/$top.sv
while [ $# -gt 0 ]; do
  case "$1" in --seed) seed=$2; shift 2;; --clocks) clocks=$2; shift 2;; --src) src=$2; shift 2;; *) echo "lockstep.sh: what is $1? (the files it needs are found by themselves)" >&2; exit 2;; esac
done
tc=$root/toolchain/oss-cad-suite/bin; [ -x "$tc/verilator" ] || tc=$HOME/openav1/toolchain/oss-cad-suite/bin
d=$root/build/lockstep/$top-${LOCKSTEP_TAG:-run}; rm -rf "$d"; mkdir -p "$d"
git -C "$root" show "$ref:rtl/$top.sv" | sed -E "s/^module $top\b/module ${top}_ref/" > "$d/${top}_ref.sv"
grep -q "^module ${top}_ref" "$d/${top}_ref.sv" || { echo "lockstep.sh: no module $top in rtl/$top.sv at $ref" >&2; exit 2; }
src=$(realpath "$src"); bench=$root/tb/lockstep/ls_$top.sv
deps=$(python3 "$here/rtl_files.py" "$src" "$d/${top}_ref.sv" "$bench") || exit 2
deps=$(sed "s#^#$root/#" <<< "$deps" | grep -vxF "$src" || true)
"$tc/verilator" ${LOCKSTEP_DEFS:-} --binary --timing --assert -Wno-fatal -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNOPTFLAT --top-module "ls_$top" -Mdir "$d/obj" -j 4 \
    $deps "$src" "$d/${top}_ref.sv" "$bench" > "$d/build.log" 2>&1 || { tail -20 "$d/build.log" >&2; exit 2; }
"$d/obj/Vls_$top" +seed="$seed" +clocks="$clocks" > "$d/run.log" 2>&1 && rc=0 || rc=$?
grep -E "^LOCKSTEP|%Error|Assertion" "$d/run.log" | head -5
grep -q "^LOCKSTEP OK" "$d/run.log" && [ $rc -eq 0 ]
