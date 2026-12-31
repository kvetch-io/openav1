#!/usr/bin/env python3
"""gate_powerup_net.py <chip dir> [--clocks 16]: does the reset put every state register of the mapped netlist right, with the gate on the decoder's clock asleep or not?
(K60-289; docs/chip-idle.md)

Synthesis codes many state registers one-hot. With no bit set, or with several, most of them never find back by themselves: only an edge with the reset up puts them right. tools/gate_powerup.py
looks at the RTL, which has no such states. Here the netlist itself runs (netlist_rd.v: after mapping, the library's clock gates and OpenROAD's repair) for the shortest reset the data sheet allows, with every register, the gate's
own among them, every memory and every input unknown (tools/netlist_reset.cpp). What is known then is the same from every start.
  power  aresetn low from the first clock                      soft  CTRL bit 0 held at 1, aresetn high: a decoder in ANY state, asleep in the middle of anything
         A reset register takes CTRL bit 0 as it will be after the write under way (dec_host.sv, rst_d). A bit that stays at 1 has no write under way that clears it: byte
         enable 0 of the write (reg_q[32], reg_bus_pkg) is held at 0. Everything else of the bus stays unknown. That these registers follow CTRL is checked in simulation, in
         every suite (dec_host.sv, "dec_top's resets are").
Each as built, and with the gate's enable held at 1: no register may take longer. Then a planted fault: the gate shut during the reset.
dec_top's reset comes from a register for each tile engine and one for the rest (rtl/rst_ff.sv, K60-304): as many must be in the netlist, each known after one edge,
and with any one of them held at 0 some state registers must stay unknown."""
import argparse, collections, json, os, re, subprocess, sys
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__))); sys.path.insert(0, ROOT + '/tools')
import chip_power as cp     # noqa: E402
ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter); ap.add_argument('chip'); ap.add_argument('--clocks', type=int, default=16); ap.add_argument('--keep', action='store_true', help='the converted netlist that is there')
a = ap.parse_args(); chip = os.path.abspath(a.chip); w = f'{chip}/powerup'; os.makedirs(w, exist_ok=True); R = a.clocks; exe = f'{w}/netlist_reset'
cp.sh(['g++', '-O2', '-o', exe, f'{ROOT}/tools/netlist_reset.cpp'], log=f'{w}/gxx.log')
if not (a.keep and os.path.exists(f'{w}/info.json')):
    info = {}; cp.replay_netlist(chip, 'dec_host', f'{w}/net', info); json.dump(info, open(f'{w}/info.json', 'w'))
info = json.load(open(f'{w}/info.json')); regs = info['regs']; at = {n: q for n, q in regs}
if len(info['block_gates']) != 1:
    sys.exit(f"%Error: gates on whole blocks: {info['block_gates']}, not one")
(gate, en), = info['block_gates'].items(); print(f"{len(regs)} registers, {sum(info['behind'])} of them behind {gate}; shortest reset {R} clocks")


def run(clocks, *hold):
    o = subprocess.run([exe, f'{w}/net', str(clocks), *hold, f'?{en}'], capture_output=True, text=True)
    if o.returncode:
        sys.exit('%Error: ' + o.stderr)
    l = o.stdout.splitlines(); r = [x.split()[1:] for x in l if x.startswith('REG')]; assert len(r) == len(regs)
    return l[0].split()[2], [(int(s), v) for s, v in r]


# the re-coded state registers and their codes: from the log of the synthesis. "  011 -> 1----": the state's own bit is 1, the others are 0
NO_RESET = ('ws_ph', 'fmode_s')               # they hold data, no reset clears them (K60-293: the chip's flow is to keep the RTL's code for them)
fsm = {}; log = open(f'{chip}/yosys.log', errors='replace').read()
for m in re.finditer(r"Recoding FSM `\$fsm\$\\([^$']+)\$\d+' from module `\\?([^']+)' using[^\n]*\n\s*mapping auto encoding to `one-hot`[^\n]*\n((?:  [01-]+ -> [01-]+\n)+)", log):
    mod, reg = m[2], m[1]; path = mod.split('$', 1)[1] if '$' in mod else mod      # <module>$dec_host.<path>
    fsm[re.sub(r'^dec_host\.?', '', path).replace('.', '/') + '/' + reg] = [l.split('-> ')[1][::-1].index('1') for l in m[3].splitlines()]
said = log.count('Recoding FSM `')          # a register that this reading misses must not just be missing from the count
if len(fsm) != said:
    sys.exit(f'%Error: the log re-codes {said} state registers, {len(fsm)} of them were read')
if os.path.exists(f'{chip}/fsm.tsv'):       # the flow's own list (synth/chip/chip_fsm.cc, K60-293)
    want = sum(l.split('\t')[4] == 're-coded' for l in open(f'{chip}/fsm.tsv').read().splitlines()[1:])
    if want != said:
        sys.exit(f'%Error: fsm.tsv has {want} registers to be re-coded, the log re-codes {said}')
