# The clock's ends made to arrive together: OpenROAD's clock_tree_synthesis hangs clock gates at any depth of the tree, 3 to 9 buffers from the tap (itx2d with five taps), and the flip-flops behind them follow.
# even <rounds>: in every round each gate whose flip-flops come early (the middle of their first and last) gets small buffers in front of it, and so do the flip-flops and memories that hang on one net without a gate. Arrivals with
# estimated wires, no derates
proc arrival {t} { set q [get_pins [string map {\[ \\\[ \] \\\]} [string map {\\ {}} [pin_name $t]]]]; sta::redirect_string_begin; report_arrival $q; set r [sta::redirect_string_end]
    return [expr {[regexp {\(clk \^\) r [-0-9.]+:([-0-9.]+)} $r -> v] ? $v : ""}] }
proc in_front {pins k} {          ;# k buffers before these pins, which hang on one net; the last one a strong one before many pins or a memory (a CLKBUF_X1 took 0.27 ns for four memories)
    global even_n; set block [ord::get_db_block]; set x 0; set y 0
    foreach t $pins { set w [[$t getInst] getBBox]; incr x [$w xMin]; incr y [$w yMin] }; set x [expr {$x / [llength $pins]}]; set y [expr {$y / [llength $pins]}]; set n [[lindex $pins 0] getNet]
    for {set i 1} {$i <= $k} {incr i} {
        incr even_n; set b [odb::dbInst_create $block [[ord::get_db] findMaster [expr {$i == $k && ([llength $pins] > 4 || [[[[lindex $pins 0] getInst] getMaster] isBlock]) ? "CLKBUF_X3" : "CLKBUF_X1"}]] even_$even_n]; $b setLocation $x $y; $b setPlacementStatus PLACED
        set new [odb::dbNet_create $block even_net_$even_n]; $new setSigType CLOCK
        [$b findITerm A] connect $n; [$b findITerm Z] connect $new; set n $new }
    foreach t $pins { $t disconnect; $t connect $n }
}
proc even {rounds {step 0.035} {spef ""}} {        ;# spef: the clock's extracted wires, for one round on them
    global even_n; if {![info exists even_n]} { set even_n 0 }; while {[[ord::get_db_block] findInst even_[expr {$even_n + 1}]] ne "NULL"} { incr even_n }; derates 0; set gate {{t} { string match CLKGATE* [[[$t getInst] getMaster] getName] }}
    for {set r 1} {$r <= $rounds} {incr r} {
        estimate_parasitics -placement; if {$spef ne ""} { read_spef $spef }; array unset late; array unset first; array unset last; array unset pins; set early 1e9
        foreach t [clock_pins] { if {[apply $gate $t] || [$t getNet] eq "NULL"} { continue }
            set v [arrival $t]; if {$v eq ""} { continue }; set early [expr {min($early, $v)}]; set net [$t getNet]; set k [$net getName]; set at $t; set up $net
            for {set h 0} {$h < 8} {incr h} {          ;# is there a gate above?
                set d ""; foreach o [$up getITerms] { if {[$o isOutputSignal]} { set d [$o getInst] } }; if {$d eq ""} { break }
                set in ""; foreach u [$d getITerms] { if {[$u isInputSignal] && ![regexp {^(E|SE)$} [[$u getMTerm] getName]]} { set in $u } }; if {$in eq ""} { break }
                if {[apply $gate $in]} { set k "gate [$d getName]"; set at $in; break }; set up [$in getNet] }
            if {[string match "gate *" $k]} { set pins($k) [list $at] } else { if {[[[$t getInst] getMaster] isBlock]} { set k "memory [pin_name $t]" }; lappend pins($k) $t }          ;# a memory gets a way of its own
            if {![info exists last($k)] || $v > $last($k)} { set last($k) $v }; if {![info exists first($k)] || $v < $first($k)} { set first($k) $v } }
        foreach k [array names last] { set late($k) [expr {($first($k) + $last($k)) / 2}] }          ;# the middle: one far pin behind a gate kept the 26 others 0.11 ns early
        set all [lsort -real [lmap {k v} [array get late] { set v }]]; set top [lindex $all [expr {int([llength $all] * 0.98)}]]; set put 0; set g 0
        foreach k [array names late] { set q [expr {int(($top - $late($k)) / $step + 0.3)}]; if {$q > 0} { in_front $pins($k) $q; incr put $q; incr g } }
        puts "LAY even, round $r: [llength $all] groups, middle of each from [lindex $all 0] to [lindex $all end] ns, aim $top, earliest end $early; $put buffers in front of $g groups"
        settle; if {$put < 10} { break } }
    derates $::L(derate) }
