# tools/nightly_pool.sh: the nightly's pool of simulator processes, sourced by tools/nightly.sh (2026-11-27, WF-18).
# A pool of PAR tokens; a process takes one before it starts and puts it back when it ends, so at most PAR run at once.
# PAR = 1 too (2026-12-26, AV1-27): until then a run with the default started all shards of a sharded suite together.
# A waiting process with the longest expected run goes first, ties in the order they asked: the night ends with its
# last long process. Until 2026-11-27 the pool was a pipe of PAR bytes, which hands tokens out in the order processes
# ask (file order), and the cron night of dacf14a (2026-11-27) spent 7,738 s where the same process times, replayed
# longest first, need 6,806 s (~/fork/run9/timeline-dacf14a.txt on atium: dec_inter's 17 shards, last in the file,
# waited up to 4,527 s and ran the last 40 minutes on 4 to 11 tokens).
# Expected seconds come from the times files of earlier runs in logs/ (nightly-<tag>-times.txt: "suite key seconds" per
# process; a later file overrides an earlier one, key by key). The key says what the process runs, not where it stands
# in a list (2026-11-28, WF-31): "-" for a run suite, "b" for a runsh build, and for a runsh shard the entries of TS_IVF
# it runs, relative to the worktree and comma-joined ("streams/argon/.../test5297.obu@2-4", or a round-robin group
# "streams/synth/a.ivf,streams/synth/c.ivf"). Until then a shard was keyed by its index, and the first night of
# 77cd122 (two more Argon entries before test5297's ranges) gave test5297@0-2 and @2-4 the 276 s / 295 s of other
# streams: they started last and ended the night 1,200 s late (~/fork/run10 on atium). Lines with an index key
# (the old format) are skipped; their run and build lines are still read.
# A group whose set of entries changed is expected to take the sum of its entries' shares (each entry's share: its
# newest group's seconds over the group's size). A key with no record, and a group with an entry that has no share, is
# expected to be long (POOL_UNKNOWN): it starts before all known ones that are shorter. Starting a short process early costs the night
# nothing (its token is free again soon), starting a long one late costs its whole length at the end.
# Only a process that passed records its time (rc 0 and an OK line): a FAIL, a timeout or a kill leaves the key's
# earlier record standing, so a mutant run, a smoke or a NIGHTLY_ONLY rerun changes only the keys it ran and passed.
# With no times files at all the pool hands out tokens in ask order, as the pipe did.
#   pool_init PAR TIMES_OUT   pool_plan N ENTRY...   tok_get SECONDS   tok_put   expect SUITE KEY
#   expect_build SUITE KEY...   record SUITE KEY SECONDS RC   pool_hold   pool_open
# Since 2026-12-27 (WF-104) every suite asks at once: the pool is held empty (pool_hold) until all of them wait
# (pool_open), so the first tokens too go to the longest and not to the first in the file. NIGHTLY_TIMES="file ..." are
# times files read before the ones in logs/ (bin/nightly_run.sh names the last full night's: a new worktree has none).
# A waiter whose nightly is gone (its main shell was ended) ends too.
POOL_MAX=9999999                 # the names of the waiters have seven digits
POOL_UNKNOWN=7200                # longer than every known process but the whole te4 clip, which stays first (WF-104)
declare -A pool_expect=() pool_share=()
plan_ivf=() plan_frames=() plan_key=()
pool_init() {
  pool_par=$1; pool_times=$2
  : > "$pool_times"
  local f s i sec e es
  for f in ${NIGHTLY_TIMES:-} $(ls -tr logs/nightly-*-times.txt 2>/dev/null); do
    [[ -r "$f" ]] || continue
    [[ "$f" -ef "$pool_times" ]] && continue
    while read -r s i sec; do
      [[ "$sec" =~ ^[0-9]+$ && ( "$i" == - || "$i" == b || "$i" == */* ) ]] || continue
      pool_expect["$s $i"]=$sec
      [[ "$i" == */* ]] || continue
      IFS=, read -r -a es <<< "$i"
      for e in "${es[@]}"; do pool_share["$s $e"]=$(( sec / ${#es[@]} )); done
    done < "$f"
  done
  pool=$(mktemp -d "${TMPDIR:-/tmp}/nightly-pool.XXXXXX")
  echo "$pool_par" > "$pool/free"
  trap 'rm -rf "$pool"' EXIT     # the main shell only: a ( ) subshell does not keep the trap
}
# pool_plan N ENTRY...: the processes of a runsh suite. The plain entries round-robin over N processes (fewer when there
# are fewer entries), then a process for each "path@a-b" entry (TS_FRAMES a..b; "a-" = to the stream's end). Sets
# plan_ivf[i] (TS_IVF of process i), plan_frames[i] (TS_FRAMES, empty for a group) and plan_key[i] (its times key).
pool_plan() {
  local n=$1 list=() cuts=() e i j v k r a b; shift
  for e in "$@"; do if [[ "$e" == *@* ]]; then cuts+=("$e"); else list+=("$e"); fi; done
  (( ${#list[@]} < n )) && n=${#list[@]}
  plan_ivf=(); plan_frames=(); plan_key=()
  for ((i = 0; i < n; i++)); do
    v=""; k=""
    for ((j = i; j < ${#list[@]}; j += n)); do v+="${list[j]},"; k+="${list[j]#"$PWD"/},"; done
    plan_ivf+=("${v%,}"); plan_frames+=(""); plan_key+=("${k%,}")
  done
  for e in "${cuts[@]}"; do
    r=${e##*@}; a=${r%-*}; b=${r#*-}; [[ -n "$b" ]] || b=$((a + 999))
    plan_ivf+=("${e%@*}"); plan_frames+=("$(seq -s, "$a" "$b")"); plan_key+=("${e#"$PWD"/}")
  done
}
expect() {  # SUITE KEY: the key's newest record; for a changed group the sum of its entries' shares; else POOL_UNKNOWN
  local v=${pool_expect["$1 $2"]:-} e es sum=0
  if [[ -n "$v" ]]; then echo "$v"; return; fi
  if [[ "$2" == */* ]]; then
    IFS=, read -r -a es <<< "$2"
    for e in "${es[@]}"; do v=${pool_share["$1 $e"]:-}; [[ -n "$v" ]] || { echo $POOL_UNKNOWN; return; }; sum=$((sum + v)); done
    echo $sum; return
  fi
  echo $POOL_UNKNOWN
}
expect_build() {  # SUITE KEY...: a build is expected to take its own time plus the longest of the shards it starts
  local b=${pool_expect["$1 b"]:-} s=$1 m=0 k x unknown="" v; shift
  [[ -n "$b" ]] || { b=0; unknown=1; }
  for k in "$@"; do x=$(expect "$s" "$k"); if (( x == POOL_UNKNOWN )); then unknown=1; elif (( x > m )); then m=$x; fi; done
  v=$(( b + m )); [[ -n "$unknown" ]] && (( v < POOL_UNKNOWN )) && v=$POOL_UNKNOWN
  echo "$v"
}
record() { [[ "$4" == 0 ]] && echo "$1 $2 $3" >> "$pool_times"; return 0; }   # SUITE KEY SECONDS RC: a passed process only; one short line, appended in one write
tok_get() {  # SECONDS expected: wait for a token; the waiter expecting the most seconds takes the next one
  local p=$1; (( p > POOL_MAX )) && p=$POOL_MAX
  local me; me=$(printf 'w.%07d.%s' $(( POOL_MAX - p )) "$(date +%s%N)").$BASHPID   # this process's pid: outside $( )
  : > "$pool/$me"
  local got="" w first pid free LC_ALL=C   # the waiters' names sort by expected seconds, then by ask time
  while :; do
    kill -0 $$ 2>/dev/null || exit 143                       # $$: the nightly's main shell, also in a subshell
    {
      flock 8
      w=( "$pool"/w.* ); first=${w[0]##*/}
      pid=${first##*.}
      if [[ "$first" != "$me" ]] && ! kill -0 "$pid" 2>/dev/null; then rm -f "$pool/$first"   # a waiter that died
      else
        free=$(< "$pool/free")
        if [[ "$first" == "$me" && $free -gt 0 ]]; then echo $(( free - 1 )) > "$pool/free"; rm -f "$pool/$me"; got=1; fi
      fi
    } 8> "$pool/lock"
    [[ -n "$got" ]] && return 0
    sleep 1
  done
}
tok_put() {
  { flock 8; echo $(( $(< "$pool/free") + 1 )) > "$pool/free"; } 8> "$pool/lock"
}
pool_hold() { echo 0 > "$pool/free"; }                       # before the first suite: nobody gets a token yet
pool_open() {  # every background job of this shell waits for a token (or has ended: a missing input): hand them out
  local i w
  for ((i = 0; i < 300; i++)); do
    w=( "$pool"/w.* ); [[ -e "${w[0]}" ]] || w=()
    (( ${#w[@]} >= $(jobs -rp | wc -l) )) && break
    sleep 0.2
  done
  { flock 8; echo $(( $(< "$pool/free") + pool_par )) > "$pool/free"; } 8> "$pool/lock"
}
