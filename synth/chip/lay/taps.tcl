# A placed block whose clock comes in at several places (taps of a trunk above it, docs/chip-floorplan.md "The clock between the blocks") and not at one pin: reads TAP_IN, writes TAP_OUT, both placed
# databases; then bin/chip_lay.sh --stages cts as always (lay.tcl takes the ports clk_t* for the same clock). TAP_N pieces with about the same number of registers, cut along the longer side each time;
# a tap stands in the middle of its piece on metal6. A clock gate counts for the registers behind it and goes where it stands. TAP_N 1: one tap in the middle
read_db $::env(TAP_IN); set block [ord::get_db_block]; set tech [ord::get_db_tech]; set clk [$block findNet clk]
proc behind {net depth} { set k 0
    foreach t [$net getITerms] { if {![$t isInputSignal]} { continue }
        if {[string match CLKGATE* [[[$t getInst] getMaster] getName]] && $depth < 6} {
            foreach o [[$t getInst] getITerms] { if {[$o isOutputSignal] && [$o getNet] ne "NULL"} { incr k [behind [$o getNet] [expr {$depth + 1}]] } }
        } else { incr k } }
    return $k }
set pts {}; set gates 0
foreach t [$clk getITerms] { if {![$t isInputSignal]} { continue }
    set b [[$t getInst] getBBox]; set w 1; set m [[[$t getInst] getMaster] getName]
    if {![string match *DFF* $m]} { foreach o [[$t getInst] getITerms] { if {[$o isOutputSignal] && [$o getNet] ne "NULL" && ![[[$t getInst] getMaster] isBlock]} { set w [expr {max(1, [behind [$o getNet] 0])}] } }; incr gates }
    lappend pts [list [expr {([$b xMin] + [$b xMax]) / 2}] [expr {([$b yMin] + [$b yMax]) / 2}] $w $t] }
puts "TAP [llength $pts] pins on clk, $gates of them no flip-flops"
proc cut {pts n} {
    if {$n == 1} { return [list $pts] }
    set d {}; foreach i {0 1} { set v [lsort -integer [lmap p $pts { lindex $p $i }]]; lappend d [expr {[lindex $v end] - [lindex $v 0]}] }
    set pts [lsort -integer -index [expr {[lindex $d 1] > [lindex $d 0]}] $pts]; set a [expr {$n / 2}]
    set all 0; foreach p $pts { incr all [lindex $p 2] }; set s 0; set i 0; while {$s < $all * $a / double($n)} { incr s [lindex $pts $i 2]; incr i }
    return [concat [cut [lrange $pts 0 $i-1] $a] [cut [lrange $pts $i end] [expr {$n - $a}]]] }
set k 0; set m6 [$tech findLayer metal6]; set grid [[$block findTrackGrid $m6] getGridX]; set u [$block getDbUnitsPerMicron]; set mems {}
foreach i [$block getInsts] { if {[[$i getMaster] isBlock]} { lappend mems [$i getBBox] } }
set straps {}; foreach n {VDD VSS} { foreach w [[$block findNet $n] getSWires] { foreach b [$w getWires] { if {![$b isVia] && [[$b getTechLayer] getName] eq "metal6"} { lappend straps [list [$b xMin] [$b xMax]] } } } }
foreach g [cut $pts $::env(TAP_N)] {
    set sx 0.0; set sy 0.0; set n 0; foreach p $g { lassign $p x y w t; set sx [expr {$sx + $x * $w}]; set sy [expr {$sy + $y * $w}]; incr n $w }
    set x [expr {$sx / $n}]; set y [expr {round($sy / $n / 100) * 100}]
    # on a track of metal6, 1 um off every power bar, beside the memories
    set best ""; foreach q $grid { set bad 0
        foreach s $straps { if {$q > [lindex $s 0] - $u && $q < [lindex $s 1] + $u} { set bad 1; break } }
        if {!$bad} { foreach b $mems { if {$q > [$b xMin] - 5 * $u && $q < [$b xMax] + 5 * $u && $y > [$b yMin] - 5 * $u && $y < [$b yMax] + 5 * $u} { set bad 1; break } } }
        if {!$bad && ($best eq "" || abs($q - $x) < abs($best - $x))} { set best $q } }
    set x $best; set h [expr {[$m6 getWidth] / 2}]; set name [expr {$k ? "clk_t$k" : "clk"}]
    if {$k} { set net [odb::dbNet_create $block $name]; $net setSigType CLOCK; set bt [odb::dbBTerm_create $net $name]; $bt setIoType INPUT; $bt setSigType CLOCK
        foreach p $g { [lindex $p 3] disconnect; [lindex $p 3] connect $net }
    } else { set bt [lindex [$clk getBTerms] 0]; foreach p [$bt getBPins] { odb::dbBPin_destroy $p } }
    set bp [odb::dbBPin_create $bt]; odb::dbBox_create $bp $m6 [expr {$x - $h}] [expr {$y - 2 * $h}] [expr {$x + $h}] [expr {$y + 2 * $h}]; $bp setPlacementStatus FIRM
    puts "TAP $name at [expr {$x / double($u)}] [expr {$y / double($u)}] um: [llength $g] pins, $n registers and memories behind it"; incr k }
write_db $::env(TAP_OUT)
