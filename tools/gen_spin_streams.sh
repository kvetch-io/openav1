#!/usr/bin/env bash
# gen_spin_streams.sh <out dir>: make streams/inter/inter_spin_8bit.ivf and inter_spin_10bit.ivf and compare each with the file in the
# repository (K60-275). The picture is ours: the generated noise streams/synth/natural_8bit.y4m, turned by tools/gen_y4m_warp.py
# (seed, spin below). From about 1 degree a frame a warped 64x64 does not fit mc_filt's 72 x 72 patch and is cut to 32x32
# (rtl/warp_strip.sv); both streams have 64x64s of either kind.
# Encoder: aomenc of libaom 3.3.0 (another version writes other bytes). "same" or "DIFFERS" a stream; exit 1 if any differs.
set -euo pipefail
O=${1:?out dir}; R=$(cd "$(dirname "$0")/.." && pwd); mkdir -p "$O"; bad=0
make_one() {  # bit depth, seed, spin
    local n=inter_spin_$1bit
    python3 "$R/tools/gen_y4m_warp.py" "$R/streams/synth/natural_8bit.y4m" "$O/$n.y4m" 8 "$2" "$3" > /dev/null
    aomenc "$O/$n.y4m" -o "$O/$n.ivf" --ivf --threads=1 --end-usage=q --cq-level=45 --cpu-used=2 "--bit-depth=$1" --enable-global-motion=1 --lag-in-frames=7 2> "$O/$n.enc.log"
    rm -f "$O/$n.y4m"
    if cmp -s "$O/$n.ivf" "$R/streams/inter/$n.ivf"; then echo "same     $n"; else echo "DIFFERS  $n"; bad=1; fi
}
make_one 8 2 2.2
make_one 10 3 3
exit $bad
