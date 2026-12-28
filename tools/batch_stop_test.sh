#!/usr/bin/env bash
# tools/batch_stop_test.sh: 'batch.sh stop-nightly' ends the nightly's processes and nothing else (WF-96). HOME is a temporary
# directory, so next's worktree is a dummy one, as is every process here; a real nightly runs in another directory and is
# not found. About 15 s.
set -u; unset NIGHTLY_ONLY
batch=$(realpath "$(dirname "$0")/../bin/batch.sh")
d=$(realpath "$(mktemp -d)"); export HOME=$d; N=$d/openav1-wt-next; mkdir -p "$N/tools" "$N/logs" "$d/bin" "$d/logs"; bad=0
trap 'for x in $(cat "$d"/*.pid 2>/dev/null); do kill -KILL "$x" 2>/dev/null; done; rm -rf "$d"' EXIT
cd "$N"; git init -q .; git -c user.name=t -c user.email=t@t commit -q --allow-empty -m t
# the shape of the real one: nightly_run.sh waits for tools/nightly.sh, whose suites are subshells with a simulator below
# timeout (a process group of its own), and one simulator that has lost its parent
printf '#!/bin/bash\ncd "$1"\ntools/nightly.sh "$2" > logs/out 2>&1\necho ended >> logs/run_ended\n' > "$d/bin/nightly_run.sh"
cat > tools/nightly.sh <<'S'
#!/usr/bin/env bash
echo "PASS a" > "logs/nightly-$1.txt"
one() { timeout 300 bash -c 'echo $$ > "$HOME/'$1'.pid"; '"${2:-}"' while :; do sleep 0.3; done'; }
( one sim1 ) & ( one sim2 'trap "" TERM;' ) &
( cd build/half/obj && timeout 300 "$HOME/bin/cc1plus" 300 ) &          # a suite that is compiling, and one whose build is whole
( cd build/whole && timeout 300 sleep 300 ) &
( ( bash -c 'echo $$ > "$HOME/orphan.pid"; while :; do sleep 0.3; done' ) & )
wait
S
mkdir -p build/half/obj build/whole; cp "$(command -v sleep)" "$d/bin/cc1plus"
chmod +x tools/nightly.sh "$d/bin/nightly_run.sh"
other() { ( cd "$N"; exec setsid nohup bash -c 'echo $$ > "$HOME/'"$1"'.pid"; while :; do sleep 0.3; done' "${2:-$1}" ) > /dev/null 2>&1 < /dev/null & }
alive() { kill -0 "$(cat "$d/$1.pid")" 2>/dev/null; }
want() {  # <alive|gone> name...
  local w=$1 x; shift
  for x in "$@"; do if alive "$x"; then s=alive; else s=gone; fi; [[ $s == "$w" ]] && echo "ok    $x $s" || { echo "WRONG $x $s"; bad=1; }; done
}
pids() { for i in $(seq 50); do for x in "$@"; do [ -s "$d/$x.pid" ] || { sleep 0.1; continue 2; }; done; return 0; done; echo "WRONG not started: $*"; bad=1; }
other image; other gate; other synth; other watcher "tools/nightly.sh next-0000000"
( cd "$N"; echo $BASHPID > "$d/caller.pid"; while :; do sleep 0.3; done ) &        # a shell of this session in the worktree
echo "-- started as 'batch.sh nightly' does; stopped without USER in the environment, as under cron"
( cd "$N" && exec setsid nohup "$d/bin/nightly_run.sh" "$N" next-0123abc ) > /dev/null 2>&1 < /dev/null &
pids image gate synth caller sim1 sim2 orphan watcher
( cd "$N" && env -u USER bash "$batch" stop-nightly "a test" ) 2>&1 | sed 's/^/      /'
want gone sim1 sim2 orphan; want alive image gate synth caller watcher
[ ! -e build/half ] && [ -d build/whole ] && echo "ok    the half-compiled build directory is removed, the other is kept" || { echo "WRONG build: $(ls build)"; bad=1; }
mkdir -p build/half/obj
[ -e logs/run_ended ] && { echo "WRONG nightly_run.sh went on"; bad=1; }
echo "-- started by hand in the caller's session"
rm -f "$d"/sim?.pid; kill "$(cat "$d/orphan.pid")" 2>/dev/null; rm -f "$d/orphan.pid"
"$d/bin/nightly_run.sh" "$N" next-0123abc > /dev/null 2>&1 < /dev/null &
pids sim1 sim2
( cd "$N" && bash "$batch" stop-nightly "a test" ) 2>&1 | sed 's/^/      /'
want gone sim1 sim2; want alive image gate synth caller
( cd "$N" && bash "$batch" stop-nightly "a test" ) > /dev/null 2>&1 && { echo "WRONG: stopped a nightly that is not there"; bad=1; }
disown -a
[[ $bad -eq 0 ]] && echo "OK: {batch_stop}" || exit 1
