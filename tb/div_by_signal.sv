// What tools/check_dividers.sh must find: the cut() of rtl/pic_flush.sv as it was until 2026-12-31 (BUG-111). For each k the dividend is a constant, but the
// divisor is picked by two signals: a simulator and yosys do not mind, Vivado built dividers (140 levels, batch 38's image missed by 15 ns).
module div_by_signal #(parameter int KW = 3, parameter int HS = 128) (
    input logic clk, input logic samples, input logic [KW-1:0] k, input logic chroma, input logic f16, input logic p10, output logic [15:0] q, output logic [3:0] r
);
    function automatic logic [15:0] cut(input logic samples, input logic [KW-1:0] k, input logic chroma, input logic f16, input logic p10);
        cut = '0;
        for (int i = 0; i < (1 << KW); i++) if (k == KW'(i)) begin
            automatic int x = i * (chroma ? HS / 2 : HS), a = p10 ? 51 : f16 ? 32 : 64;
            cut = 16'(samples ? x / a * a : x / a);
        end
    endfunction
    always_ff @(posedge clk) begin q <= cut(samples, k, chroma, f16, p10); r <= 4'(q % 16'd10); end     // and one by 10, without a waiver
endmodule
