# itx2d in the outline of docs/chip-floorplan.md (synth/chip/floor/plan-s70.tsv: 793.25 x 1187.2 um), all pins on the side that faces reconstruction.
# The memories stand in a column at the left and at the right edge, their pins turned to the logic between: the residual store's 16 (g_res, 64 x 60)
# above, next to the pins it is read through, the transpose memory's 32 (g_bank, 32 x 34) below; the lower half of the numbers left, the upper half right.
set L(die) {793.25 1187.2}
set L(pitch) 39.4            ;# of the power bars: both supplies cross every memory of both columns
set L(tie) 1160             ;# um above the core's lower edge: between the last memory and the upper edge
set L(arr) sides
set L(base) 5.6
proc place_macros {} {
    global L out; lassign $L(die) W H
    set f [open $out/mems.tsv]; foreach l [split [read $f] "\n"] { set c [split $l "\t"]; set what([lindex $c 1]) [lindex $c 3] }; close $f
    foreach i [memories] {
        if {![regexp {^g_(res|bank)\[(\d+)\]} $what([[$i getMaster] getName]) -> kind n]} { error "itx2d.tcl: a memory it does not know: $what([[$i getMaster] getName])" }
        set at($kind,$n) $i
    }
    if {[array size at] != 48} { error "itx2d.tcl: [array size at] memories, not 48" }
    # two columns at the edges, or four: at the edges and back to back in the middle ("spine"), each half as high
    set mid [expr {$W / 2}]
    set cols [expr {$L(arr) eq "sides" ? {{edge0 MY} {edge1 R0}} : {{edge0 MY} {mid0 R0} {mid1 MY} {edge1 R0}}}]; set nc [llength $cols]
    set c 0
    foreach col $cols {
        lassign $col where orient; set y $L(base)
        foreach {kind all} {bank 32 res 16} {
            set num [expr {$all / $nc}]
            for {set k 0} {$k < $num} {incr k} {
                set i $at($kind,[expr {$k + $c * $num}]); set m [$i getMaster]
                set w [ord::dbu_to_microns [$m getWidth]]; set h [ord::dbu_to_microns [$m getHeight]]
                set x [dict get [list edge0 2.85 edge1 [expr {$W - 2.85 - $w}] mid0 [expr {$mid - 1.4 - $w}] mid1 [expr {$mid + 1.4}]] $where]
                put [$i getName] [expr {round($x / 0.19) * 0.19}] $y $orient
                set y [expr {$y + $h + 2.8}]
            }
        }
        puts "LAY memories in column $c ($where) up to $y um of $H"; incr c
        if {$y > $H - 2.8} { error "itx2d.tcl: the column of memories does not fit" }
    }
}
# timing-driven global placement does not come back from its first buffer repair on this block (no line in over 15 minutes, twice; OpenROAD 2026-02-17); without it 8 minutes
set L(gpl) {-routability_driven}
