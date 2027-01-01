#!/usr/bin/env bash
# chip_text_same.sh <commit>: is the chip's text (rtl/*.sv with SYNTHESIS defined, without comments, line breaks or spaces) of this tree that of the commit? For a
# change that may touch simulation only. Every file changed since then is compared; a file that cannot be read or gives no module or package is an error.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1; source env.sh > /dev/null 2>&1; rev=${1:?commit}; d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; bad=0; n=0
git archive "$rev" rtl | tar x -C "$d" || exit 1
text() { (cd "$1" && verilator -E -P -DSYNTHESIS -Irtl "$2") | grep -oE '"[^"]*"|[][(){};,]|[A-Za-z0-9_$.]+|[^][(){};,A-Za-z0-9_$. \t"]+' > "$3" && [ "$(grep -cE '^(endmodule|endpackage|endinterface)' "$3")" -gt 0 ] && [ "$(wc -l < "$3")" -gt 20 ]; }
for f in $( (git diff --name-only "$rev" -- 'rtl/*.sv'; git ls-files -o --exclude-standard 'rtl/*.sv') | sort -u); do
  text "$PWD" "$f" "$d/new" || { echo "%Error: $f gives no text"; bad=1; continue; }
  text "$d" "$f" "$d/old" || { echo "%Error: $f gives no text at $rev"; bad=1; continue; }
  if cmp -s "$d/old" "$d/new"; then echo "same $f, $(wc -l < "$d/new") words"; n=$((n + 1)); else echo "%Error: $f differs"; diff "$d/old" "$d/new" | head -8; bad=1; fi
done
[ $n -gt 0 ] || { echo "%Error: nothing was compared"; bad=1; }
[ $bad = 0 ] && echo "OK: {'same': $n}"; exit $bad
