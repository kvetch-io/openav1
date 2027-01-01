# one tile engine, flat (blk_syntax and msac are dissolved in it), in the outline of docs/chip-floorplan.md (ts0 in plan-s70.tsv, commit 4f100e2f: 2157.26 x 1523.2 um). Its 20 memories
# fill 1.92 of 3.29 mm2. The large ones stand in a column at each edge, pins inward; the small ones in a second rank where a column is narrow, 60 um before it, and in two
# rows in the middle, 40 um off the lower and upper edge: those stretches are the only ones for the 2,286 pins. ASSUMED: all of this arrangement
set L(die) {2157.26 1523.2}; set L(pins) any
set L(drop_buffers) 1
# Times at the pins, for the next layout (the finished one, lay-ts2, had 1.0 ns everywhere and 0.4 at rst): from the decoder's netlist 55fb240b with the wires of plan b41t, derates and the gates'
# factor 1.32, the worst of the four engines and of each bus. 0.175 ns are added for the difference to the neighbours' clocks, half of the 0.35 the crossings are made for (docs/chip-floorplan.md, "The clock
# between the blocks"; ASSUMED). Made by tools/chip_pin_times.py layout <pin times> ts0,ts1,ts2,ts3; to be made again from the frozen netlist
set L(in_max_of) {blk_ack 1.10 col_end_b[*] 0.60 col_start_b[*] 0.60 cq_pop 1.20 def_q[*] 1.19 def_row[*] 0.66 hdr[*] 0.90 ihdr[*] 0.36 in_data[*] 1.22 in_eos[*] 1.20 in_valid[*] 0.81 mf_dst_dist[*] 0.35 mf_we 0.84 mf_went[*] 0.84 mf_wx8[*] 0.84 mf_wy8[*] 0.84 pm_plane 1.22 pm_slot[*] 0.65 pm_x[*] 1.70 pm_y[*] 1.68 rb_addr[*] 1.08 rb_en 1.30 rb_grp[*] 1.10 rb_tile 1.08 rst 0.49 sb_hold 1.84 sp_wdata[*] 1.17 sp_we 1.24 sp_wrow[*] 1.17 sp_wwc[*] 1.17 tile_start 1.36 two 0.65 tx_ack 0.99}
set L(in_min_of) {blk_ack -0.04 col_end_b[*] -0.09 col_start_b[*] -0.08 cq_pop -0.04 def_q[*] -0.00 def_row[*] -0.06 hdr[*] -0.08 ihdr[*] -0.08 in_data[*] -0.06 in_eos[*] -0.07 in_valid[*] -0.08 mf_dst_dist[*] -0.08 mf_we -0.06 mf_went[*] -0.06 mf_wx8[*] -0.06 mf_wy8[*] -0.06 pm_plane 0.21 pm_slot[*] -0.06 pm_x[*] -0.01 pm_y[*] -0.01 rb_addr[*] -0.04 rb_en -0.03 rb_grp[*] -0.04 rb_tile -0.02 rst -0.06 sb_hold 0.03 sp_wdata[*] -0.02 sp_we 0.12 sp_wrow[*] -0.02 sp_wwc[*] -0.02 tile_start 0.05 two -0.06 tx_ack -0.04}
set L(out_max_of) {blk_info 1.25 cq_data[*] 2.23 cq_wait 1.04 def_rq 0.85 err_golomb 1.11 err_ibc 1.11 err_pad 0.54 in_ready[*] 1.78 lr_d[*] 0.55 lr_v 0.59 pal_hold 1.50 pm_idx[*] 1.46 rec_w[*] 0.92 sb_c_o[*] 1.66 sb_r_o[*] 1.92 sb_start_o 1.05 tile_busy 1.86 tile_done 0.46 tx_done 1.97 tx_rec[*] 0.70}
set L(out_min_of) {blk_info -0.10 cq_data[*] -0.11 cq_wait -0.13 def_rq -0.13 err_golomb -0.16 err_ibc -0.13 err_pad -0.16 in_ready[*] -0.15 lr_d[*] -0.19 lr_v -0.14 pal_hold -0.13 pm_idx[*] 0.04 rec_w[*] -0.23 sb_c_o[*] -0.17 sb_r_o[*] -0.18 sb_start_o -0.20 tile_busy -0.17 tile_done -0.16 tx_done -0.13 tx_rec[*] -0.20}
# hold at the crossings: what comes in too early is delayed right behind the pin (pin_buffers in lay.tcl; docs/chip-floorplan.md)
set L(pin_hold) 1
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
