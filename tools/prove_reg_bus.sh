#!/usr/bin/env bash
# prove_reg_bus.sh [outdir]: tb/reg_bus_prove.sv by induction, on dec_host as it is, for eight lanes (two tiles an engine) and for four
# (one). dec_top, tile_fetch, pic_flush, cdf_save, axi_rd_guard and rf_axi_mux are cut out: whatever they answer, it holds. Then the
# start wait, the refusals and the row's wait are taken out of a copy, and the proof must fail for each. Prints an OK line. About two minutes, 2 GB.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); tc=$root/toolchain/oss-cad-suite/bin
out=${1:-$root/build/prove_reg_bus}; rm -rf "$out"; mkdir -p "$out"; cd "$out"; out=$PWD
CUT="dec_top tile_fetch pic_flush cdf_save axi_rd_guard rf_axi_mux"
# prove <name> <rtl dir> <TE> <TPE>: 0 when both the base case and the induction hold
prove() {
  local n=$1 rtl=$2 cut="" m f src=""
  for f in $("$root/fpga/u200/build.sh" --sources); do case "$f" in "$root"/rtl/*) src="$src $rtl/${f##*/}";; */frame_mem_pr.sv) src="$src $f";; esac; done
  for m in $CUT; do cut="$cut --blackboxed-module $m"; done
  "$tc/yosys" -q -l "$n.log" -p "plugin -i slang
    read_slang --allow-use-before-declare $cut -G TE=$3 -G TPE=$4 -G FBX=10 -G FBY=10 -G ITX_LANES=2 -G FRAME_URAM=1 -G FRAME_WIN=5 -G FRAME_WIN2=3 -G SB128=1 -G REF_RING=16 -G HW8=2 -G RCH2=1 -G PK10=1 --top dec_host $src $root/tb/reg_bus_prove.sv
    hierarchy -top dec_host; cutpoint -blackbox; proc; opt_clean; flatten; async2sync; dffunmap; chformal -lower
    delete -port o:*; opt_clean -purge; memory -nomap; memory_map; opt_clean -purge; opt -nodffe -nosdff; opt_clean -purge; select -assert-count 8 t:\$assert; tee -q -o $n.stat stat
    write_smt2 -wires $n.smt2" > /dev/null || { echo "prove_reg_bus: yosys failed, see $out/$n.log"; kill $$; }
  "$tc/yosys-smtbmc" -s bitwuzla --noprogress -t 8 "$n.smt2" > "$n.base.txt" 2>&1 || return 1
  "$tc/yosys-smtbmc" -s bitwuzla --noprogress -i -t 6 "$n.smt2" > "$n.ind.txt" 2>&1 || return 2
}
for p in "8lanes 4 2" "4lanes 4 1"; do
  set -- $p; prove "$1" "$root/rtl" "$2" "$3" || { echo "prove_reg_bus: $1 not proven, see $out/$1.*.txt"; exit 1; }
  echo "$1: proven"
done
caught=0
for f in "nowait|!(a == A_START \&\& !idle)|1'b1" "refused|d: (a == A_START) ? {24'd0, ok} : d|d: d" "row|!(def_way \&\& !idle)|1'b1" "noframe|!shut \&\& !none|!shut" "tilerow|!none \&\& !row2|!none" "load|!fmt_bad \&\& !ld2|!fmt_bad"; do
  IFS='|' read -r n from to <<< "$f"; from=${from//\\&/&}
  rm -rf rtl_$n; cp -r "$root/rtl" rtl_$n
  python3 - "rtl_$n/reg_bus_src.sv" "$from" "$to" <<'P'
import sys
t = open(sys.argv[1]).read(); assert t.count(sys.argv[2]) == 1, sys.argv[2]
open(sys.argv[1], 'w').write(t.replace(sys.argv[2], sys.argv[3]))
P
  if prove "$n" "$out/rtl_$n" 4 2; then echo "prove_reg_bus: fault '$n' was not seen"; exit 1; fi
  echo "fault $n: $(grep -ho 'Assert failed in [^ ]*: .*' $n.base.txt $n.ind.txt | head -1)"; caught=$((caught + 1))
done
echo "OK: {'proven': 2, 'faults_seen': $caught}"
