#!/usr/bin/env bash
# bin/ip_faults.sh [name ...]: faults planted in the top around dec_host (rtl/openav1_ip.sv, ip_reset.sv, axi_win.sv; K60-315). The bench
# tb/test_openav1_ip.py must fail on each, in the test named here. Run from the repository root after `source env.sh`; one core.
# Exit 0: every one was found.
set -u
mkdir -p build/ip_faults logs
n=0; bad=0
try() {  # name, module, WIN, the test that must fail, sed expression
  [ $# = 5 ] || { echo "ip_faults.sh: $1: wrong line" >&2; exit 2; }
  [ -z "$ONLY" ] || [[ " $ONLY " == *" $1 "* ]] || return 0
  local f=build/ip_faults/$1.sv log=logs/ip_fault_$1.log
  sed -E "$5" rtl/$2.sv > $f
  cmp -s rtl/$2.sv $f && { echo "$1: NOT PLANTED, the expression fits nothing in rtl/$2.sv"; bad=$((bad + 1)); return; }
  n=$((n + 1))
  TS_BUILD_TAG=f_$1 IP_WIN=$3 TS_MAKE_JOBS=1 TS_NETLIST=$2=$f python tb/runner.py openav1_ip > $log 2>&1
  if ! grep -q "TESTS=" $log; then echo "$1: DID NOT RUN, $log"; bad=$((bad + 1))
  elif grep -qE "test_openav1_ip\.$4 +FAIL" $log; then echo "$1: found by $4: $(grep -m1 -oE "AssertionError: .*" $log | cut -c1-150)"; rm -rf build/openav1_ip_w$3_f_$1*
  else echo "$1: NOT FOUND by $4, $log"; bad=$((bad + 1)); fi
}
ONLY="$*"
# reset and gates
try late_quiet   ip_reset   1 resets  's/open_q <= 1.b0; end/end/'
try short_reset  ip_reset   1 resets  's/RISE = 5.d20/RISE = 5'"'"'d9/'
try async_host   ip_reset   1 resets  's/aresetn_i : h1;/aresetn_i : (h1 \&\& aresetn_i);/'
try test_sync    ip_reset   1 resets  's/h_rstn = test_mode \?/h_rstn = 1'"'"'b0 ?/'
try no_gate      ip_gate    1 power   's/\{W\{en\}\}/({W{en}} | W'"'"'(2))/'
try no_iso       openav1_ip 1 resets  's/pass = open && iso_n/pass = open/'
try host_behind  openav1_ip 1 resets  's/ & \{3\{pass\}\};/;/'
# the windows, channel by channel
try ar_luma      axi_win    1 windows 's/ar_bad\[i\] = on/ar_bad[i] = i != 0 \&\& on/'
try ar_chroma    axi_win    1 windows 's/ar_bad\[i\] = on/ar_bad[i] = i != 1 \&\& on/'
try ar_state     axi_win    1 windows 's/ar_bad\[i\] = on/ar_bad[i] = i != 2 \&\& on/'
try aw_state     axi_win    1 windows 's/aw_bad\[i\] = on/aw_bad[i] = i != 0 \&\& on/'
try aw_picture   axi_win    1 windows 's/aw_bad\[i\] = on/aw_bad[i] = i != 1 \&\& on/'
try swapped      openav1_ip 1 windows 's/\.ar_v\(\{h_m_arvalid, h_rf2_arvalid, h_rf_arvalid\}\)/.ar_v({h_m_arvalid, h_rf_arvalid, h_rf2_arvalid})/'
try edge_low     axi_win    1 windows 's/p < l \|\|/p <= l ||/'
try edge_high    axi_win    1 windows 's/p > h;/p > h + 28'"'"'d1;/'
try strobes      axi_win    1 windows 's/n != .0 \? bq\[rp\] : aw_bad/n == 4'"'"'d1 ? aw_bad[i] : n != '"'"'0 ? bq[rp] : aw_bad/'
try beat_first   axi_win    1 windows 's/known     = n != .0 \|\| push/known     = 1'"'"'b1/'
try waits_taken  axi_win    1 windows 's/known     = n != .0 \|\| push/known     = n != '"'"'0 \&\& !seen/'
try eight        axi_win    1 full    's/!n\[3\]/!(n == 4'"'"'d9)/g'
# the error bits and the lock
try err_kind     axi_win    1 windows 's/\{\|\(aw_bad \& aw_v_d\), \|\(ar_bad \& ar_v\)\}/{|(ar_bad \& ar_v), |(aw_bad \& aw_v_d)}/'
try err_sticky   axi_win    1 windows 's/err <= \(err \& .*\) \| \{/err <= {/'
try err_clear    axi_win    1 windows 's/a == 3.d5\) \? d\[1:0\]/a == 3'"'"'d5) ? 2'"'"'b11/'
try lock_open    axi_win    1 lock    's/a <= 3.d4 \&\& \(lock/a <= 3'"'"'d3 \&\& (lock/'
try lock_soft    axi_win    1 lock    's/\(lock \|\| !idle\)/(!idle)/'
try busy_write   axi_win    1 lock    's/\(lock \|\| !idle\)/lock/'
try strobe_part  axi_win    1 lock    's/be != 4.hF \|\| //'
# the register port, the constants, the top without windows
try lite_word    openav1_ip 1 lite    's/w_open \&\& !w_own \&\& !w_got;/!w_got;/'
try ids          openav1_ip 1 constants 's/assign m_rf2_axi_arid = .*AXI_ID\);/assign m_rf2_axi_arid = '"'"'0;/'
try off_strobe   openav1_ip 0 off     's/m_rf_axi_wstrb = h_rf_wstrb;/m_rf_axi_wstrb = h_rf_wstrb \& ~64'"'"'d1;/'
echo "{ip_faults: $n planted, $bad not found or not run}"
[ $bad = 0 ] && [ $n -gt 0 ] && echo "OK: {'ip_faults': $n}"
