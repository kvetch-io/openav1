// Palette syntax for one block (spec 5.11.46 palette_mode_info, 5.11.49 palette_tokens, 5.11.50
// get_palette_cache, 5.11.51 get_palette_color_context). Driven by blk_syntax in two phases:
//   1. start_mi  : palette_mode_info -> pal_y / pal_uv sizes and the sorted colour lists (col_y/col_u/col_v)
//   2. start_tok : palette_tokens    -> colour index maps (cmap, read through pm_*)
// One symbol at a time through the shared symbol sequencer (sq_*: kind 0 = CDF symbol, 2 = literal bit).
//
// Colour-index context: the wavefront visits anti-diagonals; pixel (r, c) on diagonal i = r + c needs
// (r, c-1) and (r-1, c) from diagonal i-1 and (r-1, c-1) from diagonal i-2, all indexed by column c, so
// two 64-entry diagonal buffers (d1 = previous, d2 = the one before) give the three neighbours without
// random reads of the map memory. The map itself is written once per pixel into a plain memory; only the
// onscreen part is written, and the read port replicates the last onscreen column / row into the offscreen
// part (spec 5.11.49). That part is not dead: the palette prediction writes whole transform blocks, and CfL
// averages the block's luma up to MaxLumaW / MaxLumaH (7.11.5), which reaches past MiCols * 4 for a block
// straddling the frame edge (Argon test10469 / test10467: a constant offset on the CfL plane).
// Note the palette size test is "MiSize >= BLOCK_8X8" on the enum, so 4x16 / 16x4 / 8x32 ... blocks (enum
// values 16+) qualify too; their subsampled chroma map is widened by 2 when narrower than 4 (spec 5.11.49).
module pal_syntax
  import px_pkg::*;
  import cdf_map_pkg::*;
  import blk_tables_pkg::*;
  import syn_pkg::*;
