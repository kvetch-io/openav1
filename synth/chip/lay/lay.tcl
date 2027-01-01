# One block laid out to the end: floorplan, power grid, placement, clock tree, global and detailed routing, wires extracted, timed (K60-297,
# docs/chip-layout-itx.md). bin/chip_lay.sh runs it, a process a stage; every stage reads the database of the one before.
# LAY_STAGE  plan | place | cts | grt | drt | final | mend (after drc: tools/chip_lay_mend.py) | wires | late
# The block's own part is $LAY_BLOCK (synth/chip/lay/<block>.tcl): die, macro places, pin sides, margins, see there.
set out $::env(LAY_OUT); set stage $::env(LAY_STAGE); set P /p
# the block's settings and what they are when it says nothing. cap_margin: % the repair keeps free of a cell's largest load, because an estimate by length misses a single net
# (itx2d: 1,516 outputs over their limit after extraction, half of them by 9 % or less; the estimate with the measured capacitances shows 918 of them)
array set L {gates_last 0 even 0 pin_hold 0 density 0.60 core {2.85 2.8} margin_setup 0.10 margin_hold 0.03 in_max 1.0 in_min 0.10 out_max 1.0 out_min 0.0 halo 2.8 over_macros 1 out_min_of {} in_max_of {} out_max_of {} unread {} drop_buffers 0 pins_from {} rc_measured 1 cap_margin 20 grt_iter 50 clock_space {} drt_from grt keep23 0.30 keep456 0.20 gpl {-routability_driven -timing_driven} pad 0 pins top pins_clear 1 pin_span * pitch 40 tie {} derate 1}
proc place_macros {} {}
# memories in columns at the edges, their pins turned to the logic between: the largest first, each onto the lower of the columns. where: left, right
proc columns {where} {
    global L; lassign $L(die) W H; set um {{v} { ord::dbu_to_microns $v }}
    foreach w $where { set top($w) 5.6 }
    set list [lsort -decreasing -index 0 -real [lmap i [memories] { set m [$i getMaster]; list [expr {[apply $um [$m getWidth]] * [apply $um [$m getHeight]]}] [$i getName] [apply $um [$m getWidth]] [apply $um [$m getHeight]] }]]
    foreach l $list {
        lassign $l - name w h; set c [lindex [lsort -real -index 1 [lmap q $where { list $q $top($q) }]] 0 0]
        put $name [expr {$c eq "left" ? 2.85 : round(($W - 2.85 - $w) / 0.19) * 0.19}] $top($c) [expr {$c eq "left" ? "MY" : "R0"}]; set top($c) [expr {$top($c) + $h + 2.8}]
    }
    foreach w $where { puts "LAY memories in the $w column up to $top($w) um of $H"; if {$top($w) > $H - 2.8} { error "columns: the $w column does not fit" } }
}
source $::env(LAY_BLOCK)
array set L $::env(LAY_SET)          ;# --set 'name value ...' of a trial run
set_thread_count $::env(LAY_THREADS)
set p $::env(LAY_PERIOD)
set t0 [clock seconds]
set DONT_USE {TAPCELL_X1 FILLCELL_X1 AOI211_X1 OAI211_X1}

proc constrain {} {
    global p L
    create_clock -name clk -period $p [concat [get_ports clk] [get_ports -quiet clk_t*]]        ;# clk_t*: more taps of the same clock (taps.tcl)
    # the neighbours' registers: a clock without a source, as late as this block's own tree is on average (latency, after the tree)
    create_clock -name io -period $p
    set_clock_transition 0.05 [get_clocks clk]
    set ins [list]; foreach q [all_inputs] { if {![regexp {^clk(_t\d+)?$} [get_full_name $q]]} { lappend ins $q } }
    set_input_delay -max $L(in_max) -clock io $ins; set_input_delay -min $L(in_min) -clock io $ins
    set_output_delay -max $L(out_max) -clock io [all_outputs]; set_output_delay -min $L(out_min) -clock io [all_outputs]
    # outputs whose readers are known: what the shortest way behind the pin adds, less the reader's hold time (from the decoder's netlist); and outputs nobody reads
    foreach {q v} $L(in_max_of) { set_input_delay -max $v -clock io [get_ports $q] }          ;# an input whose driver is known
    if {[info exists L(in_min_of)]} { foreach {q v} $L(in_min_of) { set_input_delay -min $v -clock io [get_ports $q] } }
    foreach {q v} $L(out_max_of) { set_output_delay -max $v -clock io [get_ports $q] }        ;# an output whose reader is known: gates and wire behind the pin, its setup
    foreach {q v} $L(out_min_of) { set_output_delay -min $v -clock io [get_ports $q] }
    foreach q $L(unread) { set_false_path -to [get_ports $q] }
    set_input_transition 0.05 [all_inputs]; set_load 10 [all_outputs]
    set_max_fanout 32 [current_design]
    # scan pins (tools/chip_scan.py): scan_en moves only while the clock stands, the chain's ends belong to the tester. So do the self-test's four (tools/chip_mbist.py): they stand still for the whole test. From flip-flop to flip-flop the chain is timed like any path
    foreach q [all_inputs] {
        if {[regexp {^((scan|mt)_|test_mode$)} [get_full_name $q]]} { set_false_path -from $q }
    }
    foreach q [all_outputs] {
        if {[regexp {^((scan|mt)_|test_mode$)} [get_full_name $q]]} { set_false_path -to $q }
    }
}
# derates for variation on the chip; derate 0 is for the comparison. The neighbours' clock (io) is a number without a tree: nothing is taken off it
source [file join [file dirname [info script]] derates.tcl]
proc write_pins {} {
    global out; set f [open $out/pins.txt w]
    foreach t [[ord::get_db_block] getBTerms] { if {[$t getSigType] in {POWER GROUND}} { continue }
        set b [$t getBBox]; set q [[lindex [[lindex [$t getBPins] 0] getBoxes] 0] getTechLayer]
        puts $f [join [concat [list [$t getName] [$q getName]] [lmap v [list [expr {([$b xMin] + [$b xMax]) / 2}] [expr {([$b yMin] + [$b yMax]) / 2}] [$b dx] [$b dy]] { ord::dbu_to_microns $v }]] "\t"] }
    close $f
}
proc rc {} { set_cmd_units -time ns -capacitance fF -resistance kOhm -distance um; source $::P/setRC.tcl
    # the platform's capacitances are too small for a crowded block: measured on itx2d's routed and extracted wires (125,120 nets over 5 um, least squares by layer), 1.22 times the platform's in all
    foreach {l r c} {metal2 3.57167e-3 0.103 metal3 3.57147e-3 0.129 metal4 1.50001e-3 0.150 metal5 1.5e-3 0.128 metal6 1.5e-3 0.123} { if {$::L(rc_measured)} { set_layer_rc -layer $l -resistance $r -capacitance $c } }     ;# the platform's resistances: right to 1.3 % on the same block; left out they become 0
    set_wire_rc -signal -layer metal3; set_wire_rc -clock -layer metal5         ;# again: it copies the layer's values as they are when it is called
    set_dont_use $::DONT_USE }
