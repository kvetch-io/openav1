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
