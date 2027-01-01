#!/usr/bin/env bash
# mc_rows_faults.sh [outdir]: mistakes in the vertical pass of scaled runs (rtl/mc_filt.sv, K60-300), one a copy. tb/test_mc_rows.py must fail on every
# one of them with a wrong sample or a wrong number of clocks, and pass on a copy without one. MR_FAULTS="name name": only these.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); o=${1:-$root/build/mc_rows_faults}; src=$root/rtl/mc_filt.sv; rm -rf "$o"; mkdir -p "$o"; o=$(cd "$o" && pwd)
names=()
f() {  # name, sed script
  [ -z "${MR_FAULTS:-}" ] || [[ " $MR_FAULTS " == *" $1 "* ]] || return 0
  sed "$2" "$src" > "$o/$1.sv"; names+=("$1")
  [ "$1" = none ] || [ "$(diff "$src" "$o/$1.sv" | grep -c '^>')" = 1 ] || { echo "mc_rows_faults.sh: $1 does not change one line of $src" >&2; exit 1; }
}
f none     ""
f shift    "s/if (v0_v \&\& v0_rd \&\& v0_gv\[j\]) begin/if (v0_v \&\& v0_gv[j]) begin/"      # the window moves in a clock without a read too: a row twice in it
f early    "s/if (v0_v \&\& v0_rd \&\& v0_gv\[j\]) begin/if (v1_v \&\& v1_gv[j]) begin/"       # it moves behind every row's sums, as until K60-300
f lane     "s/if (v0_v \&\& v0_rd \&\& v0_gv\[j\]) begin/if (v0_v \&\& v0_rd \&\& v0_gv[j] \&\& j != 3) begin/"   # lane set 3 keeps its rows
f group    "s/vpos <= 17'(v_yf0); vk <= 7'd0; /vpos <= 17'(v_yf0); /"                                            # the next group of four goes on with the rows of the one before
f run      "s/vk <= q_ty ? 7'd3 : 7'd0; vi <= 7'd0;/if (!q_scaled) vk <= q_ty ? 7'd3 : 7'd0; vi <= 7'd0;/"       # a run begins at the row where the one before (a trimmed one: row 3) left the counter
f stall    "s/V_RUNS: if (!f_stall) begin/V_RUNS: if (f_stall) begin if (vs_rd \&\& !vs_c) vk <= vk + 7'd1; end else begin/"   # a row is counted as read while the pass stands still
f stallrow "s/V_RUNS: if (!f_stall) begin/V_RUNS: if (f_stall) begin if (!vs_rd) vi <= vi + 7'd1; end else begin/"   # an output row without a read is passed over while it stands still
f fewer    "s/assign vs_c   = (vk >= vs_end);/assign vs_c   = (vk >= vs_end) || (v_ys > 12'd1024 \&\& vi != 0 \&\& vk + 7'd1 == vs_end);/"    # one row too few before an output row at steps over 1024
f again    "s/assign vs_rd  = (vk <= vs_end);/assign vs_rd  = (vk <= vs_end) || (vk == vs_end + 7'd1 \&\& vi != 0);/"   # an output row that needs no new row reads one
f parked   "s/assign pdr_re = .*/assign pdr_re = srd_re;/"                                                       # the parked words are read with the strip rows, not with the output rows
f parkedq  "s/if (v0_v \&\& v0_c \&\& v0_p) pl_q1/if (v0_v \&\& v0_rd \&\& v0_p) pl_q1/"       # ... and loaded with them
f phase    "s/v0_i <= vi; v0_ph <= vpos\[9:6\];/v0_i <= vi; if (vs_rd) v0_ph <= vpos[9:6];/"                       # an output row without a read takes the filter of the one before
f across   "s/q_scaled <= p_scaled \&\& (p_ys != 12'd1024);/q_scaled <= p_scaled;/"                                   # a run scaled across only takes the scaled pass: right samples, too many clocks
f swapped  "s/q_scaled <= p_scaled \&\& (p_ys != 12'd1024);/q_scaled <= p_scaled \&\& (p_xs != 12'd1024);/"         # the step across is asked, not the one down
f nearly   "s/q_scaled <= p_scaled \&\& (p_ys != 12'd1024);/q_scaled <= p_scaled \&\& (p_ys[11:1] != 11'd512);/"    # a step of 1025 down is taken for 1024
# the horizontal pass of HW8 = 2: two groups a clock
f hstep    "s/p_wx <= p_wx + (22'(p_xs) << 9);/p_wx <= p_wx + (22'(p_xs \& 12'hffe) << 9);/"            # the lowest bit of the step is lost from one pair of groups to the next
f hrow     "s/hk <= 5'd0; p_wx <= p_wx0;/hk <= 5'd0;/"                                                       # a row begins where the one before ended
f hodd     "s/(h4_gv\[i \& 1\] \&\& (h4_k\[0\] == 1'(i >> 1)))/(h4_gv[i \& 1] \&\& (i < 2))/"               # the second pair of a quad goes to the lanes of the first
f hpair    "s/h0_gv <= NS'({6'({hk, 1'b1}) < 6'(p_ngrp), 1'b1});/h0_gv <= NS'(1);/"                          # the second group of a pair is not written
f hring    "s/PAW'(p_ring \&\& (4'(j)/PAW'(p_warp \&\& (4'(j)/"                                              # the lanes before the first word do not go on to the next octet
f hplace   "s/k <= 2\*i; k++) if (h1_o/k < 2*i; k++) if (h1_o/"                                             # the last place a lane can begin at (a step of 2048) is missing
f hphase   "s/subpel_tap(p_fidx, h1_p\[(4 \* j + l) \& 7\], 3'(t))/subpel_tap(p_fidx, h1_p[l], 3'(t))/"      # the second group takes the filters of the first
cd "$root"; seen=0; bad=0
for n in "${names[@]}"; do
  TS_NETLIST=mc_filt=$o/$n.sv TS_BUILD_TAG=${MR_TAG:-mcr}$n python tb/runner.py mc_filt test_mc_rows > "$o/$n.log" 2>&1; rc=$?
  if [ "$n" = none ]; then [ $rc = 0 ] || { echo "mc_rows_faults.sh: fails without a fault, see $o/$n.log"; bad=1; }
  elif [ $rc != 0 ] && why=$(grep -oE "AssertionError: (run |[0-9]+ runs ).*" "$o/$n.log" | head -n 1) && [ -n "$why" ]; then seen=$((seen + 1)); echo "$n: seen, ${why:16:150}"
  # mc_filt's own check stops a run before the samples are compared (K60-311)
  elif [ $rc != 0 ] && why=$(grep -oE "%Fatal: .*mc_filt: .* in the clock of (its|their) write" "$o/$n.log" | head -n 1) && [ -n "$why" ]; then seen=$((seen + 1)); echo "$n: seen, mc_filt:${why##*mc_filt:}"
  else echo "mc_rows_faults.sh: '$n' was not seen (rc $rc), see $o/$n.log"; bad=1; fi
