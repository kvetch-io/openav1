#!/usr/bin/env bash
# harden.sh <instance path> <top name> <GB>: cut the block from the decoder's netlist and lay it out through ramq (K60-238)
set -eu
o=~/chip/k196/hb-$2
cd ~/openav1-wt-k196
python3 tools/chip_cut_block.py ~/chip/decoder-nangate45-6009c0a "$1" $o $2
python3 ~/ramq/bin/ramq run - --base-gb $3 --per-worker-gb 0 --max-width 1 --label chip-synth --name k196-hb-$2 --detach --log ~/logs/k196-hb-$2.log -- bash -lc "cd ~/openav1-wt-k196 && bin/chip_synth.sh $2 --lib nangate45 --out $o --from repair --harden --retarget 0.9 --keep-nets @macros --macro-shape 0.30" 2>&1 < /dev/null | tail -1
