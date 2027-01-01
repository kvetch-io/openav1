#!/usr/bin/env bash
# The decoder (or one module of it) synthesised for a chip standard-cell library with open-source tools, for gate
# counts, memories and a pre-layout clock estimate (K60-178, docs/chip-figures.md):
#   bin/chip_synth.sh <module|decoder> [--lib nangate45|asap7|sky130|ihp|gf180] [--corner typ|slow] [--clock-ps N] [--min-bits N] [--min-bits-per-pin R] [--out DIR]
#                     [--order N] [--jobs N] [--synth-only] [--async-macros] [--from synth|repair|sta|place] [--no-repair-timing] [--repair-timing-limit MIN] [--place [--cts] [--route] [--harden] [--retarget F] [--wire-length] [--macro-um2 A]]
#                     [-G NAME=VALUE ...]
#   decoder     dec_host (dec_top and the register shell) with the standing image's options (FBX/FBY 12, TE 4,
#               TPE 2, FRAME_URAM 1, FRAME_WIN 5 / 3, SB128 1, REF_RING 16, HW8 2, RCH2 1, PK10 1, ITX_UNROLL 1,
#               ITX_LANES 2: the mapping of fpga/u200/build.sh's options in fpga/u200/build.tcl); -G overrides one
#   <module>    that module as its own top, at its default parameters unless -G
#   --lib       nangate45 (default; FreePDK45 Open Cell Library, typical corner), asap7 (RVT, TT), sky130 (hd, tt 25C 1.8V),
#               ihp (SG13G2, typ 25C 1.2V), gf180 (mcu9t5v0, tt 25C 5V)
#   --corner slow  the same library at its slow corner, for mapping, repair and timing (docs/chip-corners.md): nangate45 0.95 V 125 C, asap7 SS 0.63 V
#               100 C, sky130 ss 1.60 V 100 C, ihp 1.08 V 125 C, gf180 ss 4.5 V 125 C. Give --clock-ps with it: the default is the typical corner's
#   --clock-ps  the clock the mapper (ABC -D) and the repair aim at (default: 1000 nangate45, 400 asap7, 4000 sky130)
#   --min-bits  arrays of at least this many bits are taken out as memory macros (default 1024); smaller ones are flip-flops
#   --min-bits-per-pin  ... unless they store fewer than this many bits for each data pin of their reads and writes (default 4, 0: off): such an array is all pins
#               and becomes flip-flops as well (K60-297). Those taken so are listed at the end of the run, in config.txt and in mems_wide.tsv
#   --async-macros       arrays read asynchronously (the FPGA's LUT RAM) become macros too, as if the RTL read them
#               synchronously; without it they are flip-flops and read muxes (the RTL as written)
#               On nangate45 the flip-flops of an enable get their clock through CLKGATE_X1 cells (yosys clockgate, from GATE_MIN
#               flip-flops on, then synth/chip/chip_gates.cc: at most GATE_MAX a gate) instead of a hold mux each (K60-283,
#               docs/chip-power.md). gates.tsv: per module flip-flops, gated ones, enables, gates; sta_gates.txt: the slack
#               of every gate's enable. The other two libraries have no gates here
#   --no-clock-gates  for one use only: the netlist that `tools/chip_power.py function --against` compares a gated one with,
#               and the gate-level activity runs of chip_power.py / chip_power_glitch.py, which have no model of a gate. Not for figures
#   --out       default ~/chip/<target>-<lib>-<commit>[-am][-nocg]
#   --order N   Every module is synthesised by itself, in a yosys process of its own and from a text that hangs on its circuit alone
#               (tools/chip_modules.py, K60-309, docs/chip-repeat.md): unchanged RTL gives the same gates, whatever changes elsewhere, and a
#               module made before comes from the store (~/chip/units). The order of the cells in that text moves size and clock by some per cent;
#               synth/chip/orders.tsv holds the best of several for each text (nangate45), and a text that is not in it gets order 0. --order N
#               gives every module order N instead: another sample of the same logic (tools/chip_check.py)
#   --jobs N    yosys processes at a time (default 4)
#   --store D   the store of made modules (default ~/chip/units; an empty one: everything is synthesised anew)
#   --synth-only  stop after yosys: netlist.v, no repair and no timing (--from repair goes on from there)
#   --keep-codes 'MODULE.REGISTER ...'  state registers that keep the RTL's codes instead of yosys' one-hot ones (default:
#               blk_syntax.ws_ph lf_filt.fmode_s, the two without a reset; '' for none). In every run synth/chip/chip_fsm.cc
#               stops the synthesis when a register that is to be re-coded has no reset, when a module named here lacks its
#               register, and on the decoder when the module is not there. fsm.tsv lists them (K60-293, docs/chip-state-codes.md)
#   --from      start at a later stage of an earlier run in the same --out: repair (OpenROAD), sta (OpenSTA) or
#               place (the placement alone, on that run's repaired netlist)
#   --no-repair-timing   buffering and slew repair only (repair_design), no setup repair (repair_timing)
#   --repair-timing-limit MIN  the repair stage's repair_timing may take MIN minutes (default 60, 0: no limit), counted
#               from the repair_design line of repair_summary.txt; past it the container is stopped and the run ends
#               with exit code 3 and a "REPAIR_TIMING TIME LIMIT" line, netlist_rd.v kept (--from sta
#               --no-repair-timing times that one). The longest repair_timing of the 90 runs under ~/chip on
#               2026-12-16 was 14 min (recon_top); tile_syntax at fce633c ran for hours without ending, because
#               OpenSTA's arrival search is about 19 times slower when a design has exactly 8192 timing tags
#               (4 x 2046 input ports + 8), which that module then had (WF-65; synth/chip/tag_guard.tcl now keeps a
#               design off such a count)
#   --place     nangate45, one module: after STA, place the repaired netlist and repair again with wire parasitics
#               from the placement (synth/chip/place.tcl -> place_summary.txt): how far the pre-layout clock moves
#               (docs/chip-layout.md)
#   --cts       with --place: then a clock tree, the clock propagated through it, setup repaired again
#   --route     with --place: then global routing (no detailed routing), timed with the routes' parasitics
#               Global placement is timing-driven (the resizer re-buffers from the cells' positions and the worst
#               paths' nets are weighted, twice during placement), as OpenROAD-flow-scripts does by default: placed
#               for wire length only, the blocks of docs/chip-layout.md lost up to 38 % of their clock to buffer
#               chains laid across the block. Blocks with memory macros may need --keep-nets @macros (RSZ-2007/2008)
#   --wire-length  with --place: wire-length-only global placement instead (the flow before 2026-12-06; kept so that
#               the old figures can be reproduced and compared: docs/chip-layout.md)
#   --timing-driven-opts 'OPTS'  further global_placement options for the timing-driven placement
#   --keep-nets 'NET ...'  nets OpenROAD's resizer must not touch (set_dont_touch); @macros: every net on a memory
#               input, during the global placement only: the way round "[CRITICAL RSZ-2008] buffering pin ...: wire
#               step options empty" with the point macros
#   --harden    with --place: a clock tree, then the block written for a run one level up: block.lef (outline, pins),
#               block.lib (timing model), block.v, block.def (K60-196)
#   --macro-shape N  the memory macros get access time, setup and size by their shape (sram_lib.py shape_model, nangate45;
#               N ns per mm of wire inside a large memory), in the repair, the timing and the placement (K60-235)
#   --macro-um2 A  with --place: the memory macros get a size for the placement, A um2 a bit + 1000 um2 (an
#               assumption, there is no memory compiler: synth/chip/sram_lib.py), and are placed before the cells;
#               without it each is a 10 x 10 um point
#   --retarget F  with --place: repair (before placement and after) at F x the clock the module's worst internal
#               path needs as synthesised, port paths left out, instead of at --clock-ps (at 1 ns the repair works
#               on one endpoint only, and on a port path where that is the worst). F = 0.9 gives the figures of
#               docs/chip-layout.md's table
# Tools: yosys and its slang front end from toolchain/oss-cad-suite; a pass of our own (synth/chip/chip_mems.cc,
# compiled on first use) that replaces each large memory by a macro and lists every array; datapath as a synthesis
# tool would build it (Booth multipliers, sums merged into one cell each, Kogge-Stone carry chains); ABC for mapping (for
# delay at --clock-ps, with ABC's buffering and sizing); then from the LibreLane container (docker): OpenROAD's
# repair_design (fanout <= 16, slew, capacitance: buffers) and repair_timing (sizing and buffering against the
# clock), with pin loads only (no placement), then OpenSTA on the repaired netlist, without wires and, for nangate45,
# with the library's wire-load model. Libraries under ~/chiplib (OpenROAD-flow-scripts' platforms: nangate45,
# asap7) and ~/pdk/sky130A. The whole decoder is heavy: run it through ramq.
# Output in --out: yosys.log, mems.tsv (every array), stat.txt / stat.json (cells and area by module, hierarchical),
# netlist.v (yosys), netlist_rd.v / netlist_rt.v (after repair_design / repair_timing, with the drivers that OpenROAD
# loses put back: synth/chip/net_drivers.py, net_drivers_*.txt; the run ends if they are not netlist.v's logic by module:
# synth/chip/net_same.py, net_same_*.txt / .tsv), area_*.txt,
# repair_summary.txt, macros.lib / macros.lef (the memory macros' timing model and abstract), sta_*.txt (paths,
# every endpoint's slack, summary; _wlm with the wire-load model); then tools/chip_figures.py <out> prints the tables.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
target=; lib=nangate45; corner=typ; clock=; minbits=1024; perpin=4; out=; from=synth; rtiming=1; rtlimit=60; am=; place=0; cts=0; route=0; gates=1; retarget=0; macroum2=; order=; jobs=4; store=$HOME/chip/units; synthonly=0; keepcodes='blk_syntax.ws_ph lf_filt.fmode_s'; td=1; tdopts=; keep=; gparams=()
while [ $# -gt 0 ]; do
  case "$1" in
    --lib) lib=$2; shift 2;; --corner) corner=$2; shift 2;; --clock-ps) clock=$2; shift 2;; --min-bits) minbits=$2; shift 2;; --min-bits-per-pin) perpin=$2; shift 2;; --out) out=$2; shift 2;;
    --order) order=$2; shift 2;; --jobs) jobs=$2; shift 2;; --store) store=$2; shift 2;; --synth-only) synthonly=1; shift;; --keep-codes) keepcodes=$2; shift 2;; --from) from=$2; shift 2;; --no-repair-timing) rtiming=0; shift;; --repair-timing-limit) rtlimit=$2; shift 2;; --async-macros) am=-am; shift;; --no-clock-gates) gates=0; shift;; --place) place=1; shift;; --cts) place=1; cts=1; shift;; --harden) place=1; cts=1; harden=1; shift;; --route) place=1; route=1; shift;; --retarget) place=1; retarget=$2; shift 2;; --macro-um2) place=1; macroum2=$2; shift 2;; --macro-shape) mshape=$2; shift 2;; --wire-length) place=1; td=0; shift;; --timing-driven-opts) place=1; tdopts=$2; shift 2;; --keep-nets) keep=$2; shift 2;; -G) gparams+=("$2"); shift 2;;
    -*) echo "chip_synth.sh: unknown option $1" >&2; exit 2;;
    *) [ -z "$target" ] || { echo "chip_synth.sh: one target, got '$target' and '$1'" >&2; exit 2; }; target=$1; shift;;
  esac
