#!/usr/bin/env python3
"""dec_host.sv with a second dec_top beside the first, on the clock that never stops (tb/runner.py GATE_TWIN=1; docs/chip-idle.md, K60-289).

    tools/gate_twin.py <rtl directory> <output file>

The twin has the same inputs in every clock. Every output of dec_top that dec_host uses is compared in every clock behind the first reset, and some registers
(INNER); the first difference ends the run. perf_val is the exception: the counters of idle clocks stand still while the clock does. There the difference
may be the clocks the gate was shut since the reset, or nothing. Written from the instance's text, so it follows dec_host by itself."""
import os, re, sys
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
READS = os.environ.get('GATE_TWIN_READS')             # ip, ctx or ring: compare that block alone (IP, CTX, RING below): a planted fault shows that they catch it by themselves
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
# state and data of blocks that read a memory one clock and use it in the next (K60-292's cut 4: the filter-intra store, the kept row of segment ids): equal in every
# clock, so nothing is lost between a read and its data; and with the clock stopped their FSMs are at rest, so no read is on its way at all. First in the list, so that a
# planted fault shows here
IP = ['state', 'fq_v', 'fe_q0', 'fe_q1', 'fe_q2', 'fe_q3', 'fe_hit', 'fe_byp']; CTX = ['qst', 'wst', 'cp_i', 'sp_rdata', 'sg_rdata', 'ar_rdata', 'wbusy']
# the final picture's ring (rtl/pic_ring.sv, rtl/pic_slots.sv, K60-266): the flush, on the clock that never stops, reads it and gives its slots back long after the filters'
# last segment. (register, when it means something: these have no reset). At rest, with the clock stopped for RING_LATE clocks: no strip to give, no segment and no read
# on its way, and every slot free, that is every strip read for the last time. The clock may be stopped for a clock or two when a reason has just risen
RING_LATE = 3
SLOTS = ['twos', 'u', 's', 'base', 'freed', 'st_u', 'fin', 'k_end', 'hold', 'strip']
RING = [('w_v', ''), ('r_v1', ''), ('r_v2', ''), *((x, 'r_v1') for x in ('r_p1', 'r_s1')), *((x, 'r_v2') for x in ('r_p2', 'r_s2'))]
RING_P = [(x, f'w_v[{p}]', p) for p in range(3) for x in ('w_l', 'w_s0', 'w_col', 'w_d')]
def ring():
    q = 'g_fb2_ring'; f = f'{q}.u_fb2'; b = f'{f}.u_slots'; r = []
    def eq(x, when=''):
        w = f'u_twin.{f}.{when} && ' if when else ''
        r.append(f'if ({w}u_dec.{x} !== u_twin.{x}) $fatal(1, "gate_twin: t=%0t ring: {x} is %h, on the clock that never stops %h (shut %b, awake %b)", $time, u_dec.{x}, u_twin.{x}, dec_shut, awake);')
    for x in SLOTS: eq(f'{b}.{x}')
    for x, when in RING: eq(f'{f}.{x}', when)
    for x, when, p in RING_P: eq(f'{f}.{x}[{p}]', when)
    eq(f'{q}.n_unit')
    for t in ('u_dec', 'u_twin'):
        r.append(f'if (tw_late && ({t}.{b}.fin || {t}.{b}.strip || {t}.{f}.w_v != 0 || {t}.{f}.r_v1)) $fatal(1, "gate_twin: t=%0t ring: the clock stands still with a strip to give, a segment or a read on its way ({t})", $time);')
        r.append(f'if (tw_late && {t}.{b}.base != {t}.{b}.freed) $fatal(1, "gate_twin: t=%0t ring: the clock stands still with slots not read yet: %0d given, %0d free again ({t})", $time, {t}.{b}.base, {t}.{b}.freed);')
    return '\n'.join('            ' + x for x in r)
