#!/usr/bin/env python3
"""chip_power_rec.py <out.sv> [block ...]: a recorder of blocks' ports inside a decoder simulation (K60-273, docs/chip-power.md)

Writes a SystemVerilog file that binds a recorder into each block (one instance of it, BLOCKS below); tb/runner.py takes it
with POW_REC=<out.sv>. In the run directory every block gets pow_<block>.rle: a line "<inputs hex> <outputs hex> <n>" for n
clocks with the same values, as the registers see them at the rising edge, from the first clock on. Make a FIFO of that
name first to compress on the way. Plusargs: +pow_from=<clock> +pow_to=<clock>: that part only (a replay then starts in the middle:
its registers are wrong until they have been loaded); +pow_stop=<clock>: end the simulation there (the bench then reports a failure).
For the whole decoder at the chip's parameters give the bench REG_COPIES=1 as well: bit 23 of register 1 says so, and a recording without it differs from the chip's
build in the clocks that read it. The port lists come from tools/gen_replay.py; a block with struct or unpacked ports is refused."""
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# block: (parameters in the decoder: tools/chip_params.py, the instance to record: this must end its hierarchical name)
BLOCKS = {
    'msac': (['TPE=2'], 'g_e[0]'),
    'mc_filt': (['HW8=2'], 'g_inter.u_mc'),
    'itx2d': (['ITX_UNROLL=1', 'NLANES=2', 'TW=20'], 'u_itx'),
    'ipred': (['NL=4'], 'u_ip'),
    'cdef_stream': (['CW=10', 'NBMAX=32', 'NL=8', 'SUB=0'], 'g_p[0]'),
    'coef_rd': (['CQ_DEPTH=16384'], 'g_e[0].u_ts.u_coef'),
    'blk_syntax': (['TPE=2'], 'g_e[0].u_ts.u_blk'),
    'lr_stream': (['CW=10', 'LUMA=1', 'SG0=2', 'SG1=3', 'SUB=0'], 'g_p[0].u_pl.u_lr'),
    # the whole decoder at the parameters of bin/chip_synth.sh's target `decoder`: its memory ports and registers (tools/chip_power_budget.py)
    'dec_host': (['FBX=12', 'FBY=12', 'ITX_LANES=2', 'ITX_UNROLL=1', 'FRAME_URAM=1', 'FRAME_WIN=5', 'FRAME_WIN2=3', 'SB128=1', 'TE=4', 'TPE=2',
                  'REF_RING=16', 'HW8=2', 'RCH2=1', 'PK10=1'], 'dec_host'),
}


def ports(block):
    """the replay bench of gen_replay.py read for its port lists: ([(name, width)] inputs, the same for outputs)"""
    p = subprocess.run([sys.executable, os.path.join(ROOT, 'tools', 'gen_replay.py'), os.path.join(ROOT, 'rtl', block + '.sv'),
                        *[x for q in BLOCKS[block][0] for x in ('--param', q)]], capture_output=True, text=True)
    if p.returncode:
        sys.exit(f"chip_power_rec: {block}: {p.stderr[-400:]}")
    r = []
    for what in ('inputs', 'outputs'):
        line = re.search(rf'//   {what} +\(MSB first\): (.*)', p.stdout).group(1)
        r.append([(n, int(w)) for n, w in re.findall(r'(\S+)\[(\d+)\]', line)])
    if '_u ' in p.stdout and re.search(r'^    logic .*_u \[', p.stdout, re.M):
        sys.exit(f"chip_power_rec: {block} has unpacked ports")
    return r


REC = '''// written by tools/chip_power_rec.py; simulation only
module pow_rec #(parameter int NI = 1, parameter int NO = 1, parameter string NAME = "", parameter string WANT = "") (
    input logic clk, input logic [NI-1:0] v, input logic [NO-1:0] q
);
    int fd; bit on; longint n, from, to, stop, run; logic [NI-1:0] v0; logic [NO-1:0] q0;
    function automatic bit has(input string s, input string t);
        has = 0;
        for (int i = 0; i + t.len() <= s.len(); i++) if (s.substr(i, i + t.len() - 1) == t) has = 1;
    endfunction
    initial begin
        n = 0; run = 0; from = 0; to = 64'h7fffffffffffffff; stop = to;
        void'($value$plusargs("pow_from=%d", from)); void'($value$plusargs("pow_to=%d", to)); void'($value$plusargs("pow_stop=%d", stop));
        on = has($sformatf("%m"), WANT);
        if (on) begin fd = $fopen({"pow_", NAME, ".rle"}, "w"); $display("pow_rec: %s at %m", NAME); end
    end
    always @(posedge clk) if (on) begin
        n <= n + 1;
        if (n >= from && n < to) begin
            if (run != 0 && v == v0 && q == q0) run <= run + 1;
            else begin
                if (run != 0) $fdisplay(fd, "%h %h %0d", v0, q0, run);
                v0 <= v; q0 <= q; run <= 1;
            end
        end
        if (n == stop) $finish;
    end
    final if (on) begin
        if (run != 0) $fdisplay(fd, "%h %h %0d", v0, q0, run);
        $fclose(fd);
    end
endmodule
'''


def main():
    out, blocks = sys.argv[1], sys.argv[2:] or [b for b in BLOCKS if b != 'dec_host']
    s = REC
    for b in blocks:
        i, o = ports(b)
        s += (f"bind {b} pow_rec #(.NI({sum(w for _, w in i)}), .NO({sum(w for _, w in o)}), .NAME(\"{b}\"), .WANT(\"{BLOCKS[b][1]}\")) "
              f"u_pow_rec (.clk, .v({{{', '.join(n for n, _ in i)}}}), .q({{{', '.join(n for n, _ in o)}}}));\n")
    open(out, 'w').write(s)


if __name__ == '__main__':
    main()
