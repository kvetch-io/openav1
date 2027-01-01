# written by tools/chip_floor.py plan --state b41: the top floorplan for OpenROAD (K60-236). Instances: part names.
initialize_floorplan -die_area {0 0 7110.00 7110.00} -core_area {60.0 60.0 7050.00 7050.00} -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
proc put {n x y} { set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }
put ts0 4818.78 110.6   ;# 2157.26 x 1523.2
put ts1 4818.78 1734.6   ;# 2157.26 x 1523.2
put ts2 4818.78 3357.2   ;# 2157.26 x 1523.2
put ts3 4818.78 4981.2   ;# 2157.26 x 1523.2
put itx 1128.41 1355.2   ;# 793.25 x 1187.2
put ip 2788.44 124.6   ;# 793.25 x 799.4
put mc 3774.16 4912.6   ;# 831.82 x 2087.4
put lb 2025.02 1037.4   ;# 1560.09 x 1138.2
put ycdef 529.91 2646.0   ;# 1394.98 x 768.6
put ylf 2025.02 110.6   ;# 660.06 x 827.4
put ylr 110.01 1353.8   ;# 915.04 x 1192.8
put ysr 111.91 2647.4   ;# 316.16 x 764.4
put uch 110.01 4352.6   ;# 1815.07 x 1274.0
put vch 110.01 5726.0   ;# 1815.07 x 1274.0
put rs 2025.02 4328.8   ;# 1560.09 x 2671.2
put fb2 110.01 110.6   ;# 1815.07 x 1143.8
put miy 3685.05 1416.8   ;# 1010.04 x 896.0
put miu 4795.03 6605.2   ;# 1052.41 x 394.8
put miv 5947.57 6605.2   ;# 1052.41 x 394.8
# the loose parts: a guide each for the placer, lower left and upper right
guide rcg 2025.02 2276.4 3585.11 4229.4
guide yg 110.01 3514.0 1925.08 4251.8
guide teg 3685.05 2412.2 4695.09 4811.8
guide hst 3685.05 110.6 4695.09 1317.4
guide reg0 4818.78 1670.2 6976.04 1698.2
guide reg1 4818.78 4916.8 6976.04 4944.8
