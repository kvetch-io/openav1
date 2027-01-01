# tools/nightly_inputs.sh: the nightly's check that a suite's inputs exist, sourced by tools/nightly.sh (K60-221).
# A suite whose stream is missing is a FAIL line naming the file. Until 2026-12-24 the Argon suites stood in an
# "if the set is there", with one FAIL of another name (argon_streams_missing) in its else: under NIGHTLY_ONLY that name
# did not match either, and 12 suites asked for by name ran as 8 PASS, 0 FAIL, rc 0.

# missing_inputs <the suite's words>: prints every input named in them that is not there, one a line (paths relative to
# the checkout). Inputs are the words (split at space, comma, quote, '=') that start with streams/ or tb/vectors/, with
# or without $PWD in front, less a frame range (@a-b). A directory is missing the files git has in it and the disk has
# not (the vector suites read whatever files are there). An empty TS_IVF= counts too: some benches take it for "generate".
missing_inputs() {
  local a w f
  for a in "$@"; do
    [[ "$a" == TS_IVF= ]] && echo "TS_IVF (empty)"
    while IFS= read -r w; do
      w=${w#"$PWD"/}; w=${w%%@*}
      [[ "$w" == streams/* || "$w" == tb/vectors/* ]] || continue
      if [[ -d "$w" ]]; then git ls-files -- "$w" | while IFS= read -r f; do [[ -e "$f" ]] || echo "$f"; done
      elif [[ ! -s "$w" ]]; then echo "$w"; fi
    done < <(tr " ,'\"=" '\n' <<< "$a")
  done | awk '!seen[$0]++'
}
# inputs_ok <suite> <its words>: true when nothing is missing; else the FAIL line in $out and false
inputs_ok() {
  local name="$1" m n; shift
  m=$(missing_inputs "$@"); [[ -z "$m" ]] && return 0
  n=$(wc -l <<< "$m")
  printf "FAIL %-22s %5ss  missing input: %s%s\n" "$name" 0 "$(head -1 <<< "$m")" "$([[ $n -gt 1 ]] && echo " and $((n - 1)) more")" >> "$out"
  rc=1; return 1
}
# only_ok <every suite's name>: a NIGHTLY_ONLY that matches no suite, or a list ^(a|b)$ with a name that is no suite's,
# is a FAIL line too (a renamed or mistyped suite would not be missed otherwise). No pipe into grep -q: it closes at the first match,
# and under nightly.sh's pipefail a printf still writing then made "no such suite" of one that ran
only_ok() {
  local re="${NIGHTLY_ONLY:-}" n w hit=0 IFS=' '
  [[ -z "$re" ]] && return 0
  for n in "$@"; do [[ "$n" =~ $re ]] && { hit=1; break; }; done
  [[ $hit -eq 1 ]] || { printf "FAIL %-22s %5ss  matches no suite: %s\n" NIGHTLY_ONLY 0 "$re" >> "$out"; rc=1; return 0; }
  [[ "$re" =~ ^\^\(([A-Za-z0-9_|]+)\)\$$ ]] || return 0
  for w in ${BASH_REMATCH[1]//|/ }; do
    [[ " $* " == *" $w "* ]] || { printf "FAIL %-22s %5ss  NIGHTLY_ONLY names it, no such suite\n" "$w" 0 >> "$out"; rc=1; }
  done
}
# words_ok run|runsh <suite> <its words>: true when somebody reads every VAR=value in front of the suite's command; else the FAIL line in $out and false.
# run asks OK_NEED only as the first word; the same word further back went to the bench as a variable that nothing reads, and the suite passed with a counter
# at 0 (dec_host_irq, clock_off, until 2027-01-01; three more). A name is known if it stands in the benches, the tools or bin/ (or its head does, as in "PF_" + k), or in the suite's own command
declare -A known_words=()
words_ok() {
  local kind=$1 name=$2 w v bad="" i=0 cmd; shift 2; cmd="$*"
  if [[ ${#known_words[@]} -eq 0 ]]; then
    while read -r w; do known_words[$w]=1; done < <(find -L tb tools bin env.sh fpga/u200/build.sh -type f \( -name '*.py' -o -name '*.sh' -o -name '*.cpp' \) ! -name nightly.sh ! -name nightly_need_test.sh -exec grep -hoE '[A-Z][A-Z0-9_]*[A-Z0-9]|"[A-Z][A-Z0-9]*_" \+' {} + | tr -d '" +' | sort -u)
  fi
  for w in "$@"; do
    [[ "$w" =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]] || break
    v=${BASH_REMATCH[1]}; i=$((i + 1))
    case "$kind $v" in
      "run OK_NEED") [[ $i -eq 1 ]] || bad="OK_NEED is word $i, and asked only as the first";;
      "run SHARDS"|"run SPLIT"|"runsh GATE_NEED") bad="$kind does not read $v";;
      "runsh OK_NEED"|"runsh SHARDS"|"runsh SPLIT"|"run GATE_NEED") ;;
      *) [[ -n "${known_words[$v]:-}${known_words[${v%%_*}_]:-}" || "$cmd" == *"\$$v"* || "$cmd" == *"\${$v"* ]] || bad="nothing reads $v";;
    esac
    [[ "$w" != *_NEED*= ]] || bad="$v asks for nothing"
    [[ -z "$bad" ]] || { printf "FAIL %-22s %5ss  %s\n" "$name" 0 "$bad" >> "$out"; rc=1; return 1; }
  done
}
