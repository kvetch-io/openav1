// Simulation only: every block's copy of the frame registers against dec_host's own registers (docs/chip-registers.md, K60-236).
// reg_tap_chk compares one tap: its start and reset pulses in every clock, its registers at every start and in the clock after every
// write, with dec_host's, which take the same bus in the same clock (K60-277). $fatal at the first difference. It is to stay when the taps
// are wired in, one beside each tap.
// reg_tap_probe (REG_PROBE=1 in tb/runner.py) is the rehearsal before the wiring: bound into dec_host it puts a tap with each block's
// groups on dec_host's bus beside the decoder, which goes on using its own registers.
// Two faults, each in one tap (uch), and the check must end the run: REG_PROBE=2 puts one more register into its bus (seen by the
// reset, the first thing a host writes), REG_PROBE=3 turns one bit of one register of its LH window over (seen at the next start).
module reg_tap_chk
    import reg_bus_pkg::*;
#(
    parameter string NAME = "",
    parameter int KEEP = 'h1FF
) (
    input logic clk,
    input logic aresetn, input logic srst, input logic wr, input logic [7:0] start, input reg_vals_t r,      // dec_host's own: a write done in this clock, the starts that count
    input logic [7:0] t_start, input logic t_rst, input reg_vals_t v                         // the tap's
);
    // aresetn acts in dec_host without a register, in the tap three clocks later: nothing is compared until it has been high for as long
    logic [2:0] rstn_q;
    logic       wr_q;
    int         n_start, n_wr, n_clk, n_kept;
    initial begin n_start = 0; n_wr = 0; n_clk = 0; n_kept = 0; rstn_q = '0; wr_q = 1'b0; end
    always @(posedge clk) begin
        rstn_q <= {rstn_q[1:0], aresetn}; wr_q <= wr && aresetn;
        if (n_clk < 8) n_clk <= n_clk + 1;
        else begin
            if (rstn_q == 3'b111 && t_start != start) $fatal(1, "reg_tap_chk %s: start %02x, dec_host gives %02x", NAME, t_start, start);
            if ((rstn_q == 3'b111 && t_rst != srst) || (rstn_q == 3'b000 && !t_rst)) $fatal(1, "reg_tap_chk %s: reset is %b", NAME, t_rst);
            if (rstn_q == 3'b111 && (start != 8'd0 || wr_q)) begin
                n_start <= n_start + 32'(start != 8'd0); n_wr <= n_wr + 32'(wr_q);
                if (v != '0 && start != 8'd0) n_kept <= n_kept + 1;
                if (v != reg_keep(r, KEEP)) $fatal(1, "reg_tap_chk %s: %s the copy is not what dec_host has", NAME, (start != 8'd0) ? "at a start" : "behind a write");
            end
        end
    end
    final $display("[reg_tap] %s: %0d starts compared, %0d of them with something in the copy, and %0d writes", NAME, n_start, n_kept, n_wr);
endmodule

module reg_tap_probe
    import syn_pkg::*;
    import reg_bus_pkg::*;
#(
    parameter int NL = 1, TPE = 1, FAULT = 0
) (
    input logic clk, input logic aresetn, input reg_bus_t bus, input logic wr,
    input logic srst, input logic [7:0] start, input reg_vals_t r
);
    reg_bus_t bus_late, bus_f;
    always_ff @(posedge clk) bus_late <= bus;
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
        reg_tap_chk #(.NAME(NM[i]), .KEEP(KP[i])) u_chk (.clk, .aresetn, .srst, .wr, .start, .r, .t_start, .t_rst, .v);
    end
endmodule

`ifndef REG_PROBE_FAULT
`define REG_PROBE_FAULT 0
`endif
bind dec_host reg_tap_probe #(.NL(NL), .TPE(TPE), .FAULT(`REG_PROBE_FAULT)) u_reg_tap_probe (.clk, .aresetn, .bus(reg_bus), .wr(do_write),
    .srst(ctrl[0]), .start({go_save, start[6], 4'd0, go_frame, go_tile}), .r('{hdr: hdr, ihdr: ihdr, rh: rh, lh: lh, ch: ch,
        ref_planes: ref_planes, ref_dims: ref_dims, ref_scales: ref_scales, ref_slot: ref_slot_r, ref_cfg: ref_cfg_r[1:0],
        cur_planes: cur_planes, cur_cfg: dma_cfg[1:0],
        mf_nsrc: mf_nsrc_r[2:0], mf_src_base: mf_src_base, mf_src_rowb: mf_src_rowb, mf_src_sign: mf_src_sign,
        mf_src_tocur: mf_src_tocur, mf_src_off: mf_src_off, mf_dst_dist: mf_dst_dist,
        eng_mask: 8'(eng_mask_r), col_start: (8 * syn_pkg::MIW)'(col_start_r), col_end: (8 * syn_pkg::MIW)'(col_end_r),
        lane_order: lane_order_r, n_tile_cols: ctrl[21:16]}));