done
[ -n "$target" ] || { echo "usage: chip_synth.sh <module|decoder> [--lib nangate45|asap7|sky130|ihp|gf180] [--corner typ|slow] [--clock-ps N] [--min-bits N] [--out DIR] [--order N] [--jobs N] [--synth-only] [--async-macros] [--from synth|repair|sta|place] [--no-repair-timing] [--repair-timing-limit MIN] [--place [--cts] [--route] [--harden] [--retarget F] [--wire-length] [--macro-um2 A]] [--macro-shape NS_PER_MM] [-G NAME=VALUE ...]" >&2; exit 2; }
case "$rtlimit" in ''|*[!0-9]*) echo "chip_synth.sh: --repair-timing-limit is whole minutes (0: no limit), not '$rtlimit'" >&2; exit 2;; esac
case "$order$jobs" in *[!0-9]*) echo "chip_synth.sh: --order and --jobs are whole numbers, not '$order' '$jobs'" >&2; exit 2;; esac
case "$corner" in typ|slow) ;; *) echo "chip_synth.sh: --corner is typ or slow, not $corner" >&2; exit 2;; esac
[ $corner = typ ] || [ -n "$clock" ] || { echo "chip_synth.sh: --corner slow needs --clock-ps" >&2; exit 2; }
case "$from" in synth|repair|sta) ;; place) place=1;; *) echo "chip_synth.sh: --from is synth, repair, sta or place, not $from" >&2; exit 2;; esac
# The front end is pinned apart from the simulators' suite: every chip figure (docs/chip-figures.md, the ledger's reach,
# chip_check's before / after) is baselined on this yosys. ~/toolchains/tc-chip is that suite where there is one (atium,
# since the simulators moved to OSS CAD Suite 20261220 on 2026-12-21, WF-71); it moves with a side-by-side re-baseline
# (WF-67), not by itself. Elsewhere the checkout's own toolchain/ is the only suite.
tc=$HOME/toolchains/tc-chip/oss-cad-suite/bin
[ -x "$tc/yosys" ] || tc=$root/toolchain/oss-cad-suite/bin
[ -x "$tc/yosys" ] || tc=$HOME/openav1/toolchain/oss-cad-suite/bin
L=$HOME/chiplib/orfs/flow/platforms
S=$HOME/pdk/sky130A/libs.ref/sky130_fd_sc_hd
K=$HOME/chiplib/corner-kits      # IHP-Open-PDK and OpenROAD-flow-scripts' gf180, commits in K/COMMITS
# per library: liberty files, LEF (OpenROAD wants them to link), the NAND2 the gate count is in, cells not to use
# (OpenROAD-flow-scripts' platform config.mk DONT_USE_CELLS; sky130's list shortened by wildcards), ABC's input
# driver and output load (config.mk ABC_DRIVER_CELL / ABC_LOAD_IN_FF), the macro model (fakeram clock-to-out /
# setup, ns), a wire-load model of the library if it has one
case "$lib" in
  nangate45)
    libs="$L/nangate45/lib/NangateOpenCellLibrary_typical.lib"
    # the release's slow file with the typical one's TAPCELL_X1 (tools/chip_corner_libs.py)
    [ $corner = typ ] || libs="$HOME/chiplib/nangate45-corners/cells/NangateOpenCellLibrary_slow.lib"
    techlef=$L/nangate45/lef/NangateOpenCellLibrary.tech.lef; sclef=$L/nangate45/lef/NangateOpenCellLibrary.macro.mod.lef; layer=metal1
    nand=NAND2_X1; dontuse="TAPCELL_X1 FILLCELL_X1 AOI211_X1 OAI211_X1"; driver=BUF_X1; load=3.898
    c2q=0.305; setup=0.050; wlm=5K_hvratio_1_1; clkslew=0.05
    : "${clock:=1000}";;
  asap7)
    pvt=TT; [ $corner = typ ] || pvt=SS
    libs=; for g in AO OA INVBUF SIMPLE; do libs="$libs $(ls $L/asap7/lib/NLDM/asap7sc7p5t_${g}_RVT_${pvt}_nldm_*.lib.gz)"; done
    libs="$libs $L/asap7/lib/NLDM/asap7sc7p5t_SEQ_RVT_${pvt}_nldm_220123.lib"
    techlef=$L/asap7/lef/asap7_tech_1x_201209.lef; sclef=$L/asap7/lef/asap7sc7p5t_28_R_1x_220121a.lef; layer=M1
    nand=NAND2x1_ASAP7_75t_R; dontuse="*x1p*_ASAP7* *xp*_ASAP7* SDF* ICG*"; driver=BUFx2_ASAP7_75t_R; load=3.898
    c2q=0.218; setup=0.050; wlm=; clkslew=0.02
    : "${clock:=400}";;
  sky130)
    libs="$S/lib/sky130_fd_sc_hd__tt_025C_1v80.lib"; [ $corner = typ ] || libs="$S/lib/sky130_fd_sc_hd__ss_100C_1v60.lib"
    techlef=$S/techlef/sky130_fd_sc_hd__nom.tlef; sclef=$S/lef/sky130_fd_sc_hd.lef; layer=met1
    nand=sky130_fd_sc_hd__nand2_1; dontuse="sky130_fd_sc_hd__probe_p_8 sky130_fd_sc_hd__probec_p_8 sky130_fd_sc_hd__lpflow_*"
    driver=sky130_fd_sc_hd__buf_1; load=17.65
    c2q=0.53; setup=0.103; wlm=; clkslew=0.15
    : "${clock:=4000}";;
  ihp)
    libs="$K/ihp/sg13g2_stdcell_typ_1p20V_25C.lib"; [ $corner = typ ] || libs="$K/ihp/sg13g2_stdcell_slow_1p08V_125C.lib"
    techlef=$K/ihp/sg13g2_tech.lef; sclef=$K/ihp/sg13g2_stdcell.lef; layer=Metal1
    nand=sg13g2_nand2_1; dontuse="sg13g2_lgcp_1 sg13g2_sighold sg13g2_slgcp_1 sg13g2_dfrbp_2"; driver=sg13g2_buf_4; load=6.0
    c2q=0.85; setup=0.14; wlm=; clkslew=0.14      # the memory: nangate45's times the FO4 delays' ratio, no macro's own
    : "${clock:=2800}";;
  gf180)
    v=tt_025C_5v00; [ $corner = typ ] || v=ss_125C_4v50
    g=gf180mcu_fd_sc_mcu9t5v0; libs="$K/gf180/${g}__$v.lib.gz"
    techlef=$K/gf180/gf180mcu_5LM_1TM_9K_9t_tech.lef; sclef=$K/gf180/gf180mcu_5LM_1TM_9K_9t_sc.lef; layer=Metal1
    nand=${g}__nand2_1; dontuse="*_1 *__icgt*"; driver=${g}__buf_4; load=13.43
    c2q=3.3; setup=0.54; wlm=; clkslew=0.54       # as ihp's
    : "${clock:=10800}";;
  *) echo "chip_synth.sh: --lib is nangate45, asap7, sky130, ihp or gf180, not $lib" >&2; exit 2;;
