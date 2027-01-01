// The CDF rows of COPIES tiles, packed by width (K60-267). A row of N symbols needs N-1 entries of 16 bits and the 6-bit
// counter, and two thirds of the rows have four symbols or fewer: three memories of 54, 22 and 246 bits in place of one of
// 246, a third of the bits. The row number's top bits name the memory (cdf_map_pkg: 0 up to 4 symbols, 10 up to 2, 11 up
// to 16), the rest is the address in it, so no table lookup stands in the symbol's path. One write port, one read port
// with the data a clock later, held until the next read. Entries a row has no room for read as 0; they are not kept.
module cdf_rows
  import cdf_map_pkg::*;
#(
    parameter int COPIES = 1                   // 1 or 2: the copies' rows lie side by side, the copy is the address's low bit
) (
    input  logic                clk,
    input  logic                we,
    input  logic [CDF_AW-1:0]   wa,
    input  logic                wc,            // the copy written (0 when COPIES = 1)
    input  logic [245:0]        wd,
    input  logic                re,
    input  logic [CDF_AW-1:0]   ra,
    input  logic                rc,
    output logic [245:0]        q
);
    localparam int CB = (COPIES > 1) ? 1 : 0;
    // Block RAM: the read is the start of the symbol loop, and a BRAM's clock-to-out is a third of an UltraRAM's with its
    // cascade (the auto choice was LUT RAM; UltraRAM was used until 2026-10-14)
    (* ram_style = "block" *) logic [53:0]  mem4  [0:COPIES*CDF_ROWS4-1];
    (* ram_style = "block" *) logic [21:0]  mem2  [0:COPIES*CDF_ROWS2-1];
    (* ram_style = "block" *) logic [245:0] mem16 [0:COPIES*CDF_ROWS16-1];

    logic w4, w2, w16, r4, r2, r16;
    assign w4  = !wa[CDF_AW-1];
    assign w2  = wa[CDF_AW-1] && !wa[CDF_AW-2];
    assign w16 = wa[CDF_AW-1] && wa[CDF_AW-2];
    assign r4  = !ra[CDF_AW-1];
    assign r2  = ra[CDF_AW-1] && !ra[CDF_AW-2];
    assign r16 = ra[CDF_AW-1] && ra[CDF_AW-2];
    logic [CDF_AW-2+CB:0] wa4, ra4;            // {row in the class, copy}
    logic [CDF_AW-3+CB:0] wax, rax;
    assign wa4 = (CDF_AW-1+CB)'({wa[CDF_AW-2:0], wc} >> (1 - CB));
    assign ra4 = (CDF_AW-1+CB)'({ra[CDF_AW-2:0], rc} >> (1 - CB));
    assign wax = (CDF_AW-2+CB)'({wa[CDF_AW-3:0], wc} >> (1 - CB));
    assign rax = (CDF_AW-2+CB)'({ra[CDF_AW-3:0], rc} >> (1 - CB));

    logic [53:0]  q4;
    logic [21:0]  q2;
    logic [245:0] q16;
    always_ff @(posedge clk) begin
        if (we && w4)  mem4[wa4]  <= {wd[245:240], wd[47:0]};
        if (re && r4)  q4  <= mem4[ra4];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(re && r4 && we && w4 && wa4 == ra4)) q4 <= ~mem4[ra4];
`endif
    end
    always_ff @(posedge clk) begin
        if (we && w2)  mem2[wax]  <= {wd[245:240], wd[15:0]};
        if (re && r2)  q2  <= mem2[rax];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(re && r2 && we && w2 && wax == rax)) q2 <= ~mem2[rax];
`endif
    end
    always_ff @(posedge clk) begin
        if (we && w16) mem16[wax] <= wd;
        if (re && r16) q16 <= mem16[rax];
`ifndef SYNTHESIS
        if (px_pkg::sram_clash(re && r16 && we && w16 && wax == rax)) q16 <= ~mem16[rax];
`endif
    end

    // the memory read last: the choice is ready at the clock edge, the memories' words come later
    logic s4, s2, s16;
    always_ff @(posedge clk)
        if (re) begin s4 <= r4; s2 <= r2; s16 <= r16; end
    assign q[15:0]    = ({16{s4}} & q4[15:0])  | ({16{s2}} & q2[15:0])  | ({16{s16}} & q16[15:0]);
    assign q[47:16]   = ({32{s4}} & q4[47:16]) | ({32{s16}} & q16[47:16]);
    assign q[239:48]  = {192{s16}} & q16[239:48];
    assign q[245:240] = ({6{s4}} & q4[53:48])  | ({6{s2}} & q2[21:16])  | ({6{s16}} & q16[245:240]);
`ifndef SYNTHESIS
    // the memories' depths are no powers of two: past the end a netlist may do another thing than the RTL (K60-303)
    always_ff @(posedge clk) begin
        if (we && ((w4 && 32'(wa4) >= COPIES * CDF_ROWS4) || (w2 && 32'(wax) >= COPIES * CDF_ROWS2) || (w16 && 32'(wax) >= COPIES * CDF_ROWS16)))
            $fatal(1, "cdf_rows %m: row %0d is written, past its memory's end", wa);
        if (re && ((r4 && 32'(ra4) >= COPIES * CDF_ROWS4) || (r2 && 32'(rax) >= COPIES * CDF_ROWS2) || (r16 && 32'(rax) >= COPIES * CDF_ROWS16)))
            $fatal(1, "cdf_rows %m: row %0d is read, past its memory's end", ra);
    end
`endif
endmodule
