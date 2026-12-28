#!/usr/bin/env bash
# tools/nightly_inputs_test.sh: checks tools/nightly_inputs.sh without simulators, in a checkout of its own (K60-221). 1 s.
set -u; unset NIGHTLY_ONLY       # the nightly that runs this test may have one
sh=$(realpath "$(dirname "$0")/nightly_inputs.sh")
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"; git init -q .
mkdir -p streams/inter tb/vectors/v; echo x > streams/inter/a.ivf; echo x > streams/inter/b.ivf; : > streams/inter/empty.ivf
echo x > tb/vectors/v/1.gz; echo x > tb/vectors/v/2.gz; git add -A; rm tb/vectors/v/2.gz
ln -s /nonexistent streams/argon
source "$sh"; out=$d/out; : > "$out"; bad=0
t() { local want="$1" got; shift; got=$(missing_inputs "$@" | paste -sd' '); [[ "$got" == "$want" ]] && echo "ok    $want" || { echo "WRONG want '$want' got '$got'"; bad=1; }; }
t "" FBX=9 "TS_IVF=$PWD/streams/inter/a.ivf,$PWD/streams/inter/b.ivf@0-3" python tb/runner.py x
t "streams/argon/s/t1.obu" "TS_IVF=$PWD/streams/inter/a.ivf,$PWD/streams/argon/s/t1.obu@0-2,$PWD/streams/argon/s/t1.obu@2-" python tb/runner.py x
t "tb/vectors/v/2.gz" "TS_LF_VEC=$PWD/tb/vectors/v" python tb/runner.py x
t "streams/inter/c.ivf" bash -c 'python3 tools/c.py --min a=1,b=2 streams/inter/a.ivf && python3 tools/c.py streams/inter/c.ivf && echo "OK: {}"'
t "streams/inter/empty.ivf" "TS_IVF=$PWD/streams/inter/empty.ivf"
t "TS_IVF (empty)" "TS_IVF=" python tb/runner.py x
inputs_ok s1 "TS_IVF=$PWD/streams/inter/c.ivf,$PWD/streams/inter/d.ivf" && bad=1
NIGHTLY_ONLY='^(s1|s9)$' only_ok s1 s2; NIGHTLY_ONLY='zz' only_ok s1 s2; NIGHTLY_ONLY='s' only_ok s1 s2; only_ok s1
want=$(printf "FAIL %-22s     0s  %s\n" s1 "missing input: streams/inter/c.ivf and 1 more" s9 "NIGHTLY_ONLY names it, no such suite" NIGHTLY_ONLY "matches no suite: zz")
[[ "$(cat "$out")" == "$want" ]] && echo "ok    the FAIL lines" || { echo "WRONG lines:"; cat "$out"; bad=1; }
# a name at the head of a long list, with nightly.sh's pipefail
: > "$out"; ( set -o pipefail; NIGHTLY_ONLY='^(n1|n20000)$' only_ok $(seq -f 'n%.0f' 20000) ); NIGHTLY_ONLY='^(s1|s)$' only_ok s1 s2
[[ "$(cat "$out")" == "$(printf "FAIL %-22s     0s  %s" s "NIGHTLY_ONLY names it, no such suite")" ]] && echo "ok    a long list, part of a name" || { echo "WRONG lines:"; cat "$out"; bad=1; }
[[ $bad -eq 0 ]] && echo "OK: {nightly_inputs}" || exit 1
