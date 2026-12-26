# written by tools/chip_floor.py plan --state s29: the top floorplan for OpenROAD (K60-236). Instances: part names.
initialize_floorplan -die_area {0 0 7203.97 7203.97} -core_area {60.0 60.0 7143.97 7143.97} -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
proc put {n x y} { set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }
put ts0 110.01 110.6   ;# 1671.05 x 2060.8
put ts1 1881.0 110.6   ;# 1671.05 x 2060.8
put ts2 3651.99 110.6   ;# 1671.05 x 2060.8
put ts3 5422.98 110.6   ;# 1671.05 x 2060.8
put itx 110.01 4439.4   ;# 977.36 x 1015.0
put ip 1449.51 3005.8   ;# 1346.53 x 480.2
put mc 110.01 5555.2   ;# 1198.9 x 1538.6
put lb 1408.85 5555.2   ;# 1349.19 x 1538.6
put ycdef 6322.82 2270.8   ;# 771.21 x 1846.6
put ylf 6322.82 4648.0   ;# 771.21 x 806.4
put ylr 4983.51 3222.8   ;# 1239.18 x 898.8
put ysr 6322.82 4216.8   ;# 771.21 x 330.4
put uch 2857.98 5555.2   ;# 2067.96 x 1538.6
put vch 5026.07 5555.2   ;# 2067.96 x 1538.6
put pj 1187.5 3005.8   ;# 162.07 x 480.2
put rs 2895.98 4421.2   ;# 1987.59 x 1033.2
put fb2 110.01 2270.8   ;# 977.36 x 2069.2
put miy 4983.51 2270.8   ;# 1239.18 x 851.2
put miu 2895.98 3907.4   ;# 943.73 x 414.4
put miv 3939.65 3907.4   ;# 943.73 x 414.4
# the loose parts: a guide each for the placer, lower left and upper right
guide rcg 1187.5 3586.8 2796.04 5455.8
guide yg 4983.51 4221.0 6222.69 5454.4
guide teg 2895.98 2270.8 4883.57 3806.6
guide hst 1187.5 2270.8 2796.04 2906.4
