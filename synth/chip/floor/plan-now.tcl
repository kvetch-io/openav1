# written by tools/chip_floor.py plan --state now: the top floorplan for OpenROAD (K60-236). Instances: part names.
initialize_floorplan -die_area {0 0 8410.00 8410.00} -core_area {60.0 60.0 8350.00 8350.00} -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
proc put {n x y} { set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }
put ts0 6121.42 110.6   ;# 2157.26 x 1523.2
put ts1 6121.42 1734.6   ;# 2157.26 x 1523.2
put ts2 6121.42 3358.6   ;# 2157.26 x 1523.2
put ts3 6121.42 4982.6   ;# 2157.26 x 1523.2
put itx 5185.86 2294.6   ;# 793.25 x 1187.2
put ip 3805.89 5457.2   ;# 793.25 x 799.4
put mc 5166.67 3605.0   ;# 831.82 x 2087.4
put lb 5164.96 110.6   ;# 835.05 x 2077.6
put ycdef 3759.91 7480.2   ;# 1304.92 x 819.0
put ylf 7500.06 6606.6   ;# 800.09 x 655.2
put ylr 5164.96 7005.6   ;# 835.05 x 1293.6
put ysr 4746.96 5474.0   ;# 316.16 x 764.4
put uch 110.01 6962.2   ;# 1725.01 x 1338.4
put vch 1934.96 6962.2   ;# 1725.01 x 1338.4
put rs 110.01 110.6   ;# 3549.96 x 6752.2
put fb2 6099.95 7361.2   ;# 2200.01 x 939.4
put miy 5164.96 5807.2   ;# 835.05 x 1099.0
put miu 6099.95 6606.6   ;# 600.02 x 655.2
put miv 6799.91 6606.6   ;# 600.02 x 655.2
# the loose parts: a guide each for the placer, lower left and upper right
guide rcg 3759.91 3105.2 5064.83 5356.4
guide yg 3759.91 6357.4 5064.83 7380.8
guide teg 3759.91 1145.2 5064.83 3004.4
guide hst 3759.91 110.6 5064.83 1045.8
guide reg0 6121.42 1670.2 8278.68 1698.2
guide reg1 6121.42 4918.2 8278.68 4946.2
