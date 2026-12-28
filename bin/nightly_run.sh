#!/usr/bin/env bash
# nightly_run.sh <worktree> <tag> [VAR=value ...]  (2026-11-17): every run of tools/nightly.sh goes through here, so it
# has a ticket on the Builds board: opened at the start, closed with the PASS / FAIL counts. Extra VAR=value words are
# the nightly's environment (NIGHTLY_ONLY=..., NIGHTLY_PAR=..., ...). CHG=CHG-n in the environment links the change under test.
set -u
W=$1; tag=$2; shift 2
# an empty word among them ended the first sign-off run of batch 34 before its first suite (2026-12-28: "env: '': No such file or directory")
for x in "$@"; do [[ "$x" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || { echo "nightly_run.sh: '$x' is not VAR=value; nothing was started" >&2; exit 2; }; done
here=$(cd "$(dirname "$0")" && pwd); cd "$W" || exit 1
"$here/wt_links.sh" "$PWD" || exit 1     # before the ticket is opened: a worktree that cannot run a suite opens none
h=$(git rev-parse --short HEAD); mkdir -p logs
BLD=$($(dirname "$0")/vk build-open nightly "nightly $tag" --commit "$h" --config "${*:-all suites} NIGHTLY_PAR=${NIGHTLY_PAR:-12}" --output "atium $W/logs/nightly-$tag.txt" --changes "${CHG:-}")
[ -n "$BLD" ] && echo "$BLD" > "logs/nightly-$tag.bld"     # for bin/batch.sh stop-nightly
# the process times of the last full nights: the order of the suites (tools/nightly_pool.sh); a new worktree has none of its own
export NIGHTLY_TIMES="${NIGHTLY_TIMES-$(ls -tr ~/openav1-wt-main/logs/nightly-main-*-times.txt ~/openav1-wt-next/logs/nightly-next-*-times.txt 2>/dev/null | tail -4 | xargs)}"
# the whole decoder is compiled once before any suite starts (WF-106): a tree that does not compile ends here, with one FAIL line
t0=$(date +%s)
if [ -x tools/compile_check.sh ] && ! why=$(tools/compile_check.sh "logs/nightly-$tag-compile.log" 2>&1); then
  { printf "FAIL %-22s %5ss  no suite was started: %s\n" compile "$(( $(date +%s) - t0 ))" "$(tail -1 <<< "$why" | cut -c1-200)"
    echo "DONE rc=1 $(date -Is)"; } | tee "logs/nightly-$tag.txt" > "logs/nightly-$tag.out"; rc=1
else
  env NIGHTLY_PAR="${NIGHTLY_PAR:-12}" "$@" tools/nightly.sh "$tag" > "logs/nightly-$tag.out" 2>&1
  rc=$?
fi
p=$(grep -c ^PASS "logs/nightly-$tag.txt" 2>/dev/null); f=$(grep -c ^FAIL "logs/nightly-$tag.txt" 2>/dev/null)
# one line a run, read from the Pi every 10 min (claw-nightly-watch.sh, WF-51): the result reaches main Claw by itself
echo "$(date -Is) $tag rc=$rc ${p:-0} pass ${f:-?} fail $W" >> ~/logs/nightly-runs.log
if [ -n "$BLD" ]; then
  if [ "$rc" = 0 ] && [ "${f:-1}" = 0 ] && [ "${p:-0}" -gt 0 ] && grep -q "^DONE rc=0" "logs/nightly-$tag.txt"; then st=Passed; else st=Failed; fi
  $(dirname "$0")/vk build-close "$BLD" $st "PASS ${p:-0} FAIL ${f:-?} rc=$rc; $(grep ^DONE "logs/nightly-$tag.txt" | tail -1); failing: $(grep ^FAIL "logs/nightly-$tag.txt" | awk '{print $2}' | tr '\n' ' ' | cut -c1-200)" > /dev/null
fi
exit $rc
