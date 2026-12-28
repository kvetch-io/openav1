#!/usr/bin/env bash
# tools/rtl_files_test.sh: the RTL list (fpga/u200/build.sh, read by tools/rtl_files.py) is whole, and the mistakes that stopped whole
# runs on 2026-12-27 are caught: a package missing from the list, a file listed twice (WF-106). The planted ones are in a copy; 10 s.
set -u; cd "$(dirname "$0")/.."; source env.sh; bad=0
out=$(python3 tools/rtl_files.py --check 2>&1) || { echo "$out"; exit 1; }
echo "$out" | sed 's/^OK: /ok    /'
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
mkdir -p "$d/fpga" "$d/synth" "$d/tb" "$d/tools"
ln -s "$PWD/toolchain" "$d/toolchain"; cp tb/runner.py "$d/tb/"; cp tools/rtl_files.py "$d/tools/"; cp -r synth/vivado "$d/synth/"
fresh() { rm -rf "$d/rtl" "$d/fpga/u200"; cp -r rtl "$d/rtl"; cp -r fpga/u200 "$d/fpga/u200"; }
t() {  # <what> <the words of the message> <sed command on the list>
  cmp -s fpga/u200/build.sh "$d/fpga/u200/build.sh" && { [ $# -lt 3 ] || sed -i -E "/^files=/,/\"\$/ $3" "$d/fpga/u200/build.sh"; }
  local got; got=$(python3 "$d/tools/rtl_files.py" --check 2>&1); local rc=$?
  if [[ $rc -ne 0 && "$got" == *"$2"* ]]; then echo "ok    $1: $(grep -m1 -F "$2" <<< "$got" | cut -c1-150)"; else echo "WRONG $1: rc=$rc $got" | head -5; bad=1; fi
}
fresh; t "a package is missing"      "needs syn_pkg.sv, which"        's/ syn_pkg / /'
fresh; t "a module is missing"       "needs lr_sgr_f.sv, which"       's/ lr_sgr_f / /'
fresh; t "a file is listed twice"    "lists twice: lr_sgr_f.sv"       's/ lr_sgr_f / lr_sgr_f lr_sgr_f /'
# the benches read the same list: tb/runner.py stops too
got=$(TS_SHOW=1 python "$d/tb/runner.py" lr_stream 2>&1) && { echo "WRONG tb/runner.py took a list with a file twice"; bad=1; } || echo "ok    tb/runner.py: $(tail -1 <<< "$got" | cut -c1-150)"
fresh; rm "$d/rtl/msac.sv"; t "a listed file is not there"  "not there: rtl/msac.sv"
fresh; rm "$d/rtl/px_pkg.sv"; sed -i 's/files="px_pkg /files="/' "$d/fpga/u200/build.sh"
       got=$(python3 "$d/tools/rtl_files.py" --check 2>&1); [[ $? -ne 0 && "$got" == *"uses px_pkg, which no file"* ]] && echo "ok    a package nobody declares: $(grep -m1 px_pkg <<< "$got")" || { echo "WRONG a package nobody declares: $got"; bad=1; }
fresh; t "a package behind its user" "syn_pkg.sv is listed behind"    's/ syn_pkg (.*)$/ \1 syn_pkg/'
[[ $bad -eq 0 ]] && echo "OK: {rtl_files: 7 planted mistakes caught}" || exit 1
