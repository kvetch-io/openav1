// Simulation only: every block's copy of the frame registers against dec_host's own registers (docs/chip-registers.md, K60-236).
// reg_tap_chk compares one tap: its start and reset pulses in every clock, its registers at every start, with what dec_host had when
// it gave that start. $fatal at the first difference. It is to stay when the taps are wired in, one beside each tap.
// reg_tap_probe (REG_PROBE=1 in tb/runner.py) is the rehearsal before the wiring: bound into dec_host it builds the bus from
// dec_host's writes and a tap with each block's groups beside the decoder, which goes on using its own registers.
// Two faults, each in one tap (uch), and the check must end the run: REG_PROBE=2 puts one more register into its bus (seen by the
// reset, the first thing a host writes), REG_PROBE=3 turns one bit of one register of its LH window over (seen at the next start).
module reg_tap_chk
    import reg_bus_pkg::*;
#(
    parameter string NAME = "",
    parameter int KEEP = 'h1FF
) (
    input logic clk,
    input logic aresetn, input logic srst, input logic [7:0] start, input reg_vals_t r,      // dec_host's own, as they are
    input logic [7:0] t_start, input logic t_rst, input reg_vals_t v                         // the tap's
);
    // dec_host has a write's effect at t + 1, the tap at t + 3; aresetn acts in dec_host without a register, in the tap at t + 3
    logic [7:0] s1, s2;
    logic [1:0] soft_q;
    logic [2:0] rstn_q;
    reg_vals_t  r1, r2;
    int         n_start, n_clk, n_kept;
    initial begin n_start = 0; n_clk = 0; n_kept = 0; rstn_q = '0; soft_q = '0; end
    always @(posedge clk) begin
        s1 <= start; s2 <= s1;
        soft_q <= {soft_q[0], srst}; rstn_q <= {rstn_q[1:0], aresetn};
        if (start != 8'd0) r1 <= reg_keep(r, KEEP);
        if (s1 != 8'd0) r2 <= r1;
        if (n_clk < 8) n_clk <= n_clk + 1;
        else begin
            if (t_start != s2) $fatal(1, "reg_tap_chk %s: start %02x, dec_host gave %02x two clocks before", NAME, t_start, s2);
            if (t_rst != (soft_q[1] || !rstn_q[2])) $fatal(1, "reg_tap_chk %s: reset is %b", NAME, t_rst);
            if (s2 != 8'd0) begin
                n_start <= n_start + 1;
                if (v != '0) n_kept <= n_kept + 1;
                if (v != r2) $fatal(1, "reg_tap_chk %s: at start %02x the copy is not what dec_host had", NAME, s2);
            end
        end
    end
    final $display("[reg_tap] %s: %0d starts compared, %0d of them with something in the copy", NAME, n_start, n_kept);
endmodule

module reg_tap_probe
    import syn_pkg::*;
    import reg_bus_pkg::*;
#(
    parameter int NL = 1, TPE = 1, FAULT = 0
) (
    input logic clk, input logic aresetn, input logic do_write, input logic [9:0] wi, input logic [31:0] w_d, input logic [3:0] w_s,
    input logic srst, input logic [7:0] start, input reg_vals_t r
);
    reg_bus_t bus, bus_late, bus_f;
    always_ff @(posedge clk) begin
        bus <= '{rstn: aresetn, v: do_write, a: wi, be: w_s, d: w_d};
        bus_late <= bus;
    end
    always_comb begin
        bus_f = (FAULT == 1) ? bus_late : bus;
        if (FAULT == 2 && bus.a == 10'h040) bus_f.d[0] = !bus.d[0];
    end
    // the blocks of docs/chip-registers.md's table that have a tap
    localparam int N = 6;
    localparam int KP [N] = '{K_IHDR | K_HDR,                                         // ts
                                      K_REF | K_IHDR | K_RH | K_CUR | K_HDR,                  // rcg
                                      K_LH | K_HDR | K_CH,                                    // yg
                                      K_LH | K_CH,                                            // uch, vch
                                      K_MF | K_HDR,                                           // pj
                                      K_LANE | K_HDR};                                        // teg
    localparam string NM [N] = '{"ts", "rcg", "yg", "uch", "pj", "teg"};
    for (genvar i = 0; i < N; i++) begin : g
        logic [7:0] t_start; logic t_rst; reg_vals_t v;
        reg_tap #(.KEEP(KP[i]), .NL(NL), .TPE(TPE)) u_tap (.clk, .bus((i == 3) ? bus_f : bus), .v, .start(t_start), .rst(t_rst));
        reg_tap_chk #(.NAME(NM[i]), .KEEP(KP[i])) u_chk (.clk, .aresetn, .srst, .start, .r, .t_start, .t_rst, .v);
    end
endmodule

`ifndef REG_PROBE_FAULT
`define REG_PROBE_FAULT 0
`endif
bind dec_host reg_tap_probe #(.NL(NL), .TPE(TPE), .FAULT(`REG_PROBE_FAULT)) u_reg_tap_probe (.clk, .aresetn, .do_write, .wi, .w_d, .w_s,
    .srst(ctrl[0]), .start, .r('{hdr: hdr, ihdr: ihdr, rh: rh, lh: lh, ch: ch,
        ref_planes: ref_planes, ref_dims: ref_dims, ref_scales: ref_scales, ref_slot: ref_slot_r, ref_cfg: ref_cfg_r[1:0],
        cur_planes: cur_planes, cur_cfg: dma_cfg[1:0],
        mf_nsrc: mf_nsrc_r[2:0], mf_src_base: mf_src_base, mf_src_rowb: mf_src_rowb, mf_src_sign: mf_src_sign,
        mf_src_tocur: mf_src_tocur, mf_src_off: mf_src_off, mf_dst_dist: mf_dst_dist,
        eng_mask: 8'(eng_mask_r), col_start: (8 * syn_pkg::MIW)'(col_start_r), col_end: (8 * syn_pkg::MIW)'(col_end_r),
        lane_order: lane_order_r, n_tile_cols: ctrl[21:16]}));
