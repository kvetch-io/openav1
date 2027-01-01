# written by tools/chip_floor.py plan --state b41t: the top floorplan for OpenROAD (K60-236). Instances: part names.
initialize_floorplan -die_area {0 0 7210.00 7210.00} -core_area {60.0 60.0 7150.00 7150.00} -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
proc put {n x y} { set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }
put ts0 4941.33 121.8   ;# 2157.26 x 1523.2
put ts1 4941.33 1769.6   ;# 2157.26 x 1523.2
put ts2 4941.33 3417.4   ;# 2157.26 x 1523.2
put ts3 4941.33 5063.8   ;# 2157.26 x 1523.2
put itx 1183.32 1351.0   ;# 793.25 x 1187.2
put ip 2898.45 112.0   ;# 793.25 x 799.4
put mc 3906.59 5012.0   ;# 831.82 x 2087.4
put lb 2079.93 1013.6   ;# 1625.07 x 1145.2
put ycdef 529.91 2639.0   ;# 1450.08 x 785.4
put ylf 2079.93 110.6   ;# 705.09 x 803.6
put ylr 110.01 1351.0   ;# 969.95 x 1188.6
put ysr 111.91 2650.2   ;# 316.16 x 764.4
put uch 110.01 4356.8   ;# 1869.98 x 1321.6
put vch 110.01 5779.2   ;# 1869.98 x 1321.6
put rs 2079.93 4257.4   ;# 1625.07 x 2843.4
put fb2 110.01 110.6   ;# 1869.98 x 1141.0
put miy 3804.94 1468.6   ;# 1034.93 x 883.4
put miu 4940.0 6699.0   ;# 1029.99 x 400.4
put miv 6069.93 6699.0   ;# 1029.99 x 400.4
# the loose parts: a guide each for the placer, lower left and upper right
guide rcg 2079.93 2258.2 3705.0 4156.6
guide yg 110.01 3523.8 1979.99 4256.0
guide teg 3804.94 2451.4 4839.87 4911.2
guide hst 3804.94 110.6 4839.87 1369.2
guide reg0 4941.33 1694.0 7098.59 1722.0
guide reg1 4941.33 4988.2 7098.59 5016.2
