#!/usr/bin/env python3
"""chip_lay_macros.py <mems.tsv> <netlist.v> <out.lef> <out.lib> [--ns-per-mm 0.30]: the memories of one block as macros that can be routed (K60-297,
docs/chip-layout-itx.md)

There is no memory compiler. Width, depth and ports decide: area, access time and setup by synth/chip/sram_lib.py's shape_model, the same as in the
floorplan and in chip_synth.sh --macro-shape. The rest follows the 26 fakeram45 macros of OpenROAD-flow-scripts for Nangate45:
  outline     a rectangle of the model's area (the LEF's own area goes into the liberty file), as tall as its pins need and at least as tall as wide x 0.6
  signal pins metal3, 0.07 um squares on the left edge, one every 0.28 um (every second track); MY turns them to the right. No pin on another side
              One write enable a bit, as the netlist has it. In the order of the data path: for each bit Q, D, enable; addresses, enables and clocks in the middle
  power pins  metal4 bars 0.28 um wide, VSS and VDD by turns every 2.24 um, over the height less 2.8 um at both ends
  blocked     metal1 to metal4 over the whole outline but for the pins; metal5 and above are open
  timing      clock to output by shape_model, no load in it, output slew 9 to 227 ps from 5 to 500 fF; setup by shape_model, hold 0.05 ns; pins 5 fF, clocks 25 fF
  antennas    an input is the gate of a NAND2_X1 (0.052 um2), an output has the diffusion of its output (0.13 um2)
ASSUMED throughout: nothing here was measured on a memory."""
import argparse
import math
import os
import re
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'synth', 'chip'))
from sram_lib import ports, shape_model, thresholds      # noqa: E402

STEP, EDGE = 0.28, 2.8                                   # pin pitch; kept free of pins at the lower and upper end
X, Y = 0.28, 1.4                                         # the outline in steps of metal4's pitch and of a cell row: neighbours keep their pins on the tracks