(
    input  logic        clk,
    input  logic        rst,
    input  hdr_t        hdr,
    input  logic        clr,                    // block start: sizes := 0
    // phase 1: palette_mode_info
    input  logic        start_mi,
    input  logic [4:0]  bs,
    input  logic [3:0]  ymode, uvmode,
    input  logic        hc,
    input  logic        avail_u, avail_l,
    input  logic [MIW-1:0] br,
    input  logic [3:0]  a_pal_y, l_pal_y, a_pal_uv, l_pal_uv,
    input  logic [8*PW-1:0] a_col_y, l_col_y, a_col_u, l_col_u,
    output logic        done_mi,
    // phase 2: palette_tokens
    input  logic        start_tok,
    input  logic [7:0]  os_w, os_h,             // onscreen luma width/height of the block (pixels)
    output logic        done_tok,
    // results
    output logic [3:0]  pal_y, pal_uv,
    output logic [8*PW-1:0] col_y, col_u, col_v,    // 8 x PW bits, colour k at [PW k +: PW]
    // colour map read port (1-cycle latency)
    input  logic        map_reset,              // tile start: the next map goes to slot 0
    input  logic        map_next,               // this block's map is complete: the next one goes to the next slot
    input  logic [1:0]  pm_slot,                // the slot read
    input  logic        pm_plane,
    input  logic [5:0]  pm_x, pm_y,
    output logic [2:0]  pm_idx,
    // symbol sequencer master
    output logic              sq_go,          // a request in any case
    output logic              sq_nx,          // a request in this clock if sq_done comes in it (the user ands the two)
    output logic [CDF_AW-1:0] sq_addr,
    output logic [3:0]        sq_n,
    output logic [1:0]        sq_kind,
    input  logic              sq_done,
    input  logic [3:0]        sq_sym
);
    localparam logic [3:0] DC_PRED = 4'd0;

    typedef enum logic [5:0] {
        P_IDLE,
        P_HAS, P_HAS_W,                          // has_palette_y / has_palette_uv
        P_SIZE, P_SIZE_W,                        // palette_size_*_minus_2
        P_CACHE, P_CACHE_BIT_W,                  // get_palette_cache merge + use_palette_color_cache bits
        P_LIT_COL, P_LIT_COL_W,                  // first explicit colour
        P_EXTRA, P_EXTRA_W,                      // palette_num_extra_bits
        P_DELTA, P_DELTA_W,                      // delta-coded colours
        P_SORT,                                  // sort (first half of the network) ...
        P_SORT2,                                 // ... second half + commit plane
        P_UV_CHK,
        P_V_DE, P_V_DE_W, P_V_EXTRA_W, P_V0_W, P_V_DELTA, P_V_DELTA_W, P_V_SIGN_W, P_V_LIT, P_V_LIT_W,
        P_DONE_MI,
        T_START, T_NS, T_NS_W, T_NS_X_W, T_CTX, T_PIX, T_PIX_W, T_NEXT_PLANE, T_DONE,
        P_LIT, P_LIT_W
    } st_t;
    st_t st, lit_ret;

    // ---------------------------------------------------------------- registers
    logic        pl;                             // 0 = Y, 1 = UV
    logic [3:0]  n;                              // palette size of the plane being decoded
    logic [PW-1:0] wc [8];                         // working colours
    logic [3:0]  idx, ai, li, above_n, left_n;
    logic [PW-1:0] last;
    logic        have_last;
    logic [3:0]  pbits;
    logic [3:0]  bd;
    logic [PW-1:0] maxv;                         // (1 << bd) - 1
    logic [PW-1:0] vdelta;                        // |palette_delta_v|
    // literal reader
    logic [3:0]  lit_n;
    logic [PW-1:0] lit_val;                      // a literal has at most BitDepth bits (5.11.46)
    // tokens
    logic [6:0]  tw, th;                         // onscreen plane dims
    logic [6:0]  tw_p [4][2], th_p [4][2];       // the same per map slot and plane, kept for the map read port
    logic [1:0]  mslot;                          // the slot being written
    // three positions of the wavefront: the pixel whose index is awaited (c_*), the one after it (n1_*), the one after that
    // (n2_*). Row, column; *_last: the last of its diagonal; *_v: there is one. h_r, h_j: the first pixel of n1's diagonal
    logic [5:0]  c_r, c_j, n1_r, n1_j, n2_r, n2_j, n2_l, h_r, h_j;   // n2_l: the column before n2_j
    logic        c_last, n1_v, n2_v, n2_new, n2_lfix;    // n2_new: n2 starts a diagonal; n2_lfix: its left neighbour is n1
    logic [5:0]  wl, hl;                         // the last column and row of the onscreen plane
    logic [2:0]  d1 [64];
    logic [2:0]  d2 [64];
    logic [2:0]  dcur [64];
    logic [3:0]  ns_m, ns_v;
    // colour maps
    // colour maps: one write per clock from the FSM (through cm_*), one registered read (pm_idx): block RAM.
    // One array for both maps, the plane as the address's top bit (K60-184): as two arrays behind one output register
    // the read had a multiplexer between the arrays and the register, which no memory has inside it, so for a chip
    // both maps were flip-flops (24,576 a tile engine).
    // Four slots (K60-213), so that the engine decodes on while reconstruction still paints from the maps of up to
    // three earlier palette blocks. tile_engines counts the slots in use and names the one read.
    logic [2:0]  cmap [0:32767];                   // {slot, 0, row, column}: the luma map; {slot, 1, row, column}: the chroma map
    logic        cm_we; logic [11:0] cm_addr; logic [2:0] cm_data;
    always_ff @(posedge clk) if (cm_we) cmap[{mslot, pl, cm_addr}] <= cm_data;
    always_ff @(posedge clk) if (rst || map_reset) mslot <= 2'd0; else if (map_next) mslot <= mslot + 2'd1;

    // ---------------------------------------------------------------- helpers
    function automatic logic [3:0] ceil_log2(input logic [PW:0] x);
        // CeilLog2(x): 0 for x < 2, else the smallest i with (1 << i) >= x
        logic [3:0] r;
        r = 4'd0;
        for (int i = PW; i >= 1; i--)
            if (r == 4'd0 && x > ((PW+1)'(1) << (i - 1))) r = 4'(i);
        ceil_log2 = r;
    endfunction

    function automatic logic [2:0] bsize_ctx(input logic [4:0] b);
        bsize_ctx = 3'(mi_w_log2(b) + mi_h_log2(b) - 3'd2);
    endfunction

    function automatic logic [PW-1:0] col_at(input logic [8*PW-1:0] v, input logic [3:0] k);
        col_at = v[PW * k +: PW];
    endfunction

    // 8-entry bubble sorting network (entries >= n hold all ones so they sink to the end)
    // Odd-even transposition sort: eight rounds of up to four independent compare-exchanges, so the network is
    // eight compare-exchanges deep (a bubble sort's seven passes were 28 deep in series: tile_syntax's worst path).
    // odd-even transposition sort of eight colours: rounds r0 .. r1-1 of the 8-round network (all 8 = sorted)
    function automatic logic [8*PW-1:0] sort8_rounds(input logic [8*PW-1:0] v, input int r0, input int r1);
        logic [PW-1:0] a [8];
        logic [PW-1:0] t;
        for (int k = 0; k < 8; k++) a[k] = v[PW * k +: PW];
        for (int r = r0; r < r1; r++)
            for (int k = r % 2; k < 7; k += 2)
                if (a[k] > a[k + 1]) begin t = a[k]; a[k] = a[k + 1]; a[k + 1] = t; end
        for (int k = 0; k < 8; k++) sort8_rounds[PW * k +: PW] = a[k];
    endfunction

    function automatic logic [CDF_AW-1:0] color_cdf(input logic p, input logic [3:0] nn, input logic [2:0] ctx);
        int base;
        case (nn)
            4'd2: base = p ? CDF_PALETTE_SIZE_2_UV_COLOR : CDF_PALETTE_SIZE_2_Y_COLOR;
            4'd3: base = p ? CDF_PALETTE_SIZE_3_UV_COLOR : CDF_PALETTE_SIZE_3_Y_COLOR;
            4'd4: base = p ? CDF_PALETTE_SIZE_4_UV_COLOR : CDF_PALETTE_SIZE_4_Y_COLOR;
            4'd5: base = p ? CDF_PALETTE_SIZE_5_UV_COLOR : CDF_PALETTE_SIZE_5_Y_COLOR;
            4'd6: base = p ? CDF_PALETTE_SIZE_6_UV_COLOR : CDF_PALETTE_SIZE_6_Y_COLOR;
            4'd7: base = p ? CDF_PALETTE_SIZE_7_UV_COLOR : CDF_PALETTE_SIZE_7_Y_COLOR;
            default: base = p ? CDF_PALETTE_SIZE_8_UV_COLOR : CDF_PALETTE_SIZE_8_Y_COLOR;
        endcase
        color_cdf = CDF_AW'(base + int'(ctx));
    endfunction

    // ---------------------------------------------------------------- cache merge candidate (combinational)
    // get_palette_cache is a sorted merge of the above and left lists with duplicates dropped; the merge
    // is done on the fly, one candidate per P_CACHE visit, so the cache never needs to be stored.
    logic [8*PW-1:0] above_cols, left_cols;
    logic [PW-1:0] above_c, left_c, cand;
    logic        have_a, have_l, cand_valid;
    logic [3:0]  n_ai, n_li;
    always_comb begin
        above_cols = pl ? a_col_u : a_col_y;
        left_cols  = pl ? l_col_u : l_col_y;
        above_c = col_at(above_cols, ai);
        left_c  = col_at(left_cols, li);
        have_a = ai < above_n;
        have_l = li < left_n;
        cand = '0; cand_valid = 1'b1; n_ai = ai; n_li = li;
        if (have_a && have_l) begin
            if (left_c < above_c) begin cand = left_c; n_li = li + 4'd1; end
            else begin cand = above_c; n_ai = ai + 4'd1; if (left_c == above_c) n_li = li + 4'd1; end
        end else if (have_a) begin cand = above_c; n_ai = ai + 4'd1; end
        else if (have_l) begin cand = left_c; n_li = li + 4'd1; end
        else cand_valid = 1'b0;
    end

    // delta-coded colour step (Y: delta + 1 and range - 1; U: as read)
    logic [PW:0] d_sum, d_new, d_rng;
    logic [3:0]  d_bits;
    always_comb begin
        d_sum = (PW+1)'(wc[3'(idx - 4'd1)]) + (PW+1)'(lit_val) + (pl ? (PW+1)'(0) : (PW+1)'(1));
        d_new = (d_sum > (PW+1)'(maxv)) ? (PW+1)'(maxv) : d_sum;
        d_rng = ((PW+1)'(1) << bd) - d_new - (pl ? (PW+1)'(0) : (PW+1)'(1));
        d_bits = ceil_log2(d_rng);
    end
    // v colour step: prev +/- vdelta with wrap-around modulo (1 << bd); sign bit = lit_val[0] in P_V_SIGN_W
    logic signed [PW+1:0] v_val;
    logic [PW-1:0] v_wrapped;
    always_comb begin
        v_val = $signed({2'b0, wc[3'(idx - 4'd1)]}) + (lit_val[0] ? -$signed({2'b0, vdelta}) : $signed({2'b0, vdelta}));
        if (v_val < 0) v_wrapped = PW'(v_val + $signed({2'b0, maxv}) + (PW+2)'(1));
        else if (v_val > $signed({2'b0, maxv})) v_wrapped = PW'(v_val - $signed({2'b0, maxv}) - (PW+2)'(1));
        else v_wrapped = PW'(v_val);
    end

    // token context (get_palette_color_context, rtl/pal_ctx.sv), two steps ahead of the symbol that uses it (K60-183,
    // docs/chip-clock.md; a single step, from the diagonal buffers through the context into cc_r in one clock, was the
    // decoder's longest path as a chip, 5.8 ns in Nangate45), at two clocks a colour index over the diagonals' ends too
    // (K60-211 inside a diagonal, K60-231 across them; the ends had taken three clocks more):
    //   1. nb_* : the three neighbours of the pixel after the one requested, taken in the clock of the request (adv) out
    //             of the diagonal buffers. That pixel (n2) is one or two behind the last one decoded. On the diagonal
    //             being decoded its neighbours are in d1 / d2; as one of the next diagonal (ahead) they are in dcur / d1,
    //             and one of them may be the pixel arriving in this very clock (pix_val, past the buffer).
    //             Only where a diagonal has two pixels and the next starts below row 0 is the left neighbour of its first
    //             pixel the pixel now requested: before every plane's last pixel (planes are 4 x 4 at least). nb_lfix
    //             marks that; the pixel goes into nb_lv when its symbol arrives and the next request waits for it (T_CTX).
    //   2. cc_n, cc_nx : the context and colour order of nb_* (pal_ctx, combinational), registered. nb_* is loaded in the
    //             clock of a request, cc_n follows in the next and cc_nx in the one after, which is the earliest clock the
    //             request's done can come: at a done cc_nx, and addr_nx, the CDF address made of it, are the next
    //             pixel's. So its symbol is requested in the clock of the done (pix_fast; the sequencer takes a request
    //             there) and nothing of the request is computed in that clock. cc_r is the awaited pixel's.
    //   n2_*  : follow n1_* a clock later, so they too are right from the second clock after a request on.
    logic [26:0] cc_r, cc_n, cc_nx;
    logic        pix_fast, fast_ok, lit_nx, adv;
    logic [CDF_AW-1:0] addr_nx;
    logic        nb_hl, nb_ha, nb_lfix;
    logic [2:0]  nb_lv, nb_alv, nb_av;
    logic [2:0]  pix_val;
    logic        d_par, n1_par, n2_par, ahead;           // a diagonal's index, modulo 2: dcur's, n1's, n2's
    logic        n1_last, hn_v;
    logic [5:0]  hn_r, hn_j;                             // the first pixel of the diagonal after n1's
    pal_ctx u_ctx (.has_l(nb_hl), .has_a(nb_ha), .lv(nb_lv), .alv(nb_alv), .av(nb_av), .cc(cc_n));
    always_comb begin
        n1_last = (n1_r == hl) || (n1_j == 6'd0);
        hn_v = !(h_r == hl && h_j == wl);
        hn_r = (h_j == wl) ? h_r + 6'd1 : h_r;           // along row 0, then down the last column
        hn_j = (h_j == wl) ? h_j : h_j + 6'd1;
        ahead = n2_par ^ d_par;
    end
    always_ff @(posedge clk) begin
        wl <= 6'(tw - 7'd1); hl <= 6'(th - 7'd1);
        cc_nx   <= cc_n;
        addr_nx <= color_cdf(pl, n, cc_n[26:24]);
        fast_ok <= n1_v && !nb_lfix;
        n2_v    <= n1_v && (!n1_last || hn_v);
        n2_new  <= n1_last;
        n2_par  <= n1_par ^ n1_last;
        n2_r    <= n1_last ? hn_r : n1_r + 6'd1;
        n2_j    <= n1_last ? hn_j : n1_j - 6'd1;
        n2_l    <= n1_last ? hn_j - 6'd1 : n1_j - 6'd2;
        n2_lfix <= n1_last && (hn_j != 6'd0) && (hn_j - 6'd1 == n1_j);
    end
    always_comb pix_val = cc_r[3 * sq_sym[2:0] +: 3];
    assign lit_nx = (st == P_LIT_W) && (lit_n[3:1] != 3'd0);       // more bits of the literal: the next asked for as one arrives
    assign sq_nx = ((st == T_PIX_W) && fast_ok) || lit_nx;
    assign pix_fast = sq_done && (st == T_PIX_W) && fast_ok;
    assign adv = pix_fast || (st == T_PIX);
    // the neighbours of n2 as the buffers stand in this clock
    logic [2:0]  v_l, v_a, v_al;
    always_comb begin
        v_l  = !ahead ? d1[n2_l] : (st == T_PIX_W && n2_l == c_j) ? pix_val : dcur[n2_l];
        v_a  = !ahead ? d1[n2_j] : (st == T_PIX_W && n2_j == c_j) ? pix_val : dcur[n2_j];
        v_al = !ahead ? d2[n2_l] : d1[n2_l];
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst) begin
        if (st == T_NS && (tw < 7'd4 || th < 7'd4)) $fatal(1, "pal_syntax: a plane of %0d x %0d", tw, th);
        if (sq_done && st == T_PIX_W && fast_ok != (n1_v && !nb_lfix)) $fatal(1, "pal_syntax: an index in the first clock of its wait");
    end
`endif
    // read_ns(n) parameters
    logic [3:0] ns_w_c;
    always_comb ns_w_c = (n >= 4'd8) ? 4'd4 : (n >= 4'd4) ? 4'd3 : 4'd2;   // FloorLog2(n) + 1

    // ---------------------------------------------------------------- symbol requests
    always_comb begin
        sq_go = 1'b0; sq_addr = '0; sq_n = 4'd1; sq_kind = 2'd0;
        case (st)
            P_HAS: begin
                sq_go = 1'b1; sq_n = 4'd1;
                if (!pl) sq_addr = CDF_AW'(CDF_PALETTE_Y_MODE + int'(bsize_ctx(bs)) * CDF_PALETTE_Y_MODE_S0
                                          + ((avail_u && a_pal_y != 4'd0) ? 1 : 0) + ((avail_l && l_pal_y != 4'd0) ? 1 : 0));
                else sq_addr = CDF_AW'(CDF_PALETTE_UV_MODE + ((pal_y != 4'd0) ? 1 : 0));
            end
            P_SIZE: begin
                sq_go = 1'b1; sq_n = 4'd6;
                sq_addr = pl ? CDF_AW'(CDF_PALETTE_UV_SIZE + int'(bsize_ctx(bs))) : CDF_AW'(CDF_PALETTE_Y_SIZE + int'(bsize_ctx(bs)));
            end
            T_PIX: begin sq_go = 1'b1; sq_addr = color_cdf(pl, n, cc_r[26:24]); sq_n = n - 4'd1; end
            T_PIX_W: begin sq_addr = addr_nx; sq_n = n - 4'd1; end      // sq_nx
            P_LIT: if (lit_n != 4'd0) begin sq_go = 1'b1; sq_kind = 2'd2; end
            P_LIT_W: sq_kind = 2'd2;                                    // sq_nx
            default: ;
        endcase
    end

    // ---------------------------------------------------------------- map read port
    // offscreen positions read the last onscreen column / row (the spec's ColorMap replication)
    logic [5:0] pm_xc, pm_yc;
    always_comb begin
        pm_xc = (7'(pm_x) >= tw_p[pm_slot][pm_plane]) ? 6'(tw_p[pm_slot][pm_plane] - 7'd1) : pm_x;
        pm_yc = (7'(pm_y) >= th_p[pm_slot][pm_plane]) ? 6'(th_p[pm_slot][pm_plane] - 7'd1) : pm_y;
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) pm_idx <= px_pkg::sram_clash(cm_we && {mslot, pl, cm_addr} == {pm_slot, pm_plane, pm_yc, pm_xc}) ? ~cmap[{pm_slot, pm_plane, pm_yc, pm_xc}] : cmap[{pm_slot, pm_plane, pm_yc, pm_xc}];
`else
    always_ff @(posedge clk) pm_idx <= cmap[{pm_slot, pm_plane, pm_yc, pm_xc}];
`endif
    // colour-map write: the first colour (index 0) from the literal states, then one pixel per diagonal step
    always_comb begin
        logic [3:0] v;
        v = (ns_v << 1) - ns_m + lit_val[3:0];
        cm_we = 1'b0; cm_addr = 12'd0; cm_data = lit_val[2:0];
        case (st)
            T_NS_W:   begin cm_we = (lit_val[3:0] < ns_m); cm_data = lit_val[2:0]; end
            T_NS_X_W: begin cm_we = 1'b1; cm_data = v[2:0]; end
            T_PIX_W:  begin cm_we = sq_done; cm_addr = {c_r, c_j}; cm_data = pix_val; end
            default: ;
        endcase
    end

    // ---------------------------------------------------------------- FSM
    always_ff @(posedge clk) begin
        done_mi <= 1'b0; done_tok <= 1'b0;
        if (rst) begin
            st <= P_IDLE; pal_y <= 4'd0; pal_uv <= 4'd0;
        end else begin
            if (clr) begin pal_y <= 4'd0; pal_uv <= 4'd0; end
            case (st)
                P_IDLE: begin
                    bd <= hdr.bit_depth; maxv <= PW'((PW+1)'(1) << hdr.bit_depth) - PW'(1);
                    if (start_mi) begin
                        pal_y <= 4'd0; pal_uv <= 4'd0; pl <= 1'b0;
                        st <= (ymode == DC_PRED) ? P_HAS : P_UV_CHK;
                    end else if (start_tok) begin
                        pl <= (pal_y != 4'd0) ? 1'b0 : 1'b1;
                        st <= T_START;
                    end
                end
                // ---- palette_mode_info: has / size
                P_HAS: st <= P_HAS_W;
                P_HAS_W: if (sq_done) st <= sq_sym[0] ? P_SIZE : (pl ? P_DONE_MI : P_UV_CHK);
                P_SIZE: st <= P_SIZE_W;
                P_SIZE_W: if (sq_done) begin
                    n <= sq_sym + 4'd2;
                    if (pl) pal_uv <= sq_sym + 4'd2; else pal_y <= sq_sym + 4'd2;
                    // get_palette_cache: above colours only inside the same 64x64 ((MiRow * 4) % 64 != 0), left if AvailL
                    above_n <= (br[3:0] != 4'd0) ? (pl ? a_pal_uv : a_pal_y) : 4'd0;
                    left_n  <= avail_l ? (pl ? l_pal_uv : l_pal_y) : 4'd0;
                    ai <= 4'd0; li <= 4'd0; idx <= 4'd0; have_last <= 1'b0;
                    for (int k = 0; k < 8; k++) wc[k] <= '1;
                    st <= P_CACHE;
                end
                // ---- cache colours
                P_CACHE: begin
                    if (idx >= n || !cand_valid) st <= P_LIT_COL;
                    else begin
                        ai <= n_ai; li <= n_li;
                        if (!have_last || cand != last) begin
                            last <= cand; have_last <= 1'b1;
                            lit_n <= 4'd1; lit_val <= '0; lit_ret <= P_CACHE_BIT_W; st <= P_LIT;
                        end
                    end
                end
                P_CACHE_BIT_W: begin
                    if (lit_val[0]) begin wc[idx[2:0]] <= last; idx <= idx + 4'd1; end
                    st <= P_CACHE;
                end
                // ---- explicit + delta colours
                P_LIT_COL: begin
                    if (idx < n) begin lit_n <= bd; lit_val <= '0; lit_ret <= P_LIT_COL_W; st <= P_LIT; end
                    else st <= P_SORT;
                end
                P_LIT_COL_W: begin wc[idx[2:0]] <= lit_val; idx <= idx + 4'd1; st <= P_EXTRA; end
                P_EXTRA: begin
                    if (idx < n) begin lit_n <= 4'd2; lit_val <= '0; lit_ret <= P_EXTRA_W; st <= P_LIT; end
                    else st <= P_SORT;
                end
                P_EXTRA_W: begin pbits <= bd - 4'd3 + lit_val[3:0]; st <= P_DELTA; end
                P_DELTA: begin
                    if (idx < n) begin lit_n <= pbits; lit_val <= '0; lit_ret <= P_DELTA_W; st <= P_LIT; end
                    else st <= P_SORT;
                end
                P_DELTA_W: begin
                    wc[idx[2:0]] <= d_new[PW-1:0]; idx <= idx + 4'd1;
                    pbits <= (d_bits < pbits) ? d_bits : pbits;
                    st <= P_DELTA;
                end
                // Sorting the eight colours is an 8-round compare-exchange network, split over two states (24 logic
                // levels in one cycle was -0.56 ns at 80 MHz, 2026-10-17): the first four rounds go back into the
                // working colours, the last four into the plane's list. Sorting is pointwise over the network, so the
                // split changes no result; the V colours overwrite the working array from index 0 afterwards.
                P_SORT: begin
                    begin
                        logic [8*PW-1:0] packed_wc, half;
                        for (int k = 0; k < 8; k++) packed_wc[PW * k +: PW] = wc[k];
                        half = sort8_rounds(packed_wc, 0, 4);
                        for (int k = 0; k < 8; k++) wc[k] <= half[PW * k +: PW];
                    end
                    st <= P_SORT2;
                end
                P_SORT2: begin
                    begin
                        logic [8*PW-1:0] packed_wc;
                        for (int k = 0; k < 8; k++) packed_wc[PW * k +: PW] = wc[k];
                        if (pl) col_u <= sort8_rounds(packed_wc, 4, 8); else col_y <= sort8_rounds(packed_wc, 4, 8);
                    end
                    st <= pl ? P_V_DE : P_UV_CHK;
                end
                P_UV_CHK: begin
                    pl <= 1'b1;
                    if (hc && uvmode == DC_PRED) st <= P_HAS;
                    else st <= P_DONE_MI;
                end
                // ---- v colours
                P_V_DE: begin lit_n <= 4'd1; lit_val <= '0; lit_ret <= P_V_DE_W; st <= P_LIT; idx <= 4'd0; end
                P_V_DE_W: begin
                    if (lit_val[0]) begin lit_n <= 4'd2; lit_val <= '0; lit_ret <= P_V_EXTRA_W; st <= P_LIT; end
                    else st <= P_V_LIT;
                end
                P_V_EXTRA_W: begin pbits <= bd - 4'd4 + lit_val[3:0]; lit_n <= bd; lit_val <= '0; lit_ret <= P_V0_W; st <= P_LIT; end
                P_V0_W: begin wc[0] <= lit_val; idx <= 4'd1; st <= P_V_DELTA; end
                P_V_DELTA: begin
                    if (idx < n) begin lit_n <= pbits; lit_val <= '0; lit_ret <= P_V_DELTA_W; st <= P_LIT; end
                    else st <= P_DONE_MI;
                end
                P_V_DELTA_W: begin
                    vdelta <= lit_val;
                    if (lit_val != '0) begin lit_n <= 4'd1; lit_val <= '0; lit_ret <= P_V_SIGN_W; st <= P_LIT; end
                    else begin wc[idx[2:0]] <= wc[3'(idx - 4'd1)]; idx <= idx + 4'd1; st <= P_V_DELTA; end
                end
                P_V_SIGN_W: begin wc[idx[2:0]] <= v_wrapped; idx <= idx + 4'd1; st <= P_V_DELTA; end
                P_V_LIT: begin
                    if (idx < n) begin lit_n <= bd; lit_val <= '0; lit_ret <= P_V_LIT_W; st <= P_LIT; end
                    else st <= P_DONE_MI;
                end
                P_V_LIT_W: begin wc[idx[2:0]] <= lit_val; idx <= idx + 4'd1; st <= P_V_LIT; end
                P_DONE_MI: begin
                    if (pl) for (int k = 0; k < 8; k++) col_v[PW * k +: PW] <= wc[k];
                    done_mi <= 1'b1; st <= P_IDLE;
                end
                // ---- palette_tokens
                T_START: begin
                    // palette_tokens dims: chroma is subsampled, and a chroma block narrower / shorter than 4
                    // (a 4xN / Nx4 block in 4:2:0 or 4:2:2) is widened by 2 (spec: blockWidth += 2, onscreenWidth += 2)
                    n <= pl ? pal_uv : pal_y;
                    tw <= pl ? 7'(os_w >> hdr.ssx) + ((hdr.ssx && blk_w(bs) == 8'd4) ? 7'd2 : 7'd0) : 7'(os_w);
                    th <= pl ? 7'(os_h >> hdr.ssy) + ((hdr.ssy && blk_h(bs) == 8'd4) ? 7'd2 : 7'd0) : 7'(os_h);
                    tw_p[mslot][pl] <= pl ? 7'(os_w >> hdr.ssx) + ((hdr.ssx && blk_w(bs) == 8'd4) ? 7'd2 : 7'd0) : 7'(os_w);
                    th_p[mslot][pl] <= pl ? 7'(os_h >> hdr.ssy) + ((hdr.ssy && blk_h(bs) == 8'd4) ? 7'd2 : 7'd0) : 7'(os_h);
                    st <= T_NS;
                end
                T_NS: begin
                    // color_index_map_y/uv = read_ns(n): w = FloorLog2(n) + 1, m = (1 << w) - n, v = L(w - 1)
                    ns_m <= 4'((5'd1 << ns_w_c) - 5'(n));
                    lit_n <= ns_w_c - 4'd1; lit_val <= '0; lit_ret <= T_NS_W; st <= P_LIT;
                end
                T_NS_W: begin
                    ns_v <= lit_val[3:0];
                    n1_v <= 1'b1; n1_r <= 6'd0; n1_j <= 6'd1; n1_par <= 1'b1; h_r <= 6'd0; h_j <= 6'd1; d_par <= 1'b1;
                    c_last <= 1'b0;
                    if (lit_val[3:0] < ns_m) begin
                        d1[0] <= lit_val[2:0]; dcur[0] <= lit_val[2:0];        // (cmap[0] written through cm_*)
                        // diagonal 1's first pixel is (0, 1): this one is its left neighbour, and there is no other
                        nb_lv <= lit_val[2:0]; nb_av <= 3'd0; nb_alv <= 3'd0; nb_hl <= 1'b1; nb_ha <= 1'b0; nb_lfix <= 1'b0;
                        st <= T_CTX;
                    end else begin lit_n <= 4'd1; lit_val <= '0; lit_ret <= T_NS_X_W; st <= P_LIT; end
                end
                T_NS_X_W: begin
                    begin
                        logic [3:0] v;
                        v = (ns_v << 1) - ns_m + lit_val[3:0];
                        d1[0] <= v[2:0]; dcur[0] <= v[2:0];
                        nb_lv <= v[2:0]; nb_av <= 3'd0; nb_alv <= 3'd0; nb_hl <= 1'b1; nb_ha <= 1'b0; nb_lfix <= 1'b0;   // as in T_NS_W
                    end
                    st <= T_CTX;
                end
                // for i in 1 .. onscreenHeight + onscreenWidth - 2: j from min(i, W-1) down to max(0, i-H+1)
                T_CTX: begin cc_r <= cc_n; st <= T_PIX; end                    // nb_* is n1's
                T_PIX: st <= T_PIX_W;                                          // n1 requested (adv)
                T_PIX_W: if (sq_done) begin
                    dcur[c_j] <= pix_val;
                    if (c_last) begin
                        for (int k = 0; k < 64; k++) begin
                            d2[k] <= d1[k];
                            d1[k] <= (6'(k) == c_j) ? pix_val : dcur[k];
                        end
                        d_par <= !d_par;
                    end
                    if (pix_fast) cc_r <= cc_nx;                               // n1 requested in this clock (adv)
                    else if (n1_v) begin nb_lv <= pix_val; st <= T_CTX; end    // nb_lfix: n1's left neighbour was this pixel
                    else st <= T_NEXT_PLANE;
                end
                T_NEXT_PLANE: begin
                    if (!pl && pal_uv != 4'd0) begin pl <= 1'b1; st <= T_START; end
                    else st <= T_DONE;
                end
                T_DONE: begin done_tok <= 1'b1; st <= P_IDLE; end
                // ---- literal reader: lit_n equiprobable bools, MSB first
                P_LIT: begin
                    if (lit_n == 4'd0) st <= lit_ret;
                    else st <= P_LIT_W;
                end
                P_LIT_W: if (sq_done) begin                                    // two clocks a bit (lit_nx)
                    lit_val <= {lit_val[PW-2:0], sq_sym[0]};
                    lit_n <= lit_n - 4'd1;
                    if (!lit_nx) st <= lit_ret;
                end
                default: st <= P_IDLE;
            endcase
            // ---- a colour index is requested: n1 is the awaited pixel from now on, and n2's neighbours are taken
            if (adv) begin
                c_r <= n1_r; c_j <= n1_j; c_last <= n1_last;
                n1_v <= n2_v; n1_r <= n2_r; n1_j <= n2_j; n1_par <= n2_par;
                if (n2_new) begin h_r <= n2_r; h_j <= n2_j; end
                nb_hl <= (n2_j != 6'd0); nb_ha <= (n2_r != 6'd0);
                nb_lv <= v_l; nb_av <= v_a; nb_alv <= v_al;
                nb_lfix <= n2_v && n2_lfix;
            end
        end
    end
endmodule
