#!/usr/bin/env bash
# check_dividers.sh [outdir] [root]: no division or modulo by a signal in what is synthesised (WF-116). The decoder is read by yosys/slang in the card image's
# parameters, in those with the reference caches, and in the chip's, and the image's bridge to the DDR4 controller; tools/dividers.py lists every $div,
# $mod, $divfloor and $modfloor before any optimisation. Constants that are no power of two: docs/warnings/dividers.txt. Then tb/div_by_signal.sv (BUG-111 as
# it was) must be found. [root]: the RTL of another checkout, with this one's tools. Prints an OK line. About three minutes, 2 GB.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd); root=$(cd "${2:-$here}" && pwd); tc=$here/toolchain/oss-cad-suite/bin
out=${1:-$here/build/check_dividers}; rm -rf "$out"; mkdir -p "$out/a/b"; out=$(cd "$out" && pwd); ln -s "$root/rtl" "$out/rtl"; cd "$out/a/b"     # qm_rom.sv opens ../../rtl/*.hex
P=$(python3 -c "import sys; sys.path.insert(0, '$here/tools'); import chip_params; print(' '.join(chip_params.config()))")
case "$P" in *TE=*) ;; *) echo "%Error: no decoder options from tools/chip_params.py: $P"; exit 1;; esac
chip=$(sed -n 's/^ *params+=(\([^)]*\)).*/\1/p' "$here/bin/chip_synth.sh" | grep REG_COPIES | tr '\n' ' ') || { echo "%Error: no REG_COPIES in bin/chip_synth.sh"; exit 1; }
srcs=; for f in $("$root/fpga/u200/build.sh" --sources); do case "$f" in */fpga/u200/*) ;; *) srcs="$srcs $f";; esac; done
# read <name> <top> <slang options> <files>
read_() {
  "$tc/yosys" -q -l "$out/$1.log" -p "plugin -i slang
    read_slang -D SYNTHESIS --allow-use-before-declare --keep-hierarchy $3 --top $2 $4
    tee -q -o $out/$1.il dump t:\$div t:\$mod t:\$divfloor t:\$modfloor" > /dev/null || { echo "%Error: yosys failed, see $out/$1.log"; exit 1; }
}
G=$(for x in $P; do printf -- '-G %s ' "$x"; done)
read_ bridge rf_ddr_bridge "-G RCH2=1 --blackboxed-module xpm_fifo_async --blackboxed-module xpm_cdc_sync_rst" "$here/tb/xpm_stub.sv $root/fpga/u200/rf_ddr_bridge.sv"
read_ image dec_host "$G" "$srcs"
read_ image_cache dec_host "$G -G REF_CACHE=16" "$srcs"
read_ chip dec_host "-D CHIP -D CHIP_NO_GATE $G $(for x in $chip; do printf -- '-G %s ' "$x"; done)" "$srcs"
read_ planted div_by_signal "" "$here/tb/div_by_signal.sv"
rc=0; python3 "$here/tools/dividers.py" /dev/null "$out/a/b" planted="$out/planted.il" > "$out/planted.txt" || rc=$?
{ [ $rc = 1 ] && [ "$(grep -c 'divisor is a signal: div_by_signal.sv:.* `x / a`' "$out/planted.txt")" = 1 ] && grep -q 'no power of two, .*`q % 16' "$out/planted.txt"; } || { echo "%Error: the planted divisions were not found (rc $rc)"; cat "$out/planted.txt"; exit 1; }
echo "planted: $(grep -c '^%Error' "$out/planted.txt") found"
python3 "$here/tools/dividers.py" "$here/docs/warnings/dividers.txt" "$out/a/b" image="$out/image.il" image_cache="$out/image_cache.il" chip="$out/chip.il" bridge="$out/bridge.il"
