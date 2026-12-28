#!/usr/bin/env bash
# tools/lint_all.sh [outdir]: Verilator --lint-only -Wall of dec_host in the configurations docs/warnings reads
# (the card image, the defaults, the image with the reference caches), every warning kind on. Prints the counts;
# the logs go to outdir (default docs/warnings/lint, as .txt: *.log is ignored by git). Run from the repository root
# after `source env.sh`.
set -u
O=${1:-docs/warnings/lint}; mkdir -p $O
L=$(python3 tools/rtl_files.py --image | tr "\n" " "); [ -n "$L" ] || exit 1      # the image's own list (WF-106)
# the image's parameters: the record of the standing image in bin/chip_synth.sh (target decoder) with TPE=2, read by
# tools/chip_params.py as tools/chip_check.py does. An image itself gets them from bin/image.sh's command line.
IMG=$(python3 -c "import sys; sys.path.insert(0, 'tools'); import chip_params; print(' '.join('-G' + p for p in chip_params.config()))")
[ -n "$IMG" ] || { echo "lint_all.sh: no parameters from tools/chip_params.py" >&2; exit 1; }
echo "image: $IMG"
V=toolchain/oss-cad-suite/bin/verilator; [ -x $V ] || V=verilator      # the suite's first, as tb/runner.py
run() { $V --lint-only -Wall -Wno-fatal --top-module dec_host $2 -Irtl $L > $O/$1.txt 2>&1; echo "$1 rc=$? $(grep -oE "^%(Warning|Error)-?[A-Z_]*" $O/$1.txt | sort | uniq -c | tr -s " " | tr "\n" ";")"; }
run dec_host-image "$IMG" &
run dec_host-defaults "" &
run dec_host-rcache "$IMG -GREF_CACHE=16" &      # the image with the reference caches, off in it (K60-281)
wait
# signals no configuration uses: dead RTL
for f in $O/dec_host-*.txt; do grep -E "Signal is not used|Signal is not driven, nor used" $f | sed -E "s/^%Warning-UNUSEDSIGNAL: //; s/:[0-9]+: /: /" | sort -u > $f.dead; done
sort $O/dec_host-*.txt.dead | uniq -c | awk -v n=$(ls $O/dec_host-*.txt.dead | wc -l) '$1 == n { $1 = ""; print substr($0, 2) }' > $O/dead-in-all.txt
rm -f $O/dec_host-*.txt.dead
echo "unused in every configuration: $(wc -l < $O/dead-in-all.txt) signals ($O/dead-in-all.txt)"