def ring_slot():        # a slot's request register: what it asks its two memories for
    a, b = (f'{t}.g_fb2_ring.u_fb2.g_p[p].g_s[s]' for t in ('u_dec', 'u_twin'))
    return f'            if ({a}.c_en !== {b}.c_en || ({b}.c_en != 0 && ({a}.c_we !== {b}.c_we || {a}.c_a !== {b}.c_a))) $fatal(1, "gate_twin: t=%0t ring: plane %0d, slot %0d asks its memories for something else than on the clock that never stops (shut %b, awake %b)", $time, p, s, dec_shut, awake);'
def same(at, regs, rest):
    a, b = f'u_dec.{at}', f'u_twin.{at}'
    r = [f'if ({a}.{x} !== {b}.{x}) $fatal(1, "gate_twin: t=%0t {at}.{x} is %h, on the clock that never stops %h (shut %b, awake %b)", $time, {a}.{x}, {b}.{x}, dec_shut, awake);' for x in regs]
    return r + [f'if (dec_shut && ({b}.{x} != 0 || {a}.{x} != 0)) $fatal(1, "gate_twin: t=%0t the clock stops with {at}.{x} at %h, on the clock that never stops %h", $time, {a}.{x}, {b}.{x});' for x in rest]
reads = '\n'.join('            ' + x for x in same('u_rc.u_ip', IP, ['state', 'fq_v']))
engines = '\n'.join('            ' + x for x in same('u_ts.g_e[e].u_ts.u_ctx', CTX, ['qst', 'wbusy']))
lines = '\n'.join(f'            if ({WHEN.get(p) or ""}{ex} !== tw_{p}) $fatal(1, "gate_twin: t=%0t {p} is %h, on the clock that never stops %h (shut %b, awake %b)", $time, {ex}, tw_{p}, dec_shut, awake);' for p, ex in cmp)
lines += '\n' + '\n'.join(f'            if (u_dec.{x} !== u_twin.{x}) $fatal(1, "gate_twin: t=%0t {x} is not what it is on the clock that never stops (shut %b, awake %b)", $time, dec_shut, awake);' for x in INNER)
ring_checks, slot_checks = ring(), ring_slot()
if READS:
    assert READS in ('ip', 'ctx', 'ring')
    lines = ''; reads = reads if READS == 'ip' else ''; engines = engines if READS == 'ctx' else ''
    if READS != 'ring': ring_checks = slot_checks = ''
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
{reads}
{lines}
            if ({int(not READS)} && perf_val !== tw_perf_val && !dec_shut && (tw_perf_val - perf_val > 32'(tw_shut + (|tw_r ? tw_old : 0))))
                $fatal(1, "gate_twin: t=%0t PERF_VAL of counter %0d is %0d, on the clock that never stops %0d, and the clock stood still for %0d", $time, perf_sel, perf_val, tw_perf_val, tw_shut);
        end
    end
    for (genvar e = 0; e < TE; e++) begin : g_tw_e
        always @(posedge clk) if (tw_up && aresetn) begin
{engines}
        end
    end
    logic [{RING_LATE - 1}:0] tw_sh; logic tw_late; initial tw_sh = '0;                    // the clock has stood still for so long
    always @(posedge clk) tw_sh <= rst ? '0 : {{tw_sh[{RING_LATE - 2}:0], dec_shut}};
    assign tw_late = dec_shut && (&tw_sh);
    generate if (FRAME_URAM != 0 && FRAME_WIN2 > 0) begin : g_tw_ring
        always @(posedge clk) if (tw_up && aresetn && !rst) begin
{ring_checks}
        end
        for (genvar p = 0; p < 3; p++) begin : g_tw_p for (genvar s = 0; s < FB2_SLOTS; s++) begin : g_tw_s
            always @(posedge clk) if (tw_up && aresetn && !rst) begin
{slot_checks}
            end
        end end
    end endgenerate
    final $display("[gate_twin] %0d clocks compared, {len(cmp)} outputs, {len(INNER) + len(IP)} registers, {len(CTX)} an engine, {len(SLOTS) + len(RING) + len(RING_P) + 1} of the picture's ring and 3 a slot and plane", tw_n);
'''
out.parent.mkdir(parents=True, exist_ok=True)
t = s[:j] + block + s[j:]
if not out.exists() or out.read_text() != t:
    out.write_text(t)
print(f'gate_twin: {len(cmp)} outputs compared, {out}')
