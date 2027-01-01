# where the scan flip-flops of a placed block stand, for tools/chip_scan.py order: /w/places.txt, lines "instance x y" (um, middle of the cell). Run by bin/chip_scan.sh
read_db /w/place.odb; set f [open /w/places.txt w]
foreach i [[ord::get_db_block] getInsts] {
    if {[string match SDFF* [[$i getMaster] getName]]} { set b [$i getBBox]; puts $f "[$i getName] [ord::dbu_to_microns [expr {([$b xMin] + [$b xMax]) / 2}]] [ord::dbu_to_microns [expr {([$b yMin] + [$b yMax]) / 2}]]" }
}
close $f; exit
