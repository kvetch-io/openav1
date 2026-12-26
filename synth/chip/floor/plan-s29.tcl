# written by tools/chip_floor.py plan --state s29: the top floorplan for OpenROAD (K60-236). Instances: part names.
initialize_floorplan -die_area {0 0 6840.45 6840.45} -core_area {60.0 60.0 6780.45 6780.45} -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
proc put {n x y} { set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }
put ts0 69.92 70.0   ;# 1660.03 x 2030.0
put ts1 1750.09 70.0   ;# 1660.03 x 2030.0
put ts2 3430.26 70.0   ;# 1660.03 x 2030.0
put ts3 5110.43 70.0   ;# 1660.03 x 2030.0
put itx 69.92 4177.6   ;# 1002.25 x 1037.4
put ip 1340.83 2816.8   ;# 1352.23 x 530.6
put mc 69.92 5236.0   ;# 1212.2 x 1534.4
put lb 1302.26 5236.0   ;# 1354.7 x 1534.4
put ycdef 5963.91 2119.6   ;# 806.55 x 1827.0
put ylf 5963.91 4375.0   ;# 806.55 x 840.0
put ylr 4693.38 3022.6   ;# 1250.58 x 926.8
put ysr 5963.91 3966.2   ;# 806.55 x 389.2
put uch 2677.1 5236.0   ;# 2036.61 x 1534.4
put vch 4733.66 5236.0   ;# 2036.61 x 1534.4
put pj 1092.12 2816.8   ;# 228.57 x 530.6
put rs 2713.01 4160.8   ;# 1960.42 x 1055.6
put fb2 69.92 2119.6   ;# 1002.25 x 2037.0
put miy 4693.38 2119.6   ;# 1250.58 x 883.4
put miu 2713.01 3672.2   ;# 970.14 x 469.0
put miv 3703.29 3672.2   ;# 970.14 x 469.0
# the loose parts: a guide each for the placer, lower left and upper right
guide rcg 1092.12 3368.4 2693.06 5216.4
guide yg 4693.38 3970.4 5943.96 5216.4
guide teg 2713.01 2119.6 4673.43 3651.2
guide hst 1092.12 2119.6 2693.06 2797.2
