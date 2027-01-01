#!/usr/bin/env bash
# collide_faults.sh [outdir]: a word read in the clock of its write (K60-311, docs/chip-collisions.md), one mistake a copy. Each has to be stopped by the check in
# the RTL that names the memory: the order of read and write hangs on two units there, and the old word the arrays give would hide the mistake.
# CF_FAULTS="name name": only these. CF_SHOW=1: say what stopped the others.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); o=${1:-$root/build/collide_faults}; rm -rf "$o"; mkdir -p "$o"; o=$(cd "$o" && pwd); cd "$root"; seen=0; bad=0
f() {  # name, module, sed script, the check's message, then the bench: VAR=value ... top [test]
  local n=$1 m=$2 s=$3 w=$4; shift 4; [ -z "${CF_FAULTS:-}" ] || [[ " $CF_FAULTS " == *" $n "* ]] || return 0
  sed "$s" "rtl/$m.sv" > "$o/$n.sv"; cmp -s "rtl/$m.sv" "$o/$n.sv" && { echo "collide_faults.sh: $n changes nothing in $m"; bad=1; return; }
  local e=(); while [[ "$1" == *=* ]]; do e+=("$1"); shift; done
  env "${e[@]}" TS_NETLIST="$m=$o/$n.sv" TS_BUILD_TAG="cf$n" python tb/runner.py "$@" > "$o/$n.log" 2>&1; local rc=$?
  if [ $rc != 0 ] && grep -q "$w" "$o/$n.log"; then seen=$((seen + 1)); echo "$n: $(grep -m 1 -oE "$w.*" "$o/$n.log" | cut -c1-140)"
  else echo "collide_faults.sh: '$n' was not stopped by its check (rc $rc), see $o/$n.log"; bad=1; [ -z "${CF_SHOW:-}" ] || grep -hE "%Error|%Fatal|Assertion|\\\$fatal|PASS=" "$o/$n.log" | head -3 | cut -c1-220; fi
}
f strip   mc_filt   "s/hdrain <= h_owe; hst/hdrain <= 3'd0; hst/" "mc_filt: strip memory .* in the clock of its write" HW8=2 mc_filt    # the vertical pass of a run of few rows starts before the strip has them
f parked  mc_filt   "s/pred_m\([0-3]\)\[pdr_addr\]/pred_m\1[pd_a]/g; s/pwr_addr == pdr_addr/pwr_addr == pd_a/g; s/^    logic        prd_re, srd_re, pdr_re;/&\n    logic [7:0] pd_a; assign pd_a = (pk_we != 4'd0) ? pwr_addr : pdr_addr;/" "mc_filt: the parked words at .* in the clock of their write" HW8=2 mc_filt    # a read that meets a write goes to the word being written
f resid   itx2d     "s/rs_raddr\[\(g*b\)\]/((wr_all_r \&\& (wr_col_r || wr_flat_r)) ? rs_waddr[\1] : rs_raddr[\1])/g; s/((wr_all_r [^:]*: rs_raddr\[b\]) =/rs_raddr[b] =/" "itx2d: the residual's bank" ITX_UNROLL=1 ITX2D_ITERS=40 itx2d   # a read that meets a write goes to the word being written
f bound   lr_bstore "s/{bl_k\[1:0\], r_seg}/(wr_valid ? {wr_tag[3:2], w_seg[CW-2:0]} : {bl_k[1:0], r_seg})/g" "lr_bstore: boundary .* in the clock of its write" FC_SR=1 TS_FMT=420 TS_W=133 TS_H=99 TS_SEEDS=41,42,43 fc_top_tb_top test_fc_top   # a read that meets a write goes to the word being written
f mvsb    mv_mem    "s/{rd_row\[4:0\], rd_col\[5:0\]}/((fill \&\& !(rd_row >= b_r \&\& rd_row < b_r + MIW'(b_h) \&\& rd_col >= b_c \&\& rd_col < b_c + MIW'(b_w))) ? {w_rr[4:0], w_cc[5:0]} : {rd_row[4:0], rd_col[5:0]})/g" "mv_mem: position" mv_mem   # a read that meets a write goes to the word being written
f mvl1    mv_mem    "s/{r_par, rd_col\[ML2C-1:0\]}/(w_l1 ? {w_par, w_cc[ML2C-1:0]} : {r_par, rd_col[ML2C-1:0]})/g" "mv_mem: position" mv_mem   # a read that meets a write goes to the word being written
f mvlf    mv_mem    "s/{rd_row\[2\], rd_col\[ML2C-1:1\]}/(w_lf ? {w_rr[2], w_cc[ML2C-1:1]} : {rd_row[2], rd_col[ML2C-1:1]})/g" "mv_mem: position" mv_mem   # a read that meets a write goes to the word being written
f mvown   blk_syntax "s/assign last_hit = last_v \&\&/assign last_hit = 1'b0 \&\& last_v \&\&/" "tile_syntax: position .* of the block being filled" TS_SCREEN=1 TS_SEEDS=1,2,3,4,5,241,7,8 tile_syntax   # blk_syntax does not keep the block before: the read goes to the word of the fill
f lrunit  mi_store  "s/assign u_raddr = \(.*\);/logic u_re; assign u_re = lrr_re || lr_we; assign u_raddr = lr_we ? u_waddr : \1;/; s/if (lrr_re) u_rdata/if (u_re) u_rdata/; s/lrr_re \&\& lr_we/u_re \&\& lr_we/g" "mi_store: restoration unit" TS_STAGE=lr TS_SEEDS=2,3,4,5,7,8 dec_top   # every record written is read in that clock
f room    fc_plane  "s/^    sr_stream #(.CW(CW), .NL(1)) u_srb/    logic [8*PW+10:0] z [50]; logic [8*PW+10:0] z0; always_ff @(posedge clk) begin z[0] <= z0; for (int i = 1; i < 50; i++) z[i] <= z[i-1]; end assign {bu_v, bu_last, bu_tag, bu_line} = z[49];\n&/; s/.out_valid(bu_v), .out_ready(1'b1), .out_line(bu_line), .out_tag(bu_tag), .out_last(bu_last)/.out_valid(z0[8*PW+10]), .out_ready(1'b1), .out_line(z0[0 +: 8*PW]), .out_tag(z0[8*PW +: 9]), .out_last(z0[8*PW+9])/" "fc_plane: restoration reads line .* only" TS_FMT=420 TS_W=16 TS_H=72 TS_SEEDS=3,42 fc_top_tb_top test_fc_top   # the boundary lines reach the store 50 clocks late
[ $bad = 0 ] && echo "OK: {'faults_seen': $seen}"; exit $bad
