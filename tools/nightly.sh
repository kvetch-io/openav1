#!/usr/bin/env bash
# Nightly regression (run from cron on the batch host): RTL syntax decoder on generated streams, the full decoder
# on generated frames, and the corpus through the whole RTL pipeline compared with dav1d's pictures (model-free).
# Writes logs/nightly-<date>.txt with one line per suite and exits non-zero on any failure.
# Two decoder forms are in here on purpose (2026-11-22): the dec_top suites (corpus, Argon features, dec_inter*) use the
# plain whole-picture frame memory (FRAME_URAM = 0), a test harness that simulates fast and is never built for the card;
# the dec_host suites use the card's form (a ring of picture rows, DDR areas), which the gate and the card runs check further.
# Usage: [NIGHTLY_ONLY=regex] tools/nightly.sh [tag]   (needs bootstrap.sh done and refout/ populated by tools/regress.sh once)
set -uo pipefail
cd "$(dirname "$0")/.."
source env.sh
tag="${1:-$(date +%Y-%m-%d)}"
out="logs/nightly-$tag.txt"
mkdir -p logs
: > "$out"
rc=0
# NIGHTLY_PAR=<n> (default 1: one simulator at a time, one suite after another): up to n suites at the same time, each with its own
# build directory (TS_BUILD_TAG = the suite's name). The lines of the result file then come in the order the suites
# finish; rc is counted from the FAIL lines at the end. The suites were sequential from habit and from the days the
# CPU ran hot; 22 of them took 3.4 h on a 64-thread machine (2026-11-11).
PAR=${NIGHTLY_PAR:-1}
# Every suite asks the pool of tokens (below) at once, and the one with the longest process starts first (2026-12-27, WF-104).
# Until then only PAR suites could be open at a time, in file order: in the night of 537943f the whole te4 clip (9,395 s) waited
# 5,970 s for its turn and ran the last half hour alone.
# NIGHTLY_PAR is also the number of simulator processes at a time (2026-11-26, WF-18 / WF-28). runsh starts a process per
# shard inside its one suite slot (dec_inter: 17), so with only the suites counted a run could hold many more processes
# than NIGHTLY_PAR and than the width ramq gave it. Each process (a run suite, a runsh build, a runsh shard) takes a token
# from a pool of NIGHTLY_PAR before it starts and puts it back when it ends. A process never holds more than one token,
# so the pool cannot deadlock. Without NIGHTLY_PAR, or with 1, the shards of a sharded suite run one after another, so the suite
# takes the sum of their times (dec_inter: hours); until 2026-12-26 they all started at once. Since 2026-11-27 the waiter expecting the longest run takes
# the next token (tools/nightly_pool.sh), from the process times of earlier runs, which every run records in
# logs/nightly-<tag>-times.txt (passed processes only, keyed by what they run: 2026-11-28, WF-31).
source tools/nightly_pool.sh
pool_init "$PAR" "logs/nightly-$tag-times.txt"
te4="dec_host_te4 streams/inter/te4_tall_8bit.ivf"; : "${pool_expect["$te4"]:=9400}"      # one process, first also without a record
[[ $PAR -gt 1 ]] && pool_hold
[[ $PAR -gt 1 ]] && export TS_MAKE_JOBS=1          # a build under its token is one compiler, not four (tb/runner.py)
source tools/nightly_inputs.sh        # a suite with a missing stream is a FAIL line naming it
suites=()                             # every suite's name, run or not (only_ok)
run() {
  suites+=("$1")
  [[ -n "${NIGHTLY_ONLY:-}" && ! "$1" =~ ${NIGHTLY_ONLY} ]] && return 0
  words_ok run "$@" || return 0
  if [[ $PAR -gt 1 ]]; then local n="$1"; shift; ( if [[ "$1" == OK_NEED=* ]]; then k="$1"; shift; run_one "$n" "$k" TS_BUILD_TAG="$n" "$@"; else run_one "$n" TS_BUILD_TAG="$n" "$@"; fi ) &
  else run_one "$@"; fi
}
runsh() {
  suites+=("$1")
  [[ -n "${NIGHTLY_ONLY:-}" && ! "$1" =~ ${NIGHTLY_ONLY} ]] && return 0
  words_ok runsh "$@" || return 0
  if [[ $PAR -gt 1 ]]; then local n="$1"; shift; ( runsh_one "$n" TS_BUILD_TAG="$n" "$@" ) &
  else runsh_one "$@"; fi
}
# how often the gate on the decoder's clock shut in these logs (rtl/idle_gate.sv prints it; nothing without one): on every PASS line. A suite in which it never
# shut says nothing about the gate; GATE_NEED=n among a suite's variables: fewer is a FAIL (K60-289)
gate_shut() { grep -ahoE "\[idle_gate\] [^ ]+ shut in [0-9]+ of [0-9]+ clocks, [0-9]+ times" "$@" 2>/dev/null | awk '{s += $(NF - 1)} END {if (NR) print s}' || true; }
run_one() {  # name, env..., -- command  (NIGHTLY_ONLY=<regex> runs just the suites whose name matches: reruns after a fix)
  local name="$1" okneed=""; shift
  [[ "$1" == OK_NEED=* ]] && { okneed="${1#OK_NEED=}"; shift; }
  inputs_ok "$name" "$@" || return 0
  local t0=$(date +%s)
  local log="logs/nightly-$tag-$name.log"
  # Every step is capped (NIGHTLY_STEP_TIMEOUT seconds, default 4 h; the longest step, dec_inter, takes ~2.7 h): on
  # 2026-10-31 a hung simulation (test4592, intrabc at the top edge) held argon_features for 10.5 h and the rest of
  # the night with it. SIGINT lets cocotb print what it had; the FAIL line says it was a timeout.
  local step_rc=0 t1
  tok_get "$(expect "$name" -)"; t1=$(date +%s)
  timeout --signal=INT --kill-after=60 "${NIGHTLY_STEP_TIMEOUT:-14400}" env "$@" > "$log" 2>&1 || step_rc=$?
  # a bench of several tests exits 0 and prints an OK line for each test that passed: cocotb's summary line is what
  # says none failed (BUG-43, 2026-12-02: TESTS=3 PASS=2 FAIL=1 with two OK lines was counted PASS)
  grep -qE "TESTS=[0-9]+ PASS=[0-9]+ FAIL=[1-9]" "$log" && step_rc=1
  # OK_NEED=counter:n,.. (the first word after the name, words_ok refuses any other place): what the bench's own OK line must count (tb/features.py, AV1-27)
  if [[ $step_rc -eq 0 && -n "$okneed" ]]; then python3 tb/features.py --ok "$okneed" "$log" > "$log.need" 2>&1 || { step_rc=1; cat "$log.need" >> "$log"; }; rm -f "$log.need"; fi
  local shut need w; shut=$(gate_shut "$log"); need=""; for w in "$@"; do [[ "$w" == GATE_NEED=* ]] && need="${w#GATE_NEED=}"; done
  if [[ $step_rc -eq 0 && -n "$need" && "${shut:-0}" -lt "$need" ]]; then step_rc=1; echo "%Error: the gate on the decoder's clock shut ${shut:-0} times, GATE_NEED=$need" >> "$log"; fi
  local rec_rc=$step_rc; grep -q "OK:" "$log" || rec_rc=1
  local how="ran $(( $(date +%s) - t1 ))s, waited $(( t1 - t0 ))s${shut:+, gate shut ${shut}x}"
  tok_put; record "$name" - $(( $(date +%s) - t1 )) $rec_rc
  if [[ $step_rc -eq 0 ]] && grep -q "OK:" "$log"; then
    printf "PASS %-22s %5ss  %s  %s\n" "$name" "$(( $(date +%s) - t0 ))" "$how" "$(grep -o 'OK: {.*}' "$log" | tail -1 | cut -c1-140)" >> "$out"
  else
    local why
    if [[ $step_rc -eq 124 || $step_rc -eq 137 ]]; then why="TIMEOUT after ${NIGHTLY_STEP_TIMEOUT:-14400}s: $(grep -E '^\[rc\]' "$log" | tail -1 | cut -c1-120)"
    else why=$(grep -m1 'AssertionError\|%Error' "$log" | cut -c1-160); [[ -n "$why" ]] || why=$(grep -oE 'TESTS=[0-9]+ PASS=[0-9]+ FAIL=[1-9][0-9]*' "$log" | tail -1); fi
    printf "FAIL %-22s %5ss  %s  %s\n" "$name" "$(( $(date +%s) - t0 ))" "$how" "$why" >> "$out"
    rc=1
  fi
}
# runsh: like run, but the streams of TS_IVF are split round-robin over NIGHTLY_SHARDS processes (default 4) after one
# build (TS_BUILD_ONLY=1), each shard in its own run directory (TS_TEST_DIR). The suites that loop over many streams
# (dec_inter 3 h, corpus_full_rtl 2 h, argon_features 1 h) were the nightly's wall; 2026-11-07. PASS needs every shard OK.
#   runsh name [SHARDS=n] env... TS_IVF="a,b,c" python tb/runner.py top [test]
# TS_NEED=name:n,.. (tb/features.py): what the suite must have on the frames its RTL ran; run hands it to the bench, runsh adds up
# the shards (a frame that two ranges share counts twice). Every suite made for a feature or a condition has one (AV1-27).
# SPLIT=name (before that list): the list that is cut is that variable's, not TS_IVF's (BAD_CASES: a process a damage case). Each shard
# must then count frames in its OK line, and OK_NEED=counter:n,.. is asked of the sum of the shards' OK lines.
# SHARDS=n: this suite's number of round-robin shards (default NIGHTLY_SHARDS, 4). A stream written "path@a-b" or "path@a-"
# runs in a process of its own with TS_FRAMES=a..b (a- = from a to the stream's end); the other frames of that process are
# decoded by the model only, so a long stream is cut into frame ranges (2026-11-20, WF-18: dec_inter's and dec_host_band's
# longest streams were each over an hour in one process). The model-compare tests take TS_FRAMES (test_dec_inter,
# test_dec_host_inter), and test_dec_top's model-free mode for streams of intra frames only; the ranges of a stream must start at 0, each start at the frame where the one before it ends
# (they overlap by one frame) and end open: checked before the build. "path@n" runs frame n alone, for a suite that wants that frame only. The overlap (2026-11-26, WF-18): the first RTL frame
# of a process runs on what the model left (reference pictures and the motion-field / segment-map / CDF areas packed by
# the testbench, a decoder fresh from reset), not on what the RTL's previous frame left, so the hand-over k-1 -> k is
# exercised only where frame k-1 runs on the RTL in the same process; with the overlap every consecutive pair does.
runsh_one() {
  local name="$1"; shift
  inputs_ok "$name" "$@" || return 0
  local t0=$(date +%s) n=${NIGHTLY_SHARDS:-4} envs=() ivf="" need="" cmd=() split=TS_IVF okneed=""
  while [[ $# -gt 0 ]]; do case "$1" in SHARDS=*) n="${1#SHARDS=}";; SPLIT=*) split="${1#SPLIT=}";; OK_NEED=*) okneed="${1#OK_NEED=}";; "$split"=*) ivf="${1#*=}";; TS_NEED=*) need="${1#TS_NEED=}"; envs+=("$1" TS_NEED_SUM=1);; python) cmd=("$@"); break;; *) envs+=("$1");; esac; shift; done
  IFS=, read -r -a all <<< "$ivf"
  local e p r a b bad="" k
  declare -A nextf=()
  for e in "${all[@]}"; do
    if [[ "$e" == *@* ]]; then
      p=${e%@*}; r=${e##*@}; a=${r%-*}; b=${r#*-}
      [[ "$r" =~ ^[0-9]+$ ]] && continue                            # path@n: that one frame, chosen on purpose
      [[ "$r" =~ ^[0-9]+-[0-9]*$ && "${nextf[$p]:-0}" == "$a" && ( -z "$b" || "$b" -gt "$a" || "$a" -eq 0 ) ]] || bad="$bad $e"
      [[ -n "$b" ]] && nextf[$p]=$b || nextf[$p]=open
    fi
  done
  for k in "${!nextf[@]}"; do [[ "${nextf[$k]}" == open ]] || bad="$bad $k(not open-ended)"; done
  if [[ -n "$bad" ]]; then printf "FAIL %-22s %5ss  frame ranges: %s\n" "$name" 0 "$bad" >> "$out"; rc=1; return; fi
  pool_plan "$n" "${all[@]}"                                       # plan_ivf / plan_frames / plan_key, one per process
  local log="logs/nightly-$tag-$name.log" step_rc=0 first="${all[0]%@*}" t1
  tok_get "$(expect_build "$name" "${plan_key[@]}")"; t1=$(date +%s)
  env "${envs[@]}" "$split=$first" TS_BUILD_ONLY=1 "${cmd[@]}" > "$log" 2>&1 || step_rc=$?
  local waited=$(( t1 - t0 )); echo $(( $(date +%s) - t1 )) > "$pool/ran.$name"
  tok_put; record "$name" b $(( $(date +%s) - t1 )) $step_rc
  if [[ $step_rc -ne 0 ]]; then printf "FAIL %-22s %5ss  build: %s\n" "$name" "$(( $(date +%s) - t0 ))" "$(grep -m1 '%Error' "$log" | cut -c1-140)" >> "$out"; rc=1; return; fi
  local i pids=()
  n=${#plan_ivf[@]}
  for ((i = 0; i < n; i++)); do
    mkdir -p "logs/shards/$tag-$name-$i"
    ( tok_get "$(expect "$name" "${plan_key[i]}")"; t1=$(date +%s)
      timeout --signal=INT --kill-after=60 "${NIGHTLY_STEP_TIMEOUT:-14400}" env "${envs[@]}" "$split=${plan_ivf[i]}" ${plan_frames[i]:+TS_FRAMES=${plan_frames[i]}} TS_TEST_DIR="$PWD/logs/shards/$tag-$name-$i" "${cmd[@]}" > "$log.$i" 2>&1; r=$?
      rec_rc=$r; grep -q "OK:" "$log.$i" || rec_rc=1
      echo $(( $(date +%s) - t1 )) >> "$pool/ran.$name"
      tok_put; record "$name" "${plan_key[i]}" $(( $(date +%s) - t1 )) $rec_rc; exit $r ) &
    pids+=($!); sleep 2
  done
  local fails=0 how oks="" nf total=0 bad failed=""
  for ((i = 0; i < n; i++)); do
    bad=0
    wait "${pids[i]}" || bad=1
    grep -q "OK:" "$log.$i" || bad=1
    nf=$(grep -o 'OK: {.*}' "$log.$i" | tail -1 | grep -oE "'frames': [0-9]+" | grep -oE '[0-9]+')
    [[ ( -n "${plan_frames[i]}" || $split != TS_IVF ) && "${nf:-0}" -eq 0 ]] && bad=1     # a frame range that ran no frame on the RTL is not a pass
    fails=$((fails + bad))                                         # a shard counts once ("29 of 17 shards failed", 2026-11-26)
    [[ $bad -eq 1 ]] && failed="$failed,$i${plan_frames[i]:+@${plan_frames[i]%%,*}-${plan_frames[i]##*,}}"
    oks="$oks $i:${nf:-FAIL}"; total=$((total + ${nf:-0}))
  done
  how=$(awk -v w="$waited" '{s += $1; if ($1 > m) m = $1} END {printf "ran %ds in %d processes, longest %ds, waited %ds", s, NR, m, w}' "$pool/ran.$name")
  local shut; shut=$(gate_shut $(for ((i = 0; i < n; i++)); do echo "$log.$i"; done)); how="$how${shut:+, gate shut ${shut}x}"
  local short=""
  if [[ $fails -eq 0 && -n "$need" ]]; then short=$(python3 tb/features.py "$need" $(for ((i = 0; i < n; i++)); do echo "$log.$i"; done) 2>&1) || { fails=1; failed="the sum"; [[ -n "$short" ]] || short="tb/features.py failed"; echo "$short" >> "$log"; }; fi
  if [[ $fails -eq 0 && -n "$okneed" ]]; then short=$(python3 tb/features.py --ok "$okneed" $(for ((i = 0; i < n; i++)); do echo "$log.$i"; done) 2>&1) || { fails=1; failed="the sum"; [[ -n "$short" ]] || short="tb/features.py failed"; echo "$short" >> "$log"; }; fi
  if [[ $fails -eq 0 ]]; then printf "PASS %-22s %5ss  %s  OK: %d shards, frames per shard:%s (%d frames)\n" "$name" "$(( $(date +%s) - t0 ))" "$how" "$n" "$oks" "$total" >> "$out"
  else local why; why=$(grep -h -m1 'AssertionError\|%Error\|fatal' "$log".[0-9]* | head -1 | cut -c1-150); [[ -z "$short" ]] || why=$(tail -1 <<< "$short" | cut -c1-300); printf "FAIL %-22s %5ss  %s  %d of %d shards failed (%s): %s\n" "$name" "$(( $(date +%s) - t0 ))" "$how" "$fails" "$n" "${failed#,}" "$why" >> "$out"; rc=1; fi
}
ARGON=$PWD/streams/argon/profile0_core/streams
# identifiers used before their declaration: Verilator accepts them, Vivado makes implicit 1-bit nets (2026-11-09: mc_filt's
# v_hold was tied to 0 in three netlists while every suite and gate rung passed)
run decl_order         bash -c 'python3 tools/check_decl_order.py rtl/*.sv && echo "OK: {decl_order: clean}" || { echo "%Error: identifiers used before their declaration"; exit 1; }'
# no division or modulo by a signal in the image, in the chip or in the bridge to the DDR4 controller: Vivado builds the divider in one clock, yosys and the simulators say nothing (BUG-111, WF-116)
run dividers           OK_NEED=configs:4,waived:2 bash tools/check_dividers.sh build/check_dividers
run size_casts         bash -c 'python3 tools/check_casts.py --test && python3 tools/check_casts.py rtl/*.sv && echo "OK: {size_casts: clean}" || { echo "%Error: a size cast that a reader may take for something else (tools/check_casts.py)"; exit 1; }'   # the RTL's second reading, sv2v (K60-293)
# a read past an array's end or a division by 0 has an open result, and the chip's front end need not choose what the simulation did: each such place is judged in tools/open_reads.tsv (BUG-121)
run open_reads         bash -c 'python3 tools/check_open_reads.py --test && python3 tools/check_open_reads.py && echo "OK: {open_reads: clean}" || { echo "%Error: a read past an array or a division that nobody has judged (tools/check_open_reads.py)"; exit 1; }'
run reset_check        bash -c 'python3 tools/reset_check.py --test && python3 tools/reset_check.py && echo "OK: {reset_check: clean}" || { echo "%Error: a valid, busy, state or pending without a reset (rtl/reset_waivers.txt)"; exit 1; }'   # BUG-103
# the one list of RTL files (fpga/u200/build.sh) is whole, and a missing or doubled file is caught (WF-106)
run rtl_files          bash -c 'tools/rtl_files_test.sh || { echo "%Error: the list of RTL files"; exit 1; }'
run nightly_inputs     bash -c 'tools/nightly_inputs_test.sh || { echo "%Error: tools/nightly_inputs.sh"; exit 1; }'
# a suite whose minimum is not met fails, in every form a minimum has, and a word nobody reads is refused (until 2027-01-01 four suites' OK_NEED was never asked)
run nightly_need       bash -c 'tools/nightly_need_test.sh || { echo "%Error: a minimum that is not met passes"; exit 1; }'
run runner_rc          bash -c 'tools/runner_rc_test.sh || { echo "%Error: tb/runner.py: exit status"; exit 1; }'
# one build folder, one user: a second run stops and names the first (WF-109)
run build_lock         OK_NEED=build_lock:11 bash -c 'tools/build_lock_test.sh || { echo "%Error: tb/build_lock.py"; exit 1; }'
run batch_stop         bash -c 'tools/batch_stop_test.sh || { echo "%Error: bin/batch.sh stop-nightly"; exit 1; }'
run head_start         bash -c 'python3 tools/head_start.py --selftest || { echo "%Error: tools/head_start.py"; exit 1; }'
# what compares two nights' counters finds one planted at 0, and is not taken in by a reworded line (WF-111)
run suite_counts       OK_NEED=suite_counts:10 bash -c 'python3 tools/suite_counts.py --selftest || { echo "%Error: tools/suite_counts.py"; exit 1; }'
# the boundary lines' upscaler keeps ahead of the picture lines' in every picture; NL of both from the RTL, chroma at NL = 4 as the planted fault (K60-292)
run boundary_room      OK_NEED=room_luma:1,room_chroma:1 python3 tools/boundary_room.py --selftest
run perf_names         bash -c 'python3 tools/check_perf_names.py && echo "OK: {perf_names: match}" || { echo "%Error: host_regs state names differ from recon_top enums"; exit 1; }'
# the loop-restoration record queues of the tile engines never overflow: a proof on the RTL text, and a stress bench (K60-242)
run lr_queue           bash -c 'python3 tb/formal/lr_queue.py build/lr_queue'
run ev_store_drain     bash -c 'python3 tb/formal/ev_store_drain.py build/ev_store_drain'   # the engines' deep store never overflows and a transform record that waits is always taken: proved for any time, small depths (K60-291)
run rec_fifo_head      bash -c 'python3 tb/formal/rec_fifo_head.py build/rec_fifo_head'   # the event queue's head registers are the entry at the head: proved for any stream, tile starts and resets at any time (K60-317)
run add_clip           bash -c 'python3 tb/formal/add_clip.py build/add_clip'   # prediction + residual clipped (px_pkg::add_clip) is the wide sum with its two comparisons, for every input (K60-317)
run dq_clip            bash -c 'python3 tb/formal/dq_clip.py build/dq_clip'   # a dequantised coefficient clipped (px_pkg::dq_clip) is the absolute value, shifted, with its two comparisons, for every input (K60-317)
run pic_slots          bash -c 'python3 tb/formal/pic_slots.py build/pic_slots'   # why one port is enough for the ring of the final picture: the slots' books in the RTL, proved for any time (K60-266)
run strip_slots bash -c 'python3 tb/formal/strip_slots.py build/strip_slots'   # the final picture by slots of a superblock column: no slot lost, no strip early, no standstill, any order (K60-266)
run fi_near_end        python3 tb/formal/fi_near_end.py   # why a term of ipred's near_end for filter-intra changes nothing (K60-274, fault nearlyfi)
# the intra predictor vs tb/intra_model.py: every mode, size, angle, 8/10 bit, edge filter / upsampling, groups placed in
# the run of 16 samples, each block held to the R_IP_W rule of tools/recon_candidates/ip/built_ip<lanes>.json (K60-172;
# the bench was in no suite until 2026-12-05). _ip8: the eight-lane build (IP_LANES = 8)
# 3,000 blocks a build and test, in seeds that run beside each other (one run took 168 and 119 s, AV1-30)
run ipred_unit             IPRED_ITERS=750 IPRED_SEED=1 python tb/runner.py ipred
run ipred_unit_seed3       IPRED_ITERS=750 IPRED_SEED=3 python tb/runner.py ipred
run ipred_unit_seed4       IPRED_ITERS=750 IPRED_SEED=4 python tb/runner.py ipred
run ipred_unit_seed5       IPRED_ITERS=750 IPRED_SEED=5 python tb/runner.py ipred
run ipred_unit_ip8         IP_LANES=8 IPRED_ITERS=1000 IPRED_SEED=2 python tb/runner.py ipred
run ipred_unit_ip8_seed6   IP_LANES=8 IPRED_ITERS=1000 IPRED_SEED=6 python tb/runner.py ipred
run ipred_unit_ip8_seed7   IP_LANES=8 IPRED_ITERS=1000 IPRED_SEED=7 python tb/runner.py ipred
run warp_setup_unit   OK_NEED=local_valid:3000,sums_valid:1000,singular:400,global_valid:1200,edge_valid:450,wild:800,resets:250 WS_ITERS=10000 python tb/runner.py warp_setup   # warp parameters and shear vs tb/recon_model.py, local and global (the bench was in no suite until K60-183)
run warp_strip_unit   OK_NEED=fit:4000,outside:700 python tb/runner.py warp_strip   # the patch and the size of a warped strip against the specification's positions, matrices at and over the 64 x 64 limit (K60-275)
run cfl_unit           CFL_ITERS=400 python tb/runner.py cfl   # chroma from luma vs tb/intra_model.py
run cfl_unit_el8       CFL_LANES=8 CFL_ITERS=400 python tb/runner.py cfl   # the 8-pixel emit (rtl/cfl.sv EL = 8; the decoder builds 4)
run itx2d_unit         ITX2D_ITERS=12 python tb/runner.py itx2d   # the 2D inverse transform vs the spec model, all 19 sizes; every block's clocks vs the cost rule of tools/recon_whatif.py (K60-135; the bench was in no suite before)
# ITX_UNROLL = 1 (K60-165): the unrolled engine (rtl/itx_unr.sv, generated by tools/gen_itx_unr.py), a vector a clock.
# itx_unr_gen: the generator's own check and the file in git against its output; itx_unr_unit: the engine alone, back-to-back
# vectors; itx2d_unit_unroll: the 2D block with it, clocks vs tools/recon_candidates/itx/f2_rtl_itx2d_short.json (K60-218),
# the residual of a block read while the next one is loaded and transformed;
# _seed2: other random blocks (until 12 bits went, K60-247, these three ran a word width of their own)
run itx_unr_gen        bash -c 'python3 tools/gen_itx_unr.py --check && python3 tools/gen_itx_unr.py | cmp - rtl/itx_unr.sv && echo "OK: {itx_unr: generated file matches}" || { echo "%Error: rtl/itx_unr.sv is not what tools/gen_itx_unr.py emits, or its check failed"; exit 1; }'
run itx_unr_unit       python tb/runner.py itx_unr
run itx_unr_unit_seed2 ITX_FUZZ_SEED=2 python tb/runner.py itx_unr
run itx2d_unit_unroll  ITX_UNROLL=1 ITX2D_ITERS=12 python tb/runner.py itx2d
run itx2d_unit_unroll_seed2 ITX_UNROLL=1 ITX2D_ITERS=12 ITX2D_SEED=2 python tb/runner.py itx2d
run itx2d_unit_seed2   ITX2D_ITERS=12 ITX2D_SEED=2 python tb/runner.py itx2d
# a copy of itx2d's `col` (rtl/copy_ff.sv, K60-305) that stays at 0 ends the run by itx2d's own check, in both engines
run itx2d_copy         bash -c 'n=0; for u in 0 1; do for k in 1 2; do ITX_UNROLL=$u ITX2D_ITERS=1 TS_PLUSARGS=+copy_lost=$k python tb/runner.py itx2d > logs/itx2d-copy.txt 2>&1 && { echo "FAIL: copy $k lost and the run went on"; exit 1; }; grep -q "itx2d: a copy of col differs" logs/itx2d-copy.txt || { echo "FAIL: copy $k: another end:"; tail -5 logs/itx2d-copy.txt; exit 1; }; n=$((n + 1)); done; done; echo "OK: {copies: $n}"'
run lf_edge_unit       OK_NEED=on:10000,param_sets:48,size16:3000,size8:4000,size4:1600 TS_SEEDS=2,3,7,8,20,47,70 TS_W=192 TS_H=160 python tb/runner.py lf_edge   # the deblocking edge decision (apply, size, strength) vs lf_model, every position of every plane
run lf_edge_inter      OK_NEED=on:15000,inter_positions:17000,size16:1700,size8:400,size4:2000 TS_LF_VEC="$PWD/tb/vectors/lf_edge_inter" python tb/runner.py lf_edge   # six inter frames of our own streams (tools/gen_filter_vectors.py): reference and mode deltas, the skip-and-inter rule
run lf_filt_chroma     OK_NEED=chroma6:3600,narrow_hev:3200 LFF_PIPE=1 LF_CHROMA_ONLY=1 python tb/runner.py lf_filt   # the chroma-only build (LUMA = 0)
run lf_stream_chroma   OK_NEED=filtered:40000 LF_CHROMA_ONLY=1 TS_SEEDS=2,3,7,20,47,70 TS_W=192 TS_H=160 python tb/runner.py lf_stream   # the chroma-only stage on the chroma planes
run lf_stream_short    OK_NEED=filtered:70000 TS_SEEDS=2,3,7,20,47 TS_W=192 TS_H=136 python tb/runner.py lf_stream   # a last band of two luma block rows (one chroma row in 4:2:0): bands shorter than the stage's pipeline
run lf_stage_short     OK_NEED=filtered:12000 TS_SEEDS=2,3,7,20 TS_W=176 TS_H=136 python tb/runner.py lf_stage_tb_top test_lf_stage
run lf_stage_unit      OK_NEED=filtered:25000 TS_SEEDS=2,3,7,20,47,70 TS_W=192 TS_H=160 python tb/runner.py lf_stage_tb_top test_lf_stage   # mi_store + lf_feed + lf_edge + lf_stream vs lf_model: the deblock stage with nothing supplied but what the decoder has
run cdef_dir_unit      OK_NEED=blocks:4000,var0:300 python tb/runner.py cdef_dir         # the CDEF direction search of the streaming chain vs cdef_model
# the simulation's frame memory against a Python picture (tb/test_frame_mem.py), its ports 16 samples wide too (K60-139)
run frame_mem_model    FBX=9 FBY=9 FM_ITERS=20000 FM_SEED=3 python tb/runner.py frame_mem test_frame_mem
run cdef_stream_unit   OK_NEED=changed:90000,chroma_runs:8 TS_IVF="$PWD/streams/synth/natural_lf_cdef_8bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf,$PWD/streams/synth/screen_8bit.ivf,$PWD/streams/synth/synth_8bit.ivf" python tb/runner.py cdef_stream   # the streaming CDEF stage (luma) vs cdef_model, band by band
run cdef_stream_inter  OK_NEED=changed:140000,skipped8:900 TS_CDEF_VEC="$PWD/tb/vectors/cdef_stream_inter" python tb/runner.py cdef_stream   # six inter frames of our own streams (tools/gen_filter_vectors.py): unfiltered blocks
run cdef_stream_fmt    OK_NEED=changed:24000,chroma_runs:14,dark_frames:1 TS_SEEDS=3,23,228,43,299 TS_W=128 TS_H=96 python tb/runner.py cdef_stream   # generated 4:4:4 and 4:2:2 frames where CDEF changes the chroma planes (8 / 10 bit)
run cdef_stream_nl4  OK_NEED=changed:16000,chroma_runs:14 CDEF_NL=4 TS_SEEDS=3,23,228,43,299 TS_W=128 TS_H=96 python tb/runner.py cdef_stream   # the chroma planes' 4-lane build (K60-146): 4:2:2 at full rate, 4:4:4 lines in two halves
run cdef_stream_444   OK_NEED=changed:17000,chroma_runs:12 CDEF_NL=4 TS_FMT=444 TS_SEEDS=3,5,8,11,23 TS_W=132 TS_H=100 python tb/runner.py cdef_stream   # the same on 4:4:4 frames only (33 4x4 columns: a right half outside the plane)
run cdef_stream_real4 OK_NEED=changed:19000,chroma_runs:6 CDEF_NL=4 TS_IVF="$PWD/streams/synth/natural_lf_cdef_8bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf,$PWD/streams/synth/screen_8bit.ivf" python tb/runner.py cdef_stream   # 4:2:0 chroma of real streams
run cdef_str_unit      OK_NEED=pri0:10000,sec4:3000 python tb/runner.py cdef_str         # the CDEF block parameters (direction, strengths, shifts) vs cdef_model
run cdef_row_unit      OK_NEED=changed:9000,pri0:75,sec0:500 python tb/runner.py cdef_row         # the CDEF line filter (8 lanes) of the streaming chain vs cdef_model
run cdef_row_4         OK_NEED=changed:17000,pri0:80,sec0:500 CR_N=4 python tb/runner.py cdef_row   # the 4-lane build (4:2:0 chroma lines)
run fc_rstore_unit     OK_NEED=taken_back:10000,wide_with_lane:180,rc_killed:5000 python tb/runner.py fc_rstore        # the chain's row store (superblock slots, a mirror of reconstruction's writes) vs a plain picture: lane writes, slots given to new superblocks, three readers
run fc_rstore_whole    RS_SUB=0 RS_WHOLE=1 python tb/runner.py fc_rstore        # the same as the builds without a frame window have it: a slot for every superblock, 4:4:4 and 4:2:2 too
# the final picture's ring of single-port memories and the books of its slots (rtl/pic_ring.sv, rtl/pic_slots.sv, K60-265, K60-266) with a made-up filter chain
# and flush: pictures of any width, height, colour and super-resolution, strips of 512 and 128, the fewest slots that do (6 and 8, tb/formal/strip_slots.py),
# superblocks of 64 alone. _fatal: one clock that breaks the rules must end the simulation, in the RTL's own words
for c in "512 PR_SEED=1" "4k FBX=12 PR_N=25 PR_SEED=6" "few FB2_SLOTS=8 PR_SEED=4" "128 FL_STRIP=128 FB2_SLOTS=6 PR_N=40 PR_SEED=3" "64 PR_SB128=0 PR_SEED=5"; do
  run pic_ring_${c%% *} OK_NEED=reads:50000,both:10000,same_plane:5000,held:50000,full:3,clash:60 TS_PLUSARGS=+ring_clash_go TS_BUILD_TAG=pr_${c%% *} ${c#* } python tb/runner.py pic_ring
done
run pic_ring_fatal     RING_FATAL=1 PR_N=2 TS_BUILD_TAG=pr_fatal L=logs/pic-ring-fatal.txt bash -c 'python tb/runner.py pic_ring > $L 2>&1; rc=$?; grep -q "RING_FATAL: the clash comes now" $L && grep -q "read (line .*) and written (line .*) in one clock: one port is not enough" $L && ! grep -q "NO STOP" $L && [ $rc != 0 ] && echo "OK: {stopped: 1}"'
run sr_stream_unit     OK_NEED=geometries:600,corners:20,slow:20,samples:250000,bypass:10,empty:20,wide:10,busy:200000 SR_NL=4 SR_BANDS=200 python tb/runner.py sr_stream   # super-resolution for the chain (line segments upscaled column by column) vs superres_model: every denominator, both segment widths, back-pressure
run sr_stream_nl2      OK_NEED=geometries:600,corners:20,slow:20,samples:230000,bypass:10,empty:20,wide:10,busy:200000 SR_NL=2 SR_BANDS=200 SR_SEED=3 python tb/runner.py sr_stream   # a chroma plane's upscaler: two samples a clock
run sr_stream_nl1      OK_NEED=geometries:600,corners:20,slow:20,samples:230000,bypass:10,empty:20,wide:10,busy:200000 SR_NL=1 SR_BANDS=200 SR_SEED=4 python tb/runner.py sr_stream   # the upscaler of the boundary lines: one sample a clock
run sr_stream_wide     OK_NEED=geometries:600,samples:230000,busy:200000 SR_NL=4 SR_WIDE=3840 SR_BANDS=48 SR_SEED=5 python tb/runner.py sr_stream   # pictures up to 3,840 samples wide
run sr_stream_widths   OK_NEED=geometries:37552 SR_GEOM=all SR_NL=2 SR_BANDS=60 SR_SEED=6 python tb/runner.py sr_stream   # the step and the first position of every pair of plane widths up to 4,096
run sr_stream_faults   OK_NEED=faults_seen:3 bash tools/sr_stream_faults.sh build/sr_stream_faults   # its own checks: a tag that changes between columns, a word used that was written while it was read (BUG-115)
run collide_faults     OK_NEED=faults_seen:10 bash tools/collide_faults.sh build/collide_faults   # a word read in the clock of its write, one mistake a memory whose order hangs on two units, and boundary lines that come late (K60-311)
run fc_plane_sr        OK_NEED=sr_frames:8,by_lr:800,by_cdef:330 FC_SR=1 TS_SEEDS=3,5,7,403,11,13,41,42,218 python tb/runner.py fc_plane_tb_top test_fc_plane   # one plane of the chain on frames taken as super-resolution frames (a denominator and fresh restoration units drawn per frame)
run fc_top_sr          OK_NEED=sr_frames:8,by_lr:800,by_cdef:230,mono:1 FC_SR=1 TS_SEEDS=2,3,4,5,254,7,8,278,218 python tb/runner.py fc_top_tb_top test_fc_top
run fc_top_sr_odd      OK_NEED=sr_frames:6,by_lr:800,by_cdef:480 FC_SR=1 TS_SEEDS=41,42,43,44,45,46 TS_W=133 TS_H=99 python tb/runner.py fc_top_tb_top test_fc_top
run fc_plane_unit      OK_NEED=by_lf:180,by_cdef:240,by_lr:100 TS_SEEDS=3,5,7,403,11,13,218 python tb/runner.py fc_plane_tb_top test_fc_plane   # one plane of the chain (deblock -> CDEF -> restoration, mi_store + block memory) vs the three models, and with deblocking and CDEF switched off
run fc_plane_odd       OK_NEED=by_lf:500,by_cdef:600,by_lr:240 TS_SEEDS=41,42,43,44,45,46,47,48 TS_W=133 TS_H=99 python tb/runner.py fc_plane_tb_top test_fc_plane   # odd picture sizes: plane and unit rounding, 4:2:0 chroma restoration
run fc_plane_real      OK_NEED=by_lf:390,by_cdef:600,by_lr:430 TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_8bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf,$PWD/streams/synth/screen_8bit.ivf,$PWD/streams/synth/synth_8bit.ivf" python tb/runner.py fc_plane_tb_top test_fc_plane
run fc_top_unit        OK_NEED=by_lf:180,by_cdef:260,chroma_by_cdef:140,by_lr:120,mono:1 TS_SEEDS=2,3,4,5,254,7,8,278,226,11,12,13,201 python tb/runner.py fc_top_tb_top test_fc_top   # the chain for all planes at once (luma's CDEF directions handed to chroma inside) vs the three models
run fc_top_hold        OK_NEED=by_lf:180,by_cdef:260,by_lr:120 TS_PLUSARGS=+bk_rand=1 TS_SEEDS=2,3,4,5,254,7,8,278,226,11,12,13,201 python tb/runner.py fc_top_tb_top test_fc_top   # the same with the chain's reads paused at random, as the block copy loader does (K60-255)
run fc_top_odd         OK_NEED=by_lf:500,by_cdef:600,by_lr:240 TS_SEEDS=41,42,43,44,45,46,47,48 TS_W=133 TS_H=99 python tb/runner.py fc_top_tb_top test_fc_top
run fc_top_real        OK_NEED=by_lf:780,by_cdef:800,by_lr:430 TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_8bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf,$PWD/streams/synth/natural_lf_cdef_8bit.ivf,$PWD/streams/synth/screen_8bit.ivf,$PWD/streams/synth/synth_8bit.ivf,$PWD/streams/synth/natural_lf_only_8bit.ivf" python tb/runner.py fc_top_tb_top test_fc_top
run lr_wiener_unit     OK_NEED=changed:2700,extreme:160,stripe_edge:40 python tb/runner.py lr_wiener_tb_top test_lr_wiener   # the Wiener line modules (8 lanes) of the streaming chain vs lr_model
run lr_wiener_4        OK_NEED=changed:2600,extreme:160,stripe_edge:40 LW_N=4 python tb/runner.py lr_wiener_tb_top test_lr_wiener
run lr_wiener_chroma   OK_NEED=changed:2700,extreme:160,stripe_edge:40 LW_CHROMA=1 python tb/runner.py lr_wiener_tb_top test_lr_wiener   # the chroma planes' build: no outermost tap
run lr_sgr_ab_unit     OK_NEED=a2_1:3900,a2_256:2600,p_floor:1100,near_steps:1500,resets:200 python tb/runner.py lr_sgr_ab        # a2 / b2 of a self-guided box position vs lr_model (20,000 fuzzed boxes)
run lr_stage_unit      OK_NEED=units_w:95,units_s:70,units_n:35,end_below_stripe:20 LS_ITERS=46 LS_SEED=2364 python tb/runner.py lr_stage_tb_top test_lr_stream   # the same stage with its boundary line store (lr_bstore) fed the deblock stage's blocks
run lr_stream_unit     OK_NEED=units_w:70,units_s:60,units_n:30,odd_w:40,odd_h:80,end_below_stripe:25 LS_ITERS=40 LS_SEED=2266 python tb/runner.py lr_stream   # the streaming restoration stage (Wiener, self-guided and no-restoration units) vs lr_model on made-up pictures: stripes, units, borders, bands
run lr_stream_edge     OK_NEED=units_s:180,odd_w:60,odd_h:60,end_below_stripe:20 LS_EDGE=1 LS_TYPES=s LS_ITERS=40 LS_SEED=11 python tb/runner.py lr_stream   # self-guided units on black, white, checkerboards and halves: every parameter set, weights at the ends of their ranges
run lr_stream_reset    OK_NEED=resets:70,resets_in_sgr:25,units_s:90,units_w:30 LS_RESET=1 LS_TYPES=nwsss LS_SEED=21 LS_ITERS=30 python tb/runner.py lr_stream   # every plane behind one that a reset of 1 to 5 clocks cut off
run lr_stream_poweron  OK_NEED=starts:40,starts_sgr:25 python tb/lr_poweron.py   # 40 starts from random register values and a reset of one clock: nothing comes out before the plane, its samples and its clocks are right (each reset of lr_stream's self-guided path left out fails it)
run lr_stream_chroma   OK_NEED=units_w:50,units_s:40,units_n:15,end_below_stripe:15 LR_CHROMA=1 LS_FMT=420 LS_SEED=5 LS_ITERS=40 python tb/runner.py lr_stream   # the 4:2:0 chroma planes' build (SUB = 1: four samples a segment, 5 clocks a row)
run lr_stream_c444     OK_NEED=units_w:50,units_s:35,units_n:12,end_below_stripe:10 LR_CHROMA=2 LS_SEED=9 LS_ITERS=40 python tb/runner.py lr_stream   # the chroma build that takes every format (LUMA = 0, SUB = 0)
run lr_rate_luma       OK_NEED=cases:20,self_guided_lines:138240 python tb/runner.py lr_stream test_lr_rate   # clocks a line by kind of unit, with limits (K60-32)
run lr_rate_chroma     OK_NEED=cases:10,self_guided_lines:46080 LR_CHROMA=1 python tb/runner.py lr_stream test_lr_rate
run lr_stream_wide     OK_NEED=cases:20,self_guided_lines:18000,far_sgr_lines:6000 LR_LIMITS=0 LR_W=4096 LR_H=8 python tb/runner.py lr_stream test_lr_rate   # a plane of 4,096 samples, 8 rows: the high bits of the column number (K60-32)
run lf_filt_unit       OK_NEED=luma14:900,luma8:1600,chroma6:1200,narrow_hev:3100 python tb/runner.py lf_filt          # the deblocking sample filter of the streaming chain vs lf_model (one line across an edge)
run lf_filt_pipe       OK_NEED=luma14:900,luma8:1600,chroma6:1200,narrow_hev:3100 LFF_PIPE=1 python tb/runner.py lf_filt   # the same filter in its two-stage form (PIPE = 1): outputs from the stage registers alone
run lf_stream_unit     OK_NEED=filtered:100000,param_sets:32 TS_SEEDS=2,3,7,8,9,10,212,47,70 TS_W=192 TS_H=160 python tb/runner.py lf_stream   # the streaming deblock stage vs lf_model, band by band (seeds 7, 20, 47, 70: samples that depend on the last column's vertical edge)
run edge_line_unit     OK_NEED=wide:1900,lane:3600,idle_last:2100 python tb/runner.py edge_line        # the unfiltered last-line copy (intra edge reads; LF a row earlier) vs a model
run ibc_fetch_unit     OK_NEED=half:360,back_to_back:1300,busy_waits:3800,resets:450 python tb/runner.py ibc_fetch        # the block copy loader vs a plain picture: words, columns, reads a row, requests back to back (K60-255)
run chip_floor_check   bash -c 'python3 tools/chip_floor_check.py && echo "OK: {chip_floor: the plan holds its parts}" || { echo "%Error: the top floorplan does not hold its parts (synth/chip/floor)"; exit 1; }'
run chip_text_lines    OK_NEED=modules:3,edits:15 python3 tools/chip_repeat_check.py lines --jobs 1   # the chip flow's text of a module hangs on its circuit, not on line numbers: comment lines and split lines give the same netlist, one gate more another (K60-309)
run bench_memory       bash -c 'python3 tools/pages_check.py && echo "OK: {pages: as a dict}" || { echo "%Error: tb/axi_mem.py Pages differs from a dict"; exit 1; }'
run ref_fetch_unit     OK_NEED=units:400,accept_early:20 python tb/runner.py ref_fetch        # the reference fetch engine vs the model: requests, rows, patch words (in no suite until 2026-11-28)
run mc_filt_unit       OK_NEED=single:35,avg:15,dist:25,scaled:25,warp:30,pair:20 python tb/runner.py mc_filt          # the motion-compensation filter vs the model: fuzz + back-to-back (overlapped) runs
# scaled runs, whose vertical pass keeps its rows (K60-300): rows read between two output rows, clocks of every run, words held back; and the mistakes that must show
run mc_rows_unit       OK_NEED=scaled:150,s32x32:100,w32_step64:3,w32_step2048:3,h32_step64:3,h32_step2048:3,across_only:10,trimmed:10,warp:5,parked:60,rows0:2500,rows1:5000,rows2:2000,one_window:16,still_both:1000,still_read:1000,still_row:200,parked_no_read:500 MR_ITERS=3 HW8=2 python tb/runner.py mc_filt test_mc_rows
run mc_rows_unit_quads OK_NEED=scaled:150,s32x32:100,w32_step64:3,w32_step2048:3,h32_step64:3,h32_step2048:3,across_only:10,trimmed:10,warp:5,parked:60,rows0:2500,rows1:5000,rows2:2000,one_window:16,still_both:1000,still_read:1000,still_row:200,parked_no_read:500 HELD_JUNK=1 MR_ITERS=3 MR_SEED=3 python tb/runner.py mc_filt test_mc_rows   # four patch words a cycle; registers that hold nothing filled with noise
run mc_rows_faults     OK_NEED=faults_seen:28 HW8=2 bash tools/mc_rows_faults.sh build/mc_rows_faults
# a prediction lane (its own fetch + filter, strip FIFO, run queue, writer) vs the model with the picture in the AXI memory:
# chasing runs behind the real fetch writer, warp and scaled runs, 8-bit and 16-bit samples (K60-153; the lane had no bench)
run mc_lane_unit       OK_NEED=single:80,avg:40,dist:40,scaled:23,warp:28,bd8:10,bd10:9 python tb/runner.py mc_lane
# HW8 = 2 (K60-153, K60-94): eight patch words a cycle from the fetch writer, through the patch store and the horizontal pass.
# _far: fetch windows far outside the picture (every lane clamps); _lat: a memory that answers 32 clocks late with 16 reads
# in flight, so the writer runs at its full rate and the filter chases it; dec_host_inter_hw8: the card's form with the
# parameter passed down (inter streams, OBMC: the shared patch port of recon_top's own lane)
run ref_fetch_hw8      OK_NEED=units:400,accept_early:20 HW8=2 python tb/runner.py ref_fetch
run ref_fetch_hw8_far  OK_NEED=units:400,accept_early:20 HW8=2 RF_FAR=1 python tb/runner.py ref_fetch
run mc_filt_hw8        OK_NEED=single:35,avg:15,dist:25,scaled:25,warp:30,pair:20 HW8=2 python tb/runner.py mc_filt
run mc_lane_hw8        OK_NEED=single:80,avg:40,dist:40,scaled:23,warp:28,bd8:10,bd10:9 HW8=2 python tb/runner.py mc_lane
run mc_lane_hw8_lat    OK_NEED=single:80,avg:40,dist:40,scaled:23,warp:28,bd8:10,bd10:9 HW8=2 TS_AXI_LAT=32 TS_AXI_OUT=16 python tb/runner.py mc_lane
run pal_ctx_unit       python tb/runner.py pal_ctx          # the palette colour context (a case analysis since K60-183) vs the specification's procedure, all 2048 inputs
run ev_store_unit      OK_NEED=ev_full:1400,br_full:2500,cut:60,tx_wait_x:15000,tx_wait_due:7000 ES_ITERS=180000 python tb/runner.py ev_store         # the deep event / block-record store: filled, wrapped, every event out in order (K60-202)
run rec_fifo_unit      OK_NEED=take_next:400,clear_next:80,clear_head:40,push_last:1500,full_pop:3000,rst_held:100 RF_ITERS=120000 python tb/runner.py rec_fifo   # the event queue against a list, the coincidences at its head counted (K60-317)
run rec_fifo_unit32    OK_NEED=take_next:100,clear_next:20,clear_head:10,full_pop:500 RF_DEPTH=32 RF_SEED=2 RF_ITERS=120000 python tb/runner.py rec_fifo   # the same at the decoder's depth
run rec_fifo_faults    bash -c 'for f in "1 ev_taken" "2 ev_sb_early" "3 the head.s slot" "4 ev_sb_early"; do TS_PLUSARGS=+hd_fault=${f%% *} python tb/runner.py rec_fifo > logs/rec-fifo-fault${f%% *}.txt 2>&1; grep -q "AssertionError: clock [0-9]*: ${f#* } is" logs/rec-fifo-fault${f%% *}.txt || { echo "%Error: +hd_fault=${f%% *} was not found"; tail -5 logs/rec-fifo-fault${f%% *}.txt; exit 1; }; done; echo "OK: {rec_fifo_faults: all four found}"'   # a head that misses an early take, an early clear or an arriving event (K60-317)
run pace_cnt_unit      python tb/runner.py pace_cnt         # the pace counters against a model: every rule, and the clocks a two-stage decoder loses to late bytes (K60-230 / K60-232)
# a block's copy of the frame registers vs a model of dec_host's (docs/chip-registers.md, K60-236), with two tiles an engine and with one;
# dec_host_regprobe: a tap with each block's groups beside a decoding dec_host, compared with its own registers at every start; _late, _bit: one more
# register in the bus of one tap, one wrong bit in one of its registers: each must end the run with the check's message
run reg_tap_unit       python tb/runner.py reg_tap
run reg_tap_unit_tpe1  NL=4 TPE=1 python tb/runner.py reg_tap
run level_window       bash -c 'python3 tools/level_window.py && echo "OK: {level_window: no read finds another level than its own}"'   # coef_rd's 128 places for the levels: every scan table and every number of coefficients (K60-292)
# what may stop a fault run as "the wrapper is wrong", and a caught fault outside the build's own limits, which may not (K60-292)
run fault_controls     OK_NEED=cases:5 python3 tools/fault_run.py --selftest
run fault_benches      OK_NEED=started:30 python tools/fault_run.py --benches 4   # every block's fault run can start: its files read, its bench passes on the netlist (docs/fault-runs.md)
run coef_top_unit      OK_NEED=coefs:3500,all_zero:30,scans:37,waits:7 COEF_TRIALS=25 python tb/runner.py coef_top         # coef_rd with its sequencer and CDF store vs the model's coeffs(), and its coefficient store popped beside the pushes (K60-201; K60-184's reads beside writes until then)
run cdf_wires_unit     OK_NEED=saves:15,given_up:20,stops:100,held:100000,waits:300 python tb/runner.py cdf_wires_tb_top test_cdf_wires   # a CDF row over 64 wires, there and back: gaps, slow writes, saves and rows given up in the middle (K60-264)
run cdf_store_unit     python tb/runner.py cdf_store   # the CDF rows' store, two tiles' copies, against a table (AV1-28)
run ibc_here_unit      python tb/runner.py ibc_here    # where a copy's source is, every distance in superblocks (AV1-28, K60-266)
run mf_band_unit       python tb/runner.py mf_band     # the motion field's band and its projection, against the model (AV1-28)
run msac_unit          python tb/runner.py msac test_msac_fuzz   # the symbol decoder vs the specification's text, as fast as it takes requests (AV1-28; in no suite until then)
run msac_unit_two      TPE=2 python tb/runner.py msac test_msac_fuzz   # and with two tiles in turn
run mv_mem_unit        python tb/runner.py mv_mem           # the motion stores vs a map of the frame: random and directed walks, the fill of a superblock's last block running into the next superblock, tile and row (K60-252)
# the motion field (K60-253): random saved vectors, distances and frame sizes through mf_project and mf_band, every position read
# for every reference and compared with the specification's seven projections (tb/mf_field_tb.sv, 482,356 reads)
run mf_field_unit      OK_NEED=reads:240000 bash -c 'mkdir -p build && verilator --binary --timing -Wno-lint -Wno-fatal -Wno-MULTITOP -DMVW_DEC -DMVW_MFN --top-module mf_field_tb -Mdir build/mf_field rtl/{px_pkg,cdf_map_pkg,tx_tables_pkg,blk_tables_pkg,syn_pkg}.sv tb/mv_win_check.sv rtl/mf_project.sv rtl/mf_band.sv tb/mf_field_tb.sv > /dev/null && build/mf_field/Vmf_field_tb'
run mv_stack_unit      OK_NEED=compound:700,tmv:1900,sb128:600 MVW=1 MVS_SEEDS=200 python tb/runner.py mv_stack_tb test_mv_stack   # find_mv_stack vs tb/tile_model.py on synthetic frames, 5,854 calls; prints clocks a call (the bench was in no suite until K60-209)
run frame_state_w_unit    FSW_SEED=1 python tb/runner.py frame_state_w           # the motion-field / segment-id sideband writer behind a slow DMA: words, rows, the block queue's bound (AV1-22)
run frame_state_w_unit128 SB128=1 FSW_SEED=2 python tb/runner.py frame_state_w
run pic_flush_unit     PF_N=300 PF_RESETS=800 TS_BUILD_TAG=n1 python tb/runner.py pic_flush test_pic_flush   # every byte of random pictures, slow memories, error answers, soft resets (K60-263)
run pic_flush_8bit     PF_PK10=0 PF_SB128=1 PF_N=150 PF_RESETS=300 TS_BUILD_TAG=n2 python tb/runner.py pic_flush test_pic_flush   # the build without packed pictures, 128-line rows
run pic_flush_strip    PF_STRIP=512 PF_SB128=1 PF_N=150 PF_RESETS=300 TS_BUILD_TAG=n3 python tb/runner.py pic_flush test_pic_flush   # strips of 512 columns: every edge, every width of a last strip, every read in its order (K60-266)
run pic_flush_faults   bin/strip_faults.sh build/strip_faults
run slot_ring_faults   SIM_FAST=1 SIM_THREADS=1 bin/slot_ring.sh build/slot_ring   # the whole decoder on the fewest slots that do, one less, and with planted faults (K60-266)
run sb_hold            SIM_FAST=1 SIM_THREADS=1 bin/sb_hold.sh build/sb_hold   # the places of superblocks in the mode-info stores and the row store: the fewest that work, narrow pictures, planted faults (K60-266)
run ibc_where          SIM_FAST=1 SIM_THREADS=1 bin/ibc_where.sh build/ibc_where s512 s512_cp s512_slow hold12 one_deeper   # where a block copy finds its source: wide desktop frames, strips of 512 to 128, slow writes, planted faults (K60-266 step E)
run ibc_where_strips   SIM_FAST=1 SIM_THREADS=1 bin/ibc_where.sh build/ibc_where_strips s256 s128 no_columns carry_lost columns_kept   # the same with narrower strips; in one suite the cases take longer than a step may (4 h)
# the tiles' bytes from DRAM (K60-121, docs/tile-bytes.md; not in the decoder yet): every byte, every read, errors, resets, the buffer given back
run tile_fetch_unit    OK_NEED=corners:500,bytes:180000,writes_refused:8000,bus_errors:120,starts_owed:200,resets:30,junked:250,powers:23,emptied:24,alone:8,dead:8,queue:1,long_bytes:1000000 TF_LONG=1 TS_BUILD_TAG=n1 python tb/runner.py tile_fetch test_tile_fetch
run tile_fetch_4lanes  OK_NEED=corners:500,bytes:120000,bus_errors:80,powers:23,emptied:12,alone:4,dead:4,queue:1 TF_NL=4 TF_BUFW=64 TF_SEED=2 TS_BUILD_TAG=n2 python tb/runner.py tile_fetch test_tile_fetch
run rf_axi_mux_unit    OK_NEED=bursts:12000 python tb/runner.py rf_axi_mux test_rf_axi_mux   # two readers on one port: recon_top without RCH2, and m_axi in dec_host (K60-121)
run axi_rd_guard_unit  python tb/runner.py axi_rd_guard test_axi_rd_guard   # reads offered or in flight at a soft reset (AV1-21)
# The top around dec_host (rtl/openav1_ip.sv, docs/chip-top.md, K60-315): its bench with and without the address windows, the planted faults, a decoder suite through it
run ip_top             OK_NEED=jobs_across_an_edge:200,beats_taken_before_their_address:100,resets_shorter_than_a_clock:50 IP_WIN=1 python tb/runner.py openav1_ip
run ip_top_nowin       IP_WIN=0 python tb/runner.py openav1_ip
run ip_top_faults      OK_NEED=ip_faults:29 bash bin/ip_faults.sh
run dec_host_ip        TS_IP=1 TS_NEED=inter:8,obmc:35,restored:15 RCH2=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_ip_win    TS_IP=win TS_NEED=inter:8,obmc:35,restored:15 RCH2=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run ref_cache_unit     python tb/runner.py ref_cache test_ref_cache         # order, data, misses against a model of the organisation, failed beats, resets (K60-281)
run check_faults_cache  OK_NEED=check_faults:1 bash tools/check_faults.sh cache build/check_faults_cache
run ibc_valid_unit     python tb/runner.py ibc_valid test_ibc_valid   # the block copy vector's rule against the specification's text (AV1-21)
# TS_CLK_MAX: the engine's own clocks over the suite's streams (K60-286: 42,651, 309,957 and, inter, 1,775,017; K60-231: 45,459, 308,399 and, inter, 1,901,475; K60-41: 53,884, 348,723, 2,460,038)
run tile_syntax_plain  TS_NEED=lossless:1,qmatrix:10,restored:5,tile_rows:1 TS_CLK_MAX=44000 TS_SCREEN=0 TS_SEEDS=1,2,3,4,5,6,7,8,9,10,11,12 python tb/runner.py tile_syntax
run tile_syntax_screen TS_NEED=palette:80,restored:10,tile_rows:2 TS_CLK_MAX=312000 TS_SCREEN=1 TS_SEEDS=1,2,3,4,5,241,7,8,9,10,11,12,13,14,15,16,228,18,19,477,21,22,23,24 python tb/runner.py tile_syntax
# the whole decoder: every frame under the frame sequencer, the streaming filter chain behind the tiles (docs/filter-chain.md)
run dec_top_small      TS_NEED=palette:20,sb128:2,lossless:2,tile_rows:1 TS_SEEDS=1,2,3,4,5,254,7,8,278,226,11,12,201 python tb/runner.py dec_top
run dec_top_large      TS_NEED=palette:15,cfl:8,tx64:6,qmatrix:10 TS_SEEDS=101,102,103,104,105,106 TS_W=256 TS_H=160 python tb/runner.py dec_top
# quantiser matrices of three levels, one a plane, in the chip's transform engine: dec_top_large has them in one frame of its six. The seeds are those of 2000 whose blocks change
# the level most often and, in four of them (qm_tiny), follow each other as closely as the dequantiser sees: a 4x4 block of one coefficient, one without any, a 4x4 block of one (K60-317)
run dec_top_qm         TS_NEED=qmatrix:240,qm_level:120,qm_tiny:4,bd8:1,bd10:8 ITX_UNROLL=1 TS_W=128 TS_H=96 TS_SEEDS=610,685,1157,1178,1203,1213,349,838,1088 "TS_FORCE=using_qmatrix=1;qm_y=3;qm_u=9;qm_v=14" python tb/runner.py dec_top
# the header corners the seeds above never draw, on Main-profile frames whose last superblocks are cut by the picture's edges, compared at the final
# picture: quantiser-matrix level 15 (no matrix), matrices with identity transforms, 16x64 / 64x16 dequantisation, chroma from luma, the below-left edge and the edge filter past the picture,
# deblocking on in V and off in U, the lower half of a 128 superblock (docs/mutation-survey.md: each was a one-line fault the generated suites passed)
run dec_top_edge       TS_NEED=qm15:25,qm_identity:15,tx16x64:1,below_left_past:4,edge_past:25,deblock_v_not_u:5,sb128_low:1,qmatrix:25,cfl:3,sb128:1,deblock:5,cdef:9,restored:2 TS_STAGE=lr TS_FMT=420 TS_BD=10 TS_W=88 TS_H=88 TS_SEEDS=46,70,142,4311,5547 "TS_FORCE=using_qmatrix=1;qm_y=3;qm_u=15;qm_v=15;loop_filter_level=[24,16,0,11]" python tb/runner.py dec_top
run dec_top_small_unroll TS_NEED=palette:20,sb128:2,lossless:2 ITX_UNROLL=1 TS_SEEDS=1,2,3,4,5,254,7,8,278,226,11,12,201 python tb/runner.py dec_top   # ITX_UNROLL = 1 (K60-165): the generated frames through the unrolled transform engine
# IP_LANES = 8 (K60-172): the generated frames, and below the card's form on the generated one-frame streams and the
# 10-bit stream, with the eight-lane intra predictor
run dec_top_small_ip8  TS_NEED=palette:20,sb128:2,lossless:2 IP_LANES=8 TS_SEEDS=1,2,3,4,5,254,7,8,278,226,11,12,201 python tb/runner.py dec_top
# generated one-frame streams through the card's configuration and host path (registers, sequencer, picture ring, row
# flush; tb/test_dec_host_inter.py): seeds 7 / 17 / 20 have CDEF + LR, 8 neither, 17 is monochrome; 5 rows at 320 wrap the
# rings; TS_RB: the working CDF store read back through the registers after the tile
run dec_host_gen       TS_NEED=bd8:1,bd10:1,restored:2,cdef:6,palette:10 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_RB=1 TS_SEEDS=7,8,228,20 TS_W=128 TS_H=96 python tb/runner.py dec_host test_dec_host_inter
run dec_host_gen_ip8   TS_NEED=bd8:1,bd10:1,restored:2,cdef:6,palette:10 IP_LANES=8 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_RB=1 TS_SEEDS=7,8,228,20 TS_W=128 TS_H=96 python tb/runner.py dec_host test_dec_host_inter
# the frame-state sideband (AV1-22): switched off, bit 0 of FS_STATUS must still fall; its last write of a frame answered with an error, bit 1 must show it
run dec_host_fsoff     TS_FS_OFF=1 TS_FRAMES=0 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/state_late_8bit.ivf,$PWD/streams/inter/inter2a_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_picberr   TS_PIC_BERR=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_SEEDS=7,20,8 TS_W=128 TS_H=96 python tb/runner.py dec_host test_dec_host_inter   # a picture write answered with an error (K60-263)
# DRAM slower than reconstruction: the ring of fb2 fills, the chain waits for a row, and the flush's reads are refused in 5 of 16 clocks; the counters must show both (K60-263)
run dec_host_flushslow TS_NEED_RING=300 TS_NEED=bd10:1,inter:1,deblock:4 TS_FLUSH_SLOW=1 FL_RDSTALL=5 TS_AXI_HOLD="m_rf_axi_:w=0.5/700" FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 FL_STRIP=128 FB2_SLOTS=4 TS_POOL=10 TE=2 TS_IVF="$PWD/streams/inter/mf_tall_8bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" TS_FRAMES=0,1 python tb/runner.py dec_host test_dec_host_inter   # 8-bit samples, and 10-bit ones in 16
# whole pictures by the registers against the signals, clock for clock (K60-302): slow writes and the chip's hold of 64; a clock that never stops, as on the card,
# behind a slow bus and memory; and a host that forgets the flush, which must be found
CLK_C="SB128=1 TE=2 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_FRAMES=0,1"
CLK_S="$PWD/streams/inter/mf_small_8bit.ivf,$PWD/streams/synth2/big_sb128_tiles_8bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf"
run dec_host_clocks      OK_NEED=clock_exact:8,clock_rows:10,clock_saves:2,clock_tail_most:60000 TS_CLOCKS=1 TS_PLUSARGS=+gate_hold=64 FL_RDSTALL=5 TS_AXI_HOLD="m_rf_axi_:w=0.5/100" $CLK_C TS_IVF="$CLK_S" python tb/runner.py dec_host test_dec_host_inter
run dec_host_clocks_open OK_NEED=clock_frames:8,clock_rows:10,clock_saves:2 TS_CLOCKS=1 TS_PLUSARGS=+gate_open TS_AXIL_GAP=30 TS_AXI_LAT=200 TS_AXI_OUT=16 $CLK_C TS_IVF="$CLK_S" python tb/runner.py dec_host test_dec_host_inter
run dec_host_clocks_bad  TS_CLOCKS=noflush FL_RDSTALL=5 TS_AXI_HOLD="m_rf_axi_:w=0.5/700" $CLK_C TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" bash -c 'python tb/runner.py dec_host test_dec_host_inter > logs/clocks-bad.txt 2>&1; grep -q "the decoder still works on it" logs/clocks-bad.txt && echo "OK: {clocks_bad: the forgotten flush was found}" || { echo "%Error: a host that does not wait for the flush was not found"; tail -5 logs/clocks-bad.txt; exit 1; }'
run dec_host_flushslow_pk10 TS_NEED_RING=300 TS_NEED=bd10:1 PK10=1 TS_FLUSH_SLOW=1 FL_RDSTALL=5 TS_AXI_HOLD="m_rf_axi_:w=0.5/400" FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 FL_STRIP=128 FB2_SLOTS=4 TS_POOL=10 TE=2 TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" TS_FRAMES=0 python tb/runner.py dec_host test_dec_host_inter   # packed, 51 samples a beat
# a memory that takes a burst's address only once it sees the burst's data, or has taken one beat, two or all of them, as AXI allows: pictures, motion vectors,
# segment ids and CDF rows (until 2026-12-31 no beat was offered before its address was taken: a standstill). The same during a soft reset: dec_host_quit
run dec_host_aw_wait   OK_NEED=aw_late:1000,frames:3,sv_frames:2 TS_AXI_AW=wait HW8=2 RCH2=1 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TS_FRAMES=0,1 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_aw_first  OK_NEED=aw_late:1000,frames:3,sv_frames:2 TS_AXI_AW=first HW8=2 RCH2=1 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TS_FRAMES=0,1 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_fsberr    TS_FS_BERR=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_SEEDS=7,20,8 TS_W=128 TS_H=96 python tb/runner.py dec_host test_dec_host_inter
run dec_host_svberr    TS_SV_BERR=0 TS_FRAMES=0,1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter   # a failed CDF save: ERR bit 9 goes with the next frame start and stays away (AV1-21)
# the sideband far behind reconstruction (BUG-83): 128x640, large flat blocks and a few small moving ones, write responses 1 to 200
# clocks late, the card's fetchers and transform engine; with the block queue's old threshold it stops at 9 entries of 8 in frame 1
run dec_host_statelate TS_NEED=wait_state:1000 TS_AXI_HOLD=m_axi_:b=1/200 TS_FRAMES=0,1 TS_AXI_STALL=0 ITX_UNROLL=1 REF_RING=16 HW8=2 RCH2=1 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/state_late_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# seed 57 took seed 32's place (AV1-27): that one has two tile columns, which one engine does not take, so only the model decoded it
run dec_host_gen_tall  TS_NEED=frames:2,restored:4,cdef:9 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_SEEDS=28,57 TS_W=128 TS_H=320 python tb/runner.py dec_host test_dec_host_inter
# two superblocks between reconstruction and the filter chain, the fewest that can work, where the chip has 16: the chain is slowed down, so that starts and early blocks are held (docs/column-chain.md section 9, K60-266; planted faults: bin/sb_hold.sh)
run dec_host_hold2     TS_PLUSARGS=+bk_slow=13 SB_HOLD=2 TS_NEED_HOLD=2 TS_PERF_RECON=1 FBX=10 FBY=10 ITX_LANES=2 ITX_UNROLL=1 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 SB128=1 TE=2 TPE=2 HW8=2 RCH2=1 PK10=1 REF_RING=8 TS_POOL=10 TS_FRAMES=0,1 TS_IVF="$PWD/streams/inter/inter_10bit.ivf,$PWD/streams/synth2/big_sb128_tiles_8bit.ivf,$PWD/streams/inter/mf_tall128_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_gen_holds TS_AXI_HOLD="m_rf_axi_:w=0.5/400" FBX=9 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 FB2_SLOTS=3 TS_POOL=10 TS_SEEDS=28 TS_W=128 TS_H=768 TS_PERF_RECON=1 SB_HOLD=2 TS_NEED_HOLD=1 python tb/runner.py dec_host test_dec_host_inter   # slow picture writes fill fb2 (three slots: a picture 128 wide needs one a band and never fills eleven) and then the row store: superblocks held for 63,541 clocks, their events counted once each (AV1-25). Until K60-32 the slow self-guided filter was enough
# inter streams through dec_host (registers, sequencer, flush; references = the flushed pictures, as on the board): tb/test_dec_host_inter.py
# reconstruction slowed down (+te_slow) so that the engine runs far ahead and waits for a free colour-map slot (K60-213)
run dec_host_palslots  TS_NEED=palette:175,wait_palslot:1000 TS_PLUSARGS="+te_slow=600" FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/synth/screen_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter     TS_NEED=inter:8,obmc:35,restored:15 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# dec_host's registers and a tap of the same bus are equal in every clock, and the starts: by induction, for any writes (K60-277)
run reg_bus_prove      OK_NEED=proven:2,faults_seen:6 bash tools/prove_reg_bus.sh build/prove_nightly
run reg_small_prove    OK_NEED=proven:1,faults_seen:3 bash tools/prove_reg_small.sh build/prove_small   # the filter planes' smaller copies leave out nothing that is read
run reg_read_prove     OK_NEED=read_kept:1,faults_seen:3 bash tools/prove_reg_read.sh build/prove_read   # the chip: no part reads a header bit that its copy leaves out
run dec_host_regprobe  REG_PROBE=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TPE=2 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf,$PWD/streams/inter/inter2a_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_regprobe_late REG_PROBE=2 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TPE=2 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" bash -c 'python tb/runner.py dec_host test_dec_host_inter > logs/regprobe-late.txt 2>&1; grep -q "reg_tap_chk uch: reset" logs/regprobe-late.txt && echo "OK: {regprobe_late: caught}" || { echo "%Error: the fault was not caught"; exit 1; }'
run dec_host_regprobe_bit REG_PROBE=3 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TPE=2 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" bash -c 'python tb/runner.py dec_host test_dec_host_inter > logs/regprobe-bit.txt 2>&1; grep -q "reg_tap_chk uch: .* the copy is not what dec_host has" logs/regprobe-bit.txt && echo "OK: {regprobe_bit: caught}" || { echo "%Error: the fault was not caught"; exit 1; }'
run dec_host_inter_hw8 TS_NEED=inter:8,obmc:35,restored:15 HW8=2 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# warped 64x64s in one strip and those cut to 32x32 (rtl/warp_strip.sv, K60-275), the card's form; measured 43 / 456 and 58 / 368 strips;
# and global motion (inter_gm, K60-290: the inter_spin blocks are all local), measured 201 / 0 and 25 / 596 strips, 204 and 178 valid set-ups
runsh dec_host_warp64  SHARDS=4 TS_NEED_WARP=inter_spin_8bit.ivf:40/400/0,inter_spin_10bit.ivf:50/300/0,inter_gm_8bit.ivf:150/0/180,inter_gm_10bit.ivf:15/450/150 HW8=2 REF_RING=16 PK10=1 RCH2=1 ITX_UNROLL=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_spin_8bit.ivf,$PWD/streams/inter/inter_spin_10bit.ivf,$PWD/streams/inter/inter_gm_8bit.ivf,$PWD/streams/inter/inter_gm_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# ITX_UNROLL = 1 (K60-165): the card's form with the unrolled transform engine, on the generated one-frame streams, the
# two inter streams and (below) the 10-bit stream and three Argon streams
# chroma-from-luma blocks whose residual comes after their prediction: written as predicted, read back by the add (K60-274). No other
# stream reaches that, so the suite fails when a stream no longer does (recon_top's counter line). One suite a sample depth: a line of their own
for b in 8 10; do
run dec_host_cfl_late$b  ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_BUILD_TAG=dec_host_cfl_late$b TS_IVF="$PWD/streams/key/cfl_late_${b}bit.ivf" L=logs/cfl-late$b.txt bash -c 'python tb/runner.py dec_host test_dec_host_inter > $L 2>&1; r=$?; cat $L; [ $r = 0 ] || exit $r; grep -qE "residual added on the way / read back.* cfl [0-9]+/[1-9]" $L || { echo "%Error: no chroma-from-luma block was read back"; exit 1; }'
done
# intra blocks right behind an inter block that waits for its residual (K60-274): the edge loader may not start ahead there. Fails when
# the streams no longer bring the case
run dec_host_inter_wait ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_AXI_STALL=0 TS_IVF="$PWD/streams/key/inter_wait8_8bit.ivf,$PWD/streams/key/inter_wait16_8bit.ivf" L=logs/inter-wait.txt bash -c 'python tb/runner.py dec_host test_dec_host_inter > $L 2>&1; r=$?; cat $L; [ $r = 0 ] || exit $r; grep -qE " [1-9][0-9]* held behind an inter block" $L || { echo "%Error: no intra block was held behind an inter block"; exit 1; }'
run dec_host_mc_ahead  ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_AXI_STALL=0 TS_PLUSARGS="+mc_ahead +mi_slow" TS_IVF="$PWD/streams/key/mc_ahead_8bit.ivf,$PWD/streams/key/mc_ahead_10bit.ivf" L=logs/mc-ahead.txt bash -c 'python tb/runner.py dec_host test_dec_host_inter > $L 2>&1; r=$?; cat $L; [ $r = 0 ] || exit $r; for w in "waiting for the ending block alone" "for the bookkeeping alone"; do grep -qE "$w [1-9][0-9]* clocks" $L || { echo "%Error: no clocks of: $w"; exit 1; }; done'   # step n: motion compensation's chroma and the next block's take each held by one rule only (K60-274; faults nch, nbk)
run dec_host_rb_any    TS_DONE_MAX=4000 ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_AXI_STALL=0 TS_PLUSARGS="+rb_any" TS_IVF="$PWD/streams/key/mc_ahead_8bit.ivf,$PWD/streams/key/mc_ahead_10bit.ivf,$PWD/streams/key/cfl_late_8bit.ivf,$PWD/streams/synth/screen_8bit.ivf" L=logs/rb-any.txt bash -c 'python tb/runner.py dec_host test_dec_host_inter > $L 2>&1; r=$?; cat $L; [ $r = 0 ] || exit $r; grep -qE "residual.s clock against the decision: .* \+1 [1-9]" $L || { echo "%Error: no residual came one clock behind the decision"; exit 1; }; grep -qE "[1-9][0-9]* in the clock of a take.* [1-9][0-9]* of them after an add" $L || { echo "%Error: step t: no residual started two ahead beside a take, or none held after an add"; exit 1; }'   # blocks read back that should have waited: a residual one clock behind the decision, which the wait rule leaves to 16x4 and 16x8 identity blocks (K60-274)
run dec_host_big_small SB128=1 ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_AXI_STALL=0 TS_IVF="$PWD/streams/key/big_small_8bit.ivf" L=logs/big-small.txt bash -c 'python tb/runner.py dec_host test_dec_host_inter > $L 2>&1; r=$?; cat $L; [ $r = 0 ] || exit $r; grep -qE "4x4 after 64 wide [1-9][0-9]*" $L || { echo "%Error: no 4x4 was taken beside the end of a block 64 wide"; exit 1; }'   # step n: a 4x4 taken beside the end of a block 64 wide (K60-274)
run dec_host_gen_unroll   TS_NEED=bd8:1,bd10:1,restored:2,cdef:6,palette:10 ITX_UNROLL=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_RB=1 TS_SEEDS=7,8,228,20 TS_W=128 TS_H=96 python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter_unroll TS_NEED=inter:10,obmc:70,restored:30,compound:28,wedge:6,diffwtd:8,wiener:14 ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf,$ARGON/test8911.obu" python tb/runner.py dec_host test_dec_host_inter
# NBQ (K60-208): the block records the reconstruction stage holds; 4 by default, here the two ends of what build.sh takes
run dec_host_inter_nbq2   TS_NEED=inter:8,obmc:35,restored:15 NBQ=2 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter_nbq8   TS_NEED=inter:8,obmc:35,restored:15 NBQ=8 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# RCH2 = 1 (K60-162): a read channel per reference fetcher (recon_top without rf_axi_mux, the chroma lane's fetch on
# m_rf2_axi). _rch2: the suite's memory (addresses and beats held back at random on both channels); _rch2_rate: with HW8
# and the controller's measured rate of two channels at 90 MHz behind them (tb/axi_mem.py ReadRate: 1.23 beats a clock,
# a memory that answers 32 clocks late), where the two channels do run into each other
run dec_host_inter_rch2 TS_NEED=inter:8,obmc:35,restored:15 RCH2=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter_rch2_rate TS_NEED=inter:8,obmc:35,restored:15 RCH2=1 HW8=2 TS_AXI_STALL=0 TS_AXI_LAT=32 TS_AXI_OUT=32 TS_AXI_RATE=1.23 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_bd10      TS_NEED=bd10:2,restored:2,cdef:24,tx64:20 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter   # 16-bit samples through the flush (2026-11-24: no host suite had them)
run dec_host_bd10_ip8 TS_NEED=bd10:2,restored:2,cdef:24,tx64:20 IP_LANES=8      FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_bd10_unroll TS_NEED=bd10:2,restored:2,cdef:24,tx64:20 ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# 10-bit inter through the card's form (K60-164): until 2026-12-03 no host suite fetched references of 16-bit samples
# (inter_10bit.ivf: eight 384x256 frames, seven inter)
run dec_host_inter_bd10 TS_NEED=bd10:8,inter:7,obmc:5 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# PK10 = 1 (K60-164, docs/packed-ref.md): 10-bit pictures packed in DDR, 51 samples a 64-byte beat. The fetch alone
# (packed planes, the beats of every packed request counted) at four and eight words; the lane; then the card's form:
# _bd10_pk10 the packed flush read back by the host (intra), _inter_bd10_pk10 flushed packed and fetched back as
# references, _pk10_rate the same with a channel per fetcher, HW8 and the controller's packed rate (1.16 beats a clock
# at 90 MHz), _gen_pk10 one-frame streams of 8 and 10 bits in a PK10 build, _inter_pk10 the 8-bit inter streams in a PK10 build (nothing packed)
run ref_fetch_pk10     OK_NEED=units:400,accept_early:20 PK10=1 RF_ITERS=600 python tb/runner.py ref_fetch
run ref_fetch_pk10_hw8 OK_NEED=units:400,accept_early:20 PK10=1 HW8=2 RF_ITERS=600 python tb/runner.py ref_fetch
run mc_lane_pk10       OK_NEED=single:80,avg:40,dist:40,scaled:23,warp:28,bd8:10,bd10:9 PK10=1 python tb/runner.py mc_lane
run mc_lane_pk10_hw8   OK_NEED=single:80,avg:40,dist:40,scaled:23,warp:28,bd8:10,bd10:9 PK10=1 HW8=2 python tb/runner.py mc_lane
run dec_host_bd10_pk10 TS_NEED=bd10:2,restored:2,cdef:24,tx64:20 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter_bd10_pk10 TS_NEED=bd10:8,inter:7,obmc:5 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter_bd10_pk10_rate TS_NEED=bd10:8,inter:7,obmc:5 PK10=1 RCH2=1 HW8=2 TS_AXI_STALL=0 TS_AXI_LAT=32 TS_AXI_OUT=32 TS_AXI_RATE=1.16 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_gen_pk10  TS_NEED=bd8:1,bd10:1,restored:2,cdef:6,palette:10 PK10=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_RB=1 TS_SEEDS=7,8,228,20 TS_W=128 TS_H=96 python tb/runner.py dec_host test_dec_host_inter
# the options of one image together (batch 7, 2026-12-03): packed 10-bit, a read channel per fetcher and the unrolled
# transform were each proven alone on their branches; this is the first run of all three in one decoder
run dec_host_inter_bd10_pk10_rch2_unroll TS_NEED=bd10:11,inter:9,obmc:9,compound:31,wedge:8,diffwtd:4,distance:7 PK10=1 RCH2=1 ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_10bit.ivf,$ARGON/test1493.obu" python tb/runner.py dec_host test_dec_host_inter
run dec_host_strip FL_STRIP=128 TS_NEED=bd10:11,inter:9,obmc:9,compound:31,wedge:8,diffwtd:4,distance:7 PK10=1 RCH2=1 ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_10bit.ivf,$ARGON/test1493.obu" python tb/runner.py dec_host test_dec_host_inter   # strips of 128 columns: up to 8 edges a line in small pictures, packed 10-bit (K60-266)
run dec_host_strip_quit FL_STRIP=128 QUIT_STEP=5 PK10=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 python tb/runner.py dec_host test_dec_host_quit   # a soft reset at the phases of a flush with several strips
run dec_host_inter_pk10 TS_NEED=inter:8,obmc:35,restored:15 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# git's list, not the directory's: a stream that is gone from the disk is a missing input, not a shorter corpus
# (big_sb128_tiles has two tile columns: dec_host_tilecols; c420_12bit is refused: dec_host_bad_12bit)
IVFS=$(git ls-files 'streams/synth/*.ivf' 'streams/synth2/*.ivf' | grep -v 'big_sb128_tiles\|c420_12bit' | sed "s#^#$PWD/#" | paste -sd,)
# the corpus, model-free: the RTL alone decodes every stream and its final picture (fb2) is compared with dav1d's
runsh corpus_full_rtl  TS_NEED=palette:300,cfl:130,filter_intra:1300,tx64:160,qmatrix:2500,bd10:6,wiener:25,sgr:6,cdef:300 SHARDS=8 TS_NOMODEL=1 TS_IVF="$IVFS" python tb/runner.py dec_top
# Argon feature streams (intra block copy, super-resolution, re-shown frames)
# test5297 (eight intra frames, 2048 x 72 bd10) took 6,057 s in one process (2026-11-26): four frame ranges.
# test5366 (five intra frames) took 3,153 s (nightly-main-dacf14a, 2026-11-27): two ranges, cut at the even split (frame 2: 731 s).
# The set's streams with several tile columns are in dec_host_tilecols (5644, 7463) and dec_host_ibc (8304: a block copy in its frame 2 reads rows only the
# DRAM still has, and dec_top alone has none)
AIVFS=$(for s in 4592 60 6617; do echo -n "$ARGON/test$s.obu,"; done
        echo -n "$ARGON/test5297.obu@0-2,$ARGON/test5297.obu@2-4,$ARGON/test5297.obu@4-6,$ARGON/test5297.obu@6-,"
        echo -n "$ARGON/test5366.obu@0-2,$ARGON/test5366.obu@2-")
runsh argon_features   TS_NEED=ibc:9000,ibc_half:40,superres:2,reshown:1 SHARDS=8 TS_NOMODEL=1 FBX=12 FBY=9 TS_IVF="$AIVFS" python tb/runner.py dec_top
# inter frames through the RTL tile syntax vs the model (the frame sequence: inherited CDFs, segmentation map, motion field)
# test8854: the one suite stream with a far warp sample (blk_syntax ls_z; tools/warp_census.py, K60-192): the record's
# least-squares sums show a wrong ls_z here, the pictures of dec_inter do not. inter_wedge: ls_first and ls_ok.
# inter_mask2: inter blocks over 64 samples with a residual (wide_inter in the OK line, 11; the others here have none), the
# only ones whose transform-size walk has several max-tx units
# a header that moves while a tile is decoded ends the run (tile_syntax's check, K60-305): one bit of hdr, of ihdr, of the distances, 300 clocks after the start
run tile_syntax_still TS_SCREEN=0 TS_SEEDS=1 bash -c 'for q in hdr:235 ihdr:1149 mf_dst_dist:7; do TS_HDR_MOVE=$q:300 python tb/runner.py tile_syntax > logs/still.txt 2>&1 && { echo "FAIL: $q moved and the run went on"; exit 1; }; grep -q "a frame value moved while a tile is decoded" logs/still.txt || { echo "FAIL: $q: another end:"; tail -5 logs/still.txt; exit 1; }; done; echo "OK: {still: 3}"'
IIVFS=$(for s in 10046 10001 10041 8854; do echo -n "$ARGON/test$s.obu,"; done; echo -n "$PWD/streams/inter/inter_wedge_8bit.ivf,$PWD/streams/inter/inter_mask2_8bit.ivf")
# MVW=1: every read of the motion stores against their window and against the full-size store of before K60-252
# (tb/mv_win_check.sv, docs/motion-stores.md); no measurable time (inter 375 s of processor time with it, 381 without)
run tile_syntax_inter  TS_NEED=local_warp:500,wedge:60,ii_wedge:160,ii_smooth:160,distance:40,obmc:20,motion_field:8 MVW=1 TS_CLK_MAX=1830000 TS_IVF="$IIVFS" python tb/runner.py tile_syntax
# one engine takes two tiles in turn (TPE = 2, docs/eight-columns.md, K60-179): each pair against its tiles alone, record
# by record; then with a starved byte feed and every register that is not listed as kept overwritten at each switch
PIVFS="$ARGON/test1350_10519_8249.obu@0-1,$ARGON/test10111.obu@3,$ARGON/test10299.obu@4"
run tile_pair          TS_NEED=palette:100,restored:500,inter:1 MVW=1 TPE=2 TS_PAIR=ends TS_TWIN=1 TS_IVF="$PIVFS" python tb/runner.py tile_syntax
run tile_pair_scrub    TS_NEED=palette:100,restored:500,inter:1 MVW=1 TPE=2 TS_PAIR=ends TS_SCRUB=1 TS_FEED_GAP=1,60 TS_IVF="$PIVFS" python tb/runner.py tile_syntax
# a superblock row that ends with a skipped block, whose context reset still writes when the next row's clear comes (BUG-78);
# without added feed gaps, which hide it. Frame 7 of te4_tall is the only inter frame of the clip that shows it (2 to 7 tried, 2026-12-26)
run tile_pair_rowend   OK_NEED=row_reset:10 TS_NEED=inter_blocks:1000 MVW=1 TPE=2 TS_PAIR=ends TS_FRAMES=7 TS_IVF="$PWD/streams/inter/te4_tall_8bit.ivf" python tb/runner.py tile_syntax
# the parser against a reconstruction side that takes records at once, or late, with gaps in the bytes, and tiles started in
# the clock after the one before (K60-231: the simulation checks of what runs beside the walk are only near their limits then)
run tile_syntax_bp     OK_NEED=bp_ack:1000,bp_sb:100,bp_gap:10000,bp_fast:1 TS_NEED=local_warp:500,wedge:60,ii_wedge:160,obmc:20 MVW=1 TS_FAST_START=1 TS_BP=104,ack=95,sb=5,feed=30,pal=40 TS_IVF="$IIVFS" python tb/runner.py tile_syntax
run tile_pair_bp       OK_NEED=bp_ack:1000,bp_sb:1000,bp_gap:1000,bp_fast:1 TS_NEED=palette:100,restored:500,inter:1 MVW=1 TPE=2 TS_PAIR=ends TS_FAST_START=1 TS_BP=103,ack=30,sb=60,feed=5 TS_IVF="$PIVFS" python tb/runner.py tile_syntax
run check_faults_tile   OK_NEED=check_faults:2 bash tools/check_faults.sh tile build/check_faults_tile
# the same inside the decoder: dec_top with two engines of two tiles on tile rows of two to four columns, every way the
# host could pair them, each picture and each lane's CDFs against the model (tb/test_dec_pairs.py; docs/eight-columns.md
# section 13). _screen: palettes in both tiles of a pair and loop restoration, two superblocks a column; _inter and _tall:
# inter frames (test98: two tile rows; te4_tall: twelve superblock rows, one pairing for its
# length); _limit: the window build refuses a fifth column
run dec_top_pairs_screen SIM_FAST=1 SIM_THREADS=1 TE=2 TPE=2 FBX=10 FBY=10 TS_STAGE=lr TS_SEEDS=263,201 TS_SCREEN=1 TS_W=512 TS_H=128 TS_FORCE="tile_cols_log2=2" TS_NEED=palpairs:6,restored:1 python tb/runner.py dec_top test_dec_pairs
run dec_top_pairs_inter  SIM_FAST=1 SIM_THREADS=1 TE=2 TPE=2 FBX=10 FBY=10 TS_STAGE=lr TS_NEED=inter_blocks:1 TS_IVF="$ARGON/test98.obu" TS_FRAMES=1 python tb/runner.py dec_top test_dec_pairs
run dec_top_pair_wide64  SIM_FAST=1 SIM_THREADS=1 TE=2 TPE=2 FBX=10 FBY=10 TS_STAGE=lr TS_NEED=inter_blocks:1 TS_PAIRS=0+1/2+3 TS_IVF="$ARGON/test98.obu" TS_FRAMES=1 L=logs/pair-wide64.txt bash -c 'python tb/runner.py dec_top test_dec_pairs > $L 2>&1; r=$?; cat $L; [ $r = 0 ] || exit $r; grep -qE "[^0-9][1-9][0-9]* whole-store transforms started as an add" $L || { echo "%Error: no transform of the whole store started as an add read its last run"; exit 1; }'   # one pairing of dec_top_pairs_inter: a transform 64 wide starts the moment an inter block's add has read its last run (K60-274 step t)
run dec_top_pairs_tall   SIM_FAST=1 SIM_THREADS=1 TE=2 TPE=2 FBX=10 FBY=10 TS_STAGE=lr TS_NEED=inter_blocks:1 TS_PAIRS=0+3/1+2 TS_IVF="$PWD/streams/inter/te4_tall_8bit.ivf" TS_FRAMES=1 python tb/runner.py dec_top test_dec_pairs
run dec_top_pairs_limit  TS_LIMIT_ONLY=1 TE=2 TPE=2 FBX=10 FBY=10 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 python tb/runner.py dec_top test_dec_pairs
# inter frames through the whole decoder (translational MC; test10046 has no compound block, dec_inter below has them), references =
# the model's pictures in the AXI memory model (tb/test_dec_inter.py); test10046 is the stage-2a-clean Argon stream
run lf_edge_argon      OK_NEED=on:1100 TS_IVF="$ARGON/test10963.obu,$ARGON/test1057_6368.obu,$ARGON/test10446_512_421.obu" python tb/runner.py lf_edge   # frame 0s where the level fallback to the neighbour changes the picture (delta LF / segment features)
run dec_inter_argon    TS_NEED=inter_blocks:25,bd10:4,tile_cols:1 FBX=12 FBY=9 TS_STAGE=recon TS_IVF="$ARGON/test10046.obu" python tb/runner.py dec_top test_dec_inter
# inter frames through the WHOLE pipeline (deblocking with the inter ref / mode deltas and the skipped-inter edge rule,
# CDEF, super-resolution, loop restoration): the corpus runs stop at recon, which hid two gaps in the deblocking filter until 2026-10-20
run dec_inter_lr       TS_NEED=inter:5,obmc:5,cdef:20,deblock:7,qmatrix:45,lossless:1,delta_lf:3 FBX=12 FBY=12 TS_STAGE=lr TS_IVF="$ARGON/test47.obu" python tb/runner.py dec_top test_dec_inter
# the streams with two to four tile columns that corpus_full_rtl, argon_features and dec_inter_lr decoded one column after the other, top to bottom,
# with one engine and memory for the whole picture, until 2026-12-26 (K60-257): the engines side by side, in raster order, on the chip's form of the
# decoder. test8304 (block copy, two tile rows) is in dec_host_ibc; test11: five super-res frames; test5644, test7463: super-res. TS_REF_CHECK: the pictures of
# every stream also against dav1d's (refout), test6491 and test11 against the Argon set's md5 (tb/ref_pics.py), since the RTL is compared with our model
runsh dec_host_tilecols TS_NEED=tile_cols:11,tile_cols4:4,superres:6,restored:35,cdef:150,inter:6,obmc:100 SHARDS=3 TS_REF_CHECK=1 TE=4 SB128=1 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_RING=8 NBQ=4 FBX=11 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/synth2/big_sb128_tiles_8bit.ivf,$ARGON/test6491.obu,$ARGON/test5644.obu,$ARGON/test7463.obu,$ARGON/test11.obu" python tb/runner.py dec_host test_dec_host_inter
# Argon inter streams through dec_host's RING build: test5439 local warp and Wiener (AV1-27), test47 multi-tile rows, test6641 / test8854 CDEF + LR (test11 is sb128: model
# only there). None of the three has a super-res frame (read from their headers 2026-12-24; this line said they had until then)
run dec_host_inter_argon TS_NEED=tile_rows:11,cdef:20,restored:10,obmc:8,scaled:80,local_warp:40,wiener:3 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$ARGON/test47.obu,$ARGON/test6641.obu,$ARGON/test8854.obu,$ARGON/test5439.obu" python tb/runner.py dec_host test_dec_host_inter
# intra block copy (K60-254): one 512x768 frame each with 64x64 and with 128x128 superblocks, tall enough that the copies
# reach rows the filter chain is reading or the row store no longer has (the Argon streams above are a few rows tall)
# Argon since 2026-12-26: test8010 (mono, many copies), test4592 and test1583 (half-sample chroma, sources on the chip and in DRAM),
# test8304 (128-pixel superblocks, 2,070 copies in frame 2, some from rows only the DRAM still has),
# frame 5 of test5843_56, its only one with block copy (from chroma columns 0 and 1, where ibc_fetch starts left of the picture). The streams and what each must bring are
# one list: a stream without its copies fails, so a run with none cannot pass (dec_host_inter_ibc, until then, had not one copy).
# ERR is read as 0 behind every frame, so these copies are also the proof that ibc_valid refuses no valid one (AV1-21)
IBC_NEED="$PWD/tb/vectors/ibc_b64.ivf:copies,$PWD/tb/vectors/ibc_b128.ivf:copies,$ARGON/test8010.obu:copies,$ARGON/test4592.obu:half,$ARGON/test1583.obu:half+x0,$ARGON/test8304.obu:half+x0+x1,$ARGON/test5843_56.obu@5:half+x0+x1"
runsh dec_host_ibc     TS_NEED=ibc:3600,ibc_half:340,tile_cols:5,tile_rows:7 SHARDS=4 TS_REF_CHECK=test8304.obu HW8=2 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=4 REF_RING=8 RCH2=1 PK10=1 ITX_UNROLL=1 TS_NEED_IBC="$(sed -E 's|[^,]*/||g' <<< "$IBC_NEED")" TS_IVF="$(sed -E 's/:[a-z0-9+]+//g' <<< "$IBC_NEED")" python tb/runner.py dec_host test_dec_host_inter
# block records of every kind through an extension memory of eight words, that is full much of the time (K60-291, docs/block-record.md)
runsh dec_host_rec_ext SHARDS=2 TS_NEED=obmc:40,local_warp:20,palette:5,ibc:1,rec_full:1000,rec_x1:10,rec_x2:50,rec_x3:10,rec_x4:3 XRQ_DEPTH=8 HW8=2 FBX=11 FBY=11 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=4 REF_RING=8 RCH2=1 PK10=1 ITX_UNROLL=1 TS_IVF="$ARGON/test8300.obu@1,$ARGON/test3718.obu@2,$ARGON/test8911.obu@3,$ARGON/test5439.obu,$PWD/tb/vectors/ibc_b64.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_inter_argon_unroll TS_NEED=tile_rows:11,cdef:20,restored:10,obmc:8,scaled:80,local_warp:40,wiener:3 ITX_UNROLL=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$ARGON/test47.obu,$ARGON/test6641.obu,$ARGON/test8854.obu,$ARGON/test5439.obu" python tb/runner.py dec_host test_dec_host_inter
# inter frames that read flushed super-res pictures: no suite had one until 2026-12-24 (BUG-72: the bench's model upscaled such a
# reference twice). test8776 frames 5 (91 -> 181, 10 bit packed) and 6 (two tile columns); test8899 frames
# 2 (84 -> 105, 8 bit) to 4: one tile column. Both fail without the change; the whole of test8899 and test8153 passed once (an hour each)
run dec_host_superres_ref TS_NEED=superres:1,inter:1,bd10:2,tile_cols:1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 REF_RING=8 PK10=1 RCH2=1 HW8=2 ITX_UNROLL=1 TS_FRAMES=5,6 TS_IVF="$ARGON/test8776_5417_882.obu" python tb/runner.py dec_host test_dec_host_inter
run dec_host_superres_ref8 TS_NEED=superres:1,inter:1,bd8:3 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 REF_RING=8 PK10=1 RCH2=1 HW8=2 ITX_UNROLL=1 TS_FRAMES=2,3,4 TS_IVF="$ARGON/test8899.obu" python tb/runner.py dec_host test_dec_host_inter
# test10111 frame 1: blocks of 128x128 from scaled references, three of the five with two; recon_top cuts them into 32x32 strips and mc_filt stops the
# simulation at a larger one (K60-300). No other suite ran one on the RTL
run dec_host_scaled128 TS_NEED=scaled128:5,scaled128c:3,superres:1 FBX=9 FBY=11 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 REF_RING=8 PK10=1 RCH2=1 HW8=2 ITX_UNROLL=1 TS_FRAMES=1 TS_IVF="$ARGON/test10111.obu" python tb/runner.py dec_host test_dec_host_inter
# test8012 (AV1-27): four super-res frames on the RTL, two of them inter frames with every block scaled; the other three are too wide
run dec_host_superres_ref_inter TS_NEED=superres:2,inter:1,scaled:75,obmc:20 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 REF_RING=8 PK10=1 RCH2=1 HW8=2 ITX_UNROLL=1 TS_IVF="$ARGON/test8012.obu" python tb/runner.py dec_host test_dec_host_inter
# loop-restoration records of a picture taller than 16 units of 64 lines, parsed far ahead of the filter (BUG-76: 195 samples
# differed with 16 rows of records): 64x1088, one tile, whole 64x64 blocks without coefficients; made by tools/gen_lr_tall.py
run dec_host_lr_rows TS_NEED=lr_ahead:1,lr_rows17:1,wiener:8,sgr:5 FBX=9 FBY=11 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/tb/vectors/lr64x1088.ivf" python tb/runner.py dec_host test_dec_host_inter
# stage B (docs/frame-state.md: the card loads / saves the frame state itself) with the host's 10-buffer pool and recycling rule
# (TS_POOL): test5439 is the stream whose state areas aliased on the card (2026-11-01), test47 the multi-tile-row one
run dec_host_cardload  TS_NEED=tile_rows:7,motion_field:4,inter:6 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_PERF_RECON=1 TS_IVF="$ARGON/test5439.obu,$ARGON/test47.obu" python tb/runner.py dec_host test_dec_host_inter
# the memory answers a read of a tile's last 700 bytes 9,000 clocks later than others: the picture stays, and the pace counters see it (K60-232, K60-121)
runsh dec_host_byteslow TS_NEED=inter:8,obmc:35 TS_TILE_LAT=9000:700 TS_LATE_MIN=1000 TS_PERF_RECON=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf@0-2,$PWD/streams/inter/inter_obmc_8bit.ivf@2-" python tb/runner.py dec_host test_dec_host_inter
# the card's own configuration (two tile engines, an 8-deep reference ring, sb128, FBX 11) on two streams of card census 15
# (2026-11-10): the run-record reuse under the blend pipelines (rung B) passed every suite above and the gate rung and
# showed only on the card, in 30 Argon streams; test5530 fails on 86c2847 only with TE=2, test6687 with one engine as well
# test1493 brings wedge blocks, frame 5 of test9133 alone (the whole clip takes 20 minutes) temporal segmentation (AV1-27)
runsh dec_host_census15 SHARDS=1 TS_NEED=sb128:8,inter:6,tile_cols:3,obmc:20,wedge:8,seg_temporal:2 FBX=11 FBY=11 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 REF_RING=8 TS_IVF="$ARGON/test5530.obu,$ARGON/test6687.obu,$ARGON/test1493.obu,$ARGON/test9133.obu@5" python tb/runner.py dec_host test_dec_host_inter
# the five streams the gate replays, with the gate's own settings (bin/gate.sh: one engine, FBX/FBY 9, the card-like
# memory with 16 reads in flight). Until 2026-11-19 they ran only as the gate's recordings: test7588_6663 (the picture
# changes height between frames) hung on the band's engine hold there and in no suite (BUG-11).
runsh dec_host_gatecfg  TS_NEED=obmc:35,inter:13,scaled:90,restored:20 HW8=2 REF_RING=8 TE=1 SB128=0 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_AXI_LAT=48 TS_AXI_OUT=16 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf,$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf,$ARGON/test47.obu,$ARGON/test7588_6663.obu,$ARGON/test7056.obu" python tb/runner.py dec_host test_dec_host_inter
# The motion field as a band (docs/motion-field-band.md): clips taller than the four bands the store keeps (generated
# leaves, 704 and 768 lines; tools/gen_foliage_streams.sh makes all the *_tall* clips and mf_small), so bands are
# overwritten and an engine waits past the third. dec_host_band: two tile columns on two engines, 64- and 128-pixel superblocks. The engine hold itself is only tested when the projection falls behind
# the engines, which TS_MF_SLOW does (extra cycles on the reads of the state areas): a decoder without the hold passes
# every other suite and fails these two at frame 4 (mutant runs of 2026-11-19, 300 and 1000 cycles; 300 is enough).
# The four band suites run as frame ranges, one a process (runsh, WF-18): in one process dec_host_band took 11,155 s and
# the other two 4,484 / 4,132 s (2026-11-19). The ranges of _slow and _te1 start with frames 0-4 in one process, the frame
# at which a decoder without the hold failed on the clips of then. Consecutive ranges share a frame (see runsh): 0-3 / 3-, 0-1 / 1-3 / 3-.
BANDS=$PWD/streams/inter
# MVW=1: every answer of the motion field against the projections formed when it was written (MFREF, K60-253); _tpe2: both columns by one engine
# A decoder that fills a band too early can stand still instead of giving a wrong picture. TS_DONE_MAX (status reads 128 clocks
# apart) names that in minutes, where the default took 2.6 hours (2026-12-26). The most read so far is 3,686.
runsh dec_host_band      TS_NEED=motion_field:9,diffwtd:1900,sb128:5,tile_cols:10 MVW=1 TS_DONE_MAX=20000 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TS_IVF="$BANDS/mf_tall_8bit.ivf@0-3,$BANDS/mf_tall_8bit.ivf@3-,$BANDS/mf_tall128_8bit.ivf@0-1,$BANDS/mf_tall128_8bit.ivf@1-3,$BANDS/mf_tall128_8bit.ivf@3-6,$BANDS/mf_tall128_8bit.ivf@6-" python tb/runner.py dec_host test_dec_host_inter
runsh dec_host_band_slow TS_NEED=motion_field:4,wait_band:1000 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TS_MF_SLOW=300 TS_IVF="$BANDS/mf_tall_8bit.ivf@0-4,$BANDS/mf_tall_8bit.ivf@4-" python tb/runner.py dec_host test_dec_host_inter
runsh dec_host_band_tpe2 TS_NEED=motion_field:9,diffwtd:1900,sb128:5,tile_cols:10 MVW=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=1 TPE=2 TS_IVF="$BANDS/mf_tall_8bit.ivf@0-3,$BANDS/mf_tall_8bit.ivf@3-,$BANDS/mf_tall128_8bit.ivf@0-3,$BANDS/mf_tall128_8bit.ivf@3-6,$BANDS/mf_tall128_8bit.ivf@6-" python tb/runner.py dec_host test_dec_host_inter
runsh dec_host_band_te1  TS_NEED=motion_field:4,wait_band:1000 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_MF_SLOW=300 TS_IVF="$BANDS/mf_tall1c_8bit.ivf@0-4,$BANDS/mf_tall1c_8bit.ivf@4-" python tb/runner.py dec_host test_dec_host_inter
# The segment map as a band (docs/segment-map-band.md): tall pictures of the same kind encoded with aomenc --aq-mode=3 (cyclic
# refresh: segmentation with temporal update, six of eight frames read the previous frame's map; headers checked with
# tb/obu_parser.py, 2026-11-20). dec_host_segband: both superblock sizes on two engines, a clip a process (in one
# process it took 13,854 s alone and ran into the 4 h step limit beside an image build). _slow: the loads behind the
# engines, on the same picture encoded with --enable-ref-frame-mvs=0: the engines' wait for the segment map is only its
# own when no motion field is projected (the loader goes first on the read port, so with a projection the field's
# band is never in before the map's; a decoder without the wait on the map passed the clip that has both). TS_SEG_SLOW
# delays the segment-id area's reads alone (a band is 16 one-burst lines here: 300 cycles a burst left the map ahead of
# the engines and the same broken decoder passed again; 4000 puts a band at 64k cycles).
# Frame ranges, one a process (WF-18, 2026-11-26): in one process a clip took up to 8,696 s (segband's 256 x 768 clip),
# _slow 6,796 s, te4 below 9,528 s (nightly-sf-shardproof). The intra frame 0 of a 256 x 768 clip is about 22 M simulated
# ns (about 2,400 s); since the ranges overlap by one frame (see runsh) it runs with frame 1, so the hand-over from the
# intra frame runs on the RTL too.
SEGS=$PWD/streams/inter
runsh dec_host_segband    TS_NEED=seg_temporal:7,sb128:5,tile_cols:10 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TS_IVF="$SEGS/seg_tall_8bit.ivf@0-3,$SEGS/seg_tall_8bit.ivf@3-,$SEGS/seg_tall128_8bit.ivf@0-1,$SEGS/seg_tall128_8bit.ivf@1-3,$SEGS/seg_tall128_8bit.ivf@3-5,$SEGS/seg_tall128_8bit.ivf@5-" python tb/runner.py dec_host test_dec_host_inter
runsh dec_host_segband_slow TS_NEED=seg_temporal:4,wait_band:1000 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TS_SEG_SLOW=4000 TS_IVF="$SEGS/seg_tall_nomf_8bit.ivf@0-2,$SEGS/seg_tall_nomf_8bit.ivf@2-4,$SEGS/seg_tall_nomf_8bit.ivf@4-6,$SEGS/seg_tall_nomf_8bit.ivf@6-" python tb/runner.py dec_host test_dec_host_inter
# Two tile engines of two tile columns each (K60-226, K60-227, 2026-12-24): four columns on the lanes the host's
# pairing by size gives them; bytes, columns, order and the saved CDFs a lane each.
# _gen: 10-bit, palettes and loop restoration, with a slow memory behind the last 700 bytes of a tile (TS_TILE_LAT) so that the engines run dry: an end
# of stream given to a wrong lane shows only then. The tile row then stands still: TS_DONE_MAX (status reads 128 clocks apart)
# names it within minutes, where the default outlasts the step's time (K60-228). The most read so far is 2,516.
# te4_tall: inter frames whose context tile is not on the lane of its column number.
run host_lanes_unit    python3 tools/host/test_lanes.py
# the reference caches (REF_CACHE = 16 KB a fetcher, K60-281; off in every other suite): each line that comes from one is compared with memory
# as it is delivered (tb/ref_cache_shadow.sv), so a stale one fails whatever the picture makes of it. TS_NO_RST: no soft reset between the
# frames, the frame start alone must forget the lines. _ibc: the flush's answers come late, so the copies wait for their rows and read them right after
# starts beside work that still runs (a tile or a load beside a tile row, a load beside a load) and formats the build has not: refused, and the pictures stay right
run dec_host_starts OK_NEED=tile_beside_tile:10,load_beside_tile:10,load_beside_load:2,formats:3 HW8=2 RCH2=1 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TS_FRAMES=0,1,2 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf,$PWD/streams/inter/mf_tall1c_8bit.ivf" python tb/runner.py dec_host test_dec_host_starts
# three streams without a soft reset anywhere, two of them 11 bands high, and the tiles start only when the loads have run as far ahead as they may (TS_PAUSE):
# until 2026-12-31 the limit of the frame before stood, and the bands 4 and up were written over the first ones. And a frame without a motion field behind a smaller
# one that had it: it must not wait for that one's bands. dec_top names every band written and read, and stops at a wrong one
run dec_host_bands_norst OK_NEED=frames:12,mf_frames:6,seg_zero_frames:3 TS_NEED=motion_field:3 TS_NO_RST=1 TS_PAUSE=6000 HW8=2 RCH2=1 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TS_FRAMES=0,1,2,3 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf,$PWD/streams/inter/seg_tall_nomf_8bit.ivf,$PWD/streams/inter/mf_tall1c_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_rcache     TS_NEED=inter:8,obmc:35,cache_hits:2000 TS_NO_RST=1 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 TS_AXI_STALL=0 TS_AXI_LAT=32 TS_AXI_OUT=32 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf,$ARGON/test5439.obu" python tb/runner.py dec_host test_dec_host_inter   # no reset between the frames; test5439 (17x108) rewrites lines its small pictures leave in the cache: only there a frame start that forgets nothing shows
run check_faults_rcache OK_NEED=check_faults:1 ARGON="$ARGON" bash tools/check_faults.sh rcache build/check_faults_rcache   # the same with a cache that forgets nothing must fail
run dec_host_rcache_fold TS_NEED=inter:8,obmc:35,cache_hits:2000,fold_hits:2000 TS_NO_RST=1 TS_STRIDE_MULT=1024 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 TS_AXI_STALL=0 TS_AXI_LAT=32 TS_AXI_OUT=32 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf,$ARGON/test5439.obu" python tb/runner.py dec_host test_dec_host_inter   # picture rows a multiple of 1 KB apart: the second index
runsh dec_host_rcache_warp SHARDS=2 TS_NEED=cache_hits:2000 TS_NEED_WARP=inter_spin_8bit.ivf:40/400/0,inter_spin_10bit.ivf:50/300/0 REF_RING=16 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_spin_8bit.ivf,$PWD/streams/inter/inter_spin_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_rcache_bd10 TS_NEED=bd10:11,inter:9,obmc:9,compound:31,cache_hits:2000 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_10bit.ivf,$ARGON/test1493.obu" python tb/runner.py dec_host test_dec_host_inter
run dec_host_rcache_superres TS_NEED=superres:2,inter:1,scaled:75,obmc:20,cache_hits:1000 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 REF_RING=8 TS_IVF="$ARGON/test8012.obu" python tb/runner.py dec_host test_dec_host_inter
runsh dec_host_rcache_ibc TS_NEED=ibc:3600,ibc_half:340,tile_cols:5,tile_rows:7,cache_hits:1000,wait_ibc:10000 SHARDS=4 TS_AXI_HOLD=m_rf_axi_:b=1/400 TS_REF_CHECK=test8304.obu FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=4 REF_RING=8 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 TS_NEED_IBC="$(sed -E 's|[^,]*/||g' <<< "$IBC_NEED")" TS_IVF="$(sed -E 's/:[a-z0-9+]+//g' <<< "$IBC_NEED")" python tb/runner.py dec_host test_dec_host_inter
run dec_host_rcache_rdberr TS_NEED=inter:5,cache_hits:500 TS_RD_BERR=1,2,3,5 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$ARGON/test5439.obu" python tb/runner.py dec_host test_dec_host_inter
runsh dec_host_rcache_bad SPLIT=BAD_CASES SHARDS=6 OK_NEED=frames:10,refs_owed:1,cache_hits:40000 BAD_LIMIT=600000 BAD_POOL=5 BAD_LAST=1 BAD_FRAME=1 BAD_CASES=abortref:3000,abort:5000,abort:9000,abort:14000,tail:3,random:1 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_IVF="$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_bad   # given up with reference reads on their way, damaged tiles; then good frames in buffers the caches knew
# the memory a chip shares (TS_DRAM, tb/dram_model.py, docs/chip-dram.md) behind the caches: the only suite with the memory model on. OK_NEED: lines from the caches and from the
# memory, refreshes, rows opened, and reads that took as long as such a memory takes (clocks, mean; 58 when idle)
run dec_host_rcache_dram OK_NEED=cache_hits:2500,cache_misses:800,dram_refreshes:130,dram_opened:6000,ref_latency:50 TS_DRAM=shared TS_NO_RST=1 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 TS_AXI_STALL=0 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$ARGON/test5439.obu" python tb/runner.py dec_host test_dec_host_inter
# a frame given up while a row is flushed, then a good one (docs/damaged-streams.md, AV1-21): the wait after the soft reset, alone and in dec_host
run host_reset_unit    python3 tools/host/test_reset.py
run dec_host_bad_abort FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_SEEDS=1 BAD_W=64 BAD_H=256 BAD_CASES=abortdma BAD_WSTALL=0.97 python tb/runner.py dec_host test_dec_host_bad
run dec_host_bad_load  ITX_UNROLL=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_LOADS=20 BAD_SEEDS=7 BAD_W=128 BAD_H=96 L=logs/bad-load.txt bash -c 'python tb/runner.py dec_host test_dec_host_bad > $L 2>&1; r=$?; cat $L; [ $r = 0 ] || exit $r; grep -qE "[^0-9][1-9][0-9]* resets with two ahead" $L || { echo "%Error: no reset with two residuals ahead"; exit 1; }'   # a soft reset with one block's edges waiting and the next one's half loaded, 20 times (K60-274)
run dec_host_bad_end   ITX_UNROLL=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_LOADS=24 BAD_LOADS_AT=end BAD_SEEDS=7 BAD_W=128 BAD_H=96 python tb/runner.py dec_host test_dec_host_bad   # a soft reset while one block ends in the predictor and the next has been taken, 24 times (K60-274 step n)
run dec_host_bad_nowait OK_NEED=overlap:1,overlap_clocks:200 TS_AXI_HOLD=m_rf_axi_:b=1/400 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_CLEAN=0 BAD_SEEDS=1 BAD_W=64 BAD_H=256 BAD_CASES=abortdma BAD_WSTALL=0.97 python tb/runner.py dec_host test_dec_host_bad   # the same with a host that does not wait
run dec_host_quit      QUIT_STEP=4 PK10=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 python tb/runner.py dec_host test_dec_host_quit   # a soft reset at every phase of the writers' bursts
# the chip's build from a random start (TS_XINIT: registers and memories; the RTL's own checks count from the end of the reset), and reset in the
# middle of a frame, then decoded from the start: by aresetn at three points, by CTRL bit 0 at three, at one with reference reads owed and at one with a
# flush beat on the channel (docs/datasheet.md, Reset; K60-293, BUG-103)
run dec_host_poweron_8  OK_NEED=mf_srcs:1 TS_NEED=inter:3 TS_XINIT=1 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 SB128=1 TE=4 TPE=2 REF_RING=16 REG_COPIES=1 FBX=12 FBY=12 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" TS_FRAMES=0,1,2,3 python tb/runner.py dec_host test_dec_host_inter
run dec_host_poweron_10 TS_NEED=inter:1 TS_XINIT=2 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 SB128=1 TE=4 TPE=2 REF_RING=16 REG_COPIES=1 FBX=12 FBY=12 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_masks_10bit.ivf" TS_FRAMES=0,1 python tb/runner.py dec_host test_dec_host_inter
run dec_host_warm       TS_NEED=inter:1 TS_DONE_MAX=4000 TS_WARM=200p,3000p,20000p,200ps,6000s,20000ps,25000rs,1000ws,16250ws,17000ws,20000es TS_AXI_LAT=400 TS_AXI_OUT=8 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 SB128=1 TE=4 TPE=2 REF_RING=16 REG_COPIES=1 FBX=12 FBY=12 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" TS_FRAMES=0,1 python tb/runner.py dec_host test_dec_host_warm
# the same in the motion-field projection (K60-303), which the points above never meet: reads of a source owed, a cell on its way into the band, between two
# sources, each by aresetn and by CTRL bit 0. Frame 5 alone (its references come from the model): two sources, so the first load after each reset projects too
run dec_host_warm_mf    OK_NEED=mf_reads:4,mf_cells:2,mf_between:2,mf_at_work:6,offer_ls:1,offer_rf:1,offer_rf2:1,rf2_reads:1,offers_held:3,bursts_dropped:15 TS_NEED=inter:1,motion_field:1 TS_DONE_MAX=4000 TS_WARM=0m,0c,0b,0ao,0i,0ms,0cs,0bs,0aos,0js TS_AXI_LAT=400 TS_AXI_OUT=8 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 SB128=1 TE=2 TPE=2 REF_RING=16 REG_COPIES=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" TS_FRAMES=5 python tb/runner.py dec_host test_dec_host_warm
# and in the in-loop filters (K60-303): deblocking, CDEF, restoration and a self-guided filter handing on in the same clock, with three engines or more at work and a
# palette being read, and later with the engines done; then an inter frame with super-resolution too, the second reference port owed two reads or more. Each by aresetn and by CTRL bit 0.
# Before that frame an 8-bit one without super-resolution: what a reset forgets to clear there may matter only to a frame that does not use it
run dec_host_warm_pf    OK_NEED=filters:4,self_guided:4,lanes3:2,palette:2 TS_NEED=deblock:1,cdef:10,sgr:2,palette:30,tile_cols4:1 TS_DONE_MAX=4000 TS_WARM=0fgkl,0fgkls,60000fg,60000fgs TS_AXI_LAT=400 TS_AXI_OUT=8 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 SB128=1 TE=4 TPE=2 REF_RING=8 REG_COPIES=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_SEEDS=8 TS_SCREEN=1 TS_W=512 TS_H=128 TS_FORCE="tile_cols_log2=2" python tb/runner.py dec_host test_dec_host_warm
run dec_host_warm_sr    OK_NEED=filters:2,self_guided:2,superres:2,rf2_reads:2,bursts_dropped:2 TS_NEED=superres:1,inter:2,bd8:1,bd10:1,deblock:1,cdef:10,sgr:1 TS_DONE_MAX=20000 TS_WARM=0fgun,0fguns TS_AXI_LAT=400 TS_AXI_OUT=8 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 SB128=1 TE=4 TPE=2 REF_RING=8 REG_COPIES=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf,$PWD/tb/vectors/superres_tall_10bit.ivf" TS_FRAMES=1 python tb/runner.py dec_host test_dec_host_warm
# the tile bytes' reads (K60-121): a failed one at the start, middle and end of a tile; a length, an address, a register that is refused;
# registers written while the row runs (the picture stays). And a soft reset while the memory owes tile bytes, the buffer used again at once;
# and a tile far longer than it needs, whose last reads are owed when the row is done
run dec_host_bad_bytes FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_SEEDS=9,6 BAD_W=128 BAD_H=64 BAD_CASES=rderr:0,rderr:50,rderr:99,latewrite BAD_NEED_ERR=0xC00 python tb/runner.py dec_host test_dec_host_bad
run dec_host_bad_regs  FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_SEEDS=9,6 BAD_W=128 BAD_H=64 BAD_CASES=hugelen,pastend,unwritten,strobe BAD_NEED_ERR=0x400 python tb/runner.py dec_host test_dec_host_bad
# host values outside their range (K60-303, docs/datasheet.md), in the chip's form: the picture is the good one; without a limit the RTL's own checks end the run
run dec_host_bad_values OK_NEED=bad_values:1096,dec_host_bad:4 FBX=9 FBY=9 ITX_LANES=2 TE=2 TPE=2 REG_COPIES=1 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 BAD_LAST=3 BAD_FRAME=3 BAD_IVF="$PWD/streams/inter/mf_small_8bit.ivf" BAD_CASES=values:7 python tb/runner.py dec_host test_dec_host_bad
run dec_host_bad_owed  FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 TS_TILE_LAT=700 TS_AXI_OUT=8 BAD_SEEDS=15,6 BAD_W=128 BAD_H=128 BAD_CASES=abortowed:0,abortowed:1,abortowed:5,long:2000 BAD_NEED_OWED=6 python tb/runner.py dec_host test_dec_host_bad
# the two safeguards of K60-282: the address window for tile bytes (outside by its first or last page: refused; locked: moved by nobody, a soft reset included), and
# ERR bit 12, a tile that needs more bytes than it has: exactly when the syntax model counts more than 14 bits of padding (seed 15 whole: 14; seed 2 less a byte: 14; seed 12's is the second engine's)
# tile columns started one after another: refused with ERR bit 2, the frame after them right (K60-266)
run dec_host_bad_columns SB_HOLD=2 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_SEEDS=6 BAD_W=128 BAD_H=64 BAD_CASES=onebyone,flip:1 BAD_NEED_ERR=0x4 python tb/runner.py dec_host test_dec_host_bad
# soft resets while a superblock waits for a place in the mode-info stores, and damaged streams with it (K60-266)
run dec_host_bad_held  TS_PLUSARGS=+bk_slow=15 SB_HOLD=2 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_IVF="$PWD/streams/inter/inter_10bit.ivf" BAD_LIMIT=600000 BAD_CASES=abortheld:300,abortheld:2000,flip:2 python tb/runner.py dec_host test_dec_host_bad
run dec_host_bad_window OK_NEED=dec_host_bad:6,pad_ok:2,pad_short:4 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_SEEDS=9,6 BAD_W=128 BAD_H=64 BAD_CASES=winlow,winhigh,winlock BAD_NEED_ERR=0x1400 python tb/runner.py dec_host test_dec_host_bad
run dec_host_bad_pad OK_NEED=pad_ok:4,pad_short:8 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_SEEDS=2,15,12 BAD_W=128 BAD_H=64 BAD_CASES=cut:1,cut:2,trunc:50,long:300 BAD_NEED_ERR=0x1000 python tb/runner.py dec_host test_dec_host_bad
run dec_host_bad_golomb FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_GOLOMB=3 BAD_NEED_ERR=1 BAD_W=64 BAD_H=64 BAD_CASES=random:1 python tb/runner.py dec_host test_dec_host_bad   # a length of 20 bits decodes, one of 21 is an error the host reads at the frame's end
run dec_host_bad_size OK_NEED=bad_headers:7,dec_host_bad:10,bad_values:3 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_SEEDS=6 BAD_W=128 BAD_H=64 BAD_NEED_ERR=0x4 BAD_CASES=size:n,hdr:frame_height=72,hdr:mi_rows=14,size:129x64,hdr:upscaled_width=64,hdr:mi_cols=34,size:4096x64/8x64,hdr:upscaled_width=0/mi_cols=0,hdr:frame_height=0/mi_rows=0,hdr:upscaled_width=520/frame_height=520/mi_cols=130/mi_rows=130 python tb/runner.py dec_host test_dec_host_bad   # the picture's size: the header's alone, and refused if it contradicts itself (K60-266)
run dec_host_bad_size_sr OK_NEED=bad_headers:1,dec_host_bad:3,stood_still:1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 PK10=1 BAD_IVF="$PWD/tb/vectors/superres_tall_10bit.ivf" BAD_LIMIT=250000 BAD_CASES=sizes:upscaled_width=64,hdr:use_superres=0,sizes:superres_denom=12 python tb/runner.py dec_host test_dec_host_bad   # with super-resolution mi_cols is not checked: a wrong header may stand still, writes nothing elsewhere, and a soft reset ends it
# BUG-107: every base, stride and row size of the host's with random low bits in it, which dec_host does not keep: good pictures, areas and rows, and no burst
# across 4 KB. _cp: the chip's form, the blocks' own copies (reg_tap) and the reference cache; _lost: the mask of the CDF save's base (0x718) taken out of a copy
# of dec_host: the length of a burst at a page's end is 0 then, 256 beats on the bus, which must stop the run
run dec_host_align     OK_NEED=pic_base:9,pic_stride:9,ref_base:21,ref_stride:21,mv_base:4,mv_rowb:4,seg_base:4,seg_rowb:4,load_seg:1,load_rowb:1,load_cdf:4,save_cdf:4,src_base:1,src_rowb:1,read_back:50 TS_NEED=motion_field:1,seg_temporal:1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TS_FRAMES=0,1,2,3 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf,$PWD/streams/inter/seg_tall_8bit.ivf" python tb/runner.py dec_host test_dec_host_align
run dec_host_align_cp  OK_NEED=pic_base:9,pic_stride:9,ref_base:21,ref_stride:21,mv_base:4,mv_rowb:4,seg_base:4,seg_rowb:4,load_seg:1,load_rowb:1,load_cdf:4,save_cdf:4,src_base:1,src_rowb:1,read_back:50 TS_NEED=motion_field:1,seg_temporal:1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TPE=2 HW8=2 RCH2=1 PK10=1 REG_COPIES=1 REF_CACHE=16 REF_RING=16 TS_FRAMES=0,1,2,3 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf,$PWD/streams/inter/seg_tall_8bit.ivf" python tb/runner.py dec_host test_dec_host_align
run dec_host_align_lost ALIGN_NO_READ=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=2 TS_FRAMES=0 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" bash -c 'mkdir -p build; sed "s/strb(sv_cdf_base\[31:0\], w_d & reg_bus_pkg::AREA_AL, w_s)/strb(sv_cdf_base[31:0], w_d, w_s)/" rtl/dec_host.sv > build/dec_host_align_lost.sv; ! cmp -s rtl/dec_host.sv build/dec_host_align_lost.sv || { echo "%Error: no mask was taken out"; exit 1; }; TS_NETLIST=dec_host=$PWD/build/dec_host_align_lost.sv python tb/runner.py dec_host test_dec_host_align > logs/align-lost.txt 2>&1; grep -q "a burst crosses 4 KB" logs/align-lost.txt && echo "OK: {align_lost: caught}" || { echo "%Error: the fault was not caught"; exit 1; }'
# The interrupt, the watchdog, the lock on the reads, the idle pin (rtl/host_ctl.sv, docs/datasheet.md "Interrupt, idle, lock"; AV1-32). dec_host_irq: a host that reads a
# status register again only after an interrupt. _lost, _refused and _noframe: a cause taken out; host_ctl_unit_lost: the clear wins over a cause of the same clock; dec_host_idle_lost: idle does not know
# what the memory still owes after a soft reset. Each must be caught
run host_ctl_unit      OK_NEED=clear_and_set:300,fired:1000,irqs:1000,masked:1000,locked:1000 HC_UNIT=5 python tb/runner.py host_ctl
run host_ctl_unit_lost HC_UNIT=5 bash -c 'mkdir -p build; sed "s/st <= (st \& ~(\(.*\))) | set;/st <= (st | set) \& ~(\1);/" rtl/host_ctl.sv > build/host_ctl_unit_lost.sv; ! cmp -s rtl/host_ctl.sv build/host_ctl_unit_lost.sv || { echo "%Error: nothing was taken out"; exit 1; }; TS_NETLIST=host_ctl=$PWD/build/host_ctl_unit_lost.sv python tb/runner.py host_ctl > logs/host_ctl_unit_lost.txt 2>&1; grep -q "irq, read_ok, word" logs/host_ctl_unit_lost.txt && echo "OK: {host_ctl_unit_lost: caught}" || { echo "%Error: the fault was not caught"; exit 1; }'
run dec_host_irq       OK_NEED=sleeps:15,by_tile:4,by_frame:4,by_left:4,by_load:2,by_save:4,by_err:3,by_watchdog:2,by_idle:2,refused:3,noframe:3,locked:1,clock_off:1000 GATE_TWIN=1 TS_PAUSE=300 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TPE=2 HW8=2 RCH2=1 PK10=1 REG_COPIES=1 REF_CACHE=16 REF_RING=16 TS_FRAMES=0,1,2,3 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" python tb/runner.py dec_host test_dec_host_irq
run dec_host_irq_lost IRQ_LIMIT=300000 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TPE=2 HW8=2 RCH2=1 PK10=1 REG_COPIES=1 REF_CACHE=16 REF_RING=16 TS_FRAMES=0 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" bash -c 'mkdir -p build; sed "s/assign ev\[2\] = .*;/assign ev[2] = 0;/" rtl/dec_host.sv > build/dec_host_irq_lost.sv; ! cmp -s rtl/dec_host.sv build/dec_host_irq_lost.sv || { echo "%Error: nothing was taken out"; exit 1; }; TS_NETLIST=dec_host=$PWD/build/dec_host_irq_lost.sv python tb/runner.py dec_host test_dec_host_irq > logs/dec_host_irq_lost.txt 2>&1; grep -q "frames started, causes that came" logs/dec_host_irq_lost.txt && echo "OK: {dec_host_irq_lost: caught}" || { echo "%Error: the fault was not caught"; exit 1; }'
run dec_host_irq_refused IRQ_LIMIT=300000 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TPE=2 HW8=2 RCH2=1 PK10=1 REG_COPIES=1 REF_CACHE=16 REF_RING=16 TS_FRAMES=0 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" bash -c 'mkdir -p build; sed "s/ || (start\[1\] \&\& no_go);/;/" rtl/dec_host.sv > build/dec_host_irq_refused.sv; ! cmp -s rtl/dec_host.sv build/dec_host_irq_refused.sv || { echo "%Error: nothing was taken out"; exit 1; }; TS_NETLIST=dec_host=$PWD/build/dec_host_irq_refused.sv python tb/runner.py dec_host test_dec_host_irq > logs/dec_host_irq_refused.txt 2>&1; grep -q "causes 0x.*, not 0x22" logs/dec_host_irq_refused.txt && echo "OK: {dec_host_irq_refused: caught}" || { echo "%Error: the fault was not caught"; exit 1; }'
run dec_host_irq_noframe IRQ_LIMIT=300000 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TPE=2 HW8=2 RCH2=1 PK10=1 REG_COPIES=1 REF_CACHE=16 REF_RING=16 TS_FRAMES=0 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" bash -c 'mkdir -p build; sed "s/ || early || st_none;/ || early;/" rtl/dec_host.sv > build/dec_host_irq_noframe.sv; ! cmp -s rtl/dec_host.sv build/dec_host_irq_noframe.sv || { echo "%Error: nothing was taken out"; exit 1; }; TS_NETLIST=dec_host=$PWD/build/dec_host_irq_noframe.sv python tb/runner.py dec_host test_dec_host_irq > logs/dec_host_irq_noframe.txt 2>&1; grep -q "causes 0x.*, not 0x21" logs/dec_host_irq_noframe.txt && echo "OK: {dec_host_irq_noframe: caught}" || { echo "%Error: the fault was not caught"; exit 1; }'
run dec_host_lock_lost IRQ_LIMIT=300000 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TPE=2 HW8=2 RCH2=1 PK10=1 REG_COPIES=1 REF_CACHE=16 REF_RING=16 TS_FRAMES=0 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" bash -c 'mkdir -p build; sed "s/ || read_ok;/ || 1;/" rtl/dec_host.sv > build/dec_host_lock_lost.sv; ! cmp -s rtl/dec_host.sv build/dec_host_lock_lost.sv || { echo "%Error: nothing was taken out"; exit 1; }; TS_NETLIST=dec_host=$PWD/build/dec_host_lock_lost.sv python tb/runner.py dec_host test_dec_host_irq > logs/dec_host_lock_lost.txt 2>&1; grep -q "locked, and a CDF row was read" logs/dec_host_lock_lost.txt && echo "OK: {dec_host_lock_lost: caught}" || { echo "%Error: the fault was not caught"; exit 1; }'
run dec_host_irq_pin   OK_NEED=locked:2 TS_DBG_READ=0 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TPE=2 HW8=2 RCH2=1 PK10=1 REG_COPIES=1 REF_CACHE=16 REF_RING=16 TS_FRAMES=0 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" python tb/runner.py dec_host test_dec_host_irq
run dec_host_idle_lost TS_WARM=0ms TS_AXI_LAT=400 TS_AXI_OUT=8 TS_DONE_MAX=4000 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TPE=2 HW8=2 RCH2=1 PK10=1 REG_COPIES=1 REF_CACHE=16 REF_RING=16 TS_FRAMES=5 TS_IVF="$PWD/streams/inter/mf_small_8bit.ivf" bash -c 'mkdir -p build; sed "s/ || tr_owed || rd_live != .0);\$/);/" rtl/dec_host.sv > build/dec_host_idle_lost.sv; ! cmp -s rtl/dec_host.sv build/dec_host_idle_lost.sv || { echo "%Error: nothing was taken out"; exit 1; }; TS_NETLIST=dec_host=$PWD/build/dec_host_idle_lost.sv python tb/runner.py dec_host test_dec_host_warm > logs/dec_host_idle_lost.txt 2>&1; grep -q "idle is up with work or an access" logs/dec_host_idle_lost.txt && echo "OK: {dec_host_idle_lost: caught}" || { echo "%Error: the fault was not caught"; exit 1; }'
run dec_host_size_faults OK_NEED=size_faults:6,refused:6 bin/size_faults.sh build/size_faults   # each condition on it left out: its case finds it
run dec_host_bad_copy  FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_IVF="$ARGON/test4596.obu" BAD_CASES=leak:109,leak:9,leak:23 BAD_NEED_ERR=2 python tb/runner.py dec_host test_dec_host_bad   # a forbidden block copy vector shows nothing of the frame before: fails with recon_top's grey off, not with the vector let through (docs/damaged-streams.md)
run dec_host_bad_copymix FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_IVF="$PWD/tb/vectors/ibc_b64.ivf" BAD_CASES=tail:3 BAD_LIMIT=2000000 BAD_NEED_ERR=2 BAD_NEED_COPY=1 python tb/runner.py dec_host test_dec_host_bad   # refused and allowed block copies in one frame (2 and 5 in the model)
run dec_host_bad_ibcreset OK_NEED=good:3,resets_in_copy:3,one_read_a_row:1,more_reads_a_row:2 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_IVF="$PWD/tb/vectors/ibc_small.ivf" BAD_CASES=abortibc:1,abortibc:2,abortibc:5 python tb/runner.py dec_host test_dec_host_bad   # a soft reset on the very clock of a block copy's last read, then a good frame (K60-247); 287 bytes of nearly nothing but copies: tools/gen_y4m_copies.py
# 12-bit frames at two places of a stream with 8- and 10-bit ones, started by a host that does not look: refused with ERR bit 2, nothing written (K60-247)
run dec_host_bad_12bit OK_NEED=refused:8,good:12 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_REFUSE=1 BAD_IVF="$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf,$PWD/streams/synth2/c420_12bit.ivf,$PWD/streams/synth2/mono_8bit.ivf,$PWD/streams/synth2/c420_12bit.ivf,$PWD/streams/synth/natural_lf_cdef_lr_8bit.ivf" python tb/runner.py dec_host test_dec_host_bad
# a frame started before the one before it has left: refused with ERR bit 13, both pictures right (K60-280, docs/picture-flush.md)
# (two cases a suite: under five minutes each)
run dec_host_early_rows   OK_NEED=refused:2,good:3,rows2:2,ready:1,berr:1 SIM_FAST=1 SIM_THREADS=1 FBX=9 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 EARLY_FRAMES=2 COCOTB_TEST_FILTER=early_start EARLY_IVF="$PWD/streams/inter/state_late_8bit.ivf" EARLY_CASES=rows:2+r,berr python tb/runner.py dec_host test_dec_host_early
run dec_host_early_side   OK_NEED=refused:2,good:3,rows3:1,side:1,blind:1 SIM_FAST=1 SIM_THREADS=1 FBX=9 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 EARLY_FRAMES=2 COCOTB_TEST_FILTER=early_start EARLY_IVF="$PWD/streams/inter/state_late_8bit.ivf" EARLY_CASES=side,rows:3+b python tb/runner.py dec_host test_dec_host_early
run dec_host_early_first  OK_NEED=refused:2,good:2,twice:1,filters:1 SIM_FAST=1 SIM_THREADS=1 FBX=9 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 FL_STRIP=128 FB2_SLOTS=4 EARLY_FRAMES=2 COCOTB_TEST_FILTER=early_start EARLY_IVF="$PWD/streams/inter/state_late_8bit.ivf" EARLY_CASES=twice,rows:7 python tb/runner.py dec_host test_dec_host_early
run dec_host_early_last   OK_NEED=refused:3,good:3,last:1,ready:1,spins:3 SIM_FAST=1 SIM_THREADS=1 FBX=9 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 EARLY_FRAMES=2 COCOTB_TEST_FILTER=early_start EARLY_IVF="$PWD/streams/inter/state_late_8bit.ivf" EARLY_CASES=last+r,spin python tb/runner.py dec_host test_dec_host_early
run dec_host_early_quit   OK_NEED=refused:4,good:1,damaged:1,short:1,reset:1 SIM_FAST=1 SIM_THREADS=1 FBX=9 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 EARLY_FRAMES=2 COCOTB_TEST_FILTER=early_start EARLY_IVF="$PWD/streams/inter/state_late_8bit.ivf" EARLY_CASES=damaged,short,reset python tb/runner.py dec_host test_dec_host_early
run dec_host_early_owed   OK_NEED=refused:1,good:3,rows2:1,owed:1 SIM_FAST=1 SIM_THREADS=1 FBX=9 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 EARLY_FRAMES=2 COCOTB_TEST_FILTER=early_start EARLY_IVF="$PWD/streams/inter/state_late_8bit.ivf" EARLY_CASES=owed,plain python tb/runner.py dec_host test_dec_host_early
run dec_host_early_clock SIM_FAST=1 SIM_THREADS=1 FBX=9 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 COCOTB_TEST_FILTER=start_clock python tb/runner.py dec_host test_dec_host_early   # START at every clock around the end of a picture row, a sideband row and a CDF save
# The gate on the decoder's clock between two frames (K60-289, docs/chip-idle.md "Gate 1"). Every suite of dec_host runs with it; these have a second decoder on the
# clock that never stops beside it (GATE_TWIN=1), every output compared in every clock. _gate, with the chip's hold of 64: register writes around the clock in which it shuts, resets while it is shut,
# and planted faults. _gate_hold: clips and a host that pauses (tb/runner.py: a hold of 4, the fewest clocks that work). _gate_tile: tiles without a frame, which do not start (K60-298)
BENCH_CFG="REG_COPIES=1 TE=2 TPE=2 SB128=1 HW8=2 REF_RING=8 PK10=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3"
run dec_host_gate      OK_NEED=gate_faults:4 TS_PLUSARGS=+gate_hold=64 $BENCH_CFG bash tools/gate_faults.sh "write +gate_drop=1" "reset +gate_drop=7" "late +gate_late" "hold +gate_hold=2"
# the soft reset's length, given by reads as the datasheet says, on the fastest bus the register port allows (K60-303)
run dec_host_reset_len  OK_NEED=least:16,hard_resets:3,gate_faults:2 TS_PLUSARGS=+gate_hold=64 BENCH=test_dec_host_reset $BENCH_CFG RCH2=1 bash tools/gate_faults.sh "engine +rst_lost=1" "rest +rst_lost=3"
run dec_host_gate_up   OK_NEED=powerup_clocks:1 bash -c 'python tools/gate_powerup.py --out build/gate_up || exit 1; ! python tools/gate_powerup.py --out build/gate_up_fault --fault +gate_drop=7 > logs/gate-up-fault.txt && grep -q "^1 .*DIFFERENT" logs/gate-up-fault.txt || { echo "%Error: a gate that does not see the reset was not caught"; exit 1; }'   # power-up with random registers and the gate asleep: the reset reaches all of dec_top
run dec_host_gate_hold GATE_NEED=10 GATE_TWIN=1 TS_PAUSE=300 REG_COPIES=1 TS_NEED=inter:8,obmc:35 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
# the chip's hold of 64 with a host that waits longer than that: the chip's register copies, and the card's form with caches and packed 10-bit references
run dec_host_gate_64   GATE_NEED=10 GATE_TWIN=1 TS_PLUSARGS=+gate_hold=64 TS_PAUSE=300 REG_COPIES=1 TS_NEED=inter:8,obmc:35 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_gate_64rc GATE_NEED=3 GATE_TWIN=1 TS_PLUSARGS=+gate_hold=64 TS_PAUSE=300 TS_NO_RST=1 TS_NEED=bd10:3,inter:2 HW8=2 RCH2=1 PK10=1 ITX_UNROLL=1 REF_CACHE=16 SB128=1 TE=2 TPE=2 REF_RING=16 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter_10bit.ivf" TS_FRAMES=0,1,2 python tb/runner.py dec_host test_dec_host_inter
# frames with segment ids and with filter-intra blocks: their stores are read one clock and used in the next (K60-292's cut 4)
run dec_host_gate_seg  GATE_NEED=4 GATE_TWIN=1 TS_PAUSE=300 TS_NEED=seg_temporal:1,filter_intra:20 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TS_IVF="$PWD/streams/inter/seg_tall_8bit.ivf,$PWD/streams/inter/inter_warp_8bit.ivf" TS_FRAMES=0,1,2 python tb/runner.py dec_host test_dec_host_inter
run dec_host_gate_tile OK_NEED=noframe:1 GATE_NEED=5 GATE_TWIN=1 FBX=9 FBY=9 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TE=2 BAD_SEEDS=6 BAD_W=128 BAD_H=64 BAD_CASES=noframe,flip:1 BAD_NEED_ERR=0x4 python tb/runner.py dec_host test_dec_host_bad
# gate 1 with the ring of slots (K60-266): slow writes leave strips unread long behind the filters' end, and only `flush` holds the clock then. The ring's own comparison
# (GATE_TWIN_READS=ring) must pass, and must stop the run when that reason is taken out
run dec_host_gate_strips OK_NEED=gate_faults:1 GATE_TWIN_READS=ring BENCH=test_dec_host_inter TS_PLUSARGS=+gate_hold=64 TS_PAUSE=300 TS_NEED_RING=300 TS_NEED=bd10:1 PK10=1 TS_FLUSH_SLOW=1 FL_RDSTALL=5 TS_AXI_HOLD="m_rf_axi_:w=0.5/400" FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 FL_STRIP=128 FB2_SLOTS=4 TS_POOL=10 TE=2 TS_IVF="$PWD/streams/synth/natural_lf_cdef_lr_10bit.ivf" TS_FRAMES=0 bash tools/gate_faults.sh "flush +gate_drop=3"
run dec_host_rdberr    TS_NEED=inter:5 TS_RD_BERR=1,2,3,5 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$ARGON/test5439.obu" python tb/runner.py dec_host test_dec_host_inter   # failed reference reads in frames one behind the other, no soft reset: ERR bit 4 for each, and only for them (AV1-21)
run lockstep_verdicts  python3 tools/test_chip_lockstep.py     # the netlist comparison's verdicts: 1 only for a difference seen, 2 when nothing was judged (K60-311)
run features_unit       python3 tools/test_features.py     # the feature counts behind TS_NEED against another decoder's (K60-299)
run host_parser_unit   python3 tools/host/test_parser.py  # damaged streams: a clean error each, one bad unit loses a frame (AV1-21)
run host_recover_unit  OK_NEED=flips:400,gave_up:150,lost:1000 python3 tools/host/test_recover.py # a frame the decoder gives up is lost, the next one is right (AV1-21)
run host_pace_unit     python3 tools/host/test_pace.py    # decode.py --perf-recon over an image with the pace counters and one without (K60-230)
run dec_host_lanes_gen TS_NEED=palette:30,restored:4,tile_cols4:2,late:1000 TS_PERF_RECON=1 TS_TILE_LAT=6000:700 TS_DONE_MAX=10000 HW8=2 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TPE=2 REF_RING=8 TS_SEEDS=248,8,206 TS_SCREEN=1 TS_W=512 TS_H=128 TS_FORCE="tile_cols_log2=2" python tb/runner.py dec_host test_dec_host_inter
# the chip's variant: every part of the decoder with its own copy of the frame registers, compared with dec_host's in every clock (dec_top REG_COPIES, K60-277);
# _bit: one bit of the word at 0x204 arrives wrong at the last engine pair, which must end the run
run dec_host_cp_lanes REG_COPIES=1 TS_NEED=palette:30,restored:4,tile_cols4:2,late:1000 TS_PERF_RECON=1 TS_TILE_LAT=6000:700 TS_DONE_MAX=10000 HW8=2 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TPE=2 REF_RING=8 TS_SEEDS=248,8,206 TS_SCREEN=1 TS_W=512 TS_H=128 TS_FORCE="tile_cols_log2=2" python tb/runner.py dec_host test_dec_host_inter
run dec_host_cp_inter REG_COPIES=1 TS_NEED=inter:8,obmc:35,restored:15 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_cp_read   OK_NEED=read_windows:22,read_zero:11 REG_COPIES=1 TE=2 TPE=2 SB128=1 HW8=2 REF_RING=8 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 COCOTB_TEST_FILTER=read_windows python tb/runner.py dec_host test_dec_host_quit   # what the chip's dec_host reads back, and what the card's does
run dec_host_read      OK_NEED=read_windows:22 TE=2 TPE=2 SB128=1 HW8=2 REF_RING=8 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 COCOTB_TEST_FILTER=read_windows python tb/runner.py dec_host test_dec_host_quit
run dec_host_cp_bit REG_COPIES=1 TS_PLUSARGS=+cp_fault PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TS_IVF="$PWD/streams/inter/inter2a_8bit.ivf,$PWD/streams/inter/inter_obmc_8bit.ivf" bash -c 'python tb/runner.py dec_host test_dec_host_inter > logs/cp-bit.txt 2>&1; grep -q "the copy of engine pair 0 is not what dec_host has" logs/cp-bit.txt && echo "OK: {cp_bit: caught}" || { echo "%Error: the fault was not caught"; exit 1; }'
run check_faults_host   OK_NEED=check_faults:11 bash tools/check_faults.sh host build/check_faults_host    # checks nobody had seen fire, one planted fault each
runsh dec_host_lanes   TS_NEED=tile_cols4:5,inter:4,seg_temporal:3 SHARDS=2 HW8=2 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 TE=2 TPE=2 REF_RING=8 TS_IVF="$SEGS/te4_tall_8bit.ivf@0-1,$SEGS/te4_tall_8bit.ivf@1-3,$SEGS/te4_tall_8bit.ivf@3-" python tb/runner.py dec_host test_dec_host_inter
# Four tile engines (2026-11-20; nothing above runs more than two): the 256 x 768 picture in four tile columns of one
# 64-pixel superblock (aomenc --tile-columns=2 --aq-mode=3: a motion field and a segment map, both as bands).
# The last entry is the whole clip in one process: a shard starts from the model's state, so every frame before it is
# decoded by the model alone, and a fault that needs the hardware's own history stays hidden (BUG-35, 2026-11-29).
# With the BUG-35 fix taken out, this clip fails in frame 3 (13 samples of U, at both memory delays tried) and in
# frame 5 (4 samples), and passes in frame 4 (2026-12-26). That is little, and it hangs on the timing of the prediction
# lanes: whoever changes that timing takes the fix out once more and sees that this suite still fails.
# te4_flat (256 x 256, four frames): two still walls and a smooth sky beside the leaves, so that CDEF skips 18 of its 64
# units of 64x64 next to units it filters, across all three engine borders. te4_tall has no skipped unit: with such
# units filtered at a border it passes.
runsh dec_host_te4        TS_NEED=tile_cols4:11,inter:10,cdef_skip:9,seg_temporal:7,motion_field:10 HW8=2 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 TE=4 REF_RING=8 TS_IVF="$SEGS/te4_tall_8bit.ivf@0-1,$SEGS/te4_tall_8bit.ivf@1-3,$SEGS/te4_tall_8bit.ivf@3-5,$SEGS/te4_tall_8bit.ivf@5-,$SEGS/te4_tall_8bit.ivf,$SEGS/te4_flat_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter
run dec_host_te4_holds   TS_NEED_RING=300 TS_NEED=tile_cols4:2,inter:1 SB_HOLD=2 TS_NEED_HOLD=1 TS_PERF_RECON=1 TS_AXI_HOLD="m_rf_axi_:w=0.5/700" HW8=2 RCH2=1 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 FB2_SLOTS=8 TS_POOL=10 SB128=1 TE=4 TPE=2 REF_RING=8 TS_FRAMES=0,1 TS_IVF="$SEGS/te4_tall_8bit.ivf" python tb/runner.py dec_host test_dec_host_inter   # as dec_host_gen_holds, with the four engines and two columns of the chip: 135,406 clocks held in frame 1. Since K60-32 no other TE=4 suite gets there (dec_host_te4 had 96,244)
# the final picture's ring (rtl/pic_ring.sv, one port a memory, K60-265) read and written in one clock, which only a flush slower than the chain gives: behind
# super-resolution, with four tile columns, with every filter off (the shortest way from reconstruction to the ring), in one plane, 770 lines high. A slot asked
# for twice, or one of the three rules broken, ends any run of the decoder; TS_NEED_RING says that it was close
run dec_host_ring_sr     TS_NEED=superres:2,bd10:2,inter:1 TS_NEED_RING=300 TS_AXI_HOLD="m_rf_axi_:w=0.5/100" HW8=2 RCH2=1 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 REF_RING=8 TE=2 TS_IVF="$PWD/tb/vectors/superres_tall_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter   # 256x446, two frames upscaled from 8/13 (aomenc 2026-12-28); the Argon clips with super-resolution are too low: no read met a write there
run dec_host_ring_sr_cp  REG_COPIES=1 FL_STRIP=128 FB2_SLOTS=3 TS_FLUSH_SLOW=1 FL_RDSTALL=5 TS_NEED=superres:1,bd10:1 TS_NEED_RING=300 TS_AXI_HOLD="m_rf_axi_:w=0.5/700" HW8=2 RCH2=1 PK10=1 TS_FRAMES=0 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 REF_RING=8 TE=2 TS_IVF="$PWD/tb/vectors/superres_tall_10bit.ivf" python tb/runner.py dec_host test_dec_host_inter   # BUG-108: the chip's register copies and three slots under a picture two units wide, so that one slot alone is free: the hold needs the denominator from luma's copy, which left it out until 2026-12-30 (then: "whose slot is not free" in frame 0)
run dec_host_ring_cols   TS_NEED=tile_cols4:1,superres:1 TS_NEED_RING=300 TS_AXI_HOLD="m_rf_axi_:w=0.5/100" HW8=2 RCH2=1 PK10=1 FBX=11 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 REF_RING=8 TE=4 TPE=2 NBQ=4 TS_IVF="$PWD/streams/synth2/big_sb128_tiles_8bit.ivf,$ARGON/test6491.obu,$ARGON/test7463.obu" python tb/runner.py dec_host test_dec_host_inter
run dec_host_ring_off    TS_NEED_RING=300 TS_AXI_HOLD="m_rf_axi_:w=0.5/100" HW8=2 RCH2=1 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 REF_RING=8 TE=2 TS_SEEDS=7,8 TS_FMT=420 TS_W=128 TS_H=770 "TS_FORCE=loop_filter_level=[0,0,0,0];cdef=0;restoration=0;FrameRestorationType=[0,0,0]" python tb/runner.py dec_host test_dec_host_inter
run dec_host_ring_mono   TS_NEED_RING=300 TS_AXI_HOLD="m_rf_axi_:w=0.5/100" HW8=2 RCH2=1 PK10=1 FBX=10 FBY=10 ITX_LANES=2 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 TS_POOL=10 SB128=1 REF_RING=8 TE=2 TS_SEEDS=17,28 TS_FMT=mono TS_W=128 TS_H=770 python tb/runner.py dec_host test_dec_host_inter
# the stage-2a / 2b / 2c.1 streams (OBMC, wedge + DIFFWTD masks, inter-intra, scaled references via aomenc --resize-mode) encoded from streams/gen/motion_8bit.y4m (tools/gen_y4m_motion.py + aomenc, features restricted)
# WF-18 (2026-11-20): the eight-frame streams of ~40 M simulated ns (inter2b/c/d, OBMC, the masks, inter-intra) as frames
# 0-3 and 3-7 in processes of their own (overlapping by one frame, see runsh), the three short ones round-robin over three; in four shards it took 10,367 s
GIVFS=$(for s in inter2a_8bit inter_scaled_8bit inter_scaled2_8bit; do echo -n "$PWD/streams/inter/$s.ivf,"; done
        for s in inter2b_8bit inter2c_8bit inter2d_8bit inter_obmc_8bit inter_mask_8bit inter_mask2_8bit inter_ii_8bit; do echo -n "$PWD/streams/inter/$s.ivf@0-3,$PWD/streams/inter/$s.ivf@3-,"; done
        echo -n "$PWD/streams/inter/inter_wedge_8bit.ivf@0-3,$PWD/streams/inter/inter_wedge_8bit.ivf@3-6,$PWD/streams/inter/inter_wedge_8bit.ivf@6-"
        # 10-bit samples through every mask (wedge, DIFFWTD, inter-intra, OBMC): the other 10-bit stream here (inter_10bit) has ten OBMC blocks and none of the rest
        echo -n ",$PWD/streams/inter/inter_masks_10bit.ivf@0-2,$PWD/streams/inter/inter_masks_10bit.ivf@2-")
# K60-191: the streams that stand for the blend masks hold blocks of each kind (inter_mask has one DIFFWTD block and
# inter_mask2 nine wedge blocks; inter_wedge was made for the wedge and inter-intra masks, the mf_tall streams of
# dec_host_band carry the difference-weighted ones). A re-encoded stream that lost them fails here, not silently.
run mask_census        bash -c 'python3 tools/mask_census.py --min wedge=100,ii_smooth=200,ii_wedge=200 streams/inter/inter_wedge_8bit.ivf && python3 tools/mask_census.py --min wedge=30,diff0=4,diff1=5,ii_smooth=25,ii_wedge=20,obmc=130 streams/inter/inter_masks_10bit.ivf && python3 tools/mask_census.py --min diff0=200,diff1=150 streams/inter/mf_tall_8bit.ivf streams/inter/mf_tall128_8bit.ivf streams/inter/mf_tall1c_8bit.ivf && echo "OK: {mask_census: the mask streams hold their blocks}" || { echo "%Error: a mask stream has too few masked blocks"; exit 1; }'
runsh dec_inter          TS_NEED=scaled:200,wedge:95,diffwtd:6,ii_smooth:170,ii_wedge:170,obmc:120,distance:45,local_warp:600,global_warp:30,bd10:3 SHARDS=3 TS_STAGE=recon TS_IVF="$GIVFS" python tb/runner.py dec_top test_dec_inter
[[ $PAR -gt 1 ]] && pool_open
wait
only_ok "${suites[@]}"
[[ $PAR -gt 1 ]] && rc=$(( $(grep -c '^FAIL' "$out") > 0 ? 1 : 0 ))
echo "DONE rc=$rc $(date -Is)" >> "$out"
cat "$out"
exit $rc
