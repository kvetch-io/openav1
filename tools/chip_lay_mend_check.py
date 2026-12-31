#!/usr/bin/env python3
"""Test of tools/chip_lay_mend.py on a drawing of three nets: a corner whose pieces overlap by half, a gate with too much metal (its wire written over two lines), a via's own square."""
import sys, os, tempfile; sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chip_lay_mend as M

DEF = r'''UNITS DISTANCE MICRONS 2000 ;
COMPONENTS 3 ;
    - a\/g INV_X1 + PLACED ( 0 0 ) N ;
    - b BIG_X4 + PLACED ( 0 0 ) N ;
    - d INV_X1 + PLACED ( 0 0 ) N ;
END COMPONENTS
NETS 3 ;
    - bent ( d A ) + USE SIGNAL
      + ROUTED metal3 ( 2000 2000 ) ( 3000 * 0 ) ( * 4000 ) via3_2
      NEW metal3 ( 60000 60000 ) ( 61000 * 0 )
      NEW metal3 ( 60980 60000 0 ) ( * 62000 ) ;
    - n[3] ( b A ) ( a\/g A ) + USE SIGNAL
      + ROUTED metal2 ( 8000 8000 ) via2_5
     ( 18000 * ) via3_2 ;
    - square ( d A ) + USE SIGNAL
      + ROUTED metal3 ( 30000 30000 ) via3_2 ;
END NETS
'''
LEF = 'MACRO INV_X1\n  PIN A\n ANTENNAGATEAREA 0.02 ;\n  END A\nEND INV_X1\nMACRO BIG_X4\n  PIN A\n ANTENNAGATEAREA 0.2 ;\n  END A\nEND BIG_X4\n'

def item(kind, value, gate=None): return f"<item><category>'{kind}'</category><values><value>{value}</value>" + (f'<value>[#agate] float: {gate}</value>' if gate else '') + '</values></item>'
def run(*items, old=()):
    with tempfile.NamedTemporaryFile('w', suffix='.def') as f:
        f.write(DEF); f.flush(); return M.mend(M.marks(''.join(items)), M.pins(LEF), M.wires(f.name), old)
def refused(*items):
    try: run(*items)
    except SystemExit as e: return str(e)
    raise AssertionError('not refused')

c1 = item('METAL3.1', 'edge-pair: (1.5,0.9744;1.5,1)|(1.465,1.0606;1.465,1.035)'); c2 = item('METAL3.1', 'edge-pair: (1.5,1;1.5256,1)|(1.465,1.035;1.4394,1.035)')
assert run(c1, c2) == [('corner', 'bent', 'metal3', '1.5000', '1.0000')], run(c1, c2)
c3 = item('METAL3.1', 'edge-pair: (30.5,29.9744;30.5,30)|(30.455,30.0606;30.455,30.035)')
assert run(c3) == [('corner', 'bent', 'metal3', '30.4900', '30.0000'), ('corner', 'bent', 'metal3', '30.5000', '30.0000')], run(c3)
kept, moved = ('corner', 'bent', 'metal3', '1.5000', '1.0000'), ('corner', 'bent', 'metal3', '1.5000', '1.3000')
assert run(old=(kept, moved)) == [kept]
assert run(item('METAL3_ANTENNA', 'polygon: (4,3.965;4,4.035;9,4.035;9,3.965)', .02)) == [('diode', 'n[3]', r'a\/g', 'A')]
assert run(item('METAL3_ANTENNA', 'polygon: (4,3.965;4,4.035;9,4.035;9,3.965)', .22)) == [('diode', 'n[3]', r'a\/g', 'A')]     # both gates together: the smaller
assert run(item('METAL4_ANTENNA', 'polygon: (14.93,14.93;14.93,15.07;15.07,15.07;15.07,14.93)', .02)) == [('diode', 'square', 'd', 'A')]
assert 'no repair known' in refused(item('METAL3.2', 'edge-pair: (1,1;1,2)|(2,2;2,1)'))
assert 'no net found' in refused(item('METAL3_ANTENNA', 'polygon: (40,40;40,40.07;50,40.07;50,40)', .02))
inner = lambda kind, value, cell: item(kind, value).replace('<values>', f'<cell>{cell}</cell><values>', 1)           # marks KLayout files under a library cell
OWN = {('SDFF_X1', 'METAL1.5', '0.7300,0.6600 0.9816,0.6600 0.9250,0.7300 0.6734,0.7300')}; at = 'edge-pair: (0.73,0.66;0.9816,0.66)/(0.925,0.73;0.6734,0.73)'
def filed(*a, lib=('SDFF_X1', 'DFF_X1')):
    p = []
    try: return list(M.marks(inner(*a), lib, OWN, p)), p
    except SystemExit as e: return str(e)
assert filed('METAL1.5', at, 'SDFF_X1') == ([], [('SDFF_X1', 'METAL1.5')])                 # on the list: passed over and named
for bad in (('METAL1.5', at, 'DFF_X1'), ('METAL1.4', at, 'SDFF_X1'), ('METAL1.5', at.replace('0.66', '0.67'), 'SDFF_X1')):      # another cell, rule or place: an error
    assert 'not a mark it has by itself' in filed(*bad), bad
assert filed('METAL1.5', at, 'msac')[0], 'a mark of the block itself is kept'
LIM = 'max slew\n\nmax capacitance\n\nPin   Limit  Cap  Slack\n----\n%s/Z   60.65   74.80  -14.15 (VIOLATED)\n'
assert M.sizes(LIM % 'a/g', {r'a\/g': 'BUF_X1'}, {'BUF_X1', 'BUF_X2'}) == [('size', r'a\/g', 'BUF_X2')]
assert M.sizes('max capacitance\n\n', {}, set()) == []
for lim, m in ((LIM % 'b', {'b': 'BUF_X32'}), (LIM.replace('max capacitance', 'max fanout') % 'b', {'b': 'BUF_X1'})):
    try: M.sizes(lim, m, {'BUF_X1', 'BUF_X2'})
    except SystemExit as e: assert 'no repair known' in str(e)
    else: raise AssertionError('not refused')
assert M.delays('-0.003 _1_/W0_D[13]\n-0.028 q[2]\n-0.039 a/b/D\n0.01 x\n') == [('delay', '_1_/W0_D[13]', '1'), ('delay', 'q[2]', '2'), ('delay', 'a/b/D', '3')]
# marks inside a via of the power grid: a sliver is taken out by its name, a via as wide as a wire is no known case; marks() leaves both to slivers()
via = lambda n: f"<item><category>'VIA4.3'</category><cell>VIA_{n}</cell><values><value>polygon: (0,0;0,1;1,1)</value></values></item>"
assert M.slivers(via('via4_5_560_40_1_1_600_600') * 2 + c1) == [('via', 'via4_5_560_40_1_1_600_600')] and run(via('via4_5_560_40_1_1_600_600'), c1, c2) == run(c1, c2)
try: M.slivers(via('via4_5_560_1680_3_1_600_600'))
except SystemExit as e: assert 'no repair known' in str(e)
else: raise AssertionError('not refused')
print('chip_lay_mend: ok')
