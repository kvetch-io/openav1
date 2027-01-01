# The clock tree of a block after its cts stage with real wires, without routing the block: all other signals are taken out of a copy, the clock's nets routed in detail and extracted (CW_STEP route),
# then the whole block timed with these wires and the estimated ones of the signals (CW_STEP time). The signals' wires do not stand beside the clock's: a little too little capacitance, and no detours
set out $::env(LAY_OUT)
if {$::env(CW_STEP) eq "route"} {
    read_db $out/cts.odb; set block [ord::get_db_block]; set_thread_count $::env(LAY_THREADS)
    foreach l $::env(LAY_LIBS) { read_liberty $l }
    # a clock net: one that drives a clock pin, and what drives it back to the ports
    array set is {}; set todo {}
    foreach i [$block getInsts] { foreach t [$i getITerms] { if {[$t isInputSignal] && [regexp {(^|_)(CK|CLK)$} [[$t getMTerm] getName]] && [$t getNet] ne "NULL"} { lappend todo [$t getNet] } } }
    while {[llength $todo]} { set new {}; foreach n $todo { set k [$n getName]; if {[info exists is($k)]} { continue }; set is($k) 1
            foreach o [$n getITerms] { if {[$o isOutputSignal]} { foreach t [[$o getInst] getITerms] { if {[$t isInputSignal] && [$t getNet] ne "NULL" && ![regexp {^(E|SE|D)$} [[$t getMTerm] getName]]} { lappend new [$t getNet] } } } } }; set todo $new }
    set gone 0; foreach n [$block getNets] { if {[$n getSigType] in {POWER GROUND} || [info exists is([$n getName])]} { continue }; foreach b [$n getBTerms] { odb::dbBTerm_destroy $b }; odb::dbNet_destroy $n; incr gone }
    foreach n [$block getNets] { if {[info exists is([$n getName])]} { $n setSigType CLOCK; if {[$n getWire] ne "NULL"} { odb::dbWire_destroy [$n getWire] } } }          ;# a routed block: its clock alone once more
    puts "CW [array size is] clock nets, $gone others taken out"
    set_routing_layers -signal metal2-metal6 -clock metal2-metal6; global_route -allow_congestion -verbose
    detailed_route -output_drc $out/cw_drc.rpt -verbose 1
    define_process_corner -ext_model_index 0 X; extract_parasitics -ext_model_file /p/rcx_patterns.rules; write_spef $out/clock.spef
    write_db $out/clock.odb
}
