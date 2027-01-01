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
    // a coefficient times its quantiser, as the transform takes it (K60-317): the lower 24 bits of |x|, shifted right by sh, with the sign of x, clipped to
    // -2^(7 + depth) .. 2^(7 + depth) - 1. Written so it is two negations and two comparisons in a row, 24 bits each. Here x is shifted with its sign and a
    // negative one that loses a one goes up by one, towards 0. Beyond the limit is what has an upper bit unlike the sign: the carry of that one is not waited
    // for, since a value that it lifts to the limit is the limit either way. A negative x whose lower 24 bits are 0 gives 0. Proved equal: tb/formal/dq_clip.py
    /* verilator lint_off UNUSEDSIGNAL */                     // bits 36 .. 24 of x: the specification cuts |x| to 24 bits (dq & 0xFFFFFF)
    function automatic logic [RESW-1:0] dq_clip(input logic [37:0] x, input logic [1:0] sh, input logic ten);
    /* verilator lint_on UNUSEDSIGNAL */
        logic        neg, up, beyond;
        logic [23:0] s;
        logic [17:0] lo;
        neg = x[37];
        s = 24'({{3{neg}}, x[23:0]} >> sh);
        up = neg && ((sh != 2'd0 && x[0]) || (sh[1] && x[1]) || (sh == 2'd3 && x[2]));
        beyond = neg ? !((&s[23:17]) && (ten || (&s[16:15]))) : ((|s[23:17]) || (!ten && (|s[16:15])));
        lo = s[17:0] + 18'(up);
        if (neg && x[23:0] == 24'd0) dq_clip = '0;
        else if (!beyond) dq_clip = {{(RESW-18){lo[17]}}, lo};
        else if (neg) dq_clip = {{(RESW-17){1'b1}}, {2{!ten}}, 15'd0};
        else dq_clip = {{(RESW-17){1'b0}}, {2{ten}}, {15{1'b1}}};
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
