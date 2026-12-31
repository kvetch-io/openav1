#!/usr/bin/env bash
# ctc_card.sh [--card u200|u250] [--dry-run] [--host <dir>] [--out <dir>] [--table <card table>] [stream.ivf ...]
# The 8-column streams of the AOM test set (AV1-17) through the image that is on a card (no programming), each output
# picture against dav1d's (film grain off), with the per-frame clock counters kept. K60-228.
#
# Without stream names: the streams a four-column image refused ("outside the image's limits") in an earlier card table,
# --table, default ~/ctc/card-a1-b2690.txt (u200-b2690-17b163d, 2026-12-24: 16 streams, the *-8x4.ivf of ~/ctc/ivf,
# 3840x2160, 60 frames each). The 197 others were run by ~/ctc/ctc-card.sh; the lines written here have its format.
#
#   --dry-run   touches no card: makes each stream's reference with dav1d, checks its size against the shown pictures,
#               reads the tile columns, and checks the disk; run it before the image lands
#   --host      tools/ and tb/ to drive the card with, instead of those of the image's own commit (a test's stub; or a newer
#               checkout, for an image from before K60-302: only its host software counts whole pictures, need.txt "counted")
#   --out       default ~/ctc/8col-<image>: table.txt, need.txt / .csv, perf/recon_<stream>.csv, perf/perf_<stream>.csv, log/
# A reference (0.7 to 1.5 GB) is made just before its stream and deleted after it. A run that was stopped goes on where
# it was: streams with a bit-exact line in table.txt are not run again, others are.
# Last line of table.txt: CTC8_DONE <n> of <n> bit-exact, or CTC8_ABORT <why>. Exit status 0 only when all are bit-exact.
set -u
usage() { sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
card=u250; dry=0; host=; out=; table=$HOME/ctc/card-a1-b2690.txt; ivfs=()
while [ $# -gt 0 ]; do case "$1" in
  --card) card=${2:?}; shift 2;; --dry-run) dry=1; shift;; --host) host=$(readlink -f "${2:?}"); shift 2;;
  --out) out=${2:?}; shift 2;; --table) table=${2:?}; shift 2;; -*) usage;; *) ivfs+=("$(readlink -f "$1")"); shift;;
