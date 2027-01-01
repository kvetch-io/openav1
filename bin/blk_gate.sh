#!/usr/bin/env bash
# blk_gate.sh <block> <test env...> : netlist replay of one chain block: record the block's unit test (RTL, vcd), generate the
# replay harness, synthesise the block out of context for the card's part, replay the vectors against the RTL (control) and
# the funcsim netlist.
#   BGW=<worktree at the commit> [BGTEST=<test>] [BG_GEN="--gate v:sig,.."] [BLK_RTL="pkg .. block"] bin/blk_gate.sh <block> [VAR=value ...]
# BG_GEN: options for tools/gen_replay.py (cdef_stream: --gate dw_we:dw_row,dw_col,dw_info). BLK_RTL: the RTL control's files, in
# order; without it there is no control and the log says so. Steps in ~/gate/<block>/blk_gate.txt, last line BLK_GATE_DONE,
# BLK_GATE_FAILED or BLK_GATE_ABORT (exit status 0 for the first only), and a line in ~/logs/gate-runs.log, as bin/gate.sh.
set -u
export SRAM_OLD=1     # the recording is for a netlist whose memories give the old word (tb/runner.py)
blk=$1; shift
BIN=$(cd "$(dirname "$0")" && pwd); W=${BGW:-~/openav1-wt-card}; G=~/gate/$blk; mkdir -p $G; L=$G/blk_gate.txt; : > $L
blk_end() {     # however the script ends, by a signal too
  local rc=$? last ok
  case "$(tail -1 $L)" in BLK_GATE_DONE) ;; BLK_GATE_FAILED|BLK_GATE_ABORT) [ $rc != 0 ] || rc=1;; *) echo "ABORT: ended without a verdict (rc=$rc: a signal, or an error of the script itself)" >> $L; echo BLK_GATE_ABORT >> $L; [ $rc != 0 ] || rc=1;; esac
  ok=0; [ $rc = 0 ] && ok=1; last=$(tail -2 $L | tr "\n" " " | cut -c1-300)
  echo "$(date -Is) blk-$blk rc=$rc $ok pass $((1 - ok)) fail pid=$$ $W $L: $last" >> ~/logs/gate-runs.log
  exit $rc
}
trap blk_end EXIT
echo "$(date -Is) blk-$blk start pid=$$ $W $L" >> ~/logs/gate-runs.log      # SIGKILL and a power cut run no trap: bin/gate_lost.sh writes the result then
abort() { echo "ABORT: $*" >> $L; echo BLK_GATE_ABORT >> $L; exit 1; }
cd $W || abort "no worktree $W"
source env.sh && source /opt/Xilinx/2025.2.1/Vivado/settings64.sh >/dev/null || abort "env.sh or Vivado's settings"
echo "worktree $(git log --oneline -1 | cut -c1-50) $(date -u +%H:%M)" >> $L
rm -rf build/${blk}_bg
env "$@" TS_BUILD_TAG=bg WAVES=1 WAVE_FMT=vcd WAVE_DEPTH=1 timeout 3000 python tb/runner.py $blk ${BGTEST:-} > $G/rec.log 2>&1; rc=$?
echo "twin rc=$rc $(grep -oE 'OK: \{.*|AssertionError.*' $G/rec.log | tail -1 | cut -c1-140)" >> $L
[ $rc = 0 ] || abort "the block's own test failed while recording, see $G/rec.log: $(tail -1 $G/rec.log | cut -c1-160)"
B=$(ls -d build/${blk}*_bg 2>/dev/null | head -1); [ -f "$B/dump.vcd" ] || abort "no dump.vcd in ${B:-build/${blk}*_bg}"
python tools/gen_replay.py rtl/$blk.sv --maxv 400000 ${BG_GEN:-} > $G/replay_$blk.sv 2> $G/gen_replay.lists || abort "gen_replay failed: $(tail -2 $G/gen_replay.lists)"
IN=$(grep -o -- "--in [^ ]*" $G/gen_replay.lists | head -1 | cut -c6-); OUT=$(grep -o -- "--out [^ ]*" $G/gen_replay.lists | head -1 | cut -c7-)
python tools/vcd2vec.py $B/dump.vcd TOP.$blk clk --in $IN --out $OUT > $G/raw.hex 2> $G/vec.err || abort "vcd2vec failed: $(tail -1 $G/vec.err | cut -c1-160)"
cut -d" " -f1 $G/raw.hex | head -n 400000 > $G/vec.hex; cut -d" " -f2 $G/raw.hex | head -n 400000 > $G/vec.hex.out
echo "vectors: $(wc -l < $G/vec.hex) ($(tail -1 $G/vec.err | cut -c1-80))" >> $L
rm -f $B/dump.vcd $G/raw.hex
[ -s $G/vec.hex ] || abort "no vectors recorded"
S=~/openav1-synth/$blk-bg; rm -f $S/vivado.log $S/post_synth.dcp      # an earlier run's would be replayed after a failed synthesis
SYNTH_PART=xcu200-fsgd2104-2-e synth/vivado/run.sh -t $blk 11 11 bg > $G/synth.log 2>&1; rc=$?
[ $rc = 0 ] && grep -q SYNTH_DONE $S/vivado.log && [ -f $S/post_synth.dcp ] || abort "synth rc=$rc: $(grep -hm1 -iE '^ERROR' $S/vivado.log $G/synth.log 2>/dev/null | cut -c1-200)"
$BIN/../tools/ram_we_check.py --log $S/vivado.log >> $L 2>&1 || abort "Synth 8-7032 on a memory whose write enables no check reads (tools/ram_we_check.py)"
echo "synth rc=$rc $(grep -E '^\| CLB LUTs' $S/util.rpt | awk -F'|' '{print $3}' | tr -d ' ') LUT; 8-4767: $(grep -c 'Synth 8-4767' $S/vivado.log); 8-6901: $(grep -c 'Synth 8-6901' $S/vivado.log)" >> $L
[ -n "${BLK_RTL:-}" ] || echo "RTL control: none (BLK_RTL not given)" >> $L
$BIN/../tools/gate_block.sh $blk bg $S/post_synth.dcp vec.hex $(for f in ${BLK_RTL:-}; do echo -n "$W/rtl/$f.sv "; done) >> $L 2>&1 || abort "gate_block.sh failed"
# itx2d's own (WF-83)
if grep -q "Synth 8-7032" $S/vivado.log; then $BIN/../tools/ram_we_check.py $G/${blk}_bg.v >> $L 2>&1 || abort "itx2d's transpose memory has wrong write enables in the netlist"; fi
want=1; [ -n "${BLK_RTL:-}" ] && want=2
if [ "$(grep -cE "^(RTL control|netlist)( \(verilator\))?: REPLAY .* 0 mismatches -> PASS" $L)" = $want ]; then echo BLK_GATE_DONE >> $L; else echo BLK_GATE_FAILED >> $L; exit 1; fi
