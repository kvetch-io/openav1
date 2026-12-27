// Simulation only (COL_SHADOW=1 in tb/runner.py): step A of docs/column-chain.md section 6 (K60-257). A shadow of the filter chain by
// superblock columns and of its flush by strips, clocked beside the decoder, whose own chain still goes by rows. Reconstruction is
// the real one: its events and writes drive the shadow, and the shadow's holds stop it (dec_top col_hold_sb / col_hold_nb), so the
// pictures must stay exact while the new occupancy rules are at work.
//   rules    Rn superblocks complete (the marker), Rd read by the slowest plane, out columns a plane, Fl superblock columns read by the
//            flush, Dn answered by DRAM; the holds of section 4
//   checks   two stores of D and F slots kept apart from the rules: who owns a slot and whether he has been read. A write into a
//            slot still wanted, a write to a superblock the chain has begun, a write to one marked complete, and a standstill are $fatal
//   counts   clocks in which the chain and reconstruction read the same bank of the row store, with 2 and 4 banks by slot
// Plusargs: cs_d, cs_f slots of 128 (10, 11; four times as many of 64; cs_ds, cs_fs: slots as they are), cs_k strip in luma samples (512), cs_kl strip in the last band (256), cs_need columns of 4x4 a
// stage needs to the right before it can send (7), cs_lag the most in flight (19), cs_slow n of 16 of the 64-sample units take 20 times
// as long, cs_lat DRAM answer (200 to 2 x that), cs_free the shadow does not hold (counts only), cs_seed; faults: cs_fault = 1 the marker comes with the next
// superblock's first early block, 2 one slot too many given before the filters, 3 the same behind them, 4 the early take is not held
/* verilator lint_off BLKSEQ */
/* verilator lint_off WIDTH */
module col_shadow #(parameter int NBQ = 2) (
    input logic clk, rst, frame_start, frame_done, tile_done, sb128, mono, ibc, ssx, ssy, input logic [15:0] mi_rows, mi_cols, up_w,
    input logic ev_sb, sb_take, input logic [15:0] sb_r, sb_c,
    input logic nb_v, input logic [15:0] nb_r, nb_c, input logic nb_ack, blk_take, input logic [7:0] nb_slot, input logic ready [0:NBQ-1], input logic mi_busy,
    input logic [4:0] we, input logic [4:0][1:0] wp, input logic [4:0][15:0] wx, wy,
    input logic bi_we, input logic [15:0] bi_r, bi_c, input logic ti_we, input logic [15:0] ti_r, ti_c, input logic [1:0] ti_p,
    input logic rc_re, input logic [1:0] rc_p, input logic [15:0] rc_x, rc_y,
    output logic hold_sb, hold_nb
);
    localparam int MXS = 4096;
    logic act, hdr_ok, hq; int lowq, limq;                   // hq, lowq, limq: what the holds see, set with the clock like any register
    int cs_ds, cs_fs, cs_d, cs_f, cs_k, cs_kl, cs_need, cs_lag, cs_slow, cs_lat, cs_fault, cs_seed; logic cs_free;
    int unsigned rng;
    function automatic int rnd(input int n); rng = rng ^ (rng << 13); rng = rng ^ (rng >> 17); rng = rng ^ (rng << 5); return int'((rng >> 3) % n); endfunction
    initial begin
        if (!$value$plusargs("cs_d=%d", cs_d)) cs_d = 10;       if (!$value$plusargs("cs_f=%d", cs_f)) cs_f = 11;
        if (!$value$plusargs("cs_k=%d", cs_k)) cs_k = 512;      if (!$value$plusargs("cs_kl=%d", cs_kl)) cs_kl = 256;
        if (!$value$plusargs("cs_need=%d", cs_need)) cs_need = 7; if (!$value$plusargs("cs_lag=%d", cs_lag)) cs_lag = 19;
        if (!$value$plusargs("cs_slow=%d", cs_slow)) cs_slow = 0; if (!$value$plusargs("cs_lat=%d", cs_lat)) cs_lat = 200;
        if (!$value$plusargs("cs_fault=%d", cs_fault)) cs_fault = 0; if (!$value$plusargs("cs_seed=%d", cs_seed)) cs_seed = 1;
        if (!$value$plusargs("cs_ds=%d", cs_ds)) cs_ds = 0;   if (!$value$plusargs("cs_fs=%d", cs_fs)) cs_fs = 0;
        cs_free = $test$plusargs("cs_free"); rng = 32'h9E3779B9 ^ (cs_seed * 32'd2654435761); act = 0; hdr_ok = 0; hq = 0; lowq = 0; limq = 1 << 30;
    end
    // ---- geometry, taken at the frame's first superblock
    int sh, nc, nr, n, D, F, nU, sbw, hgt;
    int cin [3], cout [3], np;                                  // 4x4 columns of a plane read and sent
    function automatic int cdiv(input int a, input int b); return (a + b - 1) / b; endfunction
    task automatic geom();
        sh = sb128 ? 5 : 4; sbw = sb128 ? 128 : 64; nc = cdiv(int'(mi_cols), 1 << sh); nr = cdiv(int'(mi_rows), 1 << sh); n = nc * nr;
        D = (cs_ds != 0) ? cs_ds : cs_d * (sb128 ? 1 : 4); F = (cs_fs != 0) ? cs_fs : cs_f * (sb128 ? 1 : 4); nU = cdiv(int'(up_w), sbw); hgt = int'(mi_rows) * 4; np = mono ? 1 : 3;
        for (int p = 0; p < 3; p++) begin
            cin[p] = (p != 0 && ssx) ? cdiv(int'(mi_cols), 2) : int'(mi_cols); cout[p] = cdiv(int'(up_w), (p != 0 && ssx) ? 8 : 4);
        end
        hdr_ok = 1;
    endtask
    function automatic int idx(input int r4, input int c4); return (r4 >> sh) * nc + (c4 >> sh); endfunction
    // ---- the marker
    int npop, Rn; logic row_end; int tag [NBQ]; logic m1, m2;
    logic mk;                                                // superblock Rn is complete, two registers behind
    always_comb begin
        mk = (Rn < npop - 1) || (Rn < npop && row_end);
        for (int s = 0; s < NBQ; s++) if (!ready[s] && tag[s] == Rn) mk = 0;
        if (mi_busy) mk = 0;
    end
    // ---- the stores as they are: owners and what is still wanted
    int pre_own [MXS], post_own [MXS]; int first_w [MXS];
    // ---- chain
    int band, got [3], put [3], wt [3], tl; logic bend [3]; int Rd; logic slow_u [3];
    int cl_n;                                                // reads of this 4x4 column still to be made, for the bank count
    int lines;                                               // of the band, luma
    logic last, twos; int firstlast;
    // ---- flush
    int Fl, Dn, s_a, s_e, s_r, fl_t; logic fl_busy; int carry; int q_t [64], q_u [64]; int qw, qr;
    function automatic int unit_of(input int r, input int p, input int o); int x; x = (o * ((p != 0 && ssx) ? 8 : 4)) / sbw; return r * nU + x; endfunction
    // slots taken by the units Fl .. u: two each in the last band when it is higher than a slot
    function automatic int slots(input int u); int a; if (!twos || u < firstlast) return u - Fl + 1; a = (Fl > firstlast) ? Fl : firstlast; return (firstlast > Fl ? firstlast - Fl : 0) + 2 * (u - a + 1); endfunction
    int t, moved, held_sb, held_nb, wait_in, wait_room, m2b [2], m4b [2], nrc, nch, rcl, maxpre, maxpost, marked, n_early, bk2 [3], bk4 [3]; logic chrd [3]; int frames;
    initial frames = 0;
    task automatic wrote(input int r4, input int c4, input int k);
        int i, s;
        if (!hdr_ok || r4 >= int'(mi_rows) || c4 >= int'(mi_cols)) return;
        i = idx(r4, c4); s = i % D;
        if (i < Rn) $fatal(1, "col_shadow: MARKER EARLY: superblock %0d written (%0d) at %0d after it was marked complete (Rn %0d, starts %0d)", i, k, t, Rn, npop);
        if (pre_own[s] != i) begin
            if (pre_own[s] >= 0 && pre_own[s] >= Rd) $fatal(1, "col_shadow: OVERWRITE BEFORE THE FILTERS: superblock %0d takes the slot of %0d, the chain has read %0d", i, pre_own[s], Rd);
            if (i >= Rd + D) $fatal(1, "col_shadow: OVERWRITE BEFORE THE FILTERS: superblock %0d with %0d read and %0d slots", i, Rd, D);
            pre_own[s] = i; if (i - Rd + 1 > maxpre) maxpre = i - Rd + 1;
        end
    endtask
    task automatic step(); logic any; int rmin;                // one clock of the shadow
        any = 0;
        t = t + 1;
        if (rst || frame_start) begin
            act = frame_start && !rst; hdr_ok = 0; t = 0; npop = 0; Rn = 0; row_end = 0; m1 = 0; m2 = 0; band = 0; Rd = 0; tl = 0; Fl = 0; Dn = 0; s_a = 0; s_r = 0; fl_busy = 0; carry = 0; qw = 0; qr = 0; moved = 0;
            held_sb = 0; held_nb = 0; wait_in = 0; wait_room = 0; nrc = 0; nch = 0; rcl = 0; maxpre = 0; maxpost = 0; n_early = 0; cl_n = 0;
            for (int i = 0; i < 2; i++) begin m2b[i] = 0; m4b[i] = 0; end
            for (int p = 0; p < 3; p++) begin got[p] = 0; put[p] = 0; wt[p] = 0; bend[p] = 0; slow_u[p] = 0; chrd[p] = 0; bk2[p] = 0; bk4[p] = 0; end
            for (int i = 0; i < MXS; i++) begin pre_own[i] = -1; post_own[i] = -1; end
            for (int s = 0; s < NBQ; s++) tag[s] = -1;
            hq <= 0; lowq <= 0; limq <= 1 << 30;
        end else if (act) begin
            if (!hdr_ok && ev_sb) geom();
            if (hdr_ok) begin
                // the bank count uses this clock's reads, before anything moves
                if (rc_re) begin
                    automatic int ri = idx(int'(rc_y) >> (2 - ((rc_p != 0 && ssy) ? 1 : 0)), int'(rc_x) >> (2 - ((rc_p != 0 && ssx) ? 1 : 0)));
                    nrc++;
                    if (ri == npop - 1 || ri == npop || ri == npop - 2) begin
                        automatic int lf = (ri < npop - 1) ? 1 : 0; rcl += lf;   // 1: a sample left of the superblock (a copy of that column would answer it)
                        if (chrd[rc_p] && bk2[rc_p] == (ri % D) % 2) m2b[lf]++;
                        if (chrd[rc_p] && bk4[rc_p] == (ri % D) % 4) m4b[lf]++;
                    end
                end
                for (int p = 0; p < 3; p++) chrd[p] = 0;
                // ---- reconstruction's events
                for (int i = 0; i < 5; i++) if (we[i]) wrote(int'(wy[i]) >> (2 - ((wp[i] != 0 && ssy) ? 1 : 0)), int'(wx[i]) >> (2 - ((wp[i] != 0 && ssx) ? 1 : 0)), int'(wp[i]));
                if (bi_we) wrote(int'(bi_r), int'(bi_c), 3);
                if (ti_we) wrote(int'(ti_r) << ((ti_p != 0 && ssy) ? 1 : 0), int'(ti_c) << ((ti_p != 0 && ssx) ? 1 : 0), 4);
                if (sb_take) begin
                    if (idx(sb_r, sb_c) != npop) $fatal(1, "col_shadow: superblock %0d started, %0d expected (raster order)", idx(sb_r, sb_c), npop);
                    npop++; row_end = 0;
                end
                if (blk_take) tag[nb_slot] = idx(nb_r, nb_c);
                if (nb_ack) n_early++;
                if (tile_done) row_end = 1;
                if (cs_fault == 1 && nb_ack && Rn == npop - 1) begin Rn++; any = 1; m1 = 0; m2 = 0; end
                else if (m2 && mk) begin Rn++; any = 1; m1 = 0; m2 = 0; end
                else begin m2 = m1 && mk; m1 = mk; end
                // ---- the chain: a band, its planes column by column
                if (band < nr) begin
                    last = (band == nr - 1); twos = 0; firstlast = (nr - 1) * nU;
                    twos = (hgt - ((nr - 1) * sbw - ((nr > 1 && !ibc) ? 19 : 0))) > sbw;
                    lines = (hgt - band * sbw < sbw) ? hgt - band * sbw : sbw;
                    if (tl > 0) begin tl--; any = 1; if (tl == 0) begin band++; for (int p = 0; p < 3; p++) begin got[p] = 0; put[p] = 0; wt[p] = 0; end end end
                    else for (int p = 0; p < np; p++) begin
                        automatic int cs = sh - ((p != 0 && ssx) ? 1 : 0), ln = (p != 0 && ssy) ? lines / 2 : lines;
                        automatic int cost = (ln * 3 + 3) / 4;
                        if (wt[p] > 0) begin
                            any = 1;
                            if ((wt[p] % 3) == 0) begin chrd[p] = (wt[p] <= cost); nch += (wt[p] <= cost) ? 1 : 0; end   // one 4x4 block read in three clocks, as lf_feed's
                            wt[p]--; if (wt[p] == 0) got[p]++;
                        end else if (got[p] < cin[p]) begin
                            automatic int i = band * nc + (got[p] >> cs);
                            automatic int nn = (cs_need + 4) * cout[p] / cin[p] + 2;     // what the stages must be able to hold, in sent columns
                            if (i >= Rn) begin if (p == 0) wait_in++; end
                            else if (p != 0 && got[0] < cin[0] && got[0] < (got[p] + 1) * (ssx ? 2 : 1) + 4) ;   // luma's directions first
                            else if (got[p] * cout[p] / cin[p] - put[p] < ((cs_lag > nn) ? cs_lag : nn)) begin
                                if ((got[p] % (16 >> ((p != 0 && ssx) ? 1 : 0))) == 0) slow_u[p] = (rnd(16) < cs_slow);
                                wt[p] = slow_u[p] ? cost * 20 : cost; bk2[p] = (i % D) % 2; bk4[p] = (i % D) % 4; any = 1;
                            end
                        end
                        // sending: a column when the ones it needs are read and its slot is free
                        if (put[p] < cout[p]) begin
                            automatic int nin = ((put[p] + 1) * cin[p] + cout[p] - 1) / cout[p] + cs_need + ((cout[p] > cin[p]) ? 2 : 0);
                            if (got[p] >= cin[p] || got[p] >= nin) begin
                                automatic int u = unit_of(band, p, put[p]), lim = F + ((cs_fault == 3) ? 1 : 0);
                                if (slots(u) <= lim) begin
                                    if (post_own[u % MXS] != u) begin
                                        // the store as it is: everything from the oldest unit the flush has not read to this one
                                        if (slots(u) > F) $fatal(1, "col_shadow: OVERWRITE BEHIND THE FILTERS: unit %0d needs slot %0d of %0d (flushed %0d)", u, slots(u), F, Fl);
                                        post_own[u % MXS] = u; if (slots(u) > maxpost) maxpost = slots(u);
                                    end
                                    put[p]++; any = 1;
                                end else if (p == 0) wait_room++;
                            end
                        end
                    end
                    if (tl == 0) begin
                        automatic logic e = 1; for (int p = 0; p < np; p++) if (got[p] < cin[p] || put[p] < cout[p] || wt[p] > 0) e = 0;
                        if (e && band < nr) begin tl = 40; any = 1; end
                    end
                end
                // superblocks read: the slowest plane's columns
                rmin = MXS;
                if (band < nr) for (int p = 0; p < np; p++) begin
                    automatic int cs = sh - ((p != 0 && ssx) ? 1 : 0), k = (got[p] >= cin[p]) ? nc : (got[p] >> cs); if (band * nc + k < rmin) rmin = band * nc + k;
                end else rmin = n;
                if (rmin > Rd) begin Rd = rmin; any = 1; end
                // ---- the flush: strip after strip
                if (!fl_busy && s_r < nr) begin
                    automatic int k = ((twos && s_r == nr - 1) ? cs_kl : cs_k) / sbw, e, lnn; automatic logic fin = 1;
                    if (k < 1) k = 1; e = (s_a + k < nU) ? s_a + k : nU;
                    for (int p = 0; p < np; p++) if (!(band > s_r || (band == s_r && (put[p] >= cout[p] || put[p] * ((p != 0 && ssx) ? 8 : 4) >= e * sbw)))) fin = 0;
                    if (fin) begin
                        automatic int top = s_r * sbw - ((s_r > 0 && !ibc) ? 19 : 0), bot = (s_r == nr - 1) ? hgt : (s_r + 1) * sbw - (ibc ? 0 : 19);
                        lnn = bot - top; fl_t = (3 * (e - s_a) * sbw * lnn) / 16 + 2 * lnn; fl_busy = 1; s_e = e; any = 1;
                    end
                end else if (fl_busy) begin
                    any = 1; fl_t--;
                    if (fl_t <= 0) begin
                        // packed samples that fill no beat stay in their slot until the next strip of the row
                        carry = (s_e < nU) ? (sb128 ? 1 : 2) : 0; if (carry > s_e - s_a) carry = s_e - s_a;
                        Fl = s_r * nU + s_e - carry; fl_busy = 0;
                        q_t[qw % 64] = t + cs_lat + rnd(cs_lat + 1); q_u[qw % 64] = s_r * nc + ((s_e >= nU) ? nc : (s_e - carry) * nc / nU); qw++;
                        if (s_e >= nU) begin s_a = 0; s_r++; end else s_a = s_e;
                    end
                end
                if (qr != qw && t >= q_t[qr % 64]) begin Dn = q_u[qr % 64]; qr++; any = 1; end
                if (qr != qw) any = 1;
            end
            // ---- the holds, a clock behind the counts
            if (hdr_ok && !cs_free) begin
                automatic int lim = D + ((cs_fault == 2) ? 1 : 0), low = (ibc && Dn < Rd) ? Dn : Rd;
                hq <= 1; lowq <= low; limq <= lim;
            end else begin hq <= 0; lowq <= 0; limq <= 1 << 30; end
            if (hold_sb) held_sb++;
            if (hold_nb && nb_v) held_nb++;
            // ---- standstill
            if (any || sb_take || blk_take || (|we)) moved = t;
            if (hdr_ok && t - moved > 300000 && (npop < n || band < nr || s_r < nr) && (hold_sb || npop >= n)) $fatal(1,
                "col_shadow: STANDSTILL at %0d: starts %0d complete %0d read %0d (Y %0d U %0d V %0d of band %0d, sent %0d %0d %0d), strip row %0d from %0d, flushed %0d, answered %0d, of %0d superblocks", t, npop, Rn, Rd, got[0], got[1], got[2], band, put[0], put[1], put[2], s_r, s_a, Fl, Dn, n);
        end
    endtask
    function automatic logic undone(); return Rd < n || s_r < nr; endfunction
    int late;                                                // clocks the shadow still needed after the decoder's own chain had ended the frame
    always @(posedge clk) begin
        step();
        if (!rst && !frame_start && act && frame_done && hdr_ok) begin
            // the decoder's own chain ends the frame whether the shadow is through or not: let it finish here, in no time; one that has stopped is a standstill
            late = t; while (undone() && t - moved <= 5000) step(); late = t - late;
            if (undone()) $fatal(1, "col_shadow: STANDSTILL, seen at the frame's end: read %0d of %0d superblocks (Y %0d U %0d V %0d of band %0d, sent %0d %0d %0d), strip row %0d from %0d, flushed %0d",
                Rd, n, got[0], got[1], got[2], band, put[0], put[1], put[2], s_r, s_a, Fl);
            $display("[cols] frame %0d: %0d superblocks of %0d, %0d columns out of %0d, last band %0s; complete %0d read %0d, strip rows flushed %0d of %0d; most slots before %0d of %0d, behind %0d of %0d; starts held %0d clocks, early blocks held %0d (%0d early starts); chain waits: input %0d, room %0d",
                frames, n, sbw, nc, nU, twos ? "two slots each" : "one slot each", Rn, Rd, s_r, nr, maxpre, D, maxpost, F, held_sb, held_nb, n_early, wait_in, wait_room);
            $display("[cols] banks: reconstruction reads %0d (left column %0d), chain reads %0d; in one bank: 2 banks %0d + left %0d, 4 banks %0d + left %0d; %0d clocks, %0d of them after the decoder's frame end", nrc, rcl, nch, m2b[0], m2b[1], m4b[0], m4b[1], t, late);
            frames++;
        end
    end
    always_comb begin
        hold_sb = hq && ev_sb && (idx(sb_r, sb_c) - lowq >= limq);
        hold_nb = hq && nb_v && (cs_fault != 4) && (idx(nb_r, nb_c) - lowq >= limq);
    end
endmodule

bind dec_top col_shadow #(.NBQ(NBQ)) u_cols (.clk, .rst, .frame_start, .frame_done, .tile_done, .sb128(hdr.sb128), .mono(hdr.mono), .ibc(hdr.allow_intrabc), .ssx(hdr.ssx), .ssy(hdr.ssy),
    .mi_rows(16'(hdr.mi_rows)), .mi_cols(16'(hdr.mi_cols)), .up_w(16'(hdr.upscaled_width)),
    .ev_sb(ev_valid && ev_kind == 2'd2), .sb_take(ev_valid_rc && ev_kind == 2'd2 && ev_pop), .sb_r(16'(ev_sb_r)), .sb_c(16'(ev_sb_c)),
    .nb_v(nb_valid), .nb_r(16'(nb_blk.r)), .nb_c(16'(nb_blk.c)), .nb_ack(nb_sb_ack), .blk_take(u_rc.blk_take), .nb_slot(8'(nb_slot)), .ready(u_rc.blk_ready_q), .mi_busy(mi_blk_busy || mi_tx_busy),
    .we({fb16_we, fb4d_we, fb4c_we, fb4b_we, w_rc_we}), .wp({fb16_plane, fb4c_plane, fb4c_plane, fb4b_plane, w_rc_pl}),
    .wx({16'(fb16_x), 16'(fb4d_x), 16'(fb4c_x), 16'(fb4b_x), 16'(w_rc_x)}), .wy({16'(fb16_y), 16'(fb4c_y), 16'(fb4c_y), 16'(fb4b_y), 16'(w_rc_y)}),
    .bi_we(mi_blk_we), .bi_r(16'(mi_blk_r)), .bi_c(16'(mi_blk_c)), .ti_we(mi_tx_we), .ti_r(16'(mi_tx_row)), .ti_c(16'(mi_tx_col)), .ti_p(mi_tx_plane),
    .rc_re(fb_re), .rc_p(fb_plane), .rc_x(16'(fb_x)), .rc_y(16'(fb_y)), .hold_sb(col_hold_sb), .hold_nb(col_hold_nb));