esac; done
W=$(cd "$(dirname "$0")/.." && pwd); cd "$W" || exit 2
source env.sh > /dev/null 2>&1
CI=$(fpga/u200/card.sh "$card" image-file) || exit 2
img=$(cat "$CI" 2>/dev/null)
[ $dry = 1 ] && img=dry-run
[ -n "$img" ] || { echo "ctc_card: $CI names no image on the $card" >&2; exit 2; }
out=${out:-$HOME/ctc/8col-$img}; mkdir -p "$out/perf" "$out/log"; T=$out/table.txt
abort() { echo "CTC8_ABORT $1" | tee -a "$T" >&2; exit 1; }
if [ ${#ivfs[@]} = 0 ]; then
  [ -f "$table" ] || abort "no table $table"
  while read -r n; do ivfs+=("$HOME/ctc/ivf/$n.ivf"); done < <(grep "outside the image's limits" "$table" | awk '{print $1}')
fi
N=${#ivfs[@]}; [ "$N" -gt 0 ] || abort "no refused stream in $table"
for f in "${ivfs[@]}"; do [ -s "$f" ] || abort "no stream $f"; done
dav=$W/prefix-trace/bin/dav1d; [ -x "$dav" ] || abort "no $dav (bin/wt_setup.sh)"
free=$(df --output=avail -B1M "$out" | tail -1); [ "$free" -ge 4000 ] || abort "$free MB free at $out, a reference needs up to 1500"
echo "# image $img, card $card, $N streams, $free MB free, $(date -Is)" >> "$T"
if [ $dry = 0 ]; then
  H=$(mktemp -d); trap 'rm -rf "$H"' EXIT
  if [ -n "$host" ]; then src=$host
    # a checkout whose library was never built fails every stream at once (2026-12-29: 165 of 165); a stub has no hostlib.py
    [ ! -f "$host/tools/host/hostlib.py" ] || [ -f "$host/tools/host/libhostregs.so" ] || abort "no libhostregs.so in $host: bash $host/tools/host/build_hostlib.sh"
  else                                           # the image's own host software, as bin/card_measure.sh takes it
    sha=${img##*-}; git rev-parse -q --verify "$sha^{commit}" > /dev/null || abort "image $img: commit $sha is not in $W"
    git archive "$sha" tools tb | tar -x -C "$H" || abort "cannot extract tools/ and tb/ of $sha"
    src=$H; bash "$H/tools/host/build_hostlib.sh" > "$out/log/hostlib.log" 2>&1
    [ -f "$H/tools/host/libhostregs.so" ] || abort "build_hostlib.sh failed: $out/log/hostlib.log"
  fi
  export PYTHONPATH=$src/tools:$src/tb:$src/tools/host
  xn=$(fpga/u200/card.sh "$card" xdma decoder 2> "$out/log/card.err") || abort "$(cat "$out/log/card.err")"
  echo "# host software ${host:-of $sha}, /dev/xdma${xn}_user" >> "$T"
fi
t_run=$(date +%s); good=0
for ivf in "${ivfs[@]}"; do
  n=$(basename "$ivf" .ivf); ref=$out/$n.yuv; log=$out/log/$n.card.log
  if [ $dry = 0 ] && grep -qE "^$n .*card rc=0 \| identical ([1-9][0-9]*) other 0 of [0-9]+ coded frames, \1 shown " "$T"; then good=$((good + 1)); continue; fi
  "$dav" -q -i "$ivf" -o "$ref" --threads 8 --filmgrain 0 > "$out/log/$n.dav1d.log" 2>&1; drc=$?
  if [ $dry = 1 ]; then
    r=$(python - "$ivf" "$ref" "$W" <<'P'
import os, sys
ivf, ref, W = sys.argv[1:]
sys.path[:0] = [W + "/tb", W + "/tools/host"]
import obu_parser as op
from decode import frame_bytes
from host_regs import HostDecoder
d = op.Decoder(); d.feed_ivf(open(ivf, "rb").read())
sh = d.shown_frames(); need = sum(frame_bytes(d.tiles[d.frames[k][0]][0]) for k in sh)
hdr = [d.tiles[t[0]][0] for t in d.frames]; cols = [len({d.tiles[i][0].MiColStart for i in t}) for t in d.frames]
took = {tpe: sum(HostDecoder.window_ok(h, c, fbx=12, fby=12, sb128=True, te=4, tpe=tpe) for h, c in zip(hdr, cols)) for tpe in (1, 2)}
have = os.path.getsize(ref) if os.path.exists(ref) else 0
ok = have == need and took[2] == len(cols)
print(f"{'OK' if ok else 'BAD'} {hdr[0].FrameWidth}x{hdr[0].FrameHeight} bd{hdr[0].BitDepth}, {len(cols)} coded frames, {len(sh)} shown, tile columns {sorted(set(cols))}, "
      f"frames within the limits of TE 4: {took[1]} with TPE 1, {took[2]} with TPE 2; reference {have} bytes, the shown pictures need {need}")
P
)
    echo "$n dav1d=$drc $r" | tee -a "$T"; [ $drc = 0 ] && [[ "$r" = OK* ]] && good=$((good + 1))
  elif [ $drc != 0 ] || [ ! -s "$ref" ]; then
    echo "$n dav1d=$drc card not run: no reference" | tee -a "$T"
  else
    if pgrep -f "tools/host/decode.p[y]|fpga/u200/program.s[h]" > /dev/null; then rm -f "$ref"; abort "card busy before $n"; fi
    timeout 900 python "$src/tools/host/decode.py" "$ivf" --card "$xn" --ref "$ref" --perf-recon "$out/perf/recon_$n.csv" --perf-tiles "$out/perf/perf_$n.csv" > "$log" 2>&1; rc=$?
    id=$(grep -c "identical to the reference" "$log"); oth=$(grep -E "shown #" "$log" | grep -vc "identical to the reference")
    fr=$(grep -oE "[0-9]+ coded frames, [0-9]+ shown" "$log" | head -1); shown=$(echo "$fr" | grep -oE "[0-9]+ shown" | cut -d' ' -f1)
    echo "$n dav1d=$drc card rc=$rc | identical $id other $oth of $fr | $(grep -iE "unsupported|error|timeout|Traceback|samples differ" "$log" | head -1 | cut -c1-140) | $(grep -oE "[0-9]+ of [0-9]+ pictures output" "$log" | tail -1)" | tee -a "$T"
    [ $rc = 0 ] && [ "$oth" = 0 ] && [ "$id" -gt 0 ] && [ "$id" = "$shown" ] && [ -s "$out/perf/recon_$n.csv" ] && good=$((good + 1))
  fi
  rm -f "$ref"
done
if [ $dry = 1 ]; then echo "CTC8_DRY $good of $N ready $(date -Is)" | tee -a "$T"; [ $good = $N ]; exit; fi
# the kernel's word on the driver during the run, and the clock each stream needs at its own frame rate (K60-286)
k=$(journalctl -k --since "@$t_run" --no-pager 2>&1 | grep -iE "xdma|BUG|mce|hardware error" | tail -3)
echo "# kernel log since the start, xdma / BUG / mce lines: ${k:-none}" >> "$T"
# (the last line of a stream counts: a stream run twice has two)
tac "$T" | awk '!/^#/ && !/^CTC8/ && !seen[$1]++' | tac > "$out/last.txt"
python "$W/tools/head_start.py" "$out/perf" "${ivfs[@]}" --table "$out/last.txt" --all --csv "$out/need.csv" > "$out/need.txt" 2>&1 || echo "# head_start.py failed: $out/need.txt" | tee -a "$T"
grep -E "^(inside|over all|worst at|counted|not counted)" "$out/need.txt" | sed 's/^/# /' | tee -a "$T"
echo "CTC8_DONE $good of $N bit-exact $(date -Is)" | tee -a "$T"
[ $good = $N ]
