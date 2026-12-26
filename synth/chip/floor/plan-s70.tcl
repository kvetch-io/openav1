# written by tools/chip_floor.py plan --state s70: the top floorplan for OpenROAD (K60-236). Instances: part names.
initialize_floorplan -die_area {0 0 9467.33 9467.33} -core_area {60.0 60.0 9407.33 9407.33} -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
proc put {n x y} { set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }
put ts0 69.92 70.0   ;# 2158.4 x 1545.6
put ts1 69.92 1636.6   ;# 2158.4 x 1545.6
put ts2 69.92 3201.8   ;# 2158.4 x 1545.6
put ts3 69.92 4768.4   ;# 2158.4 x 1545.6
put itx 3534.0 938.0   ;# 842.08 x 1222.2
put ip 3534.0 70.0   ;# 842.08 x 848.4
put mc 4396.22 70.0   ;# 879.13 x 2090.2
put lb 2248.46 70.0   ;# 1265.59 x 1626.8
put ycdef 2248.46 4954.6   ;# 1265.59 x 1155.0
put ylf 4641.32 5054.0   ;# 634.03 x 1057.0
put ylr 3534.0 5054.0   ;# 1087.18 x 1057.0
put ysr 3534.0 4221.0   ;# 381.52 x 813.4
put uch 5295.3 3875.2   ;# 2789.01 x 1107.4
put vch 5295.3 5003.6   ;# 2789.01 x 1107.4
put pj 3534.0 3882.2   ;# 381.52 x 317.8
put rs 5295.3 70.0   ;# 4101.91 x 3785.6
put fb2 2248.46 6130.6   ;# 7148.94 x 3266.2
put miy 69.92 6335.0   ;# 2158.4 x 3063.2
put miu 8104.26 3875.2   ;# 1292.95 x 1107.4
put miv 8104.26 5003.6   ;# 1292.95 x 1107.4
# the loose parts: a guide each for the placer, lower left and upper right
guide rcg 3534.0 2181.2 5275.16 3864.0
guide yg 3935.66 3882.2 5275.35 5033.0
guide teg 2248.46 1716.4 3514.05 4064.2
guide hst 2248.46 4083.8 3514.05 4935.0
