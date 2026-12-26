# Run hook (fpga/u200/build.tcl): no cut-off of repeated messages, so tools/warn_census.py sees every warning.
# The parameter covers this process. Vivado splits the synthesis of a larger module over child processes, which start again
# at 100: only a limit by message ID reaches them, and only if it differs from the parameter (with the same number in both
# it did not; AV1-20, docs/warnings/README.md). The IDs: every synthesis warning our builds have printed. A kind missing
# here can still be cut off in a child; the census reports that.
set_param messaging.defaultLimit 1000000
foreach n {324 565 689 693 3295 3321 3332 3848 3886 3917 3936 4446 4767 5730 5835 6013 6014 6026 6057 6841 6901 6904 7023 7032 7071 7129 7137 7186 10940 11357 13161} {
    set_msg_config -id "Synth 8-$n" -limit 2000000
}