done
# runs that mc_filt cannot hold, one value past its limit in each (rtl unchanged): its check at the start must stop them; a run at the limits starts
if [ -z "${MR_FAULTS:-}" ] || [[ " $MR_FAULTS " == *" limits "* ]]; then
  for r in 32,32,2048,2048 32,32,64,64 64,32,2048,1024 32,64,1024,2048 32,32,2049,1024 32,32,1024,2049 32,32,63,1024 32,32,1024,63; do
    MB_RUN=$r TS_BUILD_TAG=${MR_TAG:-mcr}limits python tb/runner.py mc_filt test_mc_bad_run > "$o/limits-$r.log" 2>&1; rc=$?
    IFS=, read -r w h xs ys <<< "$r"; msg="mc_filt: a scaled run of $w x $h with steps $xs, $ys"
    case $r in
      32,32,2048,2048|32,32,64,64) [ $rc = 0 ] && ! grep -q "a scaled run of" "$o/limits-$r.log" || { echo "mc_rows_faults.sh: a run at the limits, $r, was refused, see $o/limits-$r.log"; bad=1; } ;;
      *) if [ $rc != 0 ] && grep -qF "$msg" "$o/limits-$r.log"; then seen=$((seen + 1)); echo "run $r: stopped"; else echo "mc_rows_faults.sh: run $r was not stopped (rc $rc), see $o/limits-$r.log"; bad=1; fi ;;
    esac
  done
fi
[ $bad = 0 ] && echo "OK: {'faults_seen': $seen}"; exit $bad
