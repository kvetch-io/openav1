#!/usr/bin/env bash
# prove_reg_small.sh [outdir]: tb/reg_small_prove.sv for every input: the filter chains read nothing that their smaller copies of LH and CH leave
# out. Then a needed field is taken out of a copy of reg_bus_pkg, three times, and the proof must fail each time. Prints an OK line.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); tc=$root/toolchain/oss-cad-suite/bin
out=${1:-$root/build/prove_reg_small}; rm -rf "$out"; mkdir -p "$out"; cd "$out"; out=$PWD
# prove <name> <reg_bus_pkg.sv>: 0 proven, 1 a counterexample; anything else ends the script
prove() {
  local n=$1 r=$root/rtl
  "$tc/yosys" -q -l "$n.log" -p "plugin -i slang
    read_slang --top reg_small_prove $r/px_pkg.sv $r/syn_pkg.sv $r/blk_tables_pkg.sv $r/tx_tables_pkg.sv $r/cdef_pkg.sv $2 $r/lf_edge.sv $r/cdef_str.sv $root/tb/reg_small_prove.sv
    hierarchy -top reg_small_prove; proc; flatten; opt_clean; async2sync; chformal -lower; opt -full; memory_map; opt_clean
    select -assert-min 1 t:\$assert; write_smt2 -wires $n.smt2" > /dev/null || { echo "prove_reg_small: yosys failed, see $out/$n.log"; exit 2; }
  "$tc/yosys-smtbmc" -s bitwuzla --noprogress -t 1 "$n.smt2" > "$n.txt" 2>&1 || true
  case "$(tail -1 "$n.txt")" in *PASSED*) return 0;; *FAILED*) return 1;; *) echo "prove_reg_small: no verdict, see $out/$n.txt"; exit 2;; esac
}
prove copies "$root/rtl/reg_bus_pkg.sv" || { echo "prove_reg_small: a chain sees the difference, see $out/copies.txt"; exit 1; }
caught=0
for f in "luma|p == 0 ? i > 1|p == 0 ? i > 0" "chroma|i != p + 1|i != p" "cdef|if (p == 0) reg_ch.uv_str|if (p == 0) reg_ch.y_str"; do
  IFS='|' read -r n from to <<< "$f"
  python3 - "$root/rtl/reg_bus_pkg.sv" "$n.sv" "$from" "$to" <<'P'
import sys
t = open(sys.argv[1]).read(); assert t.count(sys.argv[3]) == 1, sys.argv[3]
open(sys.argv[2], 'w').write(t.replace(sys.argv[3], sys.argv[4]))
P
  if prove "$n" "$out/$n.sv"; then echo "prove_reg_small: fault '$n' was not seen"; exit 1; fi
  echo "fault $n: $(grep -o 'Assert failed in .*' "$n.txt" | head -1)"; caught=$((caught + 1))
done
echo "OK: {'proven': 1, 'faults_seen': $caught}"
