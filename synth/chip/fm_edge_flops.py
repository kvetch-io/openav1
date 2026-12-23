#!/usr/bin/env python3
"""fm_edge_flops.py <netlist.v> <out.txt>: the frame memories' clk2x flip-flops that load at the clk-aligned clk2x edge only and are
read by clk logic (WF-84): the read selects (*_sel_q, rtl/frame_mem_uram.sv) and the output registers of the UltraRAM's stand-in
(DOUT_A / DOUT_B, nets *a_dout* / *b_dout*). One cell name a line, for synth/chip/sta.tcl, which gives their paths to clk the whole clk
period they have; fpga/u200/pre_opt.tcl excepts the same registers for Vivado. Names are the netlist's, without backslashes."""
import collections
import re
import sys

KEEP = re.compile(r'_sel_q\b|a_dout|b_dout|DOUT_[AB]')
taken, left = collections.Counter(), 0
buf = None
with open(sys.argv[2], 'w') as out:
    for line in open(sys.argv[1]):
        if buf is None:
            if re.match(r'\s*(DFF|SDFF)\S*\s', line):
                buf = line
        else:
            buf += line
        if buf is None or ';' not in buf:
            continue
        if re.search(r'\.(CK|CLK)\s*\(\s*\\?clk2x', buf):
            q = re.search(r'\.Q[N]?\s*\(\s*\\?(.*?)\s*\)\s*[,)]', buf)
            q = q.group(1) if q else ''
            if KEEP.search(q):
                out.write(re.match(r'\s*\S+\s+\\?(\S+)', buf).group(1) + '\n')
                taken[re.sub(r'\d+', '#', q.split('/')[-1])] += 1
            else:
                left += 1
        buf = None
print(f"fm_edge_flops: {sum(taken.values())} flip-flops of clk2x load at the clk-aligned edge ({dict(taken)}), {left} others")
