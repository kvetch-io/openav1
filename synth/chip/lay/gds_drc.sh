#!/bin/sh
# in the container (bin/chip_lay.sh, stage drc): the block's DEF with the cells' own drawings merged into a GDS, and FreePDK45's design rules checked on it by KLayout: a second
# program's opinion beside the router's. The memories have no drawing: they are holes here. The rules inside the cells (transistor layers) are the library's
# own affair and are left out unless LAY_FEOL=True. $1: the block; /w its directory, /n /p the platform
set -e
py=$(for p in /nix/store/*python3*-env/bin/python3; do "$p" -c 'import klayout.db' 2>/dev/null && { echo "$p"; break; }; done)
cd /w; export HOME=/tmp; mkdir -p /w/draw; cat "/w/$1.def" > "/w/draw/$1.def"      # (KLayout reads every LEF beside the DEF)
"$py" /p/util/generate_klayout_tech.py --template /p/FreePDK45.lyt --output /w/klayout.lyt --lef-files /n/lef/NangateOpenCellLibrary.tech.lef /n/lef/NangateOpenCellLibrary.macro.mod.lef /w/macros.lef
GDS_ALLOW_EMPTY='c(sram|rom)_.*' "$py" /p/util/def2stream.py --design-name="$1" --in-def="/w/draw/$1.def" --in-files=/p/gds/NangateOpenCellLibrary.gds --out-file="/w/$1.gds" --tech-file=/w/klayout.lyt --layer-map=
"$py" - "$1" <<'P'
import sys
import klayout.db as d
l = d.Layout(); l.read(f'/w/{sys.argv[1]}.gds'); t = l.top_cell(); n = 0      # 200 + n / 0: a driver that is not in the drawing, on metal n
for x in open('/w/hidden_drivers.txt'):
    m, *b = x.split(); t.shapes(l.layer(200 + int(m[5:]), 0)).insert(d.DBox(*map(float, b))); n += 1
l.write('/w/draw/drc.gds'); print('LAY drivers outside the drawing told to the antenna rules:', n)
P
PYTHONPATH=/p/util "$py" /p/util/klayout_drc.py --deck=/w/drc_deck.py --in-gds=/w/draw/drc.gds --report-file=/w/drc_klayout.lyrdb
"$py" - <<'P'
import klayout.rdb as r, collections
d = r.ReportDatabase('x'); d.load('/w/drc_klayout.lyrdb'); c = collections.Counter(d.category_by_id(i.category_id()).name() for i in d.each_item())
print('LAY KLayout design rules:', sum(c.values()), 'violations', dict(c.most_common(12)))
P
