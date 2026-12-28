#!/usr/bin/env bash
# Regression over the synthetic corpus: trace each stream with the patched dav1d (Pi build), then
#   1. xcheck_trace.py  : intra / CfL / inverse-transform models vs dav1d, block by block
#   2. msac replay      : arithmetic decoder RTL vs every symbol
# Usage: tools/regress.sh [stream.ivf ...]   (default: streams/synth/*.ivf). Bit depth from the file name.
set -uo pipefail
cd "$(dirname "$0")/.."
source env.sh   # prefix-trace libs, venv
source venv/bin/activate
mkdir -p traces
rc=0
[ $# -eq 0 ] && set -- streams/synth/*.ivf streams/synth2/*.ivf
for st in "$@"; do
  name=$(basename "$st" .ivf); bd=8; [[ $name == *10bit* ]] && bd=10; [[ $name == *12bit* ]] && continue   # refused by the decoder (K60-247)
  tr=traces/$name.txt
  mkdir -p refout
  DAV1D_TRACE=$tr DAV1D_TRACE_MASK=15 prefix-trace/bin/dav1d -q -i "$st" -o refout/$name.yuv --threads 1 >/dev/null 2>&1 || { echo "FAIL $name: dav1d"; rc=1; continue; }
  x=$(python3 tools/xcheck_trace.py "$tr" $bd 2>&1); xr=$?
  tl=$(timeout 3600 python3 tools/xcheck_tile.py "$tr" 2>&1) || { xr=1; x="$x$tl"; }; tl=$(tail -1 <<<"$tl")
  rc_=$(timeout 3600 python3 tools/xcheck_recon.py "$tr" 2>&1 | tail -1); [ "$rc_" = "OK" ] || { xr=1; x="$x recon:$rc_"; }
  fr_="n/a"
  fr_=$(timeout 3600 python3 tools/xcheck_frame.py "$tr" refout/$name.yuv --stage lr 2>&1 | tail -1); [ "$fr_" = "OK" ] || { xr=1; x="$x frame:$fr_"; }
  hd_=$(timeout 600 python3 tools/xcheck_hdr.py "$st" "$tr" 2>&1 | tail -1); [ "$hd_" = "OK" ] || { xr=1; x="$x hdr:$hd_"; }
  timeout 3600 python3 tools/decode.py "$st" -o /tmp/openav1_dec_$$.yuv 2>/dev/null; if cmp -s /tmp/openav1_dec_$$.yuv refout/$name.yuv; then dc_="identical"; else dc_="DIFFERS"; xr=1; fi; rm -f /tmp/openav1_dec_$$.yuv
  summary=$(grep -E "^(pred|cfl|itx):" <<<"$x" | sed 's/ checked, / chk /; s/ mismatches/ bad/' | paste -sd';'); summary="$summary; tile: $tl; recon: $rc_; frame: $fr_; hdr: $hd_; standalone decode: $dc_"
  m=$(MSAC_TRACE=$PWD/$tr timeout 3600 python tb/runner.py msac 2>&1)
  ms=$(grep -oE "OK: [0-9]+ symbols" <<<"$m" | head -1); [ -n "$ms" ] || { ms="msac FAIL"; xr=1; }
  if [ $xr -eq 0 ]; then echo "PASS $name ($bd-bit): $summary; $ms"; else echo "FAIL $name ($bd-bit): $summary; $ms"; grep -m3 "MISMATCH\|BAD\|Assertion" <<<"$x$m"; rc=1; fi
done
exit $rc
