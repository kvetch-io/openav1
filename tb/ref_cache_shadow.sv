// Bench only (K60-281), bound to every ref_cache: the line address of each hit as it is delivered, for the benches' memory model, which
// compares the data with what memory holds at that moment (tb/axi_mem.py watch_cache) and counts in `seen`. After a failed beat no hit may be
// answered with OKAY until the next clear or reset: checked here, since the bench's failed beats can carry the right data. Counts at the end.
module ref_cache_shadow #(parameter int QD = 6) (
    input logic clk, input logic rst, input logic clear, input logic v2, input logic h2, input logic [33:0] l2, input logic pop, input logic hd_hit, input logic [511:0] s_rdata,
    input logic s_rvalid, input logic [1:0] s_rresp, input logic bad, input logic fold_q
);
    logic [33:0] q [$];
    logic hit_v; logic [39:0] hit_a; logic [511:0] hit_d;
    int looks, hits, clears, bads, sick_hits, seen;
    initial begin hit_v = 0; looks = 0; hits = 0; clears = 0; bads = 0; sick_hits = 0; seen = 0; end
    logic h_q, lost; logic [33:0] a_q;
    always @(posedge clk) begin
        h_q <= pop && hd_hit && !rst;
        hit_v <= 0;
        if (rst || clear) lost <= 0; else if (bad) lost <= 1;
        if (h_q && !rst && s_rresp == 0 && lost) $fatal(1, "ref_cache_shadow: a hit on 0x%h after a failed beat", {a_q, 6'd0});
        if (rst) q.delete();
        else begin
            if (pop) begin
                if (q.size() == 0) $fatal(1, "ref_cache_shadow: a delivery without a look-up");
                a_q <= q.pop_front();
            end
            if (v2) begin q.push_back(l2); looks <= looks + 1; end
            if (bad) bads <= bads + 1;
            if (h_q && s_rresp != 0) sick_hits <= sick_hits + 1;
            else if (h_q) begin hit_v <= 1; hit_a <= {a_q, 6'd0}; hit_d <= s_rdata; hits <= hits + 1; end
        end
        if (clear) clears <= clears + 1;
    end
    final $display("[ref_cache] %m: %0d lines looked up, %0d hits, %0d of them compared with memory, %0d frame starts, %0d failed beats, %0d hits after one", looks, hits, seen, clears, bads, sick_hits);
endmodule
bind ref_cache ref_cache_shadow #(.QD(QD)) u_shadow (.clk, .rst, .clear, .v2, .h2, .l2, .pop, .hd_hit(hd.hit), .s_rdata, .s_rvalid, .s_rresp, .bad, .fold_q);
