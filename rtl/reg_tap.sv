// A block's own copy of the frame registers (docs/chip-registers.md, K60-236): it listens to the host's register writes
// (reg_bus_pkg::reg_bus_t, made by reg_bus_src) and keeps the groups the block reads. The chip's decoder has one beside every part (dec_top REG_COPIES).
//   clock t      the source takes a write
//         t + 1  the bus holds it (flip-flops in the register shell; this clock is for the wires across the die)
//         t + 2  q, the block's input register
//         t + 3  v, start, rst: in the same clock as dec_host's own registers, which stand behind the same bus
// Every tap does a write in the same clock, so the order and the distance of any two writes are the same everywhere, a start's included.
// A start that dec_host refuses is not on the bus. The registers' rules are dec_host's, field by field: which take the byte
// enables and which a whole word, and that a soft reset clears none of them, only aresetn (the host writes CH only when CDEF is
// on, and nothing it wrote before the reset again unless it changed).
module reg_tap
    import syn_pkg::*;
    import reg_bus_pkg::*;
#(
    parameter int KEEP = 'h1FF, // groups (K_HDR | ...); all: the largest one, no block takes that
    parameter int GM14 = 0,                  // 1: gm_params in the 14 bits the syntax can fill (reg_bus_pkg::reg_gm, dec_top); 0: all 24
    parameter int PL = -1,                   // 0 .. 2: of LH and CH only what that plane's filter chain reads (reg_lh, reg_ch); -1: all
    parameter int WHO = R_ALL,               // of HDR and IHDR only the fields this reader takes (reg_hdr, reg_ihdr)
    parameter int GO = 1,                    // 0: start and rst are not used and not built
    parameter int NL = 8,                    // lanes, TE * TPE
    parameter int TPE = 2                    // tile columns an engine takes: where the lanes' columns are (dec_host COL_W)
) (
    input  logic       clk,
    input  reg_bus_t   bus,
    output reg_vals_t  v,
    output logic [7:0] start,                // START's bits, one clock each
    output logic       rst                   // aresetn low or CTRL bit 0
);
    localparam int HDR_W = $bits(hdr_t), RH_W = $bits(rec_hdr_t), LH_W = $bits(lf_hdr_t), CH_W = $bits(cdef_hdr_t), IH_W = $bits(ihdr_t);
    localparam int COL_A = (TPE > 1) ? 'h0C0 : 'h018;
    reg_bus_t  q;
    reg_vals_t r;                            // a header is written by its bits: bit i is bit i % 32 of its window's word i / 32
`ifndef SYNTHESIS
    // +tap_fault=n (planted, tools/check_faults.sh): a write arrives with every bit wrong, and dec_host's comparison must stop on that copy. 1: the record
    // header at reconstruction's, 2: CTRL's tile columns at the lanes', 3: the loop filter's header at chain 1's, 4: HDR at luma's
    int tap_fault; initial if (!$value$plusargs("tap_fault=%d", tap_fault)) tap_fault = 0;
    reg_bus_t q_wrong;
    always_comb begin
        q_wrong = '0;
        if ((tap_fault == 1 && WHO == R_REC && bus.a[9:4] == 6'h03) || (tap_fault == 2 && WHO == R_TEG && bus.a == 10'h002)
            || (tap_fault == 3 && PL == 1 && bus.a[9:4] == 6'h04) || (tap_fault == 4 && PL == 0 && bus.a[9:4] == 6'h02)) q_wrong.d = '1;
    end
`endif
    always_ff @(posedge clk) q <= bus
