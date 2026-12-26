// The motion information in whole superblock rows, 64 rows by the width of a tile, and a bitmap of written units: what mv_mem was until
// K60-252, written plainly. Simulation only: the reference beside the small stores (tb/mv_win_check.sv, mv_ref_check).
// A block is filled one unit a clock from the clock after `we`; `clr` empties a superblock row's rows of the bitmap in one clock (the old
// module took a clock a row, and its fill stood still meanwhile). Answers two clocks after the address, from the state before that clock's write.
module mv_mem_full
  import syn_pkg::*;
(
    input  logic        clk, rst, we,
    input  logic [MIW-1:0] w_r, w_c,
    input  logic [5:0]  w_bw4, w_bh4,
    input  mv_ent_t     w_data,
    input  logic        clr, input logic [MIW-1:0] clr_row, input logic [5:0] clr_n,
    input  logic [MIW-1:0] rd_row, rd_col,
    output mv_ent_t     rd_ent,
    output logic        rd_written,
    output logic        m_we,                     // the unit filled in this clock
    output logic [MIW-1:0] w_rr, w_cc
);
    mv_ent_t mem [65536], d, q; logic [1023:0] written [64]; logic wq;
    logic [MIW-1:0] r, c; int w, h, i, n;
    assign m_we = n != 0; assign w_rr = r + MIW'(i / w); assign w_cc = c + MIW'(i % w);
    initial begin n = 0; i = 0; w = 1; h = 1; end
    always @(posedge clk) begin
        q <= mem[{rd_row[5:0], rd_col[9:0]}]; wq <= written[rd_row[5:0]][rd_col[9:0]]; rd_ent <= q; rd_written <= wq;
        if (m_we) begin mem[{w_rr[5:0], w_cc[9:0]}] <= d; written[w_rr[5:0]][w_cc[9:0]] <= 1'b1; i <= i + 1; n <= n - 1; end
        if (clr) for (int k = 0; k < int'(clr_n); k++) written[6'(clr_row + MIW'(k))] <= '0;
        if (rst) n <= 0;
        else if (we) begin
            if (n != 0) $fatal(1, "mv_mem_full %m: a block is written while the one before is being filled");
            r <= w_r; c <= w_c; d <= w_data; w <= int'(w_bw4); h <= int'(w_bh4); i <= 0; n <= int'(w_bw4) * int'(w_bh4);
        end
    end
endmodule
