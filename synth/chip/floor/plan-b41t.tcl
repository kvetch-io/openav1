# written by tools/chip_floor.py plan --state b41t: the top floorplan for OpenROAD (K60-236). Instances: part names.
initialize_floorplan -die_area {0 0 7175.00 7175.00} -core_area {60.0 60.0 7115.00 7115.00} -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
proc put {n x y} { set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }
put ts0 111.34 117.6   ;# 2157.26 x 1523.2
put ts1 111.34 1757.0   ;# 2157.26 x 1523.2
put ts2 111.34 3396.4   ;# 2157.26 x 1523.2
put ts3 111.34 5035.8   ;# 2157.26 x 1523.2
put itx 4285.83 1010.8   ;# 793.25 x 1187.2
put ip 4285.83 110.6   ;# 793.25 x 799.4
put mc 5194.03 110.6   ;# 831.82 x 2087.4
put lb 6140.04 110.6   ;# 924.92 x 2088.8
put ycdef 4285.07 6322.4   ;# 1535.01 x 742.0
put ylf 5920.02 6581.4   ;# 1144.94 x 484.4
put ylr 5920.02 5502.0   ;# 1144.94 x 978.6
put ysr 5501.83 4432.4   ;# 316.16 x 764.4
put uch 2370.06 4243.4   ;# 1815.07 x 1360.8
put vch 2370.06 5703.6   ;# 1815.07 x 1360.8
put rs 2370.06 110.6   ;# 1815.07 x 2531.2
put fb2 5920.02 3537.8   ;# 1144.94 x 1864.8
put miy 4285.07 4400.2   ;# 1114.92 x 830.2
put miu 110.01 6666.8   ;# 1029.99 x 399.0
put miv 1239.94 6666.8   ;# 1029.99 x 399.0
# the loose parts: a guide each for the placer, lower left and upper right
guide rcg 4285.07 2298.8 5820.08 4299.4
guide yg 4285.07 5329.8 5820.08 6223.0
guide teg 2370.06 2741.2 4185.13 4144.0
guide hst 5920.02 2298.8 7064.96 3437.0
guide reg0 111.34 1685.6 2268.6 1713.6
guide reg1 111.34 4963.0 2268.6 4991.0
