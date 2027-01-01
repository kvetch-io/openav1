// The width of a stored sample. The decoder takes 8- and 10-bit video (the Main profile's depths, K60-247): every memory, line buffer and bus that
// carries samples has PW bits a sample, an 8-bit one in the low 8.
package px_pkg;
    localparam int PW = 10;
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
