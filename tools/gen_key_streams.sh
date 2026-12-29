#!/usr/bin/env bash
# gen_key_streams.sh <out dir>: make the seven streams of streams/key and compare each with the file in the repository (K60-274).
# cfl_late: chroma-from-luma blocks of 16x16 full of coefficients. V's residual starts when U's transform ends, so V (and here U)
# is predicted before its residual is there, written as predicted and read back by the add: no other stream brings that for CfL.
# inter_wait: monochrome, intra blocks right behind inter blocks that wait for their residual (the edge loader may not run ahead there).
# mc_ahead: chroma of inter blocks behind pairs of small intra blocks (dec_host_mc_ahead, step n).
# big_small: monochrome key frames, a 4x4 right behind a block 64 wide (dec_host_big_small, step n).
# Encoder: aomenc of libaom 3.3.0 (another version writes other bytes). Exit 1 if a stream differs.
set -euo pipefail
O=${1:?out dir}; R=$(cd "$(dirname "$0")/.." && pwd); mkdir -p "$O"; bad=0
for b in 8 10; do
    n=cfl_late_${b}bit; python3 "$R/tools/gen_y4m_cfl.py" "$O/$n.y4m" --bits $b; x=(); [ $b = 10 ] && x=(--bit-depth=10 --input-bit-depth=10)
    aomenc "$O/$n.y4m" -o "$O/$n.ivf" --ivf --threads=1 --limit=1 --passes=1 --end-usage=q --cq-level=8 --cpu-used=2 --sb-size=64 \
        --min-partition-size=32 --max-partition-size=32 --enable-paeth-intra=0 --enable-smooth-intra=0 --enable-filter-intra=0 \
        --enable-palette=0 --enable-intrabc=0 --enable-cfl-intra=1 --kf-max-dist=0 "${x[@]}" 2> "$O/$n.enc.log"
    rm -f "$O/$n.y4m"; if cmp -s "$O/$n.ivf" "$R/streams/key/$n.ivf"; then echo "same     $n"; else echo "DIFFERS  $n"; bad=1; fi
done
for c in 16 8; do
    n=inter_wait${c}_8bit; python3 "$R/tools/gen_y4m_mix.py" "$O/$n.y4m" --w 128 --h 64 --frames 3 --first-noise 1 --cell $c --noise 8 --new 0.5 --mono
    aomenc "$O/$n.y4m" -o "$O/$n.ivf" --ivf --threads=1 --passes=1 --lag-in-frames=0 --end-usage=q --cq-level=30 --cpu-used=2 --sb-size=64 \
        --max-partition-size=$c --kf-max-dist=100 --enable-palette=0 --monochrome 2> "$O/$n.enc.log"
    rm -f "$O/$n.y4m"; if cmp -s "$O/$n.ivf" "$R/streams/key/$n.ivf"; then echo "same     $n"; else echo "DIFFERS  $n"; bad=1; fi
done
for b in 8 10; do
    n=mc_ahead_${b}bit; g=(--h 128 --frames 6 --noise 0 --new 0.45); x=(--cq-level=40 --enable-obmc=0 --enable-interintra-comp=0 --enable-masked-comp=0)
    [ $b = 10 ] && { g=(--h 64 --frames 4 --first-noise 1 --noise 8 --new 0.7); x=(--cq-level=30); }
    python3 "$R/tools/gen_y4m_mix.py" "$O/$n.y4m" --w 128 --cell 16 "${g[@]}"
    aomenc "$O/$n.y4m" -o "$O/$n.ivf" --ivf --threads=1 --passes=1 --lag-in-frames=0 --end-usage=q --cpu-used=2 --sb-size=64 --max-partition-size=16 \
        --kf-max-dist=100 --enable-palette=0 --enable-cfl-intra=0 --bit-depth=$b "${x[@]}" 2> "$O/$n.enc.log"
    rm -f "$O/$n.y4m"; if cmp -s "$O/$n.ivf" "$R/streams/key/$n.ivf"; then echo "same     $n"; else echo "DIFFERS  $n"; bad=1; fi
done
n=big_small_8bit; python3 "$R/tools/gen_y4m_big_small.py" "$O/$n.y4m" --frames 6 --fine 1
aomenc "$O/$n.y4m" -o "$O/$n.ivf" --ivf --threads=1 --passes=1 --end-usage=q --cq-level=40 --cpu-used=2 --sb-size=128 --kf-max-dist=0 \
    --enable-palette=0 --enable-intrabc=0 --monochrome 2> "$O/$n.enc.log"
rm -f "$O/$n.y4m"; if cmp -s "$O/$n.ivf" "$R/streams/key/$n.ivf"; then echo "same     $n"; else echo "DIFFERS  $n"; bad=1; fi
exit $bad
