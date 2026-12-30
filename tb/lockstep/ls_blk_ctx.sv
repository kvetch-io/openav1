// blk_ctx with the last segment ids of the superblock row above in a memory with a registered read (K60-292) beside the one that kept them in
// flip-flops (blk_ctx_ref), and both beside a map of the segment ids. Pictures of random size, tiles and superblock size, one after another
// without a reset, segmentation on and off; blocks from a random walk of the partition tree. From nb_valid on every output of the query is compared;
// the ids as their readers see them: above with nb_valid, above-left a clock later, left two (the reference has the first two a clock early).
// The next query comes 0 to 3 clocks after a block's write or the end of a superblock row, so it has to wait for the copy.
//   tools/lockstep.sh blk_ctx 8fab5b5
module ls_blk_ctx;
    import px_pkg::*;
    import syn_pkg::*;
    int seed, clocks, checks = 0, prev_u = 0, prev_ul = 0, other_word = 0, waited = 0, copy_wait = 0, frames = 0, on_again = 0, resized = 0, tiles = 0, top_tile = 0, now = 0;
    logic clk = 0; always #5 clk = ~clk;
    always @(posedge clk) now++;
    logic rst = 1, ssx = 1, ssy = 1, mono = 0, sb128 = 0, clear_above = 0, clear_left = 0, sbrow_end = 0, seg_en = 0, blk_req = 0, blk_same = 0, blk_we = 0;
    logic [MIW-1:0] mi_cols = 16, mi_rows = 16, cs = 0, ce = 16, rs = 0, re = 16, blk_r = 0, blk_c = 0;
    logic [4:0] blk_bsize = 0, w_txsz = 0; logic [3:0] w_ymode = 0, w_pal_y = 0, w_pal_uv = 0; logic w_skip = 0, w_is_inter = 0, w_vartx = 0; logic [2:0] w_seg = 0;
    logic [159:0] w_col = 0, w_row = 0; logic [8*PW-1:0] w_cy = 0, w_cu = 0;
    typedef struct packed {logic nb_valid, busy, au, al, hc, auc, alc; logic [3:0] am, lm; logic as, ls; logic [4:0] ab, lb, at, lt; logic ai, li; logic [16*24*2-1:0] ar, lr;
        logic [3:0] apy, lpy, apu, lpu; logic [8*PW-1:0] acy, lcy, acu, lcu;} out_t;
    out_t o [2]; logic [3:0] ul [2], u [2], l [2];
