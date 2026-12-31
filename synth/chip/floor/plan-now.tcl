# written by tools/chip_floor.py plan --state now: the top floorplan for OpenROAD (K60-236). Instances: part names.
initialize_floorplan -die_area {0 0 8239.16 8239.16} -core_area {60.0 60.0 8179.16 8179.16} -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
proc put {n x y} { set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }
put ts0 110.01 6626.2   ;# 1929.83 x 1503.6
put ts1 2139.78 6626.2   ;# 1929.83 x 1503.6
put ts2 4169.55 6626.2   ;# 1929.83 x 1503.6
put ts3 6199.32 6626.2   ;# 1929.83 x 1503.6
put itx 5613.74 4281.2   ;# 739.29 x 1163.4
put ip 3034.3 5545.4   ;# 379.24 x 981.4
put mc 2469.43 3375.4   ;# 1543.18 x 915.6
put lb 2469.43 4391.8   ;# 1543.18 x 1052.8
put ycdef 7247.36 3375.4   ;# 881.79 x 1106.0
put ylf 7527.99 4582.2   ;# 601.16 x 733.6
put ylr 7247.36 5415.2   ;# 881.79 x 1110.2
put ysr 7247.36 4582.2   ;# 180.69 x 733.6
put uch 110.01 3375.4   ;# 1079.77 x 2069.2
put vch 1289.72 3375.4   ;# 1079.77 x 2069.2
put rs 110.01 110.6   ;# 8019.14 x 3165.4
put fb2 110.01 5545.4   ;# 2019.89 x 981.4
put miy 6452.97 4281.2   ;# 694.45 x 1163.4
put miu 2229.84 5545.4   ;# 704.52 x 441.0
put miv 2229.84 6085.8   ;# 704.52 x 441.0
# the loose parts: a guide each for the placer, lower left and upper right
guide rcg 4112.55 3375.4 5513.8 5444.6
guide yg 5613.74 3375.4 7147.42 4180.4
guide teg 3513.48 5545.4 5897.98 6526.8
guide hst 5997.92 5545.4 7147.42 6526.8