# the hold rule of the crossings (docs/chip-floorplan.md): what comes in too early is delayed at the block's pin, in front of everything it drives, and not at the register it ends at, where a late signal
# often ends too. Before the repair, which would choose the place itself. Only where setup at the pin has the time
proc pin_buffers {} {
    global L; set block [ord::get_db_block]; set k 0; set ports 0; set no {}
    foreach q [all_inputs] { set n [get_full_name $q]; if {[regexp {^(clk(_t\d+)?|rst|test_mode|scan_.*|mt_.*)$} $n]} { continue }
        set h [get_property $q slack_min]; set u [get_property $q slack_max]; if {abs($h) > 1e6 || $h >= $L(margin_hold)} { continue }
        set m [expr {int(ceil(($L(margin_hold) - $h) / 0.027))}]; set b [$block findBTerm $n]; set net [$b getNet]; set to [$net getITerms]; if {![llength $to]} { continue }
        if {abs($u) < 1e6 && $u - 0.037 * $m < 0} { lappend no $n; continue }
        set w [$b getBBox]; incr ports
        for {set i 1} {$i <= $m} {incr i} { incr k; set d [odb::dbInst_create $block [[ord::get_db] findMaster BUF_X1] pinhold_$k]; $d setLocation [$w xMin] [$w yMin]; $d setPlacementStatus PLACED
            set new [odb::dbNet_create $block pinhold_net_$k]; [$d findITerm A] connect $net; [$d findITerm Z] connect $new; set net $new }
        foreach t $to { $t disconnect; $t connect $net } }
    puts "LAY hold at the pins: $k buffers behind $ports inputs; [llength $no] inputs are early and have no time for it: [lrange $no 0 7]"
}
proc begin {from} {
    global out p
    foreach l $::env(LAY_LIBS) { read_liberty $l }
    read_db $out/$from.odb
    constrain; rc; derates $::L(derate)
    set l $out/latency.txt; if {$from eq "final" && [file exists $out/latency_routed.txt]} { set l $out/latency_routed.txt }
    if {[file exists $l] && $from ni {plan place}} { set_propagated_clock [get_clocks clk]; set f [open $l]; set_clock_latency [string trim [read $f]] [get_clocks io]; close $f }
}
# the neighbours' clock as late as this tree on average. Said twice: with the estimated wires after the tree, and in the end with the extracted ones. Until 2026-12-31 the first was kept
# to the end; mc_filt's tree came 0.077 ns earlier than estimated, and every output looked that much too early, every input that much too late
proc neighbours {file} {
    global out
    derates 0                                                ;# the average arrival itself, not its slow end
    set all [list]; set n 0
    foreach q [all_registers -edge_triggered -clock_pins] {
        if {[incr n] % 20} { continue }
        sta::redirect_string_begin; report_arrival $q; set text [sta::redirect_string_end]
        if {[regexp {\(clk \^\) r [-0-9.]+:([-0-9.]+)} $text -> v]} { lappend all $v } elseif {$n < 200} { puts "LAY? $text" }
    }
    if {![llength $all]} { error "no clock arrivals" }
    set lat [format %.3f [expr {[tcl::mathop::+ {*}$all] / [llength $all]}]]; set f [open $out/$file w]; puts $f $lat; close $f
    puts "LAY clock tree: arrival at [llength $all] sampled registers mean $lat, [lindex [lsort -real $all] 0] to [lindex [lsort -real $all] end] ns"
    set_clock_latency $lat [get_clocks io]; derates $::L(derate)
}
proc hwm {} { set s [open /proc/self/status]; regexp {VmHWM:\s+(\d+)} [read $s] -> k; close $s; return [format %.1f [expr {$k / 1048576.0}]] }
# one line a stage: worst slack, number of endpoints below 0 and their sum, for setup and hold, over all paths and between registers and memories
proc slacks {tag} {
    global out p t0
    set s "$tag: period_ns $p"
    foreach {n d} {setup max hold min} {
        set k 0; set w 1e9; set sum 0.0
        set e [open $out/ends_${tag}_$n.txt w]
        foreach q [find_timing_paths -path_delay $d -group_path_count 1000000 -endpoint_path_count 1 -slack_max 0] {
            set v [get_property $q slack]; if {$v < 0} { incr k; set sum [expr {$sum + $v}]; puts $e "$v [get_full_name [get_property $q endpoint]]" }
        }
        close $e
        append s " ${n}_slack_ns [sta::format_time [sta::worst_slack_cmd $d] 3] ${n}_violations $k ${n}_sum_ns [format %.3f $sum]"
    }
    set i [lindex [find_timing_paths -from [get_clocks clk] -to [get_clocks clk] -group_path_count 1] 0]
    append s " inside_setup_slack_ns [format %.3f [get_property $i slack]]"
    # registers without a clock and ends without a constraint: 0, or the slacks do not say what they seem to
    check_setup -unconstrained_endpoints -no_clock -verbose > $out/check_$tag.txt
    set c [ord::get_db_block]; set r [$c getCoreArea]; set core [expr {[ord::dbu_to_microns [$r dx]] * [ord::dbu_to_microns [$r dy]]}]
    set cells 0.0; set mac 0.0; set nc 0
    foreach x [$c getInsts] {
        set m [$x getMaster]; set a [expr {[ord::dbu_to_microns [$m getWidth]] * [ord::dbu_to_microns [$m getHeight]]}]
        if {[$m isBlock]} { set mac [expr {$mac + $a}] } elseif {[string match FILL* [$m getName]] || [string match TAP* [$m getName]]} {} else { set cells [expr {$cells + $a}]; incr nc }
    }
    append s " cells $nc cells_um2 [format %.0f $cells] macros_um2 [format %.0f $mac] core_um2 [format %.0f $core] use_beside_macros [format %.3f [expr {$cells / ($core - $mac)}]]"
    append s " elapsed_s [expr {[clock seconds] - $t0}] peak_gb [hwm]"
    set f [open $out/summary.txt a]; puts $f $s; close $f; puts "LAY $s"
    report_checks -path_delay max -group_path_count 5 -fields {slew cap input fanout net} -digits 3 > $out/path_${tag}_setup.txt
    report_checks -path_delay min -group_path_count 5 -fields {slew cap input fanout net} -digits 3 > $out/path_${tag}_hold.txt
    report_checks -from [get_clocks clk] -to [get_clocks clk] -group_path_count 5 -fields {slew cap input fanout net} -digits 3 > $out/path_${tag}_inside.txt
}
proc save {n} { if {[set k [llength [open_inputs]]]} { error "$k open inputs" }; write_db $::out/$n.odb; puts "LAY saved $n.odb after [expr {[clock seconds] - $::t0}] s, peak [hwm] GB" }
proc settle {} { set_placement_padding -global -left 0 -right 0; detailed_placement -max_displacement {1500 300}; if {[catch {check_placement -verbose} e]} { puts "LAY check_placement: $e"; error $e } }
# a memory: lower left corner on the grid of cell rows (y) and of metal4 (x); orient R0 has the pins on the left, MY on the right
proc put {inst x y orient} {
    set i [[ord::get_db_block] findInst $inst]; if {$i eq "NULL"} { error "no memory $inst" }
    $i setOrient $orient
    $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM
}
# signals on metal2 to metal6, clocks on 4 to 6; OpenROAD-flow-scripts' share kept back. Over the memories metal5 and 6 are the chip's (over_macros 1): the
# global router gets none of them there; its guides are what keeps the detailed one off
proc layers {} {
    global L
    set_routing_layers -signal metal2-metal6 -clock metal4-metal6
    set_global_routing_layer_adjustment metal2-metal3 $L(keep23)
    set_global_routing_layer_adjustment metal4-metal6 $L(keep456)
    if {$L(over_macros)} { foreach i [memories] {
        set b [$i getBBox]; set r [lmap v [list [$b xMin] [$b yMin] [$b xMax] [$b yMax]] { ord::dbu_to_microns $v }]
        foreach l {metal5 metal6} { set_global_routing_region_adjustment $r -layer $l -adjustment 1.0 }
    } }
}
# This OpenROAD's clock_tree_synthesis can leave a clock gate without a clock (mf_project: 1 of 36, with every option tried), and nothing after it says so: the
# registers behind the gate are just not timed. Such a pin goes to the leaf of the tree whose nearest clock gate is nearest; the leaf is one more
# sink larger. Any other open input ends the run. tools/chip_lay_same.py proves the result afterwards
# where a net gets its driver from outside the drawing: the block's input pins and the outputs of the memories, for the antenna rules of KLayout, which sees neither
proc hidden_drivers {} {
    global out; set f [open $out/hidden_drivers.txt w]; set b [ord::get_db_block]
    set put [list apply {{f l r} { puts $f "[$l getName] [lmap v [list [$r xMin] [$r yMin] [$r xMax] [$r yMax]] { ord::dbu_to_microns $v }]" }} $f]
    foreach t [$b getBTerms] { if {[$t getIoType] eq "INPUT" && [$t getSigType] ni {POWER GROUND}} { foreach p [$t getBPins] { foreach x [$p getBoxes] { {*}$put [$x getTechLayer] $x } } } }
    foreach i [memories] { foreach t [$i getITerms] { if {[$t isOutputSignal] && [$t getNet] ne "NULL"} { foreach g [$t getGeometries] { {*}$put [lindex $g 0] [lindex $g 1] } } } }
    close $f
}
source [file join [file dirname [info script]] clock_again.tcl]
# the free place of a cell nearest to a box, in the rows of cells: {x y orient}
proc free_site {d q} {
    set b [ord::get_db_block]; set w [[$d getMaster] getWidth]; set far [ord::microns_to_dbu 15]; set near {}
    set x0 [expr {([$q xMin] + [$q xMax]) / 2}]; set y0 [$q yMin]
    foreach i [$b getInsts] { if {![$i isPlaced]} { continue }; set c [$i getBBox]; if {[$c xMax] > $x0 - $far && [$c xMin] < $x0 + $far && [$c yMax] > $y0 - $far && [$c yMin] < $y0 + $far} { lappend near [list [$c xMin] [$c yMin] [$c xMax] [$c yMax]] } }
    set best {}
    foreach r [$b getRows] { set c [$r getBBox]; set y [$c yMin]; if {abs($y - $y0) > $far} { continue }
        set step [[$r getSite] getWidth]; set x [expr {[$c xMin] + (max($x0 - $far, [$c xMin]) - [$c xMin]) / $step * $step}]
        set here [lmap n $near { if {[lindex $n 1] >= [$c yMax] || [lindex $n 3] <= $y} { continue }; set n }]
        for {} {$x + $w <= min([$c xMax], $x0 + $far)} {incr x $step} {
            set far1 [expr {abs($x - $x0) + abs($y - $y0)}]; if {$best ne "" && $far1 >= [lindex $best 0]} { continue }
            set ok 1; foreach n $here { if {[lindex $n 0] < $x + $w && [lindex $n 2] > $x} { set ok 0; break } }
            if {$ok} { set best [list $far1 $x $y [$r getOrient]] }
        }
    }
    if {$best eq ""} { error "mend: no free place within 15 um" }
    return [lrange $best 1 3]
}
# a net's guides anew: everything within 6 um of the box around its pins, metal2 to metal4 (metal5 and metal6 over a memory are the top's)
proc guides_near {n} {
    $n clearGuides; set b [ord::get_db_block]; set e [ord::microns_to_dbu 6]; set r [$n getTermBBox]; set c [$b getCoreArea]
    set q [odb::Rect]; $q init [expr {max([$c xMin], [$r xMin] - $e)}] [expr {max([$c yMin], [$r yMin] - $e)}] [expr {min([$c xMax], [$r xMax] + $e)}] [expr {min([$c yMax], [$r yMax] + $e)}]
    foreach k {2 3 4} { set l [[ord::get_db_tech] findLayer metal$k]; odb::dbGuide_create $n $l $l $q 0 }
}
proc memories {} { set r {}; foreach i [[ord::get_db_block] getInsts] { if {[[$i getMaster] isBlock]} { lappend r $i } }; return $r }

