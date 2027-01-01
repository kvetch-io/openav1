// The width of a stored sample. The decoder takes 8- and 10-bit video (the Main profile's depths, K60-247): every memory, line buffer and bus that
// carries samples has PW bits a sample, an 8-bit one in the low 8.
package px_pkg;
    localparam int PW = 10;
    // prediction + residual, clipped to the sample: clip3(0, 1023 or 255, p + r), r signed (K60-317). Only PW bits are added. The sum is below 0 when r is
    // negative and does not reach 0: unless its upper bits are all ones and the lower ones carry. It is above the samples when r is positive and has an
    // upper bit or the lower ones carry, and with 8 bits when bit 8 or 9 of a sum that is not below 0 is set. As a sum of RESW + 1 bits and two comparisons
    // it took 0.28 ns more (Nangate45) and half as much area again. Proved equal to that: tb/formal/add_clip.py
    localparam int RESW = 20;
    function automatic logic [PW-1:0] add_clip(input logic [PW-1:0] p, input logic [RESW-1:0] r, input logic ten);
        logic [PW:0] lo;
        logic        under, over;
        lo = {1'b0, p} + {1'b0, r[PW-1:0]};
        under = r[RESW-1] && !((&r[RESW-1:PW]) && lo[PW]);
        over = (!r[RESW-1] && ((|r[RESW-1:PW]) || lo[PW])) || (!ten && !under && lo[PW-1:PW-2] != 2'd0);
        add_clip = (lo[PW-1:0] | {{2{over && ten}}, {(PW-2){over}}}) & {{2{!under && ten}}, {(PW-2){!under}}};
    endfunction
`ifndef SYNTHESIS
    // A word read in the clock of its write. The arrays here give the old one; a chip's memory with a read and a write port gives anything (K60-311,
    // docs/chip-collisions.md). So in simulation every array that is a memory on the chip gives the word inverted: if (sram_clash(<it happens>)) q <= ~mem[ra];
    // and whoever uses it goes wrong. SRAM_OLD gives the old word: the RTL beside a netlist (tools/chip_lockstep.py), recordings for one (bin/gate.sh)
    function automatic bit sram_clash(input bit hit);
`ifdef SRAM_OLD
        sram_clash = 1'b0 & hit;
`else
        sram_clash = hit;
`endif
    endfunction
`endif
endpackage