esac
for f in $libs $techlef $sclef; do [ -f "$f" ] || { echo "chip_synth.sh: no $f (see docs/chip-figures.md, 'Libraries')" >&2; exit 1; }; done
sha=$(git -C "$root" rev-parse --short HEAD)$(git -C "$root" diff --quiet HEAD -- rtl || echo -dirty)
: "${out:=$HOME/chip/$target-$lib$([ $corner = typ ] || echo -slow)-$sha$am$([ $gates = 1 ] || echo -nocg)}"
# clock gates: none under 8 flip-flops (docs/chip-power.md: at a high duty a gate pays from about 7 on); at most 32 behind one:
# CLKGATE_X1 may drive 60.7 fF, 32 clock pins are 30 fF and the other half is for their wire
GATE_CELL=CLKGATE_X1; GATE_MIN=8; GATE_MAX=32
[ "$lib" = nangate45 ] || gates=0
if [ -n "${mshape:-}" ]; then
  [ "$lib" = nangate45 ] || { echo "chip_synth.sh: --macro-shape is fitted for nangate45 only" >&2; exit 2; }
  [ -z "$macroum2" ] || { echo "chip_synth.sh: --macro-shape or --macro-um2, not both" >&2; exit 2; }
  c2q=shape:$mshape
fi
mkdir -p "$out"
# the decoder's sources: the U200 build's list (fpga/u200/build.sh --sources) less the FPGA shell (fpga/u200/*: the
# Verilog wrappers and the XPM-FIFO DDR bridge), plus the sanity circuits (synth/chip/sanity.sv)
srcs=; for f in $("$root/fpga/u200/build.sh" --sources); do case "$f" in */fpga/u200/*) ;; *) srcs="$srcs $f";; esac; done
srcs="$srcs $root/synth/chip/sanity.sv $root/synth/chip/CLKGATE_X1.sv"
# a module that is not in that list (the top around dec_host, rtl/openav1_ip.sv, K60-315): with what it needs
if [ "$target" != decoder ] && [ -f "$root/rtl/$target.sv" ] && [[ "$srcs " != *"/rtl/$target.sv "* ]]; then
  for f in $(python3 "$root/tools/rtl_files.py" "$target"); do f=$root/${f#"$root/"}; [[ "$srcs " == *" $f "* ]] || srcs="$srcs $f"; done
fi
if [ "$target" = decoder ]; then
  top=dec_host
  # TPE=2 since 2026-12-25, as the card image since u250-k8b29m90-32dbc94; the runs before it have no TPE here and are
  # TPE = 1 (chip.csv's last column)
  params=(FBX=12 FBY=12 ITX_LANES=2 ITX_UNROLL=1 FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 SB128=1 TE=4 TPE=2 REF_RING=16 HW8=2 RCH2=1 PK10=1)
  params+=(REG_COPIES=1)     # the chip's alone, not the card image's (tools/chip_params.py reads the line above): the parts keep the frame registers themselves (K60-277)
else
  top=$target; params=()
fi
# a -G of a standing option's name replaces it. Until 2026-12-18 both were passed and the standing one won: a run asked
# for TE=8 built four engines (config.txt "params ... TE=4 ... TE=8", 168 engine memories of g_e[0..3]; K60-179)
for g in "${gparams[@]}"; do
  kept=(); for p in "${params[@]}"; do [ "${p%%=*}" = "${g%%=*}" ] || kept+=("$p"); done
  params=("${kept[@]}" "$g")
done
gargs=; for p in "${params[@]}"; do gargs="$gargs -G $p"; done
# liberty files uncompressed into the output (yosys, OpenROAD and OpenSTA read them from there)
mkdir -p "$out/lib"; ulibs=; clibs=
for f in $libs; do
  b=$(basename "$f" .gz)
  [ -f "$out/lib/$b" ] || case "$f" in *.gz) zcat "$f" > "$out/lib/$b";; *) cp "$f" "$out/lib/$b";; esac
  # no default wire load: OpenSTA applies a library's default_wire_load silently, so the "pin loads only" report was
  # not, and on the decoder its extrapolation to fanout-100 nets gave -1e7 ns slacks (2026-12-05); the wire-load
  # report names its model explicitly (sta.tcl)
  sed -i '/^[[:space:]]*default_wire_load[[:space:]]*:/d' "$out/lib/$b"
  ulibs="$ulibs $out/lib/$b"; clibs="$clibs /w/lib/$b"
done
cp "$techlef" "$out/lib/tech.lef"; cp "$sclef" "$out/lib/cells.lef"
period=$(python3 -c "print($clock / 1000)")
source "$root/bin/dock.sh"
mnt=(-v "$out:/w" -v "$root/synth/chip:/s:ro")      # what every tool here sees
if [ "$from" = synth ]; then
  # the pass of our own, rebuilt when its source changes
  plug=$HOME/chip/build/chip_mems-$(sha1sum "$root/synth/chip/chip_mems.cc" | cut -c1-8).so
  if [ ! -f "$plug" ]; then
    mkdir -p "$(dirname "$plug")"
    g++ $("$tc/yosys-config" --cxxflags) -O1 -shared -o "$plug.$$" "$root/synth/chip/chip_mems.cc" && mv "$plug.$$" "$plug"   # whole or not there: several runs start at once
  fi
  gplug=$HOME/chip/build/chip_gates-$(sha1sum "$root/synth/chip/chip_gates.cc" | cut -c1-8).so
  if [ $gates = 1 ] && [ ! -f "$gplug" ]; then g++ $("$tc/yosys-config" --cxxflags) -O1 -shared -o "$gplug.$$" "$root/synth/chip/chip_gates.cc"; mv "$gplug.$$" "$gplug"; fi
  fplug=$HOME/chip/build/chip_fsm-$(sha1sum "$root/synth/chip/chip_fsm.cc" | cut -c1-8).so
  if [ ! -f "$fplug" ]; then g++ $("$tc/yosys-config" --cxxflags) -O1 -shared -o "$fplug.$$" "$root/synth/chip/chip_fsm.cc"; mv "$fplug.$$" "$fplug"; fi
  cplug=$HOME/chip/build/chip_canon-$(sha1sum "$root/synth/chip/chip_canon.cc" | cut -c1-8).so
  if [ ! -f "$cplug" ]; then g++ $("$tc/yosys-config" --cxxflags) -O2 -shared -o "$cplug.$$" "$root/synth/chip/chip_canon.cc"; mv "$cplug.$$" "$cplug"; fi
  orders=none; [ "$lib$corner" != nangate45typ ] || orders=$root/synth/chip/orders.tsv
  kflags=; for k in $keepcodes; do kflags="$kflags -keep $k"; done
  [ "$target" != decoder ] || kflags="$kflags -all"
  lflags=; for f in $ulibs; do lflags="$lflags -liberty $f"; done
  duflags=; for d in $dontuse; do duflags="$duflags -dont_use $d"; done
  # ABC's script: mapping for delay, then fanout buffering and gate sizing ({D} = the clock; yosys does not fill
  # it in a script file); ABC's constraints: input driver and output load
  sed "s/{D}/$clock/g" "$root/synth/chip/abc.script" > "$out/abc.script"
  printf 'set_driving_cell %s\nset_load %s\n' "$driver" "$load" > "$out/abc.constr"
  {
    echo "# written by bin/chip_synth.sh $target --lib $lib --clock-ps $clock --min-bits $minbits --min-bits-per-pin $perpin"
    echo "plugin -i $plug"
    echo "plugin -i $fplug"
    echo "read_slang -D SYNTHESIS -D CHIP$([ $gates = 1 ] || echo ' -D CHIP_NO_GATE') --allow-use-before-declare --keep-hierarchy $gargs --top $top $srcs"
    echo "hierarchy -top $top"
    # synth's begin and coarse steps written out, less its two "check" passes: on the decoder the first of them
    # ran for over 20 minutes without finishing (2026-12-05); check runs on the mapped netlist instead (below)
    echo "hierarchy -check -top $top"
    echo "proc"
    echo "opt_expr"
    echo "opt_clean"
    echo "opt -nodffe -nosdff"
    # fsm in two steps: chip_fsm between them (K60-293)
    echo "fsm_detect"
    echo "chip_fsm$kflags -report $out/fsm.tsv"
    echo "fsm -nodetect"
    echo "opt"
    echo "wreduce"
    echo "peepopt"
    echo "opt_clean"
    echo "booth"
    echo "alumacc"
    echo "share"
    echo "opt"
    # memory -nomap written out, less opt_mem_priority and memory_share's SAT step: arrays written element by
    # element in loops have hundreds of write ports (mc_filt 1001, itx_unr 792) and the pairwise checks of those
    # two passes ran for over an hour on the decoder (2026-12-05); the write priority logic they would remove stays
    echo "opt_mem"
    echo "opt_mem_feedback"
    echo "memory_bmux2rom"
    echo "memory_dff"
    echo "opt_clean"
    echo "memory_share -nosat"
    echo "opt_mem_widen"
    echo "opt_clean"
    echo "memory_collect"
    echo "opt_clean"
    # the small arrays to flip-flops first, then memory_dff again: a large array read into an ARRAY of registers
    # (fc_rstore.sv: q[c][i] <= mem[ra]) only becomes a synchronous read once those registers are flip-flops
    echo "chip_mems -mark_small -min_bits $minbits -min_ratio $perpin -wide $out/mems_wide.tsv"
    echo "memory_map a:chip_small"
    echo "opt"
    echo "memory_dff"
    echo "opt_clean"
    echo "chip_mems -min_bits $minbits -min_ratio $perpin${am:+ -async_macros} -report $out/mems.tsv"
    [ "$target" != decoder ] || echo "write_rtlil $out/words.il"      # the decoder in words with its macros cut out: tools/chip_lockstep.py runs it
    echo "synth -top $top -extra-map +/choices/kogge-stone.v -run fine:check -noabc"
    if [ $gates = 1 ]; then
      # not the clk2x flip-flops: fm_edge_flops.py knows those that load at the clk-aligned edge by their hold muxes (WF-84). They get
      # theirs here, as dfflibmap would give them (clockgate passes over a module that is not selected whole, without a word)
      echo "plugin -i $gplug"
      echo "select -set x2 w:clk2x %co1:+[C]"
      echo "dfflegalize -cell \$_DFF_P_ x @x2"
      echo "techmap -map $root/synth/chip/gate_sdffe.v"
      echo "opt_expr"
      echo "opt_merge"
      echo "opt_clean"
      echo "clockgate$lflags -min_net_size $GATE_MIN"
      echo "chip_gates -cell $GATE_CELL CK GCK -max $GATE_MAX -report $out/gates.tsv"
    fi
    echo "dfflibmap$lflags$duflags"
    echo "abc -D $clock -constr $out/abc.constr -script $out/abc.script$lflags$duflags"
    echo "opt_clean -purge"
    echo "tee -o $out/stat.txt stat$lflags -top $top"
    echo "tee -q -o $out/stat.json stat -json$lflags -top $top"
    echo "write_verilog -noattr -noexpr -nohex -nodec $out/netlist.v"
    # the library cells as blackboxes, so that check knows their pin directions
    for f in $ulibs; do echo "read_liberty -lib $f"; done
    echo "tee -q -o $out/check.txt check"
  } > "$out/flow.ys"
  {
    echo "target $target top $top commit $sha lib $lib corner $corner clock_ps $clock min_bits $minbits async_macros ${am:-no} nand2 $nand wlm ${wlm:--}"
    echo "params ${params[*]:-(defaults)}"
    echo "order ${order:-$orders}"
    echo "liberty $libs"
    echo "lef $techlef $sclef"
    echo "dont_use $dontuse"
    echo "abc_constr driver $driver load $load"
    [ $gates = 0 ] || echo "clock_gates $GATE_CELL min $GATE_MIN max $GATE_MAX"
    echo "CLK_GATE $([ $gates = 1 ] && echo "$GATE_CELL" || echo wire)"      # the gate on a whole block's clock, rtl/clk_gate.sv (K60-289)
    echo "keep_codes ${keepcodes:-none}"
    echo "macro_model clk_to_q_ns $c2q setup_ns $setup"
    echo "yosys $("$tc/yosys" -V)"
  } > "$out/config.txt"
  echo "chip_synth $target ($top) on $lib $corner at $clock ps -> $out"
  # qm_rom loads rtl/qm_rom.hex by the path ../../rtl/ (a simulation build directory's): run where that resolves
  mkdir -p "$out/run/d"; ln -sfn "$root/rtl" "$out/rtl"
  python3 "$root/tools/chip_modules.py" "$out" --canon "$cplug" --store "$store" --jobs "$jobs" --yosys "$tc/yosys" --orders "${order:-$orders}"
  # the texts were written by a pass of our own: each must be the module that it was written from (tools/chip_text_check.py)
  python3 "$root/tools/chip_text_check.py" "$out" --store "$store" --jobs "$jobs" --yosys "$tc/yosys" || { echo "chip_synth.sh: A MODULE IS NOT ITS TEXT: no figures from this netlist (K60-309)" >&2; exit 1; }
  rm "$out/front/raw.il"
  python3 "$root/tools/chip_mems_wide.py" "$out" "$perpin" | tee -a "$out/config.txt"
  # no arith_tree: the pinned yosys' makes wrong sums, and a right one brings nothing here (K60-288, docs/chip-memories.md)
  if grep -q "Executing ARITH_TREE pass" "$out/yosys.log"; then
    echo "chip_synth.sh: $out/yosys.log: arith_tree ran: no figures from this netlist (K60-288)" >&2; exit 1
  fi
  [ $synthonly = 0 ] || { grep "^orders_not_chosen [1-9]" "$out/config.txt" || true; echo "done: $out (synthesis only)"; exit 0; }
  from=repair
fi
if [ "$from" = repair ]; then
  # the macros' liberty and LEF (cheap, so --from repair remakes them with the current sram_lib.py)
  SRAM_LIKE=$(echo $ulibs | cut -d" " -f1) python3 "$root/synth/chip/sram_lib.py" "$out/mems.tsv" "$out/macros.lib" "$c2q" "$setup" "$out/macros.lef" "$layer"
  echo "repair (OpenROAD) at $period ns"
  rm -f "$out/netlist_rd.v" "$out/netlist_rt.v" "$out/repair_summary.txt" "$out/repair_timing.limit"
  rname=chip_synth-repair-$$
  dock "${mnt[@]}" --name "$rname" -e RP_TECH_LEF=/w/lib/tech.lef -e RP_LEFS="/w/lib/cells.lef /w/macros.lef" -e RP_LIBS="$clibs /w/macros.lib" \
    -e RP_NETLIST=/w/netlist.v -e RP_TOP="$top" -e RP_PERIOD="$period" -e RP_CLK_SLEW=$clkslew -e RP_DONT_USE="$dontuse" -e RP_OUT=/w -e RP_TIMING=$rtiming \
    -- openroad -no_init -exit /s/repair.tcl > "$out/repair.log" 2>&1 8>&- &
  rpid=$!
  # repair_timing's time limit: repair.tcl writes the repair_design line of repair_summary.txt just before it starts
  # repair_timing and the repair_timing line when that has ended; --repair-timing-limit minutes after the first
  # without the second, the container is stopped (by its name: the docker client's own death would leave it running)
  if [ $rtiming = 1 ] && [ "$rtlimit" -gt 0 ]; then
    ( t0=
      while kill -0 $rpid 2>/dev/null; do
        sleep 5
        if [ -z "$t0" ]; then
          if grep -q '^repair_design:' "$out/repair_summary.txt" 2>/dev/null; then t0=$SECONDS; fi
        elif grep -q '^repair_timing:' "$out/repair_summary.txt"; then
          break
        elif [ $((SECONDS - t0)) -ge $((rtlimit * 60)) ]; then
          date -u +%FT%TZ > "$out/repair_timing.limit"; docker kill "$rname" > /dev/null || true; break
        fi
      done ) 8>&- &
  fi
  rrc=0; wait $rpid || rrc=$?
  if [ -f "$out/repair_timing.limit" ]; then
    echo "chip_synth.sh: REPAIR_TIMING TIME LIMIT: $target at $sha, repair_timing (OpenROAD, setup repair at $period ns) had not ended $rtlimit min after repair_design and was stopped; no netlist_rt.v. Last lines of $out/repair.log:" >&2
    tail -n 3 "$out/repair.log" >&2
    echo "chip_synth.sh: netlist_rd.v is whole: '--from sta --no-repair-timing' times it; --repair-timing-limit MIN sets the limit (0: none)" >&2
    exit 3
  fi
  [ $rrc = 0 ] || { echo "chip_synth.sh: OpenROAD failed (rc $rrc), see $out/repair.log" >&2; exit 1; }
  # OpenROAD loses the driver of a constant and of a sub-block's port that only passes an input on: put back from yosys' netlist
  # (AV1-19, K60-273). A net with loads that still has none ends the run
  for f in netlist_rd netlist_rt; do
    [ -f "$out/$f.v" ] || continue
    python3 "$root/synth/chip/net_drivers.py" restore "$out/netlist.v" "$out/$f.v" "$out/$f.tmp" $ulibs "$out/macros.lib" > "$out/net_drivers_$f.txt" \
      || { echo "chip_synth.sh: NETS WITHOUT A DRIVER in $out/$f.v:" >&2; tail -n 25 "$out/net_drivers_$f.txt" >&2; exit 1; }
    mv "$out/$f.tmp" "$out/$f.v"; grep "put back" "$out/net_drivers_$f.txt"
    # and nothing else may have changed since yosys: the same cells with the same drivers behind the buffers (K60-293)
    python3 "$root/synth/chip/net_same.py" check "$top" "$out/netlist.v" "$out/$f.v" "$out/net_same_$f.tsv" $ulibs "$out/macros.lib" > "$out/net_same_$f.txt" \
      || { echo "chip_synth.sh: $out/$f.v IS NOT THE LOGIC OF netlist.v:" >&2; tail -n 25 "$out/net_same_$f.txt" >&2; exit 1; }
    tail -n 1 "$out/net_same_$f.txt"
  done
fi
nl=netlist_rd.v; [ -f "$out/netlist_rt.v" ] && nl=netlist_rt.v
[ -f "$out/$nl" ] || { echo "chip_synth.sh: no $out/$nl to start --from $from" >&2; exit 1; }
if [ "$from" != repair ]; then      # (a netlist of an earlier run, perhaps of one before the repair stage put lost drivers back)
  python3 "$root/synth/chip/net_drivers.py" check "$out/$nl" $ulibs "$out/macros.lib" \
    || { echo "chip_synth.sh: nets without a driver: run --from repair, or synth/chip/net_drivers.py restore on $out/$nl" >&2; exit 1; }
  python3 "$root/synth/chip/net_same.py" check "$top" "$out/netlist.v" "$out/$nl" "$out/net_same_${nl%.v}.tsv" $ulibs "$out/macros.lib" > "$out/net_same_${nl%.v}.txt" \
    || { echo "chip_synth.sh: $out/$nl IS NOT THE LOGIC OF netlist.v: run --from repair" >&2; tail -n 25 "$out/net_same_${nl%.v}.txt" >&2; exit 1; }
fi
if [ "$from" != place ]; then
  echo "sta (OpenSTA) on $nl at $period ns"
  dock "${mnt[@]}" -e STA_LIBS="$clibs /w/macros.lib" -e STA_NETLIST=/w/$nl -e STA_TOP="$top" -e STA_PERIOD="$period" -e STA_CLK_SLEW=$clkslew \
    -e STA_WLM="$wlm" -e STA_OUT=/w -- sta -no_init -exit /s/sta.tcl > "$out/sta.log" 2>&1 \
    || { echo "chip_synth.sh: OpenSTA failed, see $out/sta.log" >&2; exit 1; }
fi
if [ $place = 1 ]; then
  [ "$lib" = nangate45 ] || { echo "chip_synth.sh: --place is for nangate45 only" >&2; exit 2; }
  mlef=macros.lef
  if [ -n "$macroum2" ]; then
    mlef=macros_sized.lef
    SRAM_LIKE=$(echo $ulibs | cut -d" " -f1) python3 "$root/synth/chip/sram_lib.py" "$out/mems.tsv" "$out/macros_sized.lib" "$c2q" "$setup" "$out/$mlef" "$layer" "$macroum2"
  fi
  echo "place (OpenROAD) on $nl at $period ns, clock tree $cts, global route $route, retarget $retarget, macros ${macroum2:-points}, timing-driven $td"
  dock "${mnt[@]}" -e RP_TECH_LEF=/w/lib/tech.lef -e RP_LEFS="/w/lib/cells.lef /w/$mlef" -e RP_LIBS="$clibs /w/macros.lib" \
    -e PL_NETLIST=/w/$nl -e RP_TOP="$top" -e RP_PERIOD="$period" -e RP_CLK_SLEW=$clkslew -e RP_DONT_USE="$dontuse" -e RP_OUT=/w \
    -e PL_SITE=FreePDK45_38x28_10R_NP_162NW_34O -e PL_CTS=$cts -e PL_HARDEN=${harden:-0} -e PL_ROUTE=$route -e PL_RETARGET=$retarget -e PL_MACROS=$([ -n "$macroum2${mshape:-}" ] && echo 1) -e PL_TD=$td -e "PL_TDOPTS=$tdopts" -e "PL_KEEP=$keep" -- openroad -no_init -exit /s/place.tcl > "$out/place.log" 2>&1 \
    || { echo "chip_synth.sh: placement failed, see $out/place.log" >&2; exit 1; }
  cat "$out/place_summary.txt"
fi
# a module whose order nobody has chosen yet may be several per cent off its best: no figure without this line (docs/chip-repeat.md)
grep "^orders_not_chosen [1-9]" "$out/config.txt" | sed 's/^/NOT ALL ORDERS CHOSEN: /; s/$/ (tools\/chip_draws.py missing)/' || true
echo "done: $out"
