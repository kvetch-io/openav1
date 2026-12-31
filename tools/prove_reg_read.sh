#!/usr/bin/env bash
# prove_reg_read.sh [outdir]: the chip's decoder reads no frame-register bit that its copies (dec_top REG_COPIES) or the ties of dec_top's ports leave
# out: tools/reg_read.py on the elaborated RTL, with bin/chip_synth.sh's options. Then a needed field is taken out of three copies of the masks,
# and each must be found. CHIP_NO_GATE: the clock gate is a wire here, its library cell is not read. Prints an OK line. About two minutes, 3 GB.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); tc=$root/toolchain/oss-cad-suite/bin
out=${1:-$root/build/prove_reg_read}; rm -rf "$out"; mkdir -p "$out/a/b"; out=$(cd "$out" && pwd); ln -s "$root/rtl" "$out/rtl"; cd "$out/a/b"     # qm_rom.sv opens ../../rtl/*.hex
g=$(sed -n 's/^ *params+*=(\([^)]*=[^)]*\)).*/\1/p' "$root/bin/chip_synth.sh" | tr '\n' ' '); case "$g" in *TE=*REG_COPIES=1*) ;; *) echo "prove_reg_read: no decoder options in bin/chip_synth.sh: $g"; exit 1;; esac
srcs=; for f in $("$root/fpga/u200/build.sh" --sources); do case "$f" in */fpga/u200/*) ;; *) srcs="$srcs $f";; esac; done
"$tc/yosys" -q -l "$out/dec.log" -p "plugin -i slang
  read_slang -D SYNTHESIS -D CHIP -D CHIP_NO_GATE -D REG_WHOLE --allow-use-before-declare --keep-hierarchy $(for x in $g; do printf -- '-G %s ' "$x"; done) --top dec_host $srcs
  hierarchy -top dec_host; proc; opt_expr; opt_clean -purge; write_json $out/dec.json" > /dev/null || { echo "prove_reg_read: yosys failed, see $out/dec.log"; exit 1; }
# masks <name> <reg_bus_pkg.sv>
masks() { "$tc/yosys" -q -l "$out/$1.log" -p "plugin -i slang
  read_slang --top reg_masks $root/rtl/px_pkg.sv $root/rtl/syn_pkg.sv $2 $root/tb/reg_masks.sv; proc; opt_expr; opt_clean; write_json $out/$1.json" > /dev/null || { echo "prove_reg_read: yosys failed, see $out/$1.log"; exit 1; }; }
masks masks "$root/rtl/reg_bus_pkg.sv"; python3 "$root/tools/reg_read.py" "$out/dec.json" "$out/masks.json"
caught=0
for f in "luma|reg_hdr.enable_cdef = h.enable_cdef;" "rec|reg_ihdr.ref_scaled = h.ref_scaled;" "port|reg_ihdr.ref_dist_neg = h.ref_dist_neg;"; do
  n=${f%%|*}
  python3 - "$root/rtl/reg_bus_pkg.sv" "$out/$n.sv" "${f#*|}" <<'P'
import sys
t = open(sys.argv[1]).read(); assert t.count(sys.argv[3]) == 1, sys.argv[3]
open(sys.argv[2], 'w').write(t.replace(sys.argv[3], ';'))
P
  masks "$n" "$out/$n.sv"; rc=0; python3 "$root/tools/reg_read.py" "$out/dec.json" "$out/$n.json" > "$out/$n.txt" || rc=$?
  { [ $rc = 1 ] && grep -q "^reg_read: .* leaves out" "$out/$n.txt"; } || { echo "prove_reg_read: fault '$n' was not seen (rc $rc)"; exit 1; }
  echo "fault $n: $(head -1 "$out/$n.txt")"; caught=$((caught + 1))
done
echo "OK: {'read_kept': 1, 'faults_seen': $caught}"
