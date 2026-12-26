// cdf_def + cdf_store with the rows packed by width (cdf_rows, K60-267) beside the store of 246-bit rows (cdf_store_ref).
// The reference counts its rows in the order of the CDF areas in DRAM, the packed one in the RTL's, joined by cdf_row_of,
// which this proves with them. The reference's defaults come from an array of the bench. Every clock: rd_data, rd_hit,
// rd_raw, rd_alt, busy, def_rq. Rounds of: new defaults, a copy into one or both sets, all rows of both sets read, a
// write-back of every row, then random reads and write-backs as sym_seq makes them (wb_pre, the row a clock later),
// half of them to a few rows, so that a row is read in the clock of its write, before it and after it. TPE = 1 and 2.
//   tools/lockstep.sh cdf_store 537943f cdf_map_pkg.sv cdf_rows.sv cdf_def.sv
module ls_cdf_store;
    import cdf_map_pkg::*;
    localparam int AW = CDF_AW;
    int seed, clocks, checks = 0, hits = 0, rounds = 0, done = 0;
    logic clk = 0; always #5 clk = ~clk;
    int syms [CDF_ROWS];                       // the most symbols a row holds, from its number in the RTL
    logic [2:0] seen [CDF_ROWS];
    initial begin
        logic [AW-1:0] a; bit used [2048];
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        if (!$value$plusargs("clocks=%d", clocks)) clocks = 200000;
        void'($urandom(seed));
        for (int i = 0; i < 2048; i++) used[i] = 0;
        for (int i = 0; i < CDF_ROWS; i++) begin
            a = cdf_row_of(AW'(i));
            if (used[a]) $fatal(1, "two rows at %0d", a);
            used[a] = 1; seen[i] = '0;
            syms[i] = !a[AW-1] ? 4 : !a[AW-2] ? 2 : 16;
            if (int'(a) >= ((syms[i] == 4) ? CDF_ROWS4 : (syms[i] == 2) ? CDF_BASE2 + CDF_ROWS2 : CDF_BASE16 + CDF_ROWS16)) $fatal(1, "row %0d outside its memory", i);
        end
    end
    function automatic logic [245:0] rnd_row(input int i);
        logic [245:0] v;
        for (int k = 0; k < 8; k++) v[31*k +: 31] = 31'($urandom);     // 248 bits, cut
        for (int k = syms[i] - 1; k < 15; k++) v[16*k +: 16] = '0;
        return v;
    endfunction
    for (genvar T = 1; T <= 2; T++) begin : g_t
        logic rst = 1, def_we = 0, init = 0, two = 0, tile = 0, rd_en = 0, wb_we = 0, wb_pre = 0;
        logic [AW-1:0] da = '0, ra = '0, wa = '0, pa = '0; logic [245:0] dd = '0, wd = '0;    // in DRAM's order
        logic rq, rqr, busy, busyr, hit, hitr; logic [AW-1:0] row; logic [245:0] q, rd, rdr, raw, rawr, alt, altr;
        cdf_def u_def (.clk, .rst, .def_we, .def_addr(cdf_row_of(da)), .def_data(dd), .rq, .row, .q);
        cdf_store #(.TPE(T)) u_new (.clk, .rst, .def_rq(rq), .def_row(row), .def_q(q), .init, .two, .busy, .tile, .rd_en, .rd_addr(cdf_row_of(ra)), .rd_data(rd),
            .rd_raw(raw), .rd_alt(alt), .rd_hit(hit), .wb_we, .wb_addr(cdf_row_of(wa)), .wb_data(wd), .wb_pre, .wb_pre_addr(cdf_row_of(pa)));
        logic [245:0] defs [CDF_ROWS]; logic [AW-1:0] rowr; logic [245:0] qr;
        always @(posedge clk) begin
            if (def_we) defs[da] <= dd;
            if (rqr) qr <= defs[rowr];
            rowr <= rst ? '0 : rqr ? ((int'(rowr) == CDF_ROWS - 1) ? '0 : rowr + 1'b1) : rowr;
        end
        cdf_store_ref #(.TPE(T)) u_ref (.clk, .rst, .def_rq(rqr), .def_row(rowr), .def_q(qr), .init, .two, .busy(busyr), .tile, .rd_en, .rd_addr(ra), .rd_data(rdr),
            .rd_raw(rawr), .rd_alt(altr), .rd_hit(hitr), .wb_we, .wb_addr(wa), .wb_data(wd), .wb_pre, .wb_pre_addr(pa));
        logic read = 0;                        // a read since the last copy: before it the words are the simulator's
        always @(negedge clk) if (!rst) begin
            if ({busy, rq} !== {busyr, rqr}) $fatal(1, "TPE %0d: busy, def_rq %b, reference %b", T, {busy, rq}, {busyr, rqr});
            if (read && {hit, rd, raw} !== {hitr, rdr, rawr}) $fatal(1, "TPE %0d tile %0d row %0d: %b %h, reference %b %h", T, tile, ra, hit, rd, hitr, rdr);
            if (read && hit && alt !== altr) $fatal(1, "TPE %0d row %0d: forwarded %h, reference %h", T, ra, alt, altr);
            if (read) checks++;
            if (read && hit) hits++;
        end
        task automatic step(); @(posedge clk); #1; if (rd_en) read = 1; endtask
        task automatic copy(input logic both);
            init = 1; two = both; step(); init = 0; two = 0;
            while (busyr) step();
        endtask
        task automatic read_all(input int bitn);
            for (int t = 0; t < T; t++) begin
                tile = t[0]; rd_en = 1;
                for (int i = 0; i < CDF_ROWS; i++) begin ra = AW'(i); step(); seen[i][bitn] = 1; end
                rd_en = 0; step();
            end
        endtask
        // write-backs as sym_seq makes them: wb_pre with the number, the row a clock later; pend: one is due
        logic pend; logic [AW-1:0] hot [4];
        function automatic logic [AW-1:0] pick(); return ($urandom % 2 == 0) ? hot[$urandom % 4] : AW'($urandom % CDF_ROWS); endfunction
        initial begin
            #1; repeat (4) step(); rst = 0; step();
            while (rounds < 2 || checks < clocks) begin
                for (int i = 0; i < CDF_ROWS; i++) begin def_we = 1; da = AW'(i); dd = rnd_row(i); step(); end
                def_we = 0;
                copy(rounds == 0 || $urandom % 2 == 0);      // not both: the second set keeps what it had
                read_all(0);
                for (int t = 0; t < T; t++) begin
                    tile = t[0];
                    for (int i = 0; i < CDF_ROWS; i++) begin wb_we = 1; wa = AW'(i); wd = rnd_row(i); rd_en = 1; ra = (i % 2 == 0) ? AW'(i) : AW'(i - 1); step(); end
                    wb_we = 0; rd_en = 0; step();
                end
                read_all(1);
                for (int s = 0; s < 40; s++) begin
                    tile = (T > 1) && ($urandom % 2 == 0); pend = 0;
                    for (int i = 0; i < 4; i++) hot[i] = AW'($urandom % CDF_ROWS);
                    for (int i = 0; i < 500; i++) begin
                        wb_we = pend; wa = pa; wd = pend ? rnd_row(int'(pa)) : wd;
                        wb_pre = (i < 499) && ($urandom % 2 == 0); pa = wb_pre ? pick() : pa; pend = wb_pre;
                        rd_en = ($urandom % 4 != 0); if (rd_en) ra = pick();
                        step();
                    end
                    wb_we = pend; wa = pa; wd = pend ? rnd_row(int'(pa)) : wd; wb_pre = 0; rd_en = 0; step(); wb_we = 0; step();
                end
                read_all(2);
                rounds++;
            end
            done++;
        end
    end
    initial begin
        wait (done == 2);
        foreach (seen[i]) if (seen[i] != 3'b111) $fatal(1, "row %0d not read", i);
        $display("LOCKSTEP OK: cdf_store, TPE 1 and 2: %0d reads compared, %0d forwarded, %0d rounds, seed %0d", checks, hits, rounds, seed);
        $finish;
    end
endmodule