`ifndef SYNTHESIS
        ^ q_wrong
`endif
        ;

    logic [31:0]      bm;                    // the byte enables, a bit a bit
    logic             w_hdr, w_rh, w_lh, w_ch, w_ih, w_ref, w_mf;
    always_comb for (int b = 0; b < 32; b++) bm[b] = q.be[b / 8];
    assign w_hdr = q.v && q.a[9:4] == 6'h02;          // 0x080
    assign w_rh  = q.v && q.a[9:4] == 6'h03;          // 0x0C0
    assign w_lh  = q.v && q.a[9:4] == 6'h04;          // 0x100
    assign w_ch  = q.v && q.a[9:4] == 6'h05;          // 0x140
    assign w_ih  = q.v && q.a[9:6] == 4'h2;           // 0x200
    assign w_ref = q.v && q.a[9:7] == 3'b010;         // 0x400
    assign w_mf  = q.v && q.a[9:6] == 4'h7;           // 0x700: the loader's words 0 .. 15, the sources from 16 on
    always_ff @(posedge clk) begin
        if (!q.rstn) begin
            r.hdr <= '0; r.ihdr <= '0; r.rh <= '0; r.lh <= '0; r.ch <= '0;
        end else if (q.v) begin
            if (w_hdr) for (int i = 0; i < HDR_W; i++) if (q.a[3:0] == 4'(i / 32) && bm[i % 32]) r.hdr[i] <= q.d[i % 32];
            if (w_rh) for (int i = 0; i < RH_W; i++) if (q.a[3:0] == 4'(i / 32) && bm[i % 32]) r.rh[i] <= q.d[i % 32];
            if (w_lh) for (int i = 0; i < LH_W; i++) if (q.a[3:0] == 4'(i / 32) && bm[i % 32]) r.lh[i] <= q.d[i % 32];
            if (w_ch) for (int i = 0; i < CH_W; i++) if (q.a[3:0] == 4'(i / 32) && bm[i % 32]) r.ch[i] <= q.d[i % 32];
            if (w_ih) for (int i = 0; i < IH_W; i++) if (q.a[5:0] == 6'(i / 32) && bm[i % 32]) r.ihdr[i] <= q.d[i % 32];
        end
    end

    // the reference table (0x400 + 0x40 slot + 0x10 plane; plane 3: the slot's size and scale), slots and format
    always_ff @(posedge clk) begin
        if (!q.rstn) begin
            r.ref_planes <= '0; r.ref_dims <= '0; r.ref_slot <= '0; r.ref_cfg <= '0;
            for (int s = 0; s < 8; s++) r.ref_scales[32 * s +: 32] <= {16'd16384, 16'd16384};
        end else if (q.v) begin
            for (int s = 0; s < 8; s++)
                if (w_ref && q.a[6:4] == 3'(s)) begin
                    for (int p = 0; p < 3; p++)
                        if (q.a[3:2] == 2'(p)) begin
                            for (int b = 0; b < 32; b++) begin
                                if (q.a[1:0] == 2'd0 && bm[b]) r.ref_planes[72 * (3 * s + p) + b] <= q.d[b] && PIC_AL[b];
                                if (q.a[1:0] == 2'd2 && bm[b]) r.ref_planes[72 * (3 * s + p) + 40 + b] <= q.d[b] && PIC_AL[b];
                            end
                            if (q.a[1:0] == 2'd1) r.ref_planes[72 * (3 * s + p) + 32 +: 8] <= q.d[7:0];
                        end
                    if (q.a[3:0] == 4'hC) r.ref_dims[32 * s +: 32] <= q.d;
                    if (q.a[3:0] == 4'hD) r.ref_scales[32 * s +: 32] <= q.d;
                end
            for (int b = 0; b < 21; b++) if (q.a == 10'h180 && bm[b]) r.ref_slot[b] <= q.d[b];
            if (q.a == 10'h181 && q.be[0]) r.ref_cfg <= q.d[1:0];
        end
    end

    // the current picture (0x190 + 0x10 plane; DMA_CFG 0x180)
    always_ff @(posedge clk) begin
        if (!q.rstn) begin
            r.cur_planes <= '0; r.cur_cfg <= '0;
        end else if (q.v) begin
            for (int p = 0; p < 3; p++)
                if (q.a[9:2] == 8'(8'h19 + p)) begin
                    for (int b = 0; b < 32; b++) begin
                        if (q.a[1:0] == 2'd0 && bm[b]) r.cur_planes[72 * p + b] <= q.d[b] && PIC_AL[b];
                        if (q.a[1:0] == 2'd2 && bm[b]) r.cur_planes[72 * p + 40 + b] <= q.d[b] && PIC_AL[b];
                    end
                    if (q.a[1:0] == 2'd1) r.cur_planes[72 * p + 32 +: 8] <= q.d[7:0];
                end
            if (q.a == 10'h060 && q.be[0]) r.cur_cfg <= q.d[1:0];
        end
    end

    // the motion-field projection (MF_NSRC 0x724, MF_DST 0x728 / 0x72C, source s at 0x740 + 0x20 s)
    always_ff @(posedge clk) begin
        if (!q.rstn) begin
            r.mf_nsrc <= '0; r.mf_src_base <= '0; r.mf_src_rowb <= '0; r.mf_src_sign <= '0; r.mf_src_tocur <= '0; r.mf_src_off <= '0; r.mf_dst_dist <= '0;
        end else if (w_mf) begin
            if (q.a[5:0] == 6'h09 && q.be[0]) r.mf_nsrc <= mf_nsrc_of(q.d[2:0]);
            for (int b = 0; b < 32; b++) if (q.a[5:0] == 6'h0A && bm[b]) r.mf_dst_dist[b] <= q.d[b];
            if (q.a[5:0] == 6'h0B) r.mf_dst_dist[55:32] <= q.d[23:0];
            for (int s = 0; s < 5; s++)
                if (q.a[5:3] == 3'(s + 2)) begin
                    for (int b = 0; b < 32; b++) begin
                        if (q.a[2:0] == 3'd0 && bm[b]) r.mf_src_base[40 * s + b] <= q.d[b] && AREA_AL[b];
                        if (q.a[2:0] == 3'd4 && bm[b]) r.mf_src_off[56 * s + b] <= q.d[b];
                    end
                    if (q.a[2:0] == 3'd1) r.mf_src_base[40 * s + 32 +: 8] <= q.d[7:0];
                    if (q.a[2:0] == 3'd2) r.mf_src_rowb[16 * s +: 16] <= {q.d[15:3], 3'd0};
                    if (q.a[2:0] == 3'd3) begin r.mf_src_sign[s] <= q.d[8]; r.mf_src_tocur[8 * s +: 8] <= q.d[7:0]; end
                    if (q.a[2:0] == 3'd5) r.mf_src_off[56 * s + 32 +: 24] <= q.d[23:0];
                end
        end
    end

    // the lanes (TILE_ENG 0x038, their columns, LANE_ORDER 0x340) and CTRL's column count
    always_ff @(posedge clk) begin
        if (!q.rstn) begin
            r.eng_mask <= '0; r.col_start <= '0; r.col_end <= '0; r.lane_order <= '0; r.n_tile_cols <= '0;
        end else if (q.v) begin
            for (int l = 0; l < NL; l++) begin
                if (q.a == 10'h00E) r.eng_mask[l] <= q.d[l];
                if (NL > 1 && q.a == 10'(COL_A + l)) begin
                    r.col_start[MIW * l +: MIW] <= q.d[MIW-1:0];
                    r.col_end[MIW * l +: MIW] <= q.d[16 +: MIW];
                end
            end
            if (TPE > 1 && q.a == 10'h0D0) r.lane_order <= q.d;
            if (q.a == 10'h002 && q.be[2]) r.n_tile_cols <= q.d[21:16];
        end
    end
    assign v = reg_part(r, KEEP, GM14, PL, WHO);

    // starts and the reset, in the clock in which the registers written with them are there
    if (GO != 0) begin : g_go
        logic srst;                              // CTRL bit 0
        always_ff @(posedge clk) begin
            start <= (q.rstn && q.v && q.a == 10'h003) ? q.d[7:0] : 8'd0;
            if (!q.rstn) begin srst <= 1'b0; rst <= 1'b1; end
            else begin
                if (q.v && q.a == 10'h002 && q.be[0]) srst <= q.d[0];
                rst <= (q.v && q.a == 10'h002 && q.be[0]) ? q.d[0] : srst;
            end
        end
    end else begin : g_nogo
        assign start = '0; assign rst = 1'b0;
    end
`ifndef SYNTHESIS
    initial if (HDR_W > 512 || RH_W > 512 || LH_W > 512 || CH_W > 512 || IH_W > 2048 || NL > 8) $fatal(1, "reg_tap: a header exceeds its window, or more than eight lanes");
`endif
endmodule
