// The smaller copies of LH and CH (reg_bus_pkg reg_lh / reg_ch, K60-277): the readers beside each other, one with the whole registers and one with the
// plane's copy, everything else free. tools/prove_reg_small.sh proves the asserts for every input. The fields fc_plane reads itself (sharpness,
// frame_width) and those dec_top reads of plane 0's copy (level, delta_lf_multi) are asserted as they are.
module reg_small_prove
  import syn_pkg::*;
  import reg_bus_pkg::*;
(
    input hdr_t hdr, input lf_hdr_t lh, input cdef_hdr_t ch, input logic [MIW-1:0] row, col, input mi_lf_t cur, input logic [4:0] cur_tx, input logic [7:0] prv,
    input logic [3:0] cs, input logic ssx, ssy, input logic [2:0] idx, ydir, input logic [31:0] var_i
);
    for (genvar p = 0; p < 3; p++) begin : g_p
        lf_hdr_t lh_s; cdef_hdr_t ch_s;
        assign lh_s = reg_lh(lh, p); assign ch_s = reg_ch(ch, p);
        for (genvar s = 0; s < 2; s++) begin : g_s
            logic [7:0] ea, eb, pa, pb;
            lf_edge u_a (.hdr, .lh,        .plane(2'(p)), .pss(1'(s)), .row, .col, .cur, .cur_tx, .prv, .ent(ea), .par(pa));
            lf_edge u_b (.hdr, .lh(lh_s), .plane(2'(p)), .pss(1'(s)), .row, .col, .cur, .cur_tx, .prv, .ent(eb), .par(pb));
            always_comb assert ({ea, pa} == {eb, pb});
        end
        logic [2:0] da, db; logic [5:0] ra, rb, sa, sb; logic [4:0] aa, ab, ba, bb; logic oa, ob;
        cdef_str u_ca (.ch,        .cs, .ssx, .ssy, .idx, .luma(p == 0), .ydir, .var_i, .dr(da), .pri(ra), .sec(sa), .adjp(aa), .adjs(ba), .priodd(oa));
        cdef_str u_cb (.ch(ch_s), .cs, .ssx, .ssy, .idx, .luma(p == 0), .ydir, .var_i, .dr(db), .pri(rb), .sec(sb), .adjp(ab), .adjs(bb), .priodd(ob));
        always_comb assert ({da, ra, sa, aa, ba, oa} == {db, rb, sb, ab, bb, ob});
        always_comb assert (lh_s.sharpness == lh.sharpness && lh_s.frame_width == lh.frame_width && lh_s.delta_lf_multi == lh.delta_lf_multi);
        if (p == 0) always_comb assert (lh_s.level == lh.level);
    end
endmodule
