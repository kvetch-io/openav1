# written by tools/chip_floor.py plan --state s70: the top floorplan for OpenROAD (K60-236). Instances: part names.
initialize_floorplan -die_area {0 0 9805.41 9805.41} -core_area {60.0 60.0 9745.41 9745.41} -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
proc put {n x y} { set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }
put ts0 3822.61 110.6   ;# 2205.9 x 1488.2
put ts1 3822.61 1698.2   ;# 2205.9 x 1488.2
put ts2 110.01 110.6   ;# 2205.9 x 1488.2
put ts3 110.01 1698.2   ;# 2205.9 x 1488.2
put itx 5153.94 5222.0   ;# 1115.68 x 845.6
put ip 5153.94 4559.8   ;# 1115.68 x 561.4
put mc 3997.03 6069.0   ;# 1056.97 x 1661.8
put lb 3997.03 7830.2   ;# 1056.97 x 1864.8
put ycdef 5153.94 3287.2   ;# 1174.77 x 1173.2
put ylf 6688.19 2385.6   ;# 737.77 x 802.2
put ylr 6428.65 3287.2   ;# 904.97 x 1173.2
put ysr 6128.45 2644.6   ;# 459.8 x 541.8
put uch 7433.75 3287.2   ;# 1080.91 x 2780.4
put vch 8614.6 3287.2   ;# 1080.91 x 2780.4
put pj 6128.45 2385.6   ;# 459.8 x 159.6
put rs 5153.94 6167.0   ;# 4541.57 x 3528.0
put fb2 110.01 3287.2   ;# 3786.89 x 6407.8
put miy 7526.09 110.6   ;# 2169.42 x 3077.2
put miu 6128.45 110.6   ;# 1297.51 x 1037.4
put miv 6128.45 1247.4   ;# 1297.51 x 1037.4
# the loose parts: a guide each for the placer, lower left and upper right
guide rcg 3997.03 3287.2 5054.0 5969.6
guide yg 6369.56 4559.8 7333.62 6066.2
guide teg 2415.85 110.6 3722.67 2333.8
guide hst 2415.85 2433.2 3722.67 3187.8
