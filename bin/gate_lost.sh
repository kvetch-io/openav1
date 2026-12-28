#!/usr/bin/env bash
# gate_lost.sh: the gates and block gates that ended without a word. gate.sh and blk_gate.sh write a start line and, from an exit trap,
# a result line to ~/logs/gate-runs.log; SIGKILL and a power cut leave the first alone. For every start line whose process is
# gone and which has no result line this writes one (rc=lost), and the ABORT verdict into the gate's own file if no later run
# has it. The Pi's watcher runs it every 10 min before it reads the log. Run by hand it does the same.
set -u
R=~/logs/gate-runs.log; [ -f $R ] || exit 0
while read -r at tag _ pid wt file; do
  p=${pid#pid=}
  # its own process, not another that got the number: both scripts' names end in gate.sh. Looked at before the log is: the line is
  # written before the process ends
  { tr '\0' ' ' < /proc/$p/cmdline; } 2>/dev/null | grep -q "gate\.sh" && continue
  grep -qE "^[^ ]+ $tag rc=[^ ]+ .* $pid " $R && continue
  note='; its ticket on the Builds board is still open'; [[ $tag == blk-* ]] && note=
  if [ "$(grep -E "^[^ ]+ $tag start " $R | tail -1)" = "$at $tag start $pid $wt $file" ]; then
    v=PF_GATE_ABORT; [[ $tag == blk-* ]] && v=BLK_GATE_ABORT
    printf '%s\n' "ABORT: the gate started $at has no process and no result: killed (SIGKILL) or a power cut" $v >> $file
  fi
  echo "$(date -Is) $tag rc=lost ? pass ? fail $pid $wt $file: started $at, no process and no result line: killed (SIGKILL) or a power cut$note" >> $R
done < <(grep -E "^[^ #]+ [^ ]+ start pid=[0-9]+ " $R)
exit 0
