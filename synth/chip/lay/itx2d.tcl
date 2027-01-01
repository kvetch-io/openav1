# itx2d in the outline of docs/chip-floorplan.md (plan-s70.tsv, commit 4f100e2f: 793.25 x 1187.2 um), all pins on the side that faces reconstruction.
# The memories stand in a column at the left and at the right edge, their pins turned to the logic between: the residual store's 16 (g_res, 64 x 60)
# above, next to the pins it is read through, the transpose memory's 32 (g_bank, 32 x 34) below; the lower half of the numbers left, the upper half right.
set L(die) {793.25 1187.2}
set L(pitch) 39.4            ;# of the power bars: both supplies cross every memory of both columns
set L(tie) 1160             ;# um above the core's lower edge: between the last memory and the upper edge
set L(arr) sides
set L(base) 5.6
set L(second) 5
set L(channel) 22.8
set L(gap) 40
proc place_macros {} {
    global L out; lassign $L(die) W H
    set f [open $out/mems.tsv]; foreach l [split [read $f] "\n"] { set c [split $l "\t"]; set what([lindex $c 1]) [lindex $c 3] }; close $f
    foreach i [memories] {
        if {![regexp {^g_(res|bank)\[(\d+)\]} $what([[$i getMaster] getName]) -> kind n]} { error "itx2d.tcl: a memory it does not know: $what([[$i getMaster] getName])" }
        set at($kind,$n) $i
    }
    if {[array size at] != 48} { error "itx2d.tcl: [array size at] memories, not 48" }
    # sides: two columns at the edges. spine: four, at the edges and back to back in the middle, each half as high (a wall for the wires across:
    # metal5 and 6 over a memory are the chip's, so nothing of the block passes it). corner: two at the edges, and what does not fit under the upper edge of a lower outline stands
    # before their lower ends, L(second) banks a side with L(channel) um between, and L(gap) um from one to the next: the wires of the memories behind
    # them pass there (close together, that rank held three quarters of what the global router could not solve)
    set mid [expr {$W / 2}]; set s [expr {$L(arr) eq "corner" ? $L(second) : 0}]
    set span {{b n} { set r {}; for {set k 0} {$k < $n} {incr k} { lappend r [expr {$b + $k}] }; return $r }}
    if {$L(arr) eq "spine"} {
        set cols {}; set c 0; foreach {w o} {edge0 MY mid0 R0 mid1 MY edge1 R0} { lappend cols [list $w $o [apply $span [expr {8 * $c}] 8] [apply $span [expr {4 * $c}] 4]]; incr c }
    } else {
        set cols [list [list edge0 MY [apply $span $s [expr {16 - $s}]] [apply $span 0 8]] [list edge1 R0 [apply $span [expr {16 + $s}] [expr {16 - $s}]] [apply $span 8 8]]]
        if {$s} { lappend cols [list front0 MY [apply $span 0 $s] {}] [list front1 R0 [apply $span 16 $s] {}] }
    }
    set wb [ord::dbu_to_microns [[$at(bank,0) getMaster] getWidth]]; set f [expr {2.85 + $wb + $L(channel)}]; set placed 0
    foreach col $cols {
        lassign $col where orient banks ress; set y $L(base)
        foreach {kind ns} [list bank $banks res $ress] {
            foreach n $ns {
                set i $at($kind,$n); set m [$i getMaster]
                set w [ord::dbu_to_microns [$m getWidth]]; set h [ord::dbu_to_microns [$m getHeight]]
                set x [dict get [list edge0 2.85 edge1 [expr {$W - 2.85 - $w}] mid0 [expr {$mid - 1.4 - $w}] mid1 [expr {$mid + 1.4}] front0 $f front1 [expr {$W - $f - $w}]] $where]
                put [$i getName] [expr {round($x / 0.19) * 0.19}] $y $orient; incr placed
                set y [expr {$y + $h + ([string match front* $where] ? round($L(gap) / 1.4) * 1.4 : 2.8)}]
            }
        }
        puts "LAY memories in column $where up to $y um of $H"
        if {$y > $H - 2.8} { error "itx2d.tcl: the column of memories does not fit" }
    }
    if {$placed != 48} { error "itx2d.tcl: $placed memories placed, not 48" }
}
# what stands beside two pins (55fb240b's decoder before layout, 1.32 for real wires, 0.18 for the wire of today's plan, 0.10 for the clock): the path from one to the other
# goes through the block without a register and was 0.275 ns late with the 1.0 assumed at both
# timing-driven global placement does not come back from its first buffer repair on this block (no line in over 15 minutes, twice; OpenROAD 2026-02-17); without it 8 minutes
set L(gpl) {-routability_driven}
# no double spacing of the clock's first level: as long as wires are over the tracks the global router takes it from five nets at a time and begins its iterations again each time
set L(clock_space) none
# the pins stand clear of the memories at both edges (with --set 'pin_span 80-890' for the outline of 970.9 um): above a memory they held the largest single knot of wires
# what the finished run used, so that it can be repeated (~/chip/lay-f-plan; the share of the tracks kept back was 0.50 / 0.25 then, placement reads it)
set L(density) 0.52; set L(pin_span) 80-713; set L(drop_buffers) 1; set L(margin_hold) 0.05
if {$stage in {plan place cts}} { set L(keep23) 0.50; set L(keep456) 0.25 }        ;# global routing ran again with 0.30 / 0.20
# Times at the pins for the next layout (the finished ones were made with others): from the decoder's netlist 55fb240b with the wires of plan b41t, derates and the gates' factor 1.32, the worst bit of
# each bus, 0.175 ns added for the difference to the neighbours' clocks (half of the 0.35 the crossings are made for, ASSUMED). tools/chip_pin_times.py layout; to be made again from the frozen netlist
set L(in_max_of) {bit_depth[*] 0.45 coef_addr[*] 0.84 coef_buf 0.43 coef_clr 0.40 coef_data[*] 2.53 coef_we 0.79 lossless 0.43 res_buf 0.43 res_flip 0.40 res_off[*] 1.05 res_re 1.05 res_row[*] 1.23 res_tw[*] 0.45 rst 0.47 start 0.43 tx_sz[*] 0.43 tx_type[*] 0.51}
set L(in_min_of) {bit_depth[*] -0.06 coef_addr[*] -0.06 coef_buf -0.06 coef_clr -0.09 coef_data[*] -0.06 coef_we -0.00 lossless -0.06 res_buf -0.06 res_flip -0.09 res_off[*] -0.06 res_re -0.03 res_row[*] -0.05 res_tw[*] -0.06 rst -0.04 start -0.06 tx_sz[*] -0.06 tx_type[*] -0.05}
set L(out_max_of) {done 1.18 res_be16[*] 0.36 res_data16[*] 1.89 t_dc 0.42 t_less[*] 0.29}
set L(out_min_of) {done -0.09 res_be16[*] -0.17 res_data16[*] -0.15 t_dc -0.18 t_less[*] -0.20}
# hold at the crossings: what comes in too early is delayed right behind the pin (pin_buffers in lay.tcl; docs/chip-floorplan.md)
set L(pin_hold) 1
