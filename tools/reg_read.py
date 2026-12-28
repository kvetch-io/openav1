#!/usr/bin/env python3
"""reg_read.py <decoder.json> <masks.json>: is every bit of the frame registers that the decoder's parts read among those their copies keep (K60-277)?

decoder.json: dec_host with REG_COPIES=1, synthesis code, REG_WHOLE (the copies keep whole headers), modules kept apart; masks.json: tb/reg_masks.sv.
A bit is read when a cell takes it, through all levels of the hierarchy; a flip-flop or a multiplexer takes a data bit only when its own output bit is
read. LH and CH are left to tools/prove_reg_small.sh (their readers pick a field by an index), gm_params to reg_gm's check at every start.
Exit 1 and the bits when one is missing. Prints an OK line."""
import functools
import json
import re
import sys

sys.setrecursionlimit(10000)
FIELDS = "hdr ihdr rh lh ch ref_planes ref_dims ref_scales ref_slot ref_cfg cur_planes cur_cfg mf_nsrc mf_src_base mf_src_rowb mf_src_sign mf_src_tocur mf_src_off mf_dst_dist eng_mask col_start col_end lane_order n_tile_cols".split()
PORTS = "rh lh ch ref_slot ref_planes ref_dims ref_scales ref_fmt16 ref_pk10 cur_planes cur_fmt16 cur_pk10 eng_mask col_start col_end lane_order n_tile_cols mf_dst_dist".split()   # tied to 0 in dec_host
GM = range(49, 49 + 1008)                                       # ihdr's gm_params


def read_bits(mods):
    @functools.lru_cache(None)
    def loads(mod):
        m, used, back = mods[mod], set(), {}
        for p in m['ports'].values():
            if p['direction'] != 'input':
                used |= {b for b in p['bits'] if not isinstance(b, str)}
        for c in m['cells'].values():
            sub, con, ff = mods.get(c['type']), c['connections'], 'dff' in c['type'] and c['type'].startswith('$')
            inner = loads(c['type']) if sub is not None and sub['cells'] else None
            data, q = ('D', 'Q') if ff else ('AB', 'Y') if c['type'] == '$mux' else ('', '')
            for n, bits in con.items():
                d = c.get('port_directions', {}).get(n) or (sub and sub['ports'][n]['direction'])
                if d == 'output':
                    continue
                for i, b in enumerate(bits):
                    if isinstance(b, str):
                        continue
                    if data and n in data:
                        back.setdefault(con[q][i], []).append(b)
                    elif inner is None or sub['ports'][n]['bits'][i] in inner:
                        used.add(b)
        todo = list(used)
        while todo:
            for b in back.get(todo.pop(), ()):
                if b not in used:
                    used.add(b); todo.append(b)
        return frozenset(used)
    return loads


def main():
    mods, masks = (json.load(open(a))['modules'] for a in sys.argv[1:3])
    loads = read_bits(mods)
    top = next(k for k in mods if k.startswith('dec_top'))
    m, used = mods[top], loads(top)
    mask = {k: v['bits'] for k, v in next(iter(masks.values()))['ports'].items()}
    keep = {k: [b == '1' for b in v] for k, v in mask.items()}
    assert all(b in ('0', '1') for v in mask.values() for b in v), "a mask is no constant"
    w = {n: len(m['ports'][n]['bits']) for n in ('hdr', 'ihdr', 'rh', 'lh', 'ch', 'ref_planes', 'ref_dims', 'ref_scales', 'ref_slot', 'cur_planes', 'mf_nsrc', 'mf_src_base', 'mf_src_rowb', 'mf_src_sign', 'mf_src_tocur', 'mf_src_off', 'mf_dst_dist')}
    w.update(ref_cfg=2, cur_cfg=2, eng_mask=8, lane_order=32, n_tile_cols=6)
    w['col_start'] = w['col_end'] = (len(mask['e']) - sum(w.values())) // 2
    bad, read, kept, taps = [], 0, 0, 0

    def look(where, name, bits, have, skip=()):
        nonlocal read, kept
        got = [i for i, b in enumerate(bits) if b in used]
        read += len(got); kept += sum(have)
        miss = [i for i in got if not have[i] and i not in skip]
        if miss:
            bad.append(f"{where} reads {name} bits {miss[:12]}{' ...' if len(miss) > 12 else ''}, which its copy leaves out")

    for cn, c in m['cells'].items():
        if not re.sub(r'^\\', '', c['type']).startswith('reg_tap'):
            continue
        k = 'e' if '.g_e[' in cn else 'r' if cn.endswith('u_rec') else 'q' if cn.endswith('u_teg') else 'l'
        v, hi, taps = c['connections']['v'], len(mask['e']), taps + 1
        for n in FIELDS:
            lo = hi - w[n]
            if n not in ('lh', 'ch'):
                look(cn, n, v[lo:hi], keep[k][lo:hi] if not (k == 'l' and '.g_p[0]' not in cn and n == 'hdr') else [False] * w[n], GM if n == 'ihdr' else ())
            hi = lo
        assert hi == 0
    look('dec_top', 'port hdr', m['ports']['hdr']['bits'], keep['ph'])
    look('dec_top', 'port ihdr', m['ports']['ihdr']['bits'], keep['pi'])
    for n in PORTS:
        look('dec_top', 'port ' + n, m['ports'][n]['bits'], [False] * len(m['ports'][n]['bits']))
    assert taps >= 6 and read > 5000, (taps, read)
    for b in bad:
        print("reg_read:", b)
    if bad:
        sys.exit(1)
    print(f"{taps} copies and the ports: {read} bits read, {kept} kept")


main()
