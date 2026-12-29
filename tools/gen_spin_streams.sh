#!/usr/bin/env bash
# gen_spin_streams.sh <out dir>: make streams/inter/inter_spin_8bit.ivf, inter_spin_10bit.ivf, inter_gm_8bit.ivf and inter_gm_10bit.ivf and
# compare each with the file in the repository (K60-275, K60-290). The picture is ours: the generated noise streams/synth/natural_8bit.y4m, turned by tools/gen_y4m_warp.py
# (seed, spin below). From about 1 degree a frame a warped 64x64 does not fit mc_filt's 72 x 72 patch and is cut to 32x32
# (rtl/warp_strip.sv); both inter_spin streams have 64x64s of either kind.
# In inter_spin every warped block is a local one: libaom fits global motion to corners, and the noise has none. inter_gm turns a drawn
# scene with edges (tools/gen_y4m_scene.py) instead: global motion in every inter frame.
# Encoder: aomenc of libaom 3.3.0 (another version writes other bytes). "same" or "DIFFERS" a stream; exit 1 if any differs.
set -euo pipefail
O=${1:?out dir}; R=$(cd "$(dirname "$0")/.." && pwd); mkdir -p "$O"; bad=0
make_one() {  # name, bit depth, seed, spin, source, frames, quantiser, speed
    local n=$1_$2bit
    python3 "$R/tools/gen_y4m_warp.py" "$5" "$O/$n.y4m" "$6" "$3" "$4" > /dev/null
    aomenc "$O/$n.y4m" -o "$O/$n.ivf" --ivf --threads=1 --end-usage=q "--cq-level=$7" "--cpu-used=$8" "--bit-depth=$2" --enable-global-motion=1 "--lag-in-frames=$(($6 < 7 ? $6 : 7))" 2> "$O/$n.enc.log"
    rm -f "$O/$n.y4m"
    if cmp -s "$O/$n.ivf" "$R/streams/inter/$n.ivf"; then echo "same     $n"; else echo "DIFFERS  $n"; bad=1; fi
}
N="$R/streams/synth/natural_8bit.y4m"
make_one inter_spin 8 2 2.2 "$N" 8 45 2
make_one inter_spin 10 3 3 "$N" 8 45 2
python3 "$R/tools/gen_y4m_scene.py" "$O/scene.y4m" 384 256 1 --noise 1 --seed 5 > /dev/null
make_one inter_gm 8 2 1 "$O/scene.y4m" 6 50 1
make_one inter_gm 10 3 2.2 "$O/scene.y4m" 6 50 1
rm -f "$O/scene.y4m"
exit $bad
