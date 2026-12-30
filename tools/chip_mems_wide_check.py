#!/usr/bin/env python3
"""chip_mems_wide_check.py: does chip_mems (synth/chip/chip_mems.cc) make flip-flops of exactly the arrays with too few bits for each data pin? (K60-297)

One module with an array on each side of the limit of 4: 256 x 8 one read one write (4.0: a macro), 256 x 7 (3.5: flip-flops), 32 x 32 written 1,024 bits at once like itx2d's
valid bits (1.0: flip-flops), one read without a clock (never a macro: not the rule's), a ROM of 256 x 8 (judged by its bits alone) and an array too small anyway. Then the same with the rule off: none may be taken."""
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
V = '''module t(input clk, input [7:0] a, b, input we, clr, input [255:0] d, output reg [255:0] q8, q7, output reg [31:0] qc, output reg [15:0] qs, output reg [7:0] qr, output [255:0] qa);
reg [255:0] at4 [0:7], under4 [0:6]; reg [31:0] valid [0:31]; reg [15:0] small [0:3]; integer i;
always @(posedge clk) begin
  if (we) begin at4[a[2:0]] <= d; under4[a[2:0]] <= d; small[a[1:0]] <= d[15:0]; end
  if (clr) for (i = 0; i < 32; i = i + 1) valid[i] <= 0; else if (we) valid[a[4:0]] <= d[31:0];
  q8 <= at4[b[2:0]]; q7 <= under4[b[2:0]]; qc <= valid[b[4:0]]; qs <= small[b[1:0]];
end
reg [7:0] rom [0:255]; initial for (i = 0; i < 256; i = i + 1) rom[i] = i * 37 + (i >> 3);
always @(posedge clk) qr <= rom[b];
reg [255:0] free [0:6]; always @(posedge clk) if (we) free[a[2:0]] <= ~d; assign qa = free[b[2:0]];
endmodule
'''


def main():
    tc = next(d for d in (os.path.expanduser('~/toolchains/tc-chip/oss-cad-suite/bin'), ROOT + '/toolchain/oss-cad-suite/bin') if os.path.exists(d + '/yosys')); bad = 0
    with tempfile.TemporaryDirectory() as w:
        open(w + '/t.v', 'w').write(V); flags = subprocess.run([tc + '/yosys-config', '--cxxflags'], capture_output=True, text=True, check=True).stdout.split()
        subprocess.run(['g++', *flags, '-O1', '-shared', '-o', w + '/m.so', ROOT + '/synth/chip/chip_mems.cc'], check=True)
        for ratio, wide, macros in ((4, {'under4', 'valid'}, {'at4', 'rom'}), (0, set(), {'at4', 'rom', 'under4', 'valid'})):
            subprocess.run([tc + '/yosys', '-q', '-p', f'plugin -i {w}/m.so; read_verilog {w}/t.v; hierarchy -top t; proc; opt; memory -nomap; chip_mems -mark_small -min_bits 1024 -min_ratio {ratio} -wide {w}/mems_wide.tsv; '
                            f'memory_map a:chip_small; opt_clean; chip_mems -min_bits 1024 -min_ratio {ratio} -report {w}/mems.tsv'], check=True)
            took = {l.split('\t')[1] for l in open(w + '/mems_wide.tsv').read().splitlines()[1:]}; left = {l.split('\t')[3] for l in open(w + '/mems.tsv').read().splitlines()[1:] if l.split('\t')[1] != '-'}
            ok = took == wide and left == macros; bad += not ok
            line = subprocess.run([sys.executable, ROOT + '/tools/chip_mems_wide.py', w, str(ratio)], capture_output=True, text=True).stdout
            if ratio: ok2 = '2 arrays of 2816 bits' in line and 'valid 32x32' in line; bad += not ok2; print(line.strip())
            print(f"{'ok  ' if ok else 'FAIL'} limit {ratio}: to flip-flops {sorted(took)}, macros {sorted(left)}")
    sys.exit(bool(bad))


main()
