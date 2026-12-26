# written by tools/chip_floor.py plan --state s70: the top floorplan for OpenROAD (K60-236). Instances: part names.
initialize_floorplan -die_area {0 0 9805.91 9805.91} -core_area {60.0 60.0 9745.91 9745.91} -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
proc put {n x y} { set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }
put ts0 110.01 110.6   ;# 2157.26 x 1523.2
put ts1 110.01 1733.2   ;# 2157.26 x 1523.2
put ts2 110.01 3355.8   ;# 2157.26 x 1523.2
put ts3 110.01 4978.4   ;# 2157.26 x 1523.2
put itx 3699.49 1009.4   ;# 793.25 x 1187.2
put ip 3699.49 110.6   ;# 793.25 x 799.4
put mc 4592.87 110.6   ;# 831.82 x 2087.4
put lb 2367.4 110.6   ;# 1232.15 x 1605.8
put ycdef 2367.4 5171.6   ;# 1232.15 x 1118.6
put ylf 4846.9 5275.2   ;# 577.79 x 1015.0
put ylr 3699.49 5275.2   ;# 1047.28 x 1015.0
put ysr 3699.49 4411.4   ;# 316.16 x 764.4
put uch 5524.63 4053.0   ;# 2810.67 x 1068.2
put vch 5524.63 5222.0   ;# 2810.67 x 1068.2
put pj 3699.49 4061.4   ;# 316.16 x 250.6
put rs 5524.63 110.6   ;# 4171.26 x 3843.0
put fb2 2367.4 6389.6   ;# 7328.68 x 3305.4
put miy 110.01 6601.0   ;# 2157.26 x 3094.0
put miu 8435.24 4053.0   ;# 1260.65 x 1068.2
put miv 8435.24 5222.0   ;# 1260.65 x 1068.2
# the loose parts: a guide each for the placer, lower left and upper right
guide rcg 3699.49 2297.4 5424.5 3960.6
guide yg 4115.59 4061.4 5424.5 5175.8
guide teg 2367.4 1815.8 3599.55 4169.2
guide hst 2367.4 4270.0 3599.55 5072.2
