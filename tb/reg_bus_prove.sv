// For the solver, not for simulation: tools/prove_reg_bus.sh binds this into dec_host with dec_top, the DMA engines and tile_fetch
// cut out (their outputs may do anything) and proves it by induction, for any writes at any distance (docs/chip-registers.md, K60-277).
// A tap with every group stands for every part's.
module reg_bus_prove
    import syn_pkg::*;
    import reg_bus_pkg::*;
#(
    parameter int NL = 1, TPE = 1
) (
    input logic clk, input logic aresetn, input reg_bus_t bus, input logic do_write, input logic [9:0] wi,
    input logic srst, input logic [7:0] go, input logic [7:0] start, input logic st_fmt, st_open, st_none, st_row, st_ld, input logic hs_run, input logic [2:0] n, input reg_vals_t r
);
    logic [7:0] t_start; logic t_rst; reg_vals_t v;
    reg_tap #(.NL(NL), .TPE(TPE)) u_tap (.clk, .bus, .v, .start(t_start), .rst(t_rst));
    logic [3:0] up;                          // aresetn has been high for four clocks: nothing of the time before is on the way
    logic [3:0] wr;                          // a write done one, two, three, four clocks ago
    logic       seen;                        // there has been a reset: before it nothing is known
    initial begin up = '0; wr = '0; seen = 1'b0; end
    always_ff @(posedge clk) begin
        up <= {up[2:0], aresetn}; seen <= seen || !aresetn;
        wr <= aresetn ? {wr[2:0], do_write} : 4'd0;
        // helps the induction, as `held` does: what is on the way and the source's count agree, from the first clock behind a reset on
        if (seen && aresetn)
            count:   assert ((!bus.v || n == 3'd4) && (!do_write || n >= 3'd3) && (!wr[0] || n >= 3'd2) && (!wr[1] || n >= 3'd1));
        if (seen && &up && aresetn) begin
            copy:    assert (v == r);                                       // every copied register, in every clock
            starts:  assert (t_start == go);                                // a part starts what dec_host starts, in the same clock, and nothing else
            reset:   assert (t_rst == srst);
            held:    assert (u_tap.g_go.srst == srst);
            settled: assert (t_start == 8'd0 || wr[3:1] == 3'd0);           // the last register before a start was written four clocks before it or earlier
            refused: assert (!(t_start[1] && (st_open || st_fmt)) && !(t_start[0] && (st_none || st_fmt || st_row)) && !(t_start[6] && (st_ld || st_fmt)));
            cdfrow:  assert (!(do_write && hs_run));                        // no register is written while a CDF row leaves
        end
    end
endmodule
bind dec_host reg_bus_prove #(.NL(NL), .TPE(TPE)) u_reg_bus_prove (.clk, .aresetn, .bus(reg_bus), .do_write, .wi, .srst(ctrl[0]),
    .go({go_save, go_load, 4'd0, go_frame, go_tile}), .start, .st_fmt, .st_open, .st_none, .st_row, .st_ld, .hs_run, .n(u_src.n), .r('{hdr: hdr, ihdr: ihdr, rh: rh, lh: lh, ch: ch,
        ref_planes: ref_planes, ref_dims: ref_dims, ref_scales: ref_scales, ref_slot: ref_slot_r, ref_cfg: ref_cfg_r[1:0],
        cur_planes: cur_planes, cur_cfg: dma_cfg[1:0],
        mf_nsrc: mf_nsrc_r[2:0], mf_src_base: mf_src_base, mf_src_rowb: mf_src_rowb, mf_src_sign: mf_src_sign,
        mf_src_tocur: mf_src_tocur, mf_src_off: mf_src_off, mf_dst_dist: mf_dst_dist,
        eng_mask: 8'(eng_mask_r), col_start: (8 * syn_pkg::MIW)'(col_start_r), col_end: (8 * syn_pkg::MIW)'(col_end_r),
        lane_order: lane_order_r, n_tile_cols: ctrl[21:16]}));
