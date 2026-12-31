#!/bin/bash
# the design rules of the stage drc on every cell of the library alone, with nothing around it: what is marked then is the cell's own drawing, not a layout's.
#   synth/chip/lay/library_marks.sh <work dir> [threads]        writes synth/chip/lay/library_marks.tsv (cell, rule, place in the cell), read by tools/chip_lay_mend.py
if [ -z "$IN_BOX" ]; then
  set -euo pipefail; root=$(cd "$(dirname "$0")/../../.." && pwd); w=$(realpath -m "$1"); n=${2:-4}; Q=$HOME/chiplib/nangate45-lay; mkdir -p "$w"; . "$root/bin/dock.sh"
  python3 "$root/synth/chip/lay/drc_deck.py" "$Q/drc/FreePDK45_drc.py" "$w/drc_deck.py" 1
  dock --memory 8g -v "$w:/w" -v "$root/synth/chip/lay:/s:ro" -v "$Q:/p:ro" -e IN_BOX=1 -e N="$n" -- bash /s/library_marks.sh
  { printf 'cell\trule\tplace\n'; sort "$w/marks.tsv"; } > "$root/synth/chip/lay/library_marks.tsv"; echo "library_marks: $(wc -l < "$w/cells.txt") cells, $(wc -l < "$w/marks.tsv") marks"; exit
fi
set -e; cd /w; export HOME=/tmp; for p in /nix/store/*python3*-env/bin/python3; do "$p" -c 'import klayout.db' 2>/dev/null && { export py=$p; break; }; done; export PYTHONPATH=/p/util
"$py" -c "import klayout.db as d; l = d.Layout(); l.read('/p/gds/NangateOpenCellLibrary.gds'); print('\n'.join(sorted(c.name for c in l.each_cell() if c.name.rsplit('_X', 1)[-1].isdigit())))" > cells.txt
one() { set -e; rm -f "$1.lyrdb"
  "$py" -c "import sys, klayout.db as d; l = d.Layout(); l.read('/p/gds/NangateOpenCellLibrary.gds'); o = d.SaveLayoutOptions(); o.clear_cells(); o.add_cell(l.cell(sys.argv[1]).cell_index()); l.write(sys.argv[1] + '.gds', o)" "$1"
  "$py" /p/util/klayout_drc.py --deck=/w/drc_deck.py --in-gds="/w/$1.gds" --report-file="/w/$1.lyrdb" > "$1.log" 2>&1
  "$py" - "$1" <<'P'
import re, sys
c = sys.argv[1]; t = open(c + '.lyrdb').read(); out = []
for i in re.findall(r'<item>(.*?)</item>', t, re.S):
    v = re.search(r'<value>(.*?)</value>', i, re.S)[1]; out.append('\t'.join((c, re.search(r'<category>(.*?)</category>', i)[1].strip("'"), ' '.join(f'{float(a):.4f},{float(b):.4f}' for a, b in re.findall(r'(-?[\d.]+),(-?[\d.]+)', v)))))
open(c + '.tsv', 'w').write(''.join(x + '\n' for x in out))
P
}; export -f one
xargs -P "$N" -I{} bash -c 'one {}' < cells.txt
while read -r c; do cat "$c.tsv"; done < cells.txt > marks.tsv
