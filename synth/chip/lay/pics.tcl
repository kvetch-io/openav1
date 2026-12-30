# Pictures of a block's stages (bin/chip_lay.sh, stage pics): placement, cells by kind of path not shown, the crowding of the global router, the routed metal
set out $::env(LAY_OUT)
if {![info exists ::drawing]} {
foreach l $::env(LAY_LIBS) { read_liberty $l }
read_db $out/$::env(LAY_FROM).odb
set ::drawing 1; gui::show "source [info script]" false; exit
}
set r [[ord::get_db_block] getDieArea]; set w [ord::dbu_to_microns [$r dx]]; set h [ord::dbu_to_microns [$r dy]]
set res [expr {max($w, $h) / 1500.0}]
proc only {args} { gui::set_display_controls "*" visible false; foreach a $args { gui::set_display_controls $a visible true } }
gui::set_display_controls "Misc/Scale bar" visible false
if {$::env(LAY_FROM) eq "place"} {
    only "Layers/*" "Instances/StdCells/*" "Instances/Macro" "Instances/Pads/*"; gui::set_display_controls "Nets/*" visible false
    save_image -resolution $res $out/pic_placed.png
}
if {$::env(LAY_FROM) eq "grt"} {
    only "Instances/Macro" "Heat Maps/Routing Congestion"; gui::set_heatmap Routing ShowLegend 1; save_image -resolution $res $out/pic_crowding.png
    only "Instances/Macro" "Heat Maps/Placement Density"; gui::set_heatmap Placement ShowLegend 1; save_image -resolution $res $out/pic_density.png
}
if {$::env(LAY_FROM) eq "final"} {
    only "Layers/*" "Nets/*" "Instances/Macro" "Shape Types/*"; save_image -resolution $res $out/pic_routed.png
    only "Layers/*" "Nets/Clock" "Instances/Macro" "Shape Types/*"; save_image -resolution $res $out/pic_clock.png
}
# close up: the corner where the memory's pins meet the logic, 24 x 16 um around the middle of the pin side of the first memory
if {$::env(LAY_FROM) eq "final"} {
    foreach i [[ord::get_db_block] getInsts] { if {[[$i getMaster] isBlock]} { set b [$i getBBox]; set o [$i getOrient]; break } }
    set x [ord::dbu_to_microns [expr {$o eq "MY" ? [$b xMax] : [$b xMin]}]]; set y [ord::dbu_to_microns [expr {([$b yMin] + [$b yMax]) / 2}]]
    only "Layers/*" "Nets/*" "Instances/*" "Shape Types/*"
    save_image -resolution 0.016 -area "[expr {$x - 10}] [expr {$y - 8}] [expr {$x + 14}] [expr {$y + 8}]" $out/pic_memory_edge.png
}
