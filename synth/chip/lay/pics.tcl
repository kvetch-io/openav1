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
