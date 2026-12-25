#!/usr/bin/env bash
# wt_links.sh <worktree>: everything the suites need that is not in git, linked into a worktree; what is there stays.
# Called by bin/wt_setup.sh, and by bin/nightly_run.sh before every run: until 2026-12-24 a run launched in a worktree
# without them failed every suite in 0 s, six times on the Bugs board (BUG-33, 34, 46, 67, 68, 74).
# venv / toolchain / dav1d trace build / msac traces from ~/openav1, the full reference pictures (~/refout-fb14, 93 files;
# ~/openav1/refout is incomplete), the Argon set, the natural streams. Exit 1, naming what is missing, if one cannot be had.
set -euo pipefail
cd "$1"
for x in venv prefix-trace toolchain traces; do [ -e $x ] || ln -sfn ~/openav1/$x $x; done
if [ -e refout ] && [ ! -L refout ]; then mv refout refout.local; fi
[ "$(readlink refout 2>/dev/null)" = "$HOME/refout-fb14" ] || ln -sfn ~/refout-fb14 refout
[ -e streams/argon ] || ln -sfn ~/openav1/streams/argon streams/argon
cp -n ~/openav1/streams/synth/natural_lf_only_*.ivf streams/synth/ 2>/dev/null || true
mkdir -p logs
bad=
for x in venv/bin/python toolchain prefix-trace/bin/dav1d traces refout streams/argon; do [ -e "$x" ] || bad="$bad $x"; done
[ -z "$bad" ] || { echo "wt_links: $1 lacks$bad" >&2; exit 1; }
