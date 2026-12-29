// The motion field's 31-bit entries, mf_project + mf_band stand-alone (docs/motion-stores.md): random saved vectors, distances (also
// outside 1 .. 31) and destinations; every reference of every position of every band is read back, one a clock, and compared with the
// seven projections formed when the position was written (mf_tap, mf_ref_check of tb/mv_win_check.sv). $fatal at the first difference.
// tools/nightly.sh mf_field_unit builds and runs it.
module mf_field_tb;
    import syn_pkg::*;
    logic clk = 0; always #5 clk = ~clk;
    int qn = 0, left = 0;
    logic rst = 1; hdr_t hdr; logic start = 0, band_go = 0;
    logic [MIW-5:0] done; logic all; logic [2:0] nsrc; logic [79:0] rowb; logic [4:0] sign; logic [39:0] tocur; logic [279:0] off; logic [55:0] dst;
    logic [39:0] araddr; logic [7:0] arlen; logic arv, rl, rv; logic [63:0] rd;
    logic we; logic [MIW-2:0] wy, wx; mf_ent_t we_ent;
    logic re = 0; logic [2:0] rf; logic [MIW-2:0] ry, rx; logic val; logic signed [15:0] rr, rc;
    mf_project u_pj (.clk, .rst, .hdr, .mf_start(start), .src_go(1'b1), .busy(), .rd_req(), .rd_busy(), .band_go, .bands_done(done), .bands_all(all), .mf_nsrc(nsrc),
        .src_base('0), .src_rowb(rowb), .src_sign(sign), .src_tocur(tocur), .src_off(off), .mf_err(),
        .m_axi_araddr(araddr), .m_axi_arlen(arlen), .m_axi_arvalid(arv), .m_axi_arready(qn < 6), .m_axi_rdata(rd), .m_axi_rresp(2'd0), .m_axi_rlast(rl), .m_axi_rvalid(rv), .m_axi_rready(),
        .mf_we(we), .mf_wy8(wy), .mf_wx8(wx), .mf_went(we_ent));
    mf_dst_tap u_dst (.d(dst));
    mf_band #(.MFL2R(5), .MFL2C(9)) u_mf (.clk, .we, .w_y8(wy), .w_x8(wx), .w_ent(we_ent), .dst_dist(dst), .rd_en(re), .rd_ref(rf), .rd_y8(ry), .rd_x8(rx), .rd_valid(val), .rd_row(rr), .rd_col(rc));
    mf_ref_check u_chk (.clk, .rst, .re, .rf, .y8(ry), .x8(rx), .rvalid(val), .rrow(rr), .rcol(rc));
    int q [$];
    function automatic logic [31:0] cell_w(); int a, b, m; m = ($urandom % 3 == 0) ? 4095 : 300; a = $urandom_range(0, 2 * m) - m; b = $urandom_range(0, 2 * m) - m;
        return {3'd0, 13'(a), 13'(b), 3'($urandom)}; endfunction
    always @(posedge clk) begin
        rv <= 0; rl <= 0;
        if (rst) begin q.delete(); left = 0; end
        else begin
            if (left > 0) begin rv <= 1; rd <= {cell_w(), cell_w()}; rl <= (left == 1); left--; end
            else if (q.size() > 0) left = q.pop_front();
            if (arv && qn < 6) q.push_back(int'(arlen) + 1);
        end
        qn <= q.size();
    end
    initial begin
        for (int f = 0; f < 40; f++) begin
            rst = 1; hdr = '0; hdr.mi_cols = MIW'(2 * $urandom_range(8, 120)); hdr.mi_rows = MIW'(2 * $urandom_range(4, 60));
            nsrc = 3'($urandom_range(1, 3)); sign = 5'($urandom);
            for (int s = 0; s < 5; s++) begin rowb[16*s +: 16] = 16'(((int'(hdr.mi_cols) / 2 + 1) / 2) * 8); tocur[8*s +: 8] = 8'($urandom_range(0, 12) - 6); end
            for (int i = 0; i < 35; i++) off[8*i +: 8] = 8'(int'($urandom_range(0, 40)) - 4);
            for (int i = 0; i < 7; i++) dst[8*i +: 8] = 8'(int'($urandom_range(0, 80)) - 40);
            repeat (4) @(negedge clk); rst = 0; @(negedge clk); start = 1; @(negedge clk); start = 0;
            for (int b = 0; b * 8 < int'(hdr.mi_rows) / 2; b++) begin
                band_go = 1; wait (int'(done) == b + 1); band_go = 0; repeat (4) @(negedge clk);
                for (int y = b * 8; y < b * 8 + 8 && y < int'(hdr.mi_rows) / 2; y++) for (int x = 0; x < int'(hdr.mi_cols) / 2; x++) for (int r = 0; r < 7; r++) begin
                    re = 1; ry = (MIW-1)'(y); rx = (MIW-1)'(x); rf = 3'(r); @(negedge clk); end
                re = 0; repeat (5) @(negedge clk);
            end
        end
        $display("OK: {'frames': 40, 'reads': %0d}", u_chk.n); $finish;
    end
endmodule
