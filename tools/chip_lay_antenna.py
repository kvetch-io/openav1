#!/usr/bin/env python3
"""chip_lay_antenna.py <tech.lef> <cells used.lef> <cells with gate areas.lef> <out tech.lef> <out cells.lef>: what OpenROAD needs to see an antenna (K60-297,
docs/chip-layout-itx.md)

Nangate45's technology LEF has no antenna limit and the cell LEF of the flow no gate areas: OpenROAD then answers "0 violations" to every layout. The limit put in
is the one of the FreePDK45 deck that KLayout checks: the metal of one layer hanging on a gate at most 300 times the gate's area, no limit once a transistor's
diffusion is connected. The areas come from the library's own second LEF (NangateOpenCellLibrary.macro.lef). ANTENNA_X1 has no diffusion area there: DIODE below is ASSUMED."""
import re
import sys

DIODE = 0.1
tech, used, full, otech, ocells = sys.argv[1:]
rule = '  ANTENNAMODEL OXIDE1 ;\n  ANTENNADIFFAREARATIO PWL ( ( 0 300 ) ( 0.001 300 ) ( 0.01 1000000 ) ( 1000 1000000 ) ) ;\n'
t, n = re.subn(r'^(LAYER (metal\d+)\n.*?)(^END \2)', lambda m: m[1] + rule + m[3], open(tech).read(), flags=re.S | re.M)
assert n == 10, n
open(otech, 'w').write(t)
macro = lambda s: re.finditer(r'^MACRO (\S+)\n(.*?)^END \1', s, re.S | re.M)
pin = r'^(  PIN (\S+)\n)(.*?)(^  END \2)'
area = {(m[1], p[2]): re.findall(r'(ANTENNA(?:GATE|DIFF)AREA)\s+([\d.]+)', p[3]) for m in macro(open(full).read()) for p in re.finditer(pin, m[2], re.S | re.M)}
none = []


def one(m):
    def p(q):
        a = area.get((m[1], q[2]), [])
        if m[1] == 'ANTENNA_X1' and q[2] == 'A':
            a = [('ANTENNADIFFAREA', DIODE)]
        if not a and not re.search(r'USE (POWER|GROUND)', q[3]):
            none.append(f'{m[1]}/{q[2]}')
        return q[1] + ''.join(f'    {k} {v} ;\n' for k, v in a) + re.sub(r'^ *ANTENNA.*\n', '', q[3], flags=re.M) + q[4]
    return f'MACRO {m[1]}\n' + re.sub(pin, p, m[2], flags=re.S | re.M) + f'END {m[1]}'


s = re.sub(r'^MACRO (\S+)\n(.*?)^END \1', one, open(used).read(), flags=re.S | re.M)
open(ocells, 'w').write(s)
print(f'antenna limits on {n} layers, areas on {len(re.findall("ANTENNAGATEAREA", s))} inputs and {len(re.findall("ANTENNADIFFAREA", s))} outputs; signal pins without an area: {len(none)} {" ".join(none[:8])}')
