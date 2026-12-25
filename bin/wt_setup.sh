#!/usr/bin/env bash
# Make (or refresh) an openav1 worktree on atium with everything the suites need that is not in git:
#   bin/wt_setup.sh <dir> <branch-or-ref>
# venv / toolchain / dav1d trace build / spec text from ~/openav1, the full reference pictures (~/refout-fb14,
# 93 files; ~/openav1/refout is incomplete), the Argon set, the natural streams, the msac traces.
set -euo pipefail
[ $# = 2 ] || { echo "usage: wt_setup.sh <dir> <branch-or-ref>" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd); d=$1; ref=$2
git -C ~/openav1 fetch -q origin
if [ ! -e "$d/.git" ]; then git -C ~/openav1 worktree prune; git -C ~/openav1 worktree add -q "$d" "origin/$ref" 2>/dev/null || git -C ~/openav1 worktree add -q "$d" "$ref"; fi
cd "$d" && git checkout -q --detach "origin/$ref" 2>/dev/null || git checkout -q --detach "$ref"
"$here/wt_links.sh" "$PWD"
echo "$d at $(git rev-parse --short HEAD): refout $(ls refout | wc -l) files, argon $(ls streams/argon/profile0_core/streams 2>/dev/null | wc -l) streams"
