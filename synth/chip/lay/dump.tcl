# for tools/chip_lay_draw.py: what stands where, and the global router's use of its cells, from one stage's database
set out $::env(LAY_OUT); read_db $out/$::env(LAY_FROM).odb; set b [ord::get_db_block]
set f [open $out/draw_$::env(LAY_FROM).txt w]; set u [list apply {{r} { return [lmap v [list [$r xMin] [$r yMin] [$r xMax] [$r yMax]] { format %.2f [ord::dbu_to_microns $v] }] }}]
puts $f "die [{*}$u [$b getDieArea]]"
foreach i [$b getInsts] {
    set m [$i getMaster]; set n [$m getName]; if {[string match FILL* $n] || [string match TAP* $n]} { continue }
    set k [expr {[$m isBlock] ? "memory" : [string match DFF* $n] ? "register" : [string match CLKGATE* $n] || [string match clkbuf* [$i getName]] || [string match delaybuf* [$i getName]] ? "clock" : [string match *BUF* $n] ? "buffer" : "logic"}]
    puts $f "$k [{*}$u [$i getBBox]]"
}
foreach t [$b getBTerms] { if {[$t getSigType] in {POWER GROUND}} { continue }; foreach p [$t getBPins] { foreach x [$p getBoxes] { puts $f "pin [{*}$u $x]" } } }
set g [$b getGCellGrid]
if {$g ne "NULL"} {
    set gx [$g getGridX]; set gy [$g getGridY]; puts $f "grid [llength $gx] [llength $gy] [ord::dbu_to_microns [expr {[lindex $gx 1] - [lindex $gx 0]}]]"
    foreach {dir ls} {up {metal2 metal4 metal6} across {metal3 metal5}} {
        set lay [lmap l $ls { [ord::get_db_tech] findLayer $l }]
        for {set x 0} {$x < [llength $gx]} {incr x} { set row {}
            for {set y 0} {$y < [llength $gy]} {incr y} { set c 0; set s 0; foreach l $lay { set c [expr {$c + [$g getCapacity $l $x $y]}]; set s [expr {$s + [$g getUsage $l $x $y]}] }; lappend row [format %.0f/%.0f $s $c] }
            puts $f "$dir $x $row" }
    }
}
close $f