flat = lambda n: re.sub(r'\[\d+\]$', '', n).replace('.', '/').lstrip('/')          # a register's name without its bit
bits = collections.defaultdict(list)
for i, (n, _) in enumerate(regs):
    bits[flat(n)].append(i)
found = sorted(f for f in fsm if f in bits); lost = sorted(set(fsm) - set(found)); kind = lambda f: re.sub(r'\[\d+\]', '[*]', f)
print(f'one-hot state registers: {len(fsm)} in the log, {len(found)} found in the netlist' + (f'; not found: {lost[:8]}' if lost else ''))
te = int(re.findall(r'\bTE=(\d+)', open(f'{chip}/config.txt').read())[-1])
ffs = {int(m[1]): i for i, (n, _) in enumerate(regs) for m in [re.fullmatch(r'rst_e\[(\d+)\]', n)] if m}   # (a register is called after the net it drives)
if sorted(ffs) != list(range(te + 1)):
    sys.exit(f"%Error: reset registers of dec_top in the netlist: {sorted(ffs)}, one for each of {te} engines and one for the rest are wanted")
print(f"reset registers of dec_top: {len(ffs)}, not merged")
rst = f"{info['inputs']['aresetn']}"; ctrl = at['ctrl[0]']; be0 = at['reg_q[32]']; bad = bool(lost) or not found; none = set()
for name, hold in (('power', (f'{rst}=0',)), ('soft', (f'{rst}=1', f'{ctrl}=1', f'{be0}=0'))):
    e, r = run(R, *hold); e1, r1 = run(R, *hold, f'{en}=1'); hold_long = run(4 * R, *hold)[1]
    late = [i for i in range(len(regs)) if (r[i][0] if r[i][0] >= 0 else 1 << 30) > (r1[i][0] if r1[i][0] >= 0 else 1 << 30)]
    known = [i for i in range(len(regs)) if info['behind'][i] and r[i][0] >= 0]; more = [i for i in range(len(regs)) if info['behind'][i] and r[i][0] < 0 <= hold_long[i][0]]
    print(f"{name}: the gate's enable in the {R} clocks: {e} -> {e.count('1')} edges; behind it {len(known)} registers known, the last after {max(r[i][0] for i in known)} clocks; known only after a longer reset: {len(more)}; later than with the gate open: {len(late)}")
    good, wrong = {}, []
    for f in found:
        s = [r[i] for i in bits[f]]
        have = {int(re.search(r'\[(\d+)\]$', regs[i][0])[1]): r[i][1] for i in bits[f]}          # (synthesis drops a bit that nothing reads: with it gone, its state is all bits 0)
        if any(x < 0 for x, _ in s) or not any(all((v == '1') == (b == one) for b, v in have.items()) for one in fsm[f]):
            wrong.append(f)
        else:
            good[f] = max(x for x, _ in s)
    none.update(wrong); h = collections.Counter(good.values())
    print(f"  one-hot, in one of its codes at the end of the reset: {len(good)} of {len(found)}, after how many clocks: {dict(sorted(h.items()))}")
    if wrong:
        print(f'  not put right, no reset clears them: {len(wrong)}: ' + ', '.join(f'{k} x{n}' for k, n in sorted(collections.Counter(map(kind, wrong)).items())))
    bad |= e != '1' * R or bool(late) or bool(more) or any(f.split('/')[-1] not in NO_RESET for f in wrong)
    for fault, want, g in ('shut during the reset', 0, f'{en}=0'),:
        ef, rf = run(R, *hold, g); lost_ = [f for f in good if info['behind'][bits[f][0]] and any(rf[i][0] < 0 for i in bits[f])]; behind = [f for f in good if info['behind'][bits[f][0]]]
        print(f"  planted, the gate {fault}: {len(lost_)} of {len(behind)} of these registers not put right -> {'caught' if len(lost_) == len(behind) and behind else 'NOT CAUGHT'}"); bad |= not behind or len(lost_) != len(behind)
    if name == 'power':
        slow = [k for k, i in ffs.items() if r[i] != (min(r[j][0] for j in ffs.values()), '1')]; bad |= bool(slow)
        print(f"  reset registers: 1 after {sorted({r[i][0] for i in ffs.values()})} clocks" + (f'; NOT RIGHT: {slow}' if slow else ''))
        for k, i in sorted(ffs.items()):
            rf = run(R, *hold, f'{regs[i][1]}=0')[1]; lost_ = [f for f in good if any(rf[j][0] < 0 for j in bits[f])]
            print(f"  planted, reset register {k} at 0: {len(lost_)} one-hot registers not put right -> {'caught' if lost_ else 'NOT CAUGHT'}"); bad |= not lost_
print(('%Error: ' if bad else 'OK: ') + str({'reset_clocks': R, 'fsm': len(found), 'no_reset': sorted({f.split('/')[-1] for f in none})})); sys.exit(bad)
