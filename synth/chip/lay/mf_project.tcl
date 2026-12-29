# mf_project (9,900 cells, one memory of 32 x 91): the small block on which the whole chain was tried first. 1,046 pins: on all sides
set L(die) {218.5 218.4}; set L(pins) any
proc place_macros {} { set m [lindex [memories] 0]; put [$m getName] 8.4 8.4 MY }
