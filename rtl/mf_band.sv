// Motion field band (spec 7.9 MotionFieldMvs[ref][y8][x8]) for the temporal candidates of the MV stack: one entry per 8x8 luma
// unit, the saved vector and its distance (mf_ent_t, 31 bits), and the projection toward the reference that is read.
// All seven references of a position come from the same saved vector (spec 7.9.2), so the seven projected vectors stored until
// K60-253 (288 bits a position) held nothing more than these 31 bits and the frame's seven distances (docs/motion-stores.md).
//
// Rows are indexed modulo 2^MFL2R: the projection never leaves its 64-pixel row band and a temporal read never leaves the
// 64x64 area of the block's corner. A read answers THREE clocks after its address, one a clock:
//   1  the entry out of the memory; the distance to the reference, clipped
//   2  K = distance * Div_Mult[the entry's distance]
//   3  the two products vector * K; the rounding and the clip are behind this register, in front of the reader's
// dst_dist (refToDst) must stand still from a frame's first tile to its last; tile_syntax checks it in simulation.
// The write port goes through a register (a write lands one clock later): its source is the projection engine, its sinks one
// memory in each tile engine. The field is written before the tiles of a frame read it; a simulation check holds that.
module mf_band
  import syn_pkg::*;
#(
    parameter int MFL2R = 4,
    parameter int MFL2C = 9
) (
    input  logic        clk,
    input  logic        we,
    input  logic [MIW-2:0] w_y8, w_x8,
    input  mf_ent_t     w_ent,
    input  logic [55:0] dst_dist,                 // refToDst for reference d (1..7): signed 8 at [8 (d - 1) +: 8]
    input  logic        rd_en,
    input  logic [2:0]  rd_ref,                   // the reference - 1; 7: none, no vector
    input  logic [MIW-2:0] rd_y8, rd_x8,
    output logic        rd_valid,
    output logic signed [15:0] rd_row, rd_col
);
    localparam int AW = MFL2R + MFL2C;
    logic [AW-1:0] wa, ra;
    logic          we_r;
    mf_ent_t       w_ent_r;
    always_ff @(posedge clk) begin
        we_r <= we; w_ent_r <= w_ent; wa <= {w_y8[MFL2R-1:0], w_x8[MFL2C-1:0]};
    end
    assign ra = {rd_y8[MFL2R-1:0], rd_x8[MFL2C-1:0]};
    (* ram_style = "ultra" *) logic [$bits(mf_ent_t)-1:0] mem [0:(1 << AW)-1];
    logic [$bits(mf_ent_t)-1:0] m_q;
    always_ff @(posedge clk) begin
        if (we_r) mem[wa] <= w_ent_r;
        if (rd_en) m_q <= mem[ra];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(rd_en && we_r && wa == ra)) m_q <= ~mem[ra];
`endif
    end
    // ---------------------------------------------------------------- mv_projection toward the reference
    mf_ent_t            e1;
    logic signed [5:0]  num1;
    logic               none1, v2, v3;
    // dont_touch: without it Vivado moves m_q into the multipliers' input registers, the memory loses its registered
    // read and is built from LUTRAM instead of UltraRAM (Synth 8-6849)
    (* dont_touch = "yes" *) logic signed [12:0] r2, c2;
    logic signed [20:0] k2;
    logic signed [33:0] xr3, xc3;                 // 13 x 21 bits
    assign e1 = mf_ent_t'(m_q);
    always_ff @(posedge clk) begin
        none1 <= (rd_ref == 3'd7);
        num1  <= (rd_ref == 3'd7) ? 6'sd0 : mf_clip31(signed'(dst_dist[8 * 6'(rd_ref) +: 8]));
        v2 <= (e1.den != 5'd0) && !none1; r2 <= e1.row; c2 <= e1.col;
        k2 <= 21'(num1) * 21'(signed'({6'd0, mf_divm(e1.den)}));
        v3 <= v2; xr3 <= 34'(r2) * 34'(k2); xc3 <= 34'(c2) * 34'(k2);
    end
    assign rd_valid = v3;
    assign rd_row   = mf_rnd14(35'(xr3));
    assign rd_col   = mf_rnd14(35'(xc3));
`ifndef SYNTHESIS
    always_ff @(posedge clk) begin
        if (rd_en && we_r && ra == wa) $fatal(1, "mf_band %m: read of an entry still in the write register");
        if (we_r && w_ent_r.den != 5'd0 && (w_ent_r.row == -13'sd4096 || w_ent_r.col == -13'sd4096)) $fatal(1, "mf_band %m: a vector beyond REFMVS_LIMIT is stored");
    end
`endif
endmodule
