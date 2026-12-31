# slack_gate.tcl: an image that cannot meet timing stops hours before its end (WF-116). Sourced after opt_design and after place_design by the hooks
# slack_opt.tcl and slack_place.tcl (build.tcl), with the design in memory. Batch 38's image stood at -16.3 ns after placement and went on for three hours (BUG-111).
#   opt    the netlist, no cell placed, delays guessed from fanout: judged on the decoder's own clock, limit -3 ns. dec_host's synthesis alone, at 100 MHz: +3.3 to
#          +3.8 ns in batches 31, 36 and 37, whose images met 90 MHz; -15.7 ns in batch 38. The whole design's figure is printed and judges nothing: no image has one yet
#   place  every clock, limit -2 ns. 174 images have this figure in their logs: the lowest that still met timing had -1.17 (u200-fm2te2s100p, October; -0.57 among those with a MET line),
#          and the two below -2 missed, by 1.7 and 15 ns
# A stop: the three worst paths and one line "SLACK_GATE STOP ..." in the log, the same line in slack_gate.txt in the run's directory (bin/image.sh takes it into
# u200-builds.log), and an error, which ends the run. When the figure cannot be read, the build goes on and says so.
proc slack_gate {step limit clk} {
    if {[catch {
        set all [lindex [get_timing_paths -setup -max_paths 1 -nworst 1] 0]
        set p $all
        if {$clk ne ""} {
            set c [get_clocks -of_objects [get_pins -hier -filter "NAME =~ $clk"]]
            set p [lindex [get_timing_paths -setup -max_paths 1 -nworst 1 -from $c -to $c] 0]
        }
        set wns [get_property SLACK $p]; set wall [get_property SLACK $all]
        if {![string is double -strict $wns]} { error "slack '$wns' of path '$p'" }
        set say "after $step: WNS $wns ns[expr {$clk ne "" ? " in the decoder's clock" : ""}], limit $limit"
        set path "[get_property STARTPOINT_PIN $p] -> [get_property ENDPOINT_PIN $p], [get_property LOGIC_LEVELS $p] levels"
    } e]} { puts "SLACK_GATE WARNING after $step: the slack could not be read, the build goes on: $e"; return }
    if {$wns >= $limit} { puts "SLACK_GATE ok $say (whole design $wall)"; return }
    catch { puts [report_timing -of_objects $p -return_string] }
    catch { puts [report_timing -setup -max_paths 3 -nworst 1 -return_string] }
    set line "SLACK_GATE STOP $say | $path"
    puts $line
    set f [open slack_gate.txt w]; puts $f $line; close $f
    error $line
}
