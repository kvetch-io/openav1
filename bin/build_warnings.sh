#!/usr/bin/env bash
# build_warnings.sh <worktree> <build dir>: what a finished image build says in its warnings, one line a check, for the
# build's log and its ticket (bin/image.sh; AV1-20). It reports and never fails the build: always exit 0. A check that is
# missing, crashes or prints no result says so in its own line (DID NOT RUN), so silence never looks like a clean build.
W=$1; B=$2
check() {   # <name> <result line's prefix> <tool> [arguments]
  local name=$1 want=$2 tool=$3 out rc; shift 3
  if [ ! -f "$tool" ]; then echo "$name DID NOT RUN: no ${tool##*/} in this worktree"; return; fi
  out=$(timeout 600 python3 "$tool" "$@" 2>&1); rc=$?
  # the tools exit 0 (clean) or 1 (findings), and print their result line in both cases; anything else is a crash
  if [ $rc -le 1 ] && grep -q "^$want" <<< "$out"; then grep "^$want" <<< "$out"
  else echo "$name DID NOT RUN: rc=$rc, $(tail -1 <<< "$out" | cut -c1-200)"; fi
}
check WARN_CENSUS WARN_CENSUS "$W/tools/warn_census.py" "$B" --waivers "$W/docs/warnings/waivers.txt" --md "$B/warn_census.md" --gate
# the test image (--design memtest) has no decoder, so no transpose memory to check
if [ -d "$B/proj/u200.gen/sources_1/bd/sys/ip/sys_host_0" ]; then check RAM_WE_CHECK RAM_WE_CHECK "$W/tools/ram_we_check.py" "$B"
else echo "RAM_WE_CHECK not run: no sys_host_0 in this build (a test image, or it stopped before the decoder was generated)"; fi
exit 0