def pins_of(ps):
    """[(name, width, direction, kind)] and the order along the edge"""
    pins = []
    for k, i, ab, db in ps:
        if k == 'a':
            raise SystemExit('chip_lay_macros.py: a port read without a clock: not a macro of a real chip')
        if k == 's':
            pins += [(f'R{i}_CLK', 1, 'INPUT', 'clk'), (f'R{i}_EN', 1, 'INPUT', 'ctl'), (f'R{i}_A', ab, 'INPUT', 'ctl'), (f'R{i}_Q', db, 'OUTPUT', 'q')]
        else:
            pins += [(f'W{i}_CLK', 1, 'INPUT', 'clk'), (f'W{i}_A', ab, 'INPUT', 'ctl'), (f'W{i}_D', db, 'INPUT', 'd'), (f'W{i}_EN', db, 'INPUT', 'd')]
    data = [p for p in pins if p[3] in 'qd']; n = max(p[1] for p in data)
    name = lambda p, b: p[0] if p[1] == 1 else f'{p[0]}[{b}]'
    bits = [(name(p, b), p[2], p[3]) for b in range(n) for p in data if b < p[1]]
    ctl = [(name(p, b), p[2], p[3]) for p in pins if p[3] in ('clk', 'ctl') for b in range(p[1])]
    h = len(bits) // 2
    return pins, bits[:h] + ctl + bits[h:]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('mems'); ap.add_argument('netlist'); ap.add_argument('lef'); ap.add_argument('lib'); ap.add_argument('--ns-per-mm', type=float, default=0.30)
    a = ap.parse_args()
    used = set(re.findall(r'^\s+(c(?:sram|rom)_\d+)\s', open(a.netlist).read(), re.M))
    rows = [l.rstrip('\n').split('\t') for l in open(a.mems)][1:]
    rows = [r for r in rows if r[0] in ('SRAM', 'ROM') and r[1] in used]
    if {r[1] for r in rows} != used:
        raise SystemExit(f'chip_lay_macros.py: {sorted(used - {r[1] for r in rows})} of the netlist are not in {a.mems}')
    if not used: print('no memory in this block')
    lef, lib = open(a.lef, 'w'), open(a.lib, 'w'); seen = {}
    lef.write('VERSION 5.7 ;\nBUSBITCHARS "[]" ;\nDIVIDERCHAR "/" ;\n')
    lib.write('library (chip_lay_macros) {\n  delay_model : table_lookup;\n  time_unit : "1ns";\n  voltage_unit : "1V";\n  current_unit : "1mA";\n  capacitive_load_unit (1, ff);\n'
              '  pulling_resistance_unit : "1kohm";\n  leakage_power_unit : "1nW";\n  nom_voltage : 1.1;\n  nom_temperature : 25;\n  nom_process : 1;\n' + thresholds()
              + '  lu_table_template (slew) { variable_1 : total_output_net_capacitance; index_1 ("5, 500"); }\n')
    for w in sorted({x for r in rows for p in ports(r[11]) for x in p[2:]}):
        lib.write(f'  type (b{w}) {{ base_type : array; data_type : bit; bit_width : {w}; bit_from : {w - 1}; bit_to : 0; downto : true; }}\n')
    for r in rows:
        name, wd, dp, detail = r[1], int(r[4]), int(r[5]), r[11]
        c2q, setup, area = shape_model(wd, dp, 'R' if r[12:13] == ['1'] else detail, a.ns_per_mm)
        ps = ports(detail); pins, order = pins_of(ps)
        h = math.ceil(max(2 * EDGE + len(order) * STEP, math.sqrt(0.6 * area)) / Y - 1e-6) * Y
        w = math.ceil(area / h / X - 1e-6) * X
        nm = f'  FOREIGN {name} 0 0 ;\n'
        lef.write(f'MACRO {name}\n  CLASS BLOCK ;\n{nm}  ORIGIN 0 0 ;\n  SIZE {w:.3f} BY {h:.3f} ;\n  SYMMETRY X Y ;\n')
        y0 = 0.07 + STEP * round((h - len(order) * STEP) / 2 / STEP)      # on metal3's tracks, 0.07 + n x 0.14, when the macro stands on a row
        ys = []
        for i, (n, d, k) in enumerate(order):
            y = y0 + i * STEP; ys.append(y)
            lef.write(f'  PIN {n}\n    DIRECTION {d} ;\n    USE {"CLOCK" if k == "clk" else "SIGNAL"} ;\n    {"ANTENNADIFFAREA 0.13" if k == "q" else "ANTENNAGATEAREA 0.052"} ;\n    PORT\n      LAYER metal3 ;\n        RECT 0 {y - 0.035:.3f} 0.070 {y + 0.035:.3f} ;\n    END\n  END {n}\n')
        bars = {'VSS': [], 'VDD': []}; x = 1.4; i = 0
        while x + 1.4 <= w:
            bars[('VSS', 'VDD')[i % 2]].append(x); x += 2.24; i += 1
        for n, use in (('VDD', 'POWER'), ('VSS', 'GROUND')):
            lef.write(f'  PIN {n}\n    DIRECTION INOUT ;\n    USE {use} ;\n    PORT\n      LAYER metal4 ;\n' + ''.join(f'        RECT {x:.3f} 2.800 {x + 0.28:.3f} {h - 2.8:.3f} ;\n' for x in bars[n]) + f'    END\n  END {n}\n')
        lef.write('  OBS\n')
        for l in ('metal1', 'metal2'):
            lef.write(f'    LAYER {l} ;\n      RECT 0 0 {w:.3f} {h:.3f} ;\n')
        lef.write(f'    LAYER metal3 ;\n      RECT 0.140 0 {w:.3f} {h:.3f} ;\n    LAYER metal4 ;\n')
        xs = sorted((x, x + 0.28) for b in bars.values() for x in b); at = 0.0
        for x0, x1 in xs:
            lef.write(f'      RECT {at:.3f} 0 {x0 - 0.14:.3f} {h:.3f} ;\n'); at = x1 + 0.14
        lef.write(f'      RECT {at:.3f} 0 {w:.3f} {h:.3f} ;\n')
        lef.write(f'  END\nEND {name}\n')
        real = w * h
        lib.write(f'  cell ({name}) {{\n    area : {real:.1f};\n    dont_use : true;\n    dont_touch : true;\n    is_macro_cell : true;\n')

        def pin(n, wi, body):
            lib.write(f'    pin ({n}) {{ {body} }}\n' if wi == 1 else f'    bus ({n}) {{ bus_type : b{wi}; {body} }}\n')
        con = lambda clk, t, v: f'timing () {{ related_pin : "{clk}"; timing_type : {t}_rising; rise_constraint (scalar) {{ values ("{v:.4f}"); }} fall_constraint (scalar) {{ values ("{v:.4f}"); }} }}'
        for n, wi, d, k in pins:
            clk = n.split('_')[0] + '_CLK'
            if k == 'clk':
                pin(n, 1, 'direction : input; clock : true; capacitance : 25;')
            elif k == 'q':
                tr = ' '.join(f'{e}_transition (slew) {{ values ("0.009, 0.227"); }}' for e in ('rise', 'fall'))
                pin(n, wi, f'direction : output; max_capacitance : 500; timing () {{ related_pin : "{clk}"; timing_type : rising_edge; timing_sense : non_unate; cell_rise (scalar) {{ values ("{c2q:.4f}"); }} cell_fall (scalar) {{ values ("{c2q:.4f}"); }} {tr} }}')
            else:
                pin(n, wi, f'direction : input; capacitance : 5; {con(clk, "setup", setup)} {con(clk, "hold", 0.05)}')
        lib.write('  }\n')
        k = (wd, dp, detail.strip()); seen.setdefault(k, [0, w, h, area, real, c2q, setup, len(order)]); seen[k][0] += 1
    lef.write('END LIBRARY\n'); lib.write('}\n')
    print('bits x words  ports                    number  outline um       model um2  outline um2  clk to q ns  setup ns  signal pins')
    for (wd, dp, detail), (n, w, h, area, real, c2q, setup, np) in seen.items():
        print(f'{wd:4} x {dp:<5}  {detail:24} {n:5}  {w:6.2f} x {h:6.2f} {area:10.0f} {real:12.0f} {c2q:12.3f} {setup:9.3f} {np:12}')


if __name__ == '__main__':
    main()
