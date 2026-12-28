#!/usr/bin/env bash
# Nightly openav1 regression on origin/main (cron 17 8 = 08:17 UTC = 00:17 PST / 01:17 PDT). Added 2026-10-26 after a forgotten hand launch.
# Skips if a nightly of main is running or waits already. Result line appended to ~/logs/nightly-cron.log.
# Through ramq since 2026-12-28 (WF-108): that night it had started 24 simulators beside another nightly's 24 and five helpers', load 94 on
# 64 threads, and ramq knew nothing of them. Now it runs 24 wide when there is room, down to 8 when there is less, and waits when there is not
# even that. A suite's time limit (NIGHTLY_STEP_TIMEOUT) starts when the suite does: neither ramq's queue nor the wait for a token counts.
set -u
cron=~/logs/nightly-cron.log
exec 9> ~/logs/nightly-main.lock
flock -n 9 && ! pgrep -f "tools/nightly.sh main-" > /dev/null || { echo "$(date -Is) skip: a main nightly is already running or waiting" >> "$cron"; exit 0; }
cd ~/openav1-wt-main || exit 1
git fetch -q origin && git checkout -q --detach origin/main || { echo "$(date -Is) checkout failed" >> "$cron"; exit 1; }
h=$(git rev-parse --short HEAD); rm -f "logs/nightly-main-$h.txt"      # an earlier night of the same commit: its count must not stand for a run that never came to a suite
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"      # cron does not set it, and without it ramq gets no control group: no ceiling, no peak
# --retries 0: a nightly killed at its ceiling is a result to read, not one to run again until noon
~/ramq/bin/ramq run sim --name "nightly-main-$h" --min-width 8 --max-width 24 --retries 0 -- \
  env NIGHTLY_PAR={J} "$(cd "$(dirname "$0")" && pwd)/nightly_run.sh" ~/openav1-wt-main "main-$h" > ~/logs/nightly-main-ramq.log 2>&1 9>&-      # opens and closes its ticket on the Builds board (2026-11-17)
rc=$?   # captured before the $(date) substitution: the old inline $? was always 0 (2026-10-30)
p=$(grep -c ^PASS "logs/nightly-main-$h.txt" 2> /dev/null); f=$(grep -c ^FAIL "logs/nightly-main-$h.txt" 2> /dev/null)      # no file: it never came to a suite
echo "$(date -Is) main-$h rc=$rc ${p:-0} pass ${f:-?} fail" >> "$cron"
