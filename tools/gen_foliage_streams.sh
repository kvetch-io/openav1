#!/usr/bin/env bash
# gen_foliage_streams.sh <out dir>: make the ten test streams of streams/inter that come from the generated leaves
# (tools/gen_y4m_foliage.py) and compare each with the file in the repository (AV1-23).
# mf_tall and mf_tall128 have header fields set afterwards: they are not an encoder's output. For these pictures the
# encoder turns the deblocking filter off in most frames, so tools/set_filter_hdr.py writes other levels into the frame
# headers; the tile data stays as encoded. The model and dav1d agree on every shown picture of both.
# Encoder: aomenc of libaom 3.3.0 (another version writes other bytes). "same" or "DIFFERS" a stream; exit 1 if any differs.
set -euo pipefail
O=${1:?out dir}; R=$(cd "$(dirname "$0")/.." && pwd); mkdir -p "$O"; bad=0
TWO="--passes=2 --cq-level=32"; ONE="--passes=1 --cq-level=30 --lag-in-frames=0 --kf-max-dist=30 --aq-mode=3"
make_one() {  # name, width, height, picture options, encoder options[, deblocking levels to set]
    local y=$O/$1.y4m f=$O/$1.ivf
    # shellcheck disable=SC2086
    python3 "$R/tools/gen_y4m_foliage.py" "$y" --w "$2" --h "$3" --contrast 0.7 --sky 1 $4
    # shellcheck disable=SC2086
    aomenc "$y" -o "$f" --ivf --threads=1 --end-usage=q --cpu-used=4 $5 2> "$O/$1.enc.log"
    rm -f "$y"
    if [ $# -gt 5 ]; then        # the deblocking levels (Y vertical, Y horizontal, U, V) of each coded frame
        local a=() i=0 l; for l in $6; do a+=(--frame $i "level=$l"); i=$((i + 1)); done
        mv "$f" "$f.enc"; python3 "$R/tools/set_filter_hdr.py" "$f.enc" "$f" "${a[@]}" > "$O/$1.hdr.log"; rm -f "$f.enc"
    fi
    if cmp -s "$f" "$R/streams/inter/$1.ivf"; then echo "same     $1"; else echo "DIFFERS  $1"; bad=1; fi
}
# the motion field in bands: difference-weighted masks, one or two tile columns, 64- and 128-pixel superblocks
make_one mf_tall_8bit       128 704 "--leaf 8.5 --noise 9 --blur 0.3 --speed 0.4 --seed 3" "$TWO --sb-size=64 --tile-columns=1" \
    "7,7,4,10 11,11,12,10 11,11,8,14 11,11,0,6 15,15,0,0 11,11,4,0 7,7,0,0 0,0,0,0 4,4,4,4"
make_one mf_tall1c_8bit     128 704 "--leaf 11 --noise 7 --speed 0.2 --seed 3"             "$TWO --sb-size=64"
make_one mf_tall128_8bit    256 768 "--leaf 8.5 --noise 9 --blur 0.3 --speed 0.3 --seed 5" "$TWO --sb-size=128 --tile-columns=1" \
    "6,6,5,9 6,6,5,9 10,10,0,13 10,10,0,0 10,10,0,0 14,14,0,0 6,6,0,0 10,10,0,0 6,6,5,9"
# the segment map in bands: cyclic refresh with temporal update; nomf: without the motion field
make_one seg_tall_8bit      128 704 "--leaf 14 --noise 4 --speed 1 --seed 1"               "$ONE --sb-size=64 --tile-columns=1"
make_one seg_tall_nomf_8bit 128 704 "--leaf 14 --noise 4 --speed 1 --seed 1"               "$ONE --sb-size=64 --tile-columns=1 --enable-ref-frame-mvs=0"
make_one seg_tall128_8bit   256 768 "--leaf 14 --noise 4 --speed 1 --seed 1"               "$ONE --sb-size=128 --tile-columns=1"
# four tile columns (the later --sky wins)
make_one te4_tall_8bit      256 768 "--leaf 14 --noise 4 --speed 1 --sky 0.6 --seed 2"     "$ONE --sb-size=64 --tile-columns=2"
# four tile columns with a drifting sky and two still walls beside the leaves: large blocks, large chroma transforms, and
# 64x64 units that CDEF skips next to units it filters, across all three engine borders
make_one te4_flat_8bit     256 256 "--frames 4 --leaf 14 --noise 4 --speed 1 --seed 1 --sky 0 --flat 0,0,128,128,3,0 --flat 192,0,256,128,0,3 --flat 64,128,192,256,0,3" \
    "--passes=1 --cq-level=20 --lag-in-frames=0 --sb-size=64 --tile-columns=2"
# 10 bits, an awkward size, still walls under 128-pixel superblocks (skipped blocks with transform edges inside): block
# state for the filters' unit tests (tools/gen_filter_vectors.py)
make_one inter_walls_10bit  500 180 "--ten --frames 6 --leaf 9 --noise 5 --speed 1 --seed 4 --sky 0 --flat 0,0,128,96,3,0 --flat 128,0,256,128,0,2 --flat 384,0,500,180,0,3" \
    "--passes=2 --cq-level=24 --lag-in-frames=5 --sb-size=128 --bit-depth=10 --input-bit-depth=10 --deltaq-mode=1 --enable-tpl-model=1 --delta-lf-mode=1 --cpu-used=2"
# the gate's small one
make_one mf_small_8bit      192 128 "--leaf 24 --noise 1 --speed 0.4 --pan 0.3 --seed 2"   "--passes=2 --cq-level=30 --lag-in-frames=0 --sb-size=64"
exit $bad