`define CTX(M, N, K) M N (.clk, .rst, .mi_cols, .mi_rows, .mi_col_start(cs), .mi_col_end(ce), .mi_row_start(rs), .mi_row_end(re), .ssx, .ssy, .mono, .sb128, \
        .clear_above, .clear_left, .sbrow_end, .seg_en, .blk_req, .blk_same, .blk_r, .blk_c, .blk_bsize, .nb_valid(o[K].nb_valid), \
        .avail_u(o[K].au), .avail_l(o[K].al), .has_chroma(o[K].hc), .avail_u_chroma(o[K].auc), .avail_l_chroma(o[K].alc), .a_ymode(o[K].am), .l_ymode(o[K].lm), \
        .a_skip(o[K].as), .l_skip(o[K].ls), .a_misize(o[K].ab), .l_misize(o[K].lb), .a_txsz(o[K].at), .l_txsz(o[K].lt), .a_is_inter(o[K].ai), .l_is_inter(o[K].li), \
        .a_recs(o[K].ar), .l_recs(o[K].lr), .a_pal_y(o[K].apy), .l_pal_y(o[K].lpy), .a_pal_uv(o[K].apu), .l_pal_uv(o[K].lpu), .seg_ul(ul[K]), .seg_u(u[K]), .seg_l(l[K]), \
        .a_col_y(o[K].acy), .l_col_y(o[K].lcy), .a_col_u(o[K].acu), .l_col_u(o[K].lcu), .blk_we, .w_ymode, .w_skip, .w_seg, .w_txsz, .w_is_inter, .w_vartx, \
        .w_txsz_col(w_col), .w_txsz_row(w_row), .w_pal_y, .w_pal_uv, .w_col_y(w_cy), .w_col_u(w_cu), .wbusy(o[K].busy), .tx_req(1'b0), .tx_plane(2'd0), .tx_x4('0), .tx_y4('0), \
        .tx_sz('0), .tx_bsize('0), .tx_valid(), .az_ctx(), .dcs_ctx(), .tx_take(1'b0), .tx_we(1'b0), .w_cul('0), .w_dccat('0), .rbc_we(1'b0));
    `CTX(blk_ctx, u_new, 0)
    `CTX(blk_ctx_ref, u_ref, 1)
    logic [2:0] map [512][1024];
    task automatic step(); @(posedge clk); #1; endtask
    function automatic int rnd(input int n); return int'($urandom % n); endfunction
    function automatic logic [3:0] id(input int r, input int c); return (r >= int'(rs) && c >= int'(cs)) ? {1'b0, map[r][c]} : 4'hF; endfunction
    task automatic same(input string w, input logic [3:0] v [2], input logic [3:0] want, input int r, input int c);
        if (!seg_en) return;                   // nobody reads them, none are written
        if (v[0] !== want || v[1] !== want) $fatal(1, "frame %0d block (%0d, %0d): %s %h, reference %h, the map has %h", frames, r, c, w, v[0], v[1], want);
        checks++;
    endtask
    task automatic query(input int r, input int c, input int bs);
        int t0; int m;
        m = sb128 ? 31 : 15;
        blk_req = 1; blk_same = 0; blk_r = MIW'(r); blk_c = MIW'(c); blk_bsize = 5'(bs); step(); blk_req = 0; t0 = now;
        while (!o[0].nb_valid) begin if (o[1].nb_valid) $fatal(1, "nb_valid late"); step(); end
        if (now - t0 > 2) waited++;
        if (now - t0 > 40) copy_wait++;            // the copy takes 128 clocks, a block's write at most 64 more than its own
        if (o[0] !== o[1]) $fatal(1, "frame %0d block (%0d, %0d): an answer differs", frames, r, c);
        same("above", u, id(r - 1, c), r, c); step();
        if ((o[0] ^ o[1]) !== '0) $fatal(1, "frame %0d block (%0d, %0d): an answer differs a clock later", frames, r, c);
        same("above", u, id(r - 1, c), r, c); same("above-left", ul, id(r - 1, c - 1), r, c); step();
        same("above", u, id(r - 1, c), r, c); same("above-left", ul, id(r - 1, c - 1), r, c); same("left", l, id(r, c - 1), r, c);
        if (seg_en && (r & m) == 0) begin
            if (r > int'(rs)) prev_u++; else top_tile++;
            if (r > int'(rs) && c > int'(cs)) begin prev_ul++; if (c % 16 == 0) other_word++; end
        end
    endtask
    function automatic int size_of(input int w, input int h);
        for (int b = 0; b < 22; b++) if (int'(blk_tables_pkg::num4x4w(5'(b))) == w && int'(blk_tables_pkg::num4x4h(5'(b))) == h) return b;
        $fatal(1, "no block of %0d x %0d", w, h);
    endfunction
    task automatic block(input int r, input int c, input int w, input int h);
        if (r >= int'(re) || c >= int'(ce)) return;
        query(r, c, size_of(w, h)); repeat (rnd(4)) step();
        blk_we = 1; w_seg = 3'($urandom); w_ymode = 4'($urandom); w_skip = 1'($urandom); w_txsz = 5'(rnd(19)); w_is_inter = 1'($urandom); w_vartx = 1'($urandom);
        w_col = {5{$urandom}}; w_row = {5{$urandom}}; w_pal_y = (w <= 16 && h <= 16 && rnd(3) == 0) ? 4'(2 + rnd(7)) : 4'd0; w_pal_uv = 0; w_cy = {3{$urandom}}; w_cu = {3{$urandom}};
        step(); blk_we = 0;
        for (int y = r; y < r + h && y < int'(mi_rows); y++) for (int x = c; x < c + w && x < int'(mi_cols); x++) map[y][x] = w_seg;
        repeat (rnd(4)) step();
    endtask
    task automatic walk(input int r, input int c, input int n);
        if (r >= int'(re) || c >= int'(ce)) return;
        if (n > 1 && (rnd(4) != 0 || r + n / 2 >= int'(re) || c + n / 2 >= int'(ce)) && (n > 4 || rnd(3) == 0)) begin
            for (int k = 0; k < 4; k++) walk(r + (k / 2) * (n / 2), c + (k % 2) * (n / 2), n / 2);
        end else if (n > 1 && rnd(3) == 0) begin block(r, c, n, n / 2); block(r + n / 2, c, n, n / 2);
        end else if (n > 1 && rnd(2) == 0) begin block(r, c, n / 2, n); block(r, c + n / 2, n / 2, n);
        end else block(r, c, n, n);
    endtask
    initial begin
        int n, tw, th; logic was_off;
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        if (!$value$plusargs("clocks=%d", clocks)) clocks = 2000000;
        void'($urandom(seed)); was_off = 0;
        repeat (4) step(); rst = 0; step();
        while (now < clocks) begin
            // a picture: another size four times in five, segmentation on in two of three
            if (rnd(5) != 0) begin
                mi_cols = MIW'(2 * (1 + rnd((rnd(6) == 0) ? 512 : 80))); mi_rows = MIW'(2 * (1 + rnd(64))); if (frames > 0) resized++;
            end
            sb128 = 1'($urandom); seg_en = (rnd(3) != 0); if (seg_en && was_off) on_again++;
            was_off = !seg_en; n = sb128 ? 32 : 16; mono = (rnd(8) == 0);
            tw = n * (1 + rnd(4)) * (1 + int'(mi_cols) / 256); th = n * (1 + rnd(4));
            for (int tr = 0; tr < int'(mi_rows); tr += th) for (int tc = 0; tc < int'(mi_cols); tc += tw) begin
                while (o[0].busy) step();
                rs = MIW'(tr); re = MIW'((tr + th < int'(mi_rows)) ? tr + th : int'(mi_rows)); cs = MIW'(tc); ce = MIW'((tc + tw < int'(mi_cols)) ? tc + tw : int'(mi_cols));
                clear_above = 1; step(); clear_above = 0; tiles++;
                for (int r = tr; r < int'(re); r += n) begin
                    clear_left = 1; step(); clear_left = 0;
                    for (int c = tc; c < int'(ce); c += n) walk(r, c, n);
                    sbrow_end = 1; step(); sbrow_end = 0; repeat (rnd(4)) step();
                end
            end
            frames++;
        end
        if (prev_u == 0 || prev_ul == 0 || other_word == 0 || copy_wait == 0 || on_again == 0 || resized == 0) $fatal(1, "a case is missing");
        $display("LOCKSTEP OK: blk_ctx: %0d ids compared, from seg_prev %0d above and %0d above-left (%0d in the word before), %0d at a tile's top, %0d queries waited, %0d of them for the copy; %0d frames, %0d of another size, %0d with segmentation on again, %0d tiles, seed %0d",
                 checks, prev_u, prev_ul, other_word, top_tile, waited, copy_wait, frames, resized, on_again, tiles, seed);
        $finish;
    end
endmodule