if {$stage eq "plan"} {
    file delete $out/summary.txt $out/latency.txt $out/latency_routed.txt
    read_lef $::env(LAY_TECH); foreach l $::env(LAY_LEFS) { read_lef $l }
    foreach l $::env(LAY_LIBS) { read_liberty $l }
    read_verilog $::env(LAY_NETLIST); link_design $::env(LAY_TOP)
    constrain; rc; derates $L(derate)
    puts "LAY derates for variation on the chip: [expr {$L(derate) ? "on" : "OFF"}]"
    lassign $L(die) W H; lassign $L(core) cx cy
    initialize_floorplan -die_area "0 0 $W $H" -core_area "$cx $cy [expr {$W - $cx}] [expr {$H - $cy}]" -site FreePDK45_38x28_10R_NP_162NW_34O
    source $P/make_tracks.tcl
    insert_tiecells LOGIC0_X1/Z; insert_tiecells LOGIC1_X1/Z
    place_macros
    foreach i [memories] { if {![$i isFixed]} { error "memory [$i getName] has no place" } }
    cut_rows -endcap_master TAPCELL_X1 -halo_width_x $L(halo) -halo_width_y $L(halo)
    tapcell -distance 120 -tapcell_master TAPCELL_X1 -endcap_master TAPCELL_X1
    source $P/global_connect.tcl; global_connect
    # power: metal1 along the cell rows, bars on metal4, 5 and 6; those on metal6 are the block's supply pins. Widths below 0.9 um, where the rules ask for
    # 0.9 um beside them; metal7 and above are the chip's
    set_voltage_domain -name CORE -power VDD -ground VSS
    define_pdn_grid -name grid -voltage_domains CORE -pins metal6
    add_pdn_stripe -grid grid -layer metal1 -width 0.17 -followpins
    add_pdn_stripe -grid grid -layer metal4 -width 0.48 -pitch $L(pitch) -offset 8
    add_pdn_stripe -grid grid -layer metal5 -width 0.84 -pitch $L(pitch) -offset 8
    add_pdn_stripe -grid grid -layer metal6 -width 0.84 -pitch $L(pitch) -offset 8
    # one more pair across, over the memories' columns: it ties the bars on metal6 that stand on memories from end to end to the others
    if {$L(tie) ne ""} { add_pdn_stripe -grid grid -layer metal5 -width 0.84 -pitch 100 -spacing 4 -number_of_straps 1 -offset $L(tie) }
    add_pdn_connect -grid grid -layers {metal1 metal4}; add_pdn_connect -grid grid -layers {metal4 metal5}; add_pdn_connect -grid grid -layers {metal5 metal6}
    if {[llength [memories]]} {
        define_pdn_grid -name memory -voltage_domains CORE -macro -default -orient {R0 R180 MX MY} -halo {2 2 2 2}
        add_pdn_stripe -grid memory -layer metal5 -width 0.84 -pitch 12 -offset 3
        add_pdn_connect -grid memory -layers {metal4 metal5}; add_pdn_connect -grid memory -layers {metal5 metal6}
    }
    pdngen
    write_def $out/plan.def
    check_power_grid -net VDD; check_power_grid -net VSS
    slacks unplaced
    save plan
} elseif {$stage eq "place"} {
    begin plan
    # synthesis built its buffers before anything had a place: a net to many cells is a chain of them, one behind the other. Without them the repair after placement builds trees along the wires
    if {$L(drop_buffers)} { set k [llength [get_cells *]]; remove_buffers; puts "LAY buffers of synthesis taken out: [expr {$k - [llength [get_cells *]]}] of $k cells" }
    if {$L(pins) ne "any"} { set_io_pin_constraint -region $L(pins):$L(pin_span) -pin_names [concat [list] {*}[lmap q [concat [all_inputs] [all_outputs]] { get_full_name $q }]] }
    set_placement_padding -global -left $L(pad) -right $L(pad)
    global_placement -density $L(density) -skip_io
    # pins_from: the pins of another run of the same outline ($out/<file>, written by its place stage as pins.txt). Without it every run places them anew, and two runs differ in more than their settings
    if {$L(pins_from) ne ""} {
        set f [open $out/$L(pins_from)]; set k 0
        foreach l [split [string trim [read $f]] "\n"] { lassign [split $l "\t"] n lay x y w h; place_pin -pin_name $n -layer $lay -location [list $x $y] -pin_size [list $w $h]; incr k }
        close $f; puts "LAY pins taken from $L(pins_from): $k"
    } else {
        # pins on any side: not where a memory stands at the edge. Its metal5 and 6 are the chip's, a pin there has no way in (mc_filt: 28,000 of 29,290 wires over the tracks were these pins')
        set no {}; if {$L(pins) eq "any" && $L(over_macros) && $L(pins_clear)} { lassign $L(die) W H; foreach i [memories] {
            set b [$i getBBox]; lassign [lmap v [list [$b xMin] [$b yMin] [$b xMax] [$b yMax]] { ord::dbu_to_microns $v }] x0 y0 x1 y1
            foreach {side near lo hi} [list left [expr {$x0 < 15}] $y0 $y1 right [expr {$x1 > $W - 15}] $y0 $y1 bottom [expr {$y0 < 15}] $x0 $x1 top [expr {$y1 > $H - 15}] $x0 $x1] {
                if {$near} { lappend no -exclude $side:[format %.2f [expr {max(0, $lo - 3)}]]-[format %.2f [expr {min($hi + 3, $side in {left right} ? $H : $W)}]] }
            }
        } }
        puts "LAY pins kept away from [expr {[llength $no] / 2}] stretches of the edges"
        place_pins -hor_layers metal5 -ver_layers metal6 -min_distance 2 -min_distance_in_tracks {*}$no
    }
    write_pins
    layers
    global_placement -density $L(density) {*}$L(gpl)
    estimate_parasitics -placement; slacks placed0
    repair_design -cap_margin $L(cap_margin) -slew_margin $L(cap_margin) -verbose
    repair_timing -setup -setup_margin $L(margin_setup) -verbose
    settle; estimate_parasitics -placement; slacks placed
    save place
} elseif {$stage eq "cts"} {
    begin place
    repair_clock_inverters
    set was [clock_before]
    clock_tree_synthesis -sink_clustering_enable -repair_clock_nets {*}[expr {$L(clock_space) ne "" ? "-apply_ndr $L(clock_space)" : ""}] \
        {*}[expr {$L(gates_last) ? [list -clk_nets [lmap q [concat [get_ports clk] [get_ports -quiet clk_t*]] { get_full_name $q }]] : ""}]      ;# gates_last: a gate is an end of the tree and drives its flip-flops itself
    clock_again $was
    set_propagated_clock [get_clocks clk]
    if {$L(even)} { source [file join [file dirname [info script]] even.tcl]; even $L(even) }
    settle; estimate_parasitics -placement
    neighbours latency.txt
    slacks tree0
    if {$L(pin_hold)} { pin_buffers; settle; estimate_parasitics -placement; slacks pins }
    repair_timing -setup -setup_margin $L(margin_setup) -verbose
    repair_timing -hold -hold_margin $L(margin_hold) -verbose
    settle; estimate_parasitics -placement; slacks tree
    report_clock_skew > $out/skew.txt; report_cts -out_file $out/cts.txt
    save cts
} elseif {$stage eq "grt"} {
    begin cts
    layers
    if {$L(grt_iter) >= 10} { pin_access }
    global_route -verbose -congestion_iterations $L(grt_iter) -allow_congestion -congestion_report_file $out/congestion0.rpt {*}[expr {$L(grt_iter) >= 10 ? "-congestion_report_iter_step 5" : ""}]
    estimate_parasitics -global_routing; slacks global0
    write_db $out/grt0.odb
    if {$L(grt_iter) < 10} { exit }                 ;# a look at the crowding only
    repair_design -cap_margin $L(cap_margin) -slew_margin $L(cap_margin) -verbose
    global_route -start_incremental -allow_congestion; settle; global_route -end_incremental -congestion_iterations [expr {max(10, $L(grt_iter) / 2)}] -allow_congestion -congestion_report_file $out/congestion1.rpt
    # moving the cells apart and routing them again undoes a part of a repair (blk_syntax: hold 0.000 after the repair, -0.032 ns at 18 ends after it): up to three rounds
    for {set k 1} {$k <= 3} {incr k} {
        estimate_parasitics -global_routing
        repair_timing -setup -setup_margin $L(margin_setup) -verbose
        repair_timing -hold -hold_margin $L(margin_hold) -verbose
        global_route -start_incremental -allow_congestion; settle; global_route -end_incremental -congestion_iterations [expr {max(10, $L(grt_iter) / 2)}] -verbose -allow_congestion -congestion_report_file $out/congestion.rpt
        estimate_parasitics -global_routing; set v [list [sta::worst_slack_cmd max] [sta::worst_slack_cmd min]]
        puts "LAY round $k of the repair on routed wires: setup and hold slack [lmap x $v { sta::format_time $x 3 }]"
        if {[tcl::mathfunc::min {*}$v] >= 0} { break }
    }
    # (refused while wires are over the tracks: GRT-0232. The detailed router's stage repairs antennas again in any case)
    if {[catch {repair_antennas ANTENNA_X1 -iterations 5} e]} { puts "LAY antennas NOT repaired before detailed routing: $e" } else { check_antennas -report_file $out/antennas_global.rpt }
    check_placement -verbose
    estimate_parasitics -global_routing; slacks global
    write_guides $out/route.guide
    save grt
} elseif {$stage eq "drt"} {
    begin $L(drt_from)          ;# grt0: the global router's own result, before the repairs that follow it
    detailed_route -output_drc $out/drc.rpt -output_maze $out/maze.log -verbose 1 -drc_report_iter_step 5 {*}[expr {$::env(LAY_DRT_END) ne "" ? "-droute_end_iter $::env(LAY_DRT_END)" : ""}]
    write_db $out/drt0.odb           ;# before the antennas: a run cut off by its time limit still has this
    for {set k 1} {[check_antennas -report_file $out/antennas.rpt] && $k <= 5} {incr k} {
        puts "LAY antennas: round $k of repair after detailed routing"
        repair_antennas ANTENNA_X1; detailed_route -output_drc $out/drc.rpt -output_maze $out/maze.log -verbose 1
    }
    check_placement -verbose
    puts "LAY antennas: [check_antennas -report_file $out/antennas.rpt] nets over the limit; diodes [llength [get_cells -quiet -filter ref_name==ANTENNA_X1 *]]"
    save drt
} elseif {$stage eq "final"} {
    begin drt
    filler_placement {FILLCELL_X1 FILLCELL_X2 FILLCELL_X4 FILLCELL_X8 FILLCELL_X16 FILLCELL_X32}
    global_connect; check_placement -verbose
    check_power_grid -net VDD; check_power_grid -net VSS
    define_process_corner -ext_model_index 0 X
    extract_parasitics -ext_model_file $P/rcx_patterns.rules
    write_spef $out/$::env(LAY_TOP).spef; read_spef $out/$::env(LAY_TOP).spef
    report_parasitic_annotation > $out/annotation.txt
    neighbours latency_routed.txt; derates 0; slacks routed; derates 1; slacks derated; derates $L(derate)
    report_clock_skew > $out/skew_routed.txt
    report_check_types -violators > $out/limits.txt
    set f [open $out/unwired.txt w]; set k 0
    foreach n [[ord::get_db_block] getNets] {
        if {[$n getSigType] in {POWER GROUND}} { continue }
        if {[llength [$n getITerms]] + [llength [$n getBTerms]] > 1 && [$n getWire] eq "NULL"} { puts $f [$n getName]; incr k }
    }
    close $f; puts "LAY nets of two ends or more without a wire: $k"
    hidden_drivers
    report_wire_length -net * -detailed_route -file $out/wire.csv
    foreach n {VDD VSS} { analyze_power_grid -net $n -voltage_file $out/ir_$n.txt }
    report_power > $out/power.txt
    # corners of wires, from mend.txt: only now, for the antenna check and the extraction put every wire into order and lose such a square
    if {[file exists $out/mend.txt]} {
        set f [open $out/mend.txt]; set k 0
        foreach l [split [string trim [read $f]] "\n"] { lassign [split $l " "] kind n lay x y
            if {$kind ne "corner"} { continue }
            set q [[ord::get_db_tech] findLayer $lay]; set h [expr {[$q getWidth] / 2}]
            set e [odb::dbWireEncoder]; $e append [[[ord::get_db_block] findNet $n] getWire]; $e newPath $q ROUTED; $e addPoint [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $e addRect -$h -$h $h $h; $e end; incr k
        }
        close $f; puts "LAY corners filled: $k"
    }
    write_verilog $out/$::env(LAY_TOP).v; write_def $out/$::env(LAY_TOP).def
    write_abstract_lef -bloat_occupied_layers $out/$::env(LAY_TOP).lef; write_timing_model $out/$::env(LAY_TOP).lib
    save final
} elseif {$stage eq "mend"} {        ;# what KLayout found and OpenROAD does not see, from mend.txt; then final, drc and same again
    begin drt; layers
    set b [ord::get_db_block]; set f [open $out/mend.txt]; set todo [split [string trim [read $f]] "\n"]; close $f; set k 0; set touched {}
    foreach l $todo { lassign [split $l " "] kind n i pin
        if {$kind ne "diode"} { continue }
        set net [$b findNet $n]; set t [[$b findInst $i] findITerm $pin]; set m [[ord::get_db] findMaster ANTENNA_X1]
        if {[$t getNet] ne $net} { error "mend: $i/$pin is not on $n" }
        set d [odb::dbInst_create $b $m mend_[incr k]_[clock seconds]]; [$d findITerm A] connect $net
        lassign [free_site $d [[$t getInst] getBBox]] x y o; $d setOrient $o; $d setLocation $x $y; $d setPlacementStatus PLACED
        if {[$net getWire] ne "NULL"} { odb::dbWire_destroy [$net getWire] }
        puts "LAY mend: diode for $n at [ord::dbu_to_microns $x] [ord::dbu_to_microns $y], its pin's cell at [ord::dbu_to_microns [[[$t getInst] getBBox] xMin]] [ord::dbu_to_microns [[[$t getInst] getBBox] yMin]]"
    }
    foreach l $todo { lassign [split $l " "] kind i m            ;# an output over its largest load: its cell one size up, at the nearest free place, its wires anew
        if {$kind ne "size"} { continue }
        set d [$b findInst $i]; set old [[$d getMaster] getName]
        if {![$d swapMaster [[ord::get_db] findMaster $m]]} { error "mend: $i does not turn from $old into $m" }
        set box [$d getBBox]; $d setPlacementStatus NONE
        lassign [free_site $d $box] x y o; $d setOrient $o; $d setLocation $x $y; $d setPlacementStatus PLACED
        foreach t [$d getITerms] { set net [$t getNet]; if {$net ne "NULL" && [$net getSigType] ni {POWER GROUND} && [$net getWire] ne "NULL"} { odb::dbWire_destroy [$net getWire] } }
        puts "LAY mend: $i from $old to $m at [ord::dbu_to_microns $x] [ord::dbu_to_microns $y]"; incr k
    }
    foreach l $todo { lassign [split $l " "] kind end n            ;# an end whose data comes too early by the extracted wires: n small buffers right before it
        if {$kind ne "delay"} { continue }
        # a port's net keeps the port's name, so its driver moves to the new net; a cell's pin moves itself
        if {[set t [$b findBTerm $end]] ne "NULL"} {
            set net [$t getNet]; set from [odb::dbNet_create $b mend_n[incr k]_[clock seconds]]; set last $net; set q [$t getBBox]
            foreach i [$net getITerms] { $i disconnect; $i connect $from }
        } else {
            set c [string last / $end]; set i [$b findInst [string range $end 0 $c-1]]; set t [$i findITerm [string range $end $c+1 end]]; set q [$t getBBox]
            set from [$t getNet]; $t disconnect; set last [odb::dbNet_create $b mend_n[incr k]_[clock seconds]]; $t connect $last; set net $from
        }
        if {[$net getWire] ne "NULL"} { odb::dbWire_destroy [$net getWire] }
        lappend touched $from $net $last
        for {set j 1} {$j <= $n} {incr j} {
            set d [odb::dbInst_create $b [[ord::get_db] findMaster CLKBUF_X1] mend_[incr k]_[clock seconds]]; [$d findITerm A] connect $from
            if {$j == $n} { set from $last } else { set from [odb::dbNet_create $b mend_n[incr k]_[clock seconds]]; lappend touched $from }
            [$d findITerm Z] connect $from
            lassign [free_site $d $q] x y o; $d setOrient $o; $d setLocation $x $y; $d setPlacementStatus PLACED
        }
        puts "LAY mend: $n buffers before $end, the last at [ord::dbu_to_microns $x] [ord::dbu_to_microns $y]"
    }
    foreach l $todo { lassign [split $l " "] kind v               ;# the power grid's vias of this name: a strap over a sliver of a supply (tools/chip_lay_mend.py)
        if {$kind ne "via"} { continue }
        set c 0
        foreach n [$b getNets] { if {![$n isSpecial]} { continue }
            foreach w [$n getSWires] { foreach x [$w getWires] { if {[$x isVia] && [set q [$x getBlockVia]] ne "NULL" && [$q getName] eq $v} { odb::dbSBox_destroy $x; incr c } } }
        }
        if {!$c} { error "mend: no via $v in the power grid" }
        puts "LAY mend: $c vias $v taken out of the power grid"
        foreach n {VDD VSS} { check_power_grid -net $n }
    }
    foreach n $touched { guides_near $n }                        ;# the new nets have no guides, and the old ones end elsewhere now
    global_connect; check_placement -verbose
    if {$k} { detailed_route -output_drc $out/drc.rpt -output_maze $out/maze.log -verbose 1 -drc_report_iter_step 1 }
    # the wires laid anew may be antennas themselves (mc_filt: 12 marks, then 8, then 1): repaired here as after the first routing, not left to another round of KLayout
    for {set r 1} {$r <= 5 && [check_antennas -report_file $out/antennas.rpt]} {incr r} {
        puts "LAY mend: round $r of antenna repair"
        if {[catch {repair_antennas ANTENNA_X1} e]} { puts "LAY mend: repair_antennas: $e"; break }
        detailed_route -output_drc $out/drc.rpt -output_maze $out/maze.log -verbose 1
    }
    puts "LAY mend: antennas after $k diodes and sizes: [check_antennas -report_file $out/antennas.rpt] nets over the limit"
    save drt
} elseif {$stage eq "wires"} {       ;# the finished netlist timed with every model of its wires we use, so that only the wires differ: wires.txt
    begin final; derates 0                                    ;# so that only the wires differ, and blocks compare
    set w [open $out/wires.txt w]; puts $w "wires\tclock\tworst register to register, ns\tMHz\tlate ends at the period\toutputs over their capacitance\tfrom\tto"
    foreach m {none wire_load_model setRC measured extracted} {
        switch $m {
            none {}
            wire_load_model { set_wire_load_mode top; set_wire_load_model -name 5K_hvratio_1_1 }
            setRC { set L(rc_measured) 0; rc; estimate_parasitics -placement }
            measured { set L(rc_measured) 1; rc; estimate_parasitics -placement }
            extracted { read_spef $out/$::env(LAY_TOP).spef }
        }
        report_check_types -max_capacitance -violators > $out/wires_cap_$m.txt; set f [open $out/wires_cap_$m.txt]; set k [regexp -all {VIOLATED} [read $f]]; close $f
        foreach c {ideal tree} {
            if {$c eq "ideal"} { unset_propagated_clock [get_clocks clk]; set_clock_latency 0 [get_clocks clk] } else { set_propagated_clock [get_clocks clk] }
            set q [lindex [find_timing_paths -from [get_clocks clk] -to [get_clocks clk] -group_path_count 1] 0]; set d [expr {$p - [get_property $q slack]}]; set ends [list [get_full_name [get_property $q startpoint]] [get_full_name [get_property $q endpoint]]]   ;# (a path is gone with the next search)
            set late [llength [find_timing_paths -from [get_clocks clk] -to [get_clocks clk] -group_path_count 1000000 -endpoint_path_count 1 -slack_max 0]]
            puts $w [join [list $m $c [format %.3f $d] [format %.0f [expr {1000 / $d}]] $late $k {*}$ends] "\t"]
            report_checks -from [get_clocks clk] -to [get_clocks clk] -fields {slew cap input fanout net} -digits 3 > $out/wires_path_${m}_$c.txt
        }
    }
    close $w; set f [open $out/wires.txt]; puts "LAY wires:\nLAY   [string map {\n "\nLAY   "} [string trim [read $f]]]"; close $f
} elseif {$stage eq "time"} {        ;# the finished block timed again from its extracted wires, nothing changed in it
    begin final; read_spef $out/$::env(LAY_TOP).spef
    neighbours latency_routed.txt; derates 0; slacks routed; derates 1; slacks derated
    # inside, at the inputs, at the outputs and straight through, each by itself, for three arrivals of the neighbours' clock: the estimated tree's, the extracted tree's, and that
    # one 0.050 ns later. The third is the proof of the table: inside and through must not move, inputs and outputs by exactly that, setup and hold in opposite directions
    set f [open $out/latency.txt]; set a [string trim [read $f]]; close $f; set f [open $out/latency_routed.txt]; set b [string trim [read $f]]; close $f
    foreach {x0 on} {{} 0 _derated 1} { derates $on
        set t [open $out/pins_time$x0.txt w]; puts $t "arrival\tns\tpaths\tsetup ns\tsetup ends below 0\thold ns\thold ends below 0"
        foreach {n l} [list estimated $a extracted $b shifted [expr {$b + 0.050}]] {
            set_clock_latency $l [get_clocks io]
            foreach {k from to} {inside clk clk inputs io clk outputs clk io through io io} {
                set row [list $n [format %.3f $l] $k]
                foreach d {max min} {
                    # each search frees the paths of the one before: what is wanted of them is read first
                    set w [find_timing_paths -path_delay $d -from [get_clocks $from] -to [get_clocks $to] -group_path_count 1]
                    lappend row [expr {[llength $w] ? [format %.4f [get_property [lindex $w 0] slack]] : "-"}]
                    set c 0; set e [open $out/pins${x0}_${n}_${k}_$d.txt w]
                    foreach x [find_timing_paths -path_delay $d -from [get_clocks $from] -to [get_clocks $to] -group_path_count 1000000 -endpoint_path_count 1 -slack_max 0] {
                        if {[get_property $x slack] < 0} { incr c; puts $e "[get_property $x slack]\t[get_full_name [get_property $x startpoint]]\t[get_full_name [get_property $x endpoint]]" }
                    }
                    close $e; lappend row $c
                }
                puts $t [join $row "\t"]; flush $t
            }
        }
        close $t
    }
} elseif {$stage eq "pins"} {        ;# each pin's own slack with derates, and the time it was given: pins_slack.tsv. tools/chip_pin_times.py puts the real times in
    begin final; read_spef $out/$::env(LAY_TOP).spef; neighbours latency_routed.txt; derates 1
    proc given {which q} { global L; set v $L($which); if {[info exists L(${which}_of)]} { foreach {m x} $L(${which}_of) { if {[string match [string map {\[ \\[ \] \\]} $m] $q] || [string match [string map {[*] *} $m] $q]} { set v $x } } }; return $v }
    set f [open $out/pins_slack.tsv w]; puts $f "dir\tport\tgiven for setup\tgiven for hold\tsetup slack\thold slack"
    foreach {d list} [list in [all_inputs] out [all_outputs]] { foreach q $list { set n [get_full_name $q]; if {[regexp {^clk(_t\d+)?$} $n]} { continue }
        puts $f "$d\t$n\t[given ${d}_max $n]\t[given ${d}_min $n]\t[get_property $q slack_max]\t[get_property $q slack_min]" } }
    close $f
} elseif {$stage eq "even"} {        ;# after clock_wires.tcl: the clock's ends evened out once more on its extracted wires; then route the clock again
    begin cts; source [file join [file dirname [info script]] even.tcl]; even 1 0.035 $out/clock.spef; save cts
} elseif {$stage eq "clock"} {       ;# after clock_wires.tcl: the block timed with the clock's extracted wires and the signals' estimated ones, and when the clock arrives
    begin cts; estimate_parasitics -placement; read_spef $out/clock.spef; neighbours latency_clock.txt; slacks clock
    foreach on {0 1} { derates $on; set lo {}; set hi {}; set f [open $out/arrivals_$on.tsv w]
      foreach q [all_registers -clock_pins] { sta::redirect_string_begin; report_arrival $q; set t [sta::redirect_string_end]
        if {[regexp {\(clk \^\) r ([-0-9.]+):([-0-9.]+)} $t -> a b]} { lappend lo $a; lappend hi $b; puts $f "[get_full_name $q]\t$a\t$b" } }
      close $f; set m {{l} {format %.3f [expr {[tcl::mathop::+ {*}$l] / [llength $l]}]}}; set a [lsort -real $lo]; set b [lsort -real $hi]; set k [llength $a]
      puts "LAY arrivals, derates $on: $k pins; early mean [apply $m $a] first [lindex $a 0] 5 % [lindex $a [expr {$k / 20}]]; late mean [apply $m $b] 95 % [lindex $b [expr {$k * 19 / 20}]] last [lindex $b end]" }
} elseif {$stage eq "late"} {        ;# every end that comes too late after the first global route, its path in full: tools/chip_lay_late.py sorts them
    begin grt0; layers
    estimate_parasitics -global_routing
    report_checks -path_delay max -group_path_count 100000 -endpoint_path_count 1 -slack_max 0 -fields {slew cap input fanout net} -digits 3 > $out/late.txt
} else { error "LAY_STAGE is plan, place, cts, grt, drt or final, not $stage" }
