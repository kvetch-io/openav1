#!/usr/bin/env bash
# batch.sh: the batch workflow on atium (WF-37; Jonah 2026-11-30: more tickets and commits into each nightly and image).
# Changes land on the integration branch `next` (worktree ~/openav1-wt-next) after their fast checks; one nightly and
# one image cover the whole batch; main moves to `next` when that nightly has passed. No per-change nightlies.
#
#   batch.sh status                    what is on next beyond main, the batch nightly's count, the batch's image lines
#   batch.sh add <ref> [<ref> ...]     put branches or commits on next: fast-forward when next is an ancestor of the ref,
#                                      otherwise cherry-pick main..ref in order; refuses while next's worktree is dirty.
#                                      Then the chip check of each ref starts by itself (tools/chip_check.py, K60-189:
#                                      every RTL module the ref changes synthesised in Nangate45 before and after, the
#                                      slower ones named; detached, through ramq; verdict in ~/chip/check/<sha>.txt,
#                                      listed in ~/logs/chip-checks.log, shown by 'batch.sh status')
#   batch.sh nightly [CHG-n,CHG-m]     the batch's nightly on next's commit (bin/nightly_run.sh: its ticket on the Builds
#                                      board, linked to the changes named); refuses while a nightly of next is running
#   batch.sh stop-nightly "<why>"      stop the running nightly of next and close its build ticket as Void (to restart a
#                                      batch that grew; the reason goes on the ticket). Ends the nightly's own processes
#                                      only: images, the gate and syntheses of the same worktree run on.
#                                      Removes the build directories that were being compiled
#   batch.sh images <tag> [CHG-n,..] [--card u200|u250] [--tpe 1|2] [--mhz N]
#                                      the image <card>-<tag><mhz>-<commit> with the standing image's options (STANDING
#                                      below: the U250's), through bin/image.sh; not held for the nightly. One image, at 90 MHz:
#                                      the card is the test bench and the figure read from it is clocks per frame,
#                                      which does not depend on its clock (WF-50; the 80 + 90 pair until 2026-12-07).
#                                      --mhz 80 builds the other one, for a commit whose 90 MHz image did not meet.
#                                      Prints the configuration line of the decoder it builds
#   batch.sh standing                  print the standing image's build.sh options (STANDING below; bin/gate.sh reads them)
#   batch.sh land                      main := next (fast-forward; the push is the Pi's), only when the nightly of next's commit reads
#                                      DONE rc=0 with no FAIL line
#
# Every verb prints what it read or did. Nothing here touches the card: measuring a built image is bin/card_measure.sh.
set -uo pipefail
USER=${USER:-$(id -un)}                                          # cron does not set it: without it no running nightly was found (2026-12-27)
R=$HOME/openav1; N=$HOME/openav1-wt-next; here=$(cd "$(dirname "$0")" && pwd)
# the standing image's options: the one copy. bin/gate.sh reads them (batch.sh standing) and builds its decoder with the
# same feature parameters (build.sh --print names them), so the gate replays what the card runs (WF-45)
# (WF-99, 2026-12-27: the U250 with two tile columns an engine, as every image since u250-k8b29m90-32dbc94 was, by hand; until then the U200's)
STANDING="--card u250 --size 4k --te 4 --tpe 2 --ring 16 --hw8 2 --rch2 1 --pk10 1 --itxu 1 --mhz 90 --strategy Performance_Explore"
h() { git -C "$N" rev-parse --short HEAD; }
nlog() { echo "$N/logs/nightly-next-$(h).txt"; }
# the shells of the nightly of next: nightly_run.sh on next's worktree, and tools/nightly.sh next-* running in it. Judged by
# their argument words and working directory: a text match also finds the shell that typed the pattern, and the watchers
nightly_shells() {
  local x a
  for x in $(pgrep -u "$USER" -f "nightly(_run)?\.sh "); do
    mapfile -d '' -t a < "/proc/$x/cmdline" 2>/dev/null || continue
    case "${a[1]:-}" in
      *nightly_run.sh) [ "${a[2]:-}" = "$N" ] && [[ "${a[3]:-}" == next-* ]] && echo "$x";;
      *tools/nightly.sh) [[ "${a[2]:-}" == next-* ]] && [ "$(readlink "/proc/$x/cwd")" = "$N" ] && echo "$x";;
    esac
  done
  return 0
}
running() { [ -n "$(nightly_shells)" ]; }
tree() { local c; echo "$1"; for c in $(pgrep -P "$1"); do tree "$c"; done; }      # a process and all below it
verb=${1:-}; [ $# -gt 0 ] && shift
case "$verb" in
  status)
    echo "next $(h), main $(git -C "$R" rev-parse --short main): $(git -C "$N" rev-list --count main..HEAD) commit(s) on next beyond main"
    git -C "$N" log --oneline main..HEAD | cut -c1-110
    if [ -f "$(nlog)" ]; then
      echo "nightly next-$(h): $(grep -c ^PASS "$(nlog)") PASS, $(grep -c ^FAIL "$(nlog)") FAIL, $(grep ^DONE "$(nlog)" | tail -1 || true)$(running && echo ' (running)')"
      grep ^FAIL "$(nlog)" | cut -c1-160
    else echo "nightly next-$(h): none yet$(running && echo ' (a nightly of an earlier commit of next is running)')"; fi
    grep -- "-$(h) rc=" ~/logs/u200-builds.log 2>/dev/null | cut -c27-200 || true
    # the chip checks of the last refs added (tools/chip_check.py): the verdict line, or that it is still running
    tail -5 ~/logs/chip-checks.log 2>/dev/null | while read -r _ ref sha f; do
      v=$(grep -E "^CHIP_CHECK" "$f" 2>/dev/null | tail -1); echo "chip check $ref ($sha): ${v:-running or not started (log ~/logs/chip-check-$sha.out)}"
    done;;
  add)
    [ $# -ge 1 ] || { echo "usage: batch.sh add <ref> [<ref> ...]" >&2; exit 2; }
    [ -z "$(git -C "$N" status --short | grep -v '^??')" ] || { echo "batch.sh: $N has uncommitted changes" >&2; exit 1; }
    running && echo "batch.sh: note: a nightly of next is running on an earlier commit; it will not cover what is added now"
    for ref in "$@"; do
      if git -C "$N" merge-base --is-ancestor HEAD "$ref"; then git -C "$N" merge -q --ff-only "$ref" && echo "next fast-forwarded to $ref ($(h))"
      else
        list=$(git -C "$N" rev-list --reverse main.."$ref")
        for c in $list; do
          git -C "$N" merge-base --is-ancestor "$c" HEAD && continue
          git -C "$N" cherry-pick -x "$c" > /dev/null || { echo "batch.sh: cherry-pick of $c ($ref) stopped: resolve in $N or 'git cherry-pick --abort'" >&2; exit 1; }
        done
        echo "next has $ref by cherry-pick ($(h))"
      fi
      sha=$(git -C "$N" rev-parse --short=7 "$ref")
      ( setsid nohup python3 "$here/../tools/chip_check.py" "$ref" --out "$HOME/chip/check/$sha.txt" > "$HOME/logs/chip-check-$sha.out" 2>&1 & )
      echo "$(date -u +%FT%TZ) $ref $sha $HOME/chip/check/$sha.txt" >> ~/logs/chip-checks.log
      echo "chip check of $ref ($sha) started: verdict in ~/chip/check/$sha.txt (last line CHIP_CHECK or CHIP_CHECK_ABORT)"
    done
    # the two-second check a branch should have had (2026-12-07: bf7096d went on next without it and cost a nightly)
    ( cd "$N" && python3 tools/check_decl_order.py rtl/*.sv ) || { echo "batch.sh: next ($(h)) FAILS tools/check_decl_order.py: fix it before 'batch.sh nightly'" >&2; exit 1; };;
  nightly)
    running && { echo "batch.sh: a nightly of next is already running (batch.sh stop-nightly to restart a batch that grew)" >&2; exit 1; }
    tag=next-$(h)
    # the subshell's own stdio goes to the log: with only the command redirected, the waiting subshell kept the caller's
    # stdout and a pipe behind batch.sh (| tail, ssh) saw no end of file until the nightly finished (WF-52)
    ( cd "$N" && CHG="${1:-}" exec setsid nohup "$here/nightly_run.sh" "$N" "$tag" ) > "$N/logs/nightly-run-$tag.out" 2>&1 < /dev/null &
    sleep 5; echo "launched nightly $tag: $(pgrep -u "$USER" -f "tools/nightly.sh $tag" | wc -l) suite shell(s); result in $N/logs/nightly-$tag.txt";;
  stop-nightly)
    why=${1:?the reason, for the build ticket}
    running || { echo "batch.sh: no nightly of next is running" >&2; exit 1; }
    tops=$(nightly_shells)
    tag=$(for x in $tops; do tr '\0' ' ' < /proc/$x/cmdline 2>/dev/null; echo; done | grep -oE -m1 'next-[0-9a-f]+')
    p=$(grep -c ^PASS "$N/logs/nightly-$tag.txt" 2>/dev/null); f=$(grep -c ^FAIL "$N/logs/nightly-$tag.txt" 2>/dev/null)
    # only the nightly's own processes (WF-96: until 2026-12-25 this ended every process whose working directory is next's
    # worktree, and with the nightly an image build, the gate and a synthesis). 'batch.sh nightly' starts it with setsid,
    # so all it starts is in the session its shell leads, also what has lost its parent; the session is noted before
    # anything is ended. A nightly started some other way shares its caller's session: then its process tree, and no more.
    own=$(ps -o sid= -p $$ | tr -d ' '); sids="" victims=""
    for x in $tops; do s=$(ps -o sid= -p "$x" | tr -d ' ')
      case " $(echo $tops) " in *" $s "*) [ "$s" != "$own" ] && { case " $sids " in *" $s "*) ;; *) sids="$sids $s";; esac; continue; };; esac
      victims="$victims $(tree "$x")"; done
    members() { local l; l=$( (echo $victims; for s in $sids; do ps -o pid= -s "$s"; done) | xargs | tr ' ' ',')
                [ -z "$l" ] || ps -o pid=,stat= -p "$l" | awk '$2 !~ /^Z/ {print $1}'; }      # those still alive
    echo "ending $(members | wc -l) process(es) of nightly $tag: $([ -n "$sids" ] && echo "session$sids" || echo "the tree below its shells")"
    for x in $tops; do kill -TERM "$x" 2>/dev/null; done             # the shells first: they start no further suite
    sleep 1
    # the build directories a compiler, make or Verilator of the nightly is working in: ended there it leaves half-written files, and the
    # next run of the suite failed on them ("PCH files were found, but they were invalid", k244f, 2026-12-25). They are removed below
    half=$(for x in $(members); do case "$(cat /proc/$x/comm 2>/dev/null)" in cc1plus|g++|c++|as|ld|ld.*|collect2|ccache|make|verilator*) readlink "/proc/$x/cwd";; esac; done | grep -oE "^$N/build/[^/]+" | sort -u)
    for x in $(members); do kill -TERM "$x" 2>/dev/null; done
    for i in 1 2 3 4 5 6 7 8 9 10; do [ -n "$(members)" ] || break; sleep 1; done
    for x in $(members); do kill -KILL "$x" 2>/dev/null; done; sleep 1
    echo "stopped nightly $tag at ${p:-0} PASS ${f:-0} FAIL; processes left: $(members | wc -l)"
    for x in $half; do rm -rf "$x" && echo "removed ${x#"$N"/}: it was being compiled"; done
    b=$(cat "$N/logs/nightly-$tag.bld" 2>/dev/null || true)          # written by bin/nightly_run.sh when it opens the ticket
    if [ -n "$b" ]; then "$here/vk" build-close "$b" Void "stopped at ${p:-0} PASS ${f:-0} FAIL: $why" && echo "$b closed as Void"
    else echo "batch.sh: could not find the build ticket 'nightly $tag': close it as Void by hand ($why)"; fi;;
  images)
    tag=${1:?image tag, e.g. k4wf}; shift; chg=; opts=$STANDING
    while [ $# -gt 0 ]; do case $1 in
      --card|--tpe|--mhz) opts=$(sed -E "s/$1 [^ ]+/$1 ${2:?a value for $1}/" <<< "$opts"); shift 2;;
      -*) echo "batch.sh images: unknown option $1" >&2; exit 2;;
      *) chg=$1; shift;;
    esac; done
    mhz=$(sed -E 's/.*--mhz ([^ ]+).*/\1/' <<< "$opts"); card=$(sed -E 's/.*--card ([^ ]+).*/\1/' <<< "$opts")
    case $mhz in 80|90) ;; *) echo "batch.sh images: --mhz is 90 (the default) or 80, not $mhz" >&2; exit 2;; esac
    cfg=$("$N/fpga/u200/build.sh" --print $opts) || exit 2          # checks the values too
    ( CHG="$chg" exec setsid nohup "$here/image.sh" "$N" "$tag$mhz" $opts ) > ~/logs/image-launch-$tag$mhz.out 2>&1 < /dev/null &
    sleep 20
    echo "launched $card-$tag$mhz-$(h): $cfg; its line will be in ~/logs/u200-builds.log"
    bash -lc "ramq ps" | grep -- "-$(h)" | cut -c1-100;;
  standing) echo "$STANDING";;
  land)
    [ -f "$(nlog)" ] || { echo "batch.sh: no nightly of next's commit $(h): $(nlog) is missing" >&2; exit 1; }
    grep -q "^DONE rc=0" "$(nlog)" || { echo "batch.sh: the nightly of $(h) has no 'DONE rc=0' line" >&2; exit 1; }
    f=$(grep -c ^FAIL "$(nlog)"); [ "$f" = 0 ] || { echo "batch.sh: the nightly of $(h) has $f FAIL line(s)" >&2; exit 1; }
    echo "nightly next-$(h): $(grep -c ^PASS "$(nlog)") PASS 0 FAIL, $(grep ^DONE "$(nlog)" | tail -1)"
    [ "$(git -C "$R" rev-parse --abbrev-ref HEAD)" = main ] || { echo "batch.sh: $R is not on main" >&2; exit 1; }
    if git -C "$R" merge-base --is-ancestor main "$(h)"; then
        git -C "$R" merge -q --ff-only "$(git -C "$N" rev-parse HEAD)" || exit 1
    else
        # main moved while the batch was open. That is expected for the checkpoint ledger (a kept image gets its row at
        # once, on main): when everything main has beyond next is under docs/ or tools/checkpoints/, the batch lands as
        # a merge commit (the nightly's commit is its second parent, the RTL is that commit's). Anything else: refuse.
        base=$(git -C "$R" merge-base main "$(h)")
        other=$(git -C "$R" diff --name-only "$base" main | grep -vE "^(docs/|tools/checkpoints/)" || true)
        [ -z "$other" ] || { echo "batch.sh: main has changes outside docs/ and tools/checkpoints/ that next lacks: $(echo $other | cut -c1-200)" >&2; exit 1; }
        git -C "$R" merge -q --no-ff -m "Batch on next $(h): merged after its nightly ($(grep -c ^PASS "$(nlog)") PASS 0 FAIL)" "$(git -C "$N" rev-parse HEAD)" || exit 1
        git -C "$N" merge -q --ff-only "$(git -C "$R" rev-parse main)" && echo "next fast-forwarded to the merge"
    fi
    echo "main is $(git -C "$R" rev-parse --short main)"
    # atium holds no credentials for origin (2026-12-01, three batches): the push is the Pi's, from its mirror
    echo "not pushed: from the Pi, cd ~/openav1-pi && git fetch <atium>:openav1 main && git push origin FETCH_HEAD:main";;
  *) sed -n 2,20p "$0"; exit 2;;
esac
