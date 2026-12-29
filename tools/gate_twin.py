#!/usr/bin/env python3
"""dec_host.sv with a second dec_top beside the first, on the clock that never stops (tb/runner.py GATE_TWIN=1; docs/chip-idle.md, K60-289).

    tools/gate_twin.py <rtl directory> <output file>

The twin has the same inputs in every clock. Every output of dec_top that dec_host uses is compared in every clock behind the first reset, and some registers
(INNER); the first difference ends the run. perf_val is the exception: the counters of idle clocks stand still while the clock does. There the difference
may be the clocks the gate was shut since the reset, or nothing. Written from the instance's text, so it follows dec_host by itself."""
import re, sys
from pathlib import Path

rtl, out = Path(sys.argv[1]), Path(sys.argv[2])
s = (rtl / 'dec_host.sv').read_text(); top = (rtl / 'dec_top.sv').read_text()
i = s.index('    dec_top #('); j = s.index('\n    );', i) + len('\n    );')
inst = re.sub(r'//[^\n]*', '', s[i:j])
head = re.sub(r'//[^\n]*', '', top[top.index(') (\n'):top.index('\n);')])
outs = {}
for m in re.finditer(r'^\s*output\s+logic\s*(\[.*?\])?\s*(\w+)\s*,?\s*$', head, re.M):
    outs[m[2]] = m[1] or ''
assert len(outs) > 40, len(outs)
assert inst.count('u_dec (') == 1 and inst.count('.clk(dclk)') == 1
k = inst.index('u_dec ('); ports = inst[k + len('u_dec ('):]
decl, cmp, n = [], [], 0
WHEN = {'fl_rdata8': 'tw_fl[1] && '}                  # the ring's model gives random samples in the clocks nobody asked for (rtl/pic_ring.sv)
# registers inside dec_top that move behind the last reason to run, by one clock or a few (rtl/dec_host.sv): the hold must not be what they need
INNER = ['flushed_cnt', 'fb2_free', 'rel_next', 'rel_upto', 'u_fc.hq'] + [f'u_fc.g_p[{p}].u_pl.{x}' for p in range(3) for x in ('hdr', 'lh', 'ch')]
def port(m):
    global n
    name, tail = m[1], m[2]
    if name not in outs:
        return m[0]
    ex = name if not tail else tail[1:-1].strip()
    if not ex:                                    # not connected
        return m[0]
    n += 1
    decl.append(f'    logic [$bits({ex})-1:0] tw_{name};')
    if name != 'perf_val':
        cmp.append((name, ex))
    return f'.{name}(tw_{name})'
new = re.sub(r'\.(\w+)(\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\))?', port, ports)
twin = inst[:k] + 'u_twin (' + new
twin = twin.replace('.clk(dclk)', '.clk(clk)')
lines = '\n'.join(f'            if ({WHEN.get(p) or ""}{ex} !== tw_{p}) $fatal(1, "gate_twin: t=%0t {p} is %h, on the clock that never stops %h (shut %b, awake %b)", $time, {ex}, tw_{p}, dec_shut, awake);' for p, ex in cmp)
lines += '\n' + '\n'.join(f'            if (u_dec.{x} !== u_twin.{x}) $fatal(1, "gate_twin: t=%0t {x} is not what it is on the clock that never stops (shut %b, awake %b)", $time, dec_shut, awake);' for x in INNER)
block = f'''
    // ---- the twin (tools/gate_twin.py)
{chr(10).join(decl)}
{twin}
    logic [1:0] tw_fl; always_ff @(posedge clk) tw_fl <= rst ? 2'b0 : {{tw_fl[0], frd_re}};
    logic tw_up; logic [3:0] tw_r; longint tw_n; int tw_shut, tw_old; initial begin tw_old = 0; tw_r = '0; tw_up = 1'b0; tw_n = 0; tw_shut = 0; end
    always @(posedge clk) begin
        if (!aresetn) tw_up <= 1'b1;
        tw_r <= {{tw_r[2:0], rst}}; if (rst && !tw_r[0]) tw_old <= tw_shut;     // (PERF_VAL shows a reset some clocks late: until then the clocks from before it count as well)
        tw_shut <= rst ? 0 : tw_shut + 32'(dec_shut);
        if (tw_up && aresetn) begin
            tw_n <= tw_n + 1;
{lines}
            if (perf_val !== tw_perf_val && !dec_shut && (tw_perf_val - perf_val > 32'(tw_shut + (|tw_r ? tw_old : 0))))
                $fatal(1, "gate_twin: t=%0t PERF_VAL of counter %0d is %0d, on the clock that never stops %0d, and the clock stood still for %0d", $time, perf_sel, perf_val, tw_perf_val, tw_shut);
        end
    end
    final $display("[gate_twin] %0d clocks compared, {len(cmp)} outputs, {len(INNER)} registers", tw_n);
'''
out.parent.mkdir(parents=True, exist_ok=True)
t = s[:j] + block + s[j:]
if not out.exists() or out.read_text() != t:
    out.write_text(t)
print(f'gate_twin: {len(cmp)} outputs compared, {out}')
