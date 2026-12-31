#!/usr/bin/env bash
# tools/runner_rc_test.sh: tb/runner.py's exit status on benches that pass, fail, or never run (WF-95), on the smallest
# block there is (pal_ctx). Its own build directory, about 5 s. The benches' output stays in a temporary directory:
# tools/nightly.sh reads the words of a failed cocotb summary in a suite's log as that suite's failure.
set -u; cd "$(dirname "$0")/.."; source env.sh; unset NIGHTLY_ONLY
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; export PYTHONPATH="$d${PYTHONPATH:+:$PYTHONPATH}" TS_BUILD_TAG=runner_rc bad=0
bench() { printf 'import cocotb\nfrom cocotb.triggers import Timer\n%b' "$2" > "$d/$1.py"; }
bench rc_pass    '@cocotb.test()\nasync def a(dut):\n    await Timer(1, "ns")\n@cocotb.test(skip=True)\nasync def b(dut):\n    pass\n'
bench rc_assert  '@cocotb.test()\nasync def a(dut):\n    await Timer(1, "ns")\n@cocotb.test()\nasync def b(dut):\n    assert False, "planted"\n'
bench rc_nofile  '@cocotb.test()\nasync def a(dut):\n    open("/nonexistent/stream.ivf@3-4")\n'
bench rc_skipped '@cocotb.test(skip=True)\nasync def a(dut):\n    pass\n'
bench rc_empty   ''
t() {  # <0 or 1: want success or failure> <top> <module>
  python tb/runner.py "$2" "$3" > "$d/log" 2>&1; local rc=$?
  if [[ $1 -eq 0 && $rc -eq 0 || $1 -ne 0 && $rc -ne 0 ]]; then echo "ok    $2 $3: rc=$rc"
  else echo "WRONG $2 $3: rc=$rc"; tail -5 "$d/log" | sed 's/TESTS=/tests /'; bad=1; fi
}
t 0 pal_ctx rc_pass; t 1 pal_ctx rc_assert; t 1 pal_ctx rc_nofile; t 1 pal_ctx rc_skipped; t 1 pal_ctx rc_empty
t 1 pal_ctx rc_no_such_module; t 1 no_such_top rc_pass
# an old Verilator is refused by name, a tree without the toolchain/ link being the case where one is found
mkdir -p "$d/tree/tb" "$d/bin"; cp tb/runner.py "$d/tree/tb/"
v() {  # <0: taken, 1: refused> <version line>
  printf '#!/bin/sh\necho "%s"\n' "$2" > "$d/bin/verilator"; chmod +x "$d/bin/verilator"
  PATH="$d/bin:$PATH" python "$d/tree/tb/runner.py" no_such_top > "$d/log" 2>&1
  local got=0; grep -q "needs Verilator 5.055 or newer, the one on the PATH is $2" "$d/log" && got=1
  if [[ $got -eq $1 ]]; then echo "ok    $2: refused=$got"; else echo "WRONG $2: refused=$got"; tail -3 "$d/log"; bad=1; fi
}
v 1 "Verilator 5.032 2025-01-01 rev (Debian 5.032-1+b2)"; v 1 "Verilator 4.228 2022-10-01"; v 1 "Verilator 5.053 devel"; v 0 "Verilator 5.055 devel"; v 0 "Verilator 6.000 2027-01-01"
[[ $bad -eq 0 ]] && echo "OK: {runner_rc: 12 cases}" || exit 1
