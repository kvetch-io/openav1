# one tile engine, flat (blk_syntax and msac are dissolved in it), in the outline of docs/chip-floorplan.md (ts0 in plan-s70.tsv, commit 4f100e2f: 2157.26 x 1523.2 um). Its 20 memories
# fill 1.92 of 3.29 mm2. The large ones stand in a column at each edge, pins inward; the small ones in a second rank where a column is narrow, 60 um before it, and in two
# rows in the middle, 40 um off the lower and upper edge: those stretches are the only ones for the 2,286 pins. ASSUMED: all of this arrangement
set L(die) {2157.26 1523.2}; set L(pins) any
set L(drop_buffers) 1
# rst comes from a register that stands beside the engine (rtl/rst_ff.sv). ASSUMED: 0.4 ns after the clock's edge, buffers and wire to the pin included
set L(in_max_of) {rst 0.4}
# with the default margin of 0.03 the first layout ended at -0.034 ns of hold at 44 outputs once the wires were real
set L(margin_hold) 0.06
proc place_macros {} {
    global L out; lassign $L(die) W H; set r {{w} {expr {round($w / 0.19) * 0.19}}}
    set f [open $out/mems.tsv]; foreach l [split [read $f] "\n"] { set c [split $l "\t"]; if {[lindex $c 1] ni {"" - name}} { set n([expr {[string match "mf_band*" [lindex $c 2]] ? "mf" : [lindex $c 3]}]) [lindex $c 1] } }; close $f
    # the motion field's band memory is called mem since a2091c17, as the coefficient store's is
    foreach i [memories] { set at([[$i getMaster] getName]) $i }
    set done 0
    foreach {side list} {left {g_b.mem mf mem mem4} right {cmap m_l1 m_sb mem16 seg_strip seg_prev}} {
        set y 5.6
        foreach m $list {
            set key $n($m)
            if {$m eq "mem4"} { set y [expr {$y + 1.4}] }          ;# tried against a strap of metal5 that covers 0.02 um of its supply with a via that breaks its own rules: it did not help, the mending takes the vias out. Kept: the finished layout has it
            set q [$at($key) getMaster]; set w [ord::dbu_to_microns [$q getWidth]]; set h [ord::dbu_to_microns [$q getHeight]]
            put [$at($key) getName] [expr {$side eq "left" ? 2.85 : [apply $r [expr {$W - 2.85 - $w}]]}] $y [expr {$side eq "left" ? "MY" : "R0"}]; incr done
            set edge($m) [list $w $y $h]; set y [expr {$y + $h + 2.8}]
        }
        puts "LAY memories in the $side column up to $y um of $H"; if {$y > $H - 2.8} { error "tile_syntax.tcl: the $side column does not fit" }
    }
    # {memory x y orientation}: the second rank and the two rows
    lassign $edge(mem) wl yl hl; lassign $edge(mem16) wr yr hr
    set x1 [apply $r [expr {2.85 + $wl + 60}]]; set yb [expr {5.6 + 28 * 1.4}]
    set rank [list [list above_rec $x1 [expr {round(($yl + 14) / 1.4) * 1.4}] MY]]
    set xr [apply $r [expr {$W - 2.85 - $wr - 60 - 48.16}]]; set k 0
    foreach m {l_pal_u_m l_pal_y_m a_pal_u_m a_pal_y_m} { lappend rank [list $m $xr [expr {round(($yr + 14) / 1.4 + $k * 80) * 1.4}] R0]; incr k }
    lappend rank [list m_lf [apply $r 880] $yb R0] [list rom [apply $r 1235] $yb R0]
    set yt [expr {floor(($H - 2.8 - 39.2) / 1.4) * 1.4}]
    foreach {m x h} {a_lvl 900 119.0 mem2 1101 105.0 g_d.mem 1314 95.2} { lappend rank [list $m [apply $r $x] [expr {$yt - $h}] R0] }
    foreach q $rank { lassign $q m x y o; put [$at($n($m)) getName] $x $y $o; incr done }
    if {$done != 20 || [array size at] != 20} { error "tile_syntax.tcl: $done of [array size at] memories placed, not 20" }
}
