# written by tools/chip_floor.py plan --state now: the top floorplan for OpenROAD (K60-236). Instances: part names.
initialize_floorplan -die_area {0 0 8237.45 8237.45} -core_area {60.0 60.0 8177.45 8177.45} -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
proc put {n x y} { set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }
put ts0 110.01 6624.8   ;# 1929.45 x 1502.2
put ts1 2139.4 6624.8   ;# 1929.45 x 1502.2
put ts2 4168.79 6624.8   ;# 1929.45 x 1502.2
put ts3 6197.99 6624.8   ;# 1929.45 x 1502.2
put itx 5612.79 4281.2   ;# 740.24 x 1163.4
put ip 3038.48 5545.4   ;# 366.89 x 980.0
put mc 2465.44 3376.8   ;# 1545.84 x 915.6
put lb 2465.44 4391.8   ;# 1545.84 x 1052.8
put ycdef 7247.55 3376.8   ;# 879.89 x 1108.8
put ylf 7529.32 4585.0   ;# 598.12 x 732.2
put ylr 7247.55 5418.0   ;# 879.89 x 1106.0
put ysr 7247.55 4585.0   ;# 181.64 x 732.2
put uch 110.01 3376.8   ;# 1077.68 x 2067.8
put vch 1287.82 3376.8   ;# 1077.68 x 2067.8
put rs 110.01 110.6   ;# 8017.43 x 3166.8
put fb2 110.01 5545.4   ;# 2022.93 x 980.0
put miy 6452.97 4281.2   ;# 694.64 x 1163.4
put miu 2232.88 5545.4   ;# 705.47 x 439.6
put miv 2232.88 6084.4   ;# 705.47 x 439.6
# the loose parts: a guide each for the placer, lower left and upper right
guide rcg 4111.41 3376.8 5512.85 5444.6
guide yg 5612.79 3376.8 7147.61 4181.8
guide teg 3505.31 5545.4 5895.13 6525.4
guide hst 5995.26 5545.4 7147.61 6525.4
