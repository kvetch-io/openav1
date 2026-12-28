#!/usr/bin/env bash
# tools/compile_check.sh [log]: does this tree build at all? The RTL list (tools/rtl_files.py --check), then dec_host with the image's
# parameters (tools/chip_params.py) through tb/runner.py, compiled and not run. An RTL error shows in the first half minute, the whole
# build takes 2 to 3 minutes, less with ccache. bin/nightly_run.sh runs it before the first suite: on 2026-12-27 two trees that did
# not compile were found out only by their suites (WF-106). Prints one OK or %Error line; exit 0 or 1.
set -uo pipefail; cd "$(dirname "$0")/.."; source env.sh
log=${1:-logs/compile_check.log}; mkdir -p "$(dirname "$log")"; t0=$(date +%s)
no() { echo "$(grep -m1 '%Error' "$log" || tail -1 "$log")" | cut -c1-300; exit 1; }
python3 tools/rtl_files.py --check > "$log" 2>&1 || no
conf=$(python3 -c "import sys; sys.path.insert(0, 'tools'); import chip_params; print(' '.join(chip_params.config()))" 2>> "$log") && [ -n "$conf" ] || no
b=compile_check_$$; trap 'rm -rf build/*_$b' EXIT
env $conf TS_BUILD_TAG=$b TS_BUILD_ONLY=1 TS_MAKE_JOBS="${TS_MAKE_JOBS:-4}" python tb/runner.py dec_host >> "$log" 2>&1 || no
echo "OK: {compile_check: dec_host built in $(( $(date +%s) - t0 )) s}"
