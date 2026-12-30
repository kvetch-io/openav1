# OpenROAD's clock_tree_synthesis can leave a clock pin without any net (2026-02-17; K60-297): 1 gate of 36 on mf_project in bin/chip_lay.sh's flow with every option tried, a
# memory's write clock on the same block in place.tcl's. Neither timing, router nor design rules say so: what hangs on it is simply not timed.
# Around it: set was [clock_before]; clock_tree_synthesis ...; clock_again $was
# A clock pin that lost its net goes to the tree net of the nearest pin that hung on the same net before; any other pin that lost its net ends the run.
proc open_inputs {} {
    set r {}
    foreach i [[ord::get_db_block] getInsts] { foreach t [$i getITerms] { if {[$t isInputSignal] && [$t getNet] eq "NULL"} { lappend r $t } } }
    return $r
}
proc pin_name {t} { return "[[$t getInst] getName]/[[$t getMTerm] getName]" }
# pins that take a clock by their names in these libraries: flip-flops and gates CK, memories R0_CLK, W0_CLK
proc clock_pins {} {
    set r {}
    foreach i [[ord::get_db_block] getInsts] { foreach t [$i getITerms] { if {[$t isInputSignal] && [string match {*C[KL]*} [[$t getMTerm] getName]] && [regexp {(^|_)(CK|CLK)$} [[$t getMTerm] getName]]} { lappend r $t } } }
    return $r
}
proc clock_before {} {
    set pins {}; set open {}
    foreach t [clock_pins] { if {[$t getNet] ne "NULL"} { lappend pins [pin_name $t] [[$t getNet] getName] } }
    foreach t [open_inputs] { lappend open [pin_name $t] }
    return [list $pins $open]
}
proc clock_again {was} {
    lassign $was p0 open0; array set from $p0; set lost {}; set there {}
    foreach t [open_inputs] { if {[pin_name $t] ni $open0} { lappend lost $t } }
    if {![llength $lost]} { puts "LAY clock tree: none of [array size from] clock pins lost its net"; return 0 }
    foreach t [clock_pins] { if {[$t getNet] ne "NULL" && [info exists from([pin_name $t])]} { set b [[$t getInst] getBBox]; lappend there [list [pin_name $t] [$t getNet] [$b xMin] [$b yMin]] } }
    foreach t $lost {
        set n [pin_name $t]; if {![info exists from($n)]} { error "clock_again: $n lost its net in the clock tree step" }
        set b [[$t getInst] getBBox]; set x [$b xMin]; set y [$b yMin]; set best ""
        foreach g $there { lassign $g m net gx gy; if {$from($m) ne $from($n)} { continue }; set d [expr {abs($gx - $x) + abs($gy - $y)}]; if {$best eq "" || $d < $best} { set best $d; set to $net; set by $m } }
        if {$best eq ""} { error "clock_again: no clock for $n" }
        $t connect $to; puts "LAY clock tree: $n had lost its net; now on [$to getName], as $by"
    }
    foreach t [open_inputs] { if {[pin_name $t] ni $open0} { error "clock_again: [pin_name $t] is still open" } }
    return [llength $lost]
}
