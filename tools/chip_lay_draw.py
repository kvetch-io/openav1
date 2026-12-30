#!/usr/bin/env python3
"""chip_lay_draw.py <draw_STAGE.txt> <out.png> placement|up|across <title>: a block's placement, or how full the global router's cells are (K60-297). Needs Pillow

The text file comes from synth/chip/lay/dump.tcl. "up": metal2, 4 and 6 together, "across": metal3 and 5. Red to white: more wires asked for than tracks left after the reserve."""
import sys

from PIL import Image, ImageDraw, ImageFont

KIND = {'logic': (96, 125, 139), 'buffer': (240, 160, 48), 'register': (66, 133, 244), 'clock': (220, 60, 60)}
MEM, INK, BG = (52, 58, 70), (30, 30, 30), (255, 255, 255)


def font(n):
    try:
        return ImageFont.truetype('/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf', n)
    except OSError:
        return ImageFont.load_default()


def ramp(r):
    """0 pale, 1 orange, above 1 red to dark"""
    if r <= 1:
        return tuple(int(a + (b - a) * r * r) for a, b in zip((235, 243, 250), (250, 190, 90)))
    q = min(1, (r - 1) / 0.5); return tuple(int(a + (b - a) * q) for a, b in zip((225, 50, 40), (90, 0, 40)))


def main():
    src, out, what, title = sys.argv[1:5]; L = [l.split() for l in open(src)]
    W, H = float(L[0][3]), float(L[0][4]); S = 1500 / max(W, H); X0, Y0 = 60, 110; w, h = int(W * S), int(H * S)
    im = Image.new('RGB', (max(w + 2 * X0, 900), h + Y0 + 130), BG); d = ImageDraw.Draw(im); box = lambda b: [X0 + b[0] * S, Y0 + h - b[3] * S, X0 + b[2] * S, Y0 + h - b[1] * S]
    d.text((X0, 24), title, INK, font(30)); inst = [(l[0], [float(x) for x in l[1:5]]) for l in L if l[0] in KIND or l[0] in ('memory', 'pin')]
    if what == 'placement':
        for k in ('logic', 'register', 'buffer', 'clock'):
            for kk, b in inst:
                if kk == k:
                    q = box(b); d.rectangle([q[0], q[1], max(q[0], q[2] - 1), max(q[1], q[3] - 1)], KIND[k])
        for k, b in inst:
            if k == 'memory': d.rectangle(box(b), MEM, (150, 160, 180))
        items = [(MEM, 'memory')] + [(KIND[k], k) for k in KIND]
    else:
        g = next(float(l[3]) for l in L if l[0] == 'grid'); use = cap = over = 0; full = tot = 0
        for l in L:
            if l[0] != what: continue
            for y, v in enumerate(l[2:]):
                u, c = map(float, v.split('/')); x = int(l[1]); use += u; cap += c; over += max(0, u - c); tot += 1; full += u > c
                d.rectangle(box([x * g, y * g, (x + 1) * g, (y + 1) * g]), ramp(u / c if c else (0 if not u else 2)))
        for k, b in inst:
            if k == 'memory': d.rectangle(box(b), None, (70, 80, 100), 2)
        items = [(ramp(0.3), '30 %'), (ramp(0.8), '80 %'), (ramp(1), '100 %'), (ramp(1.1), '110 %'), (ramp(1.5), '150 % and more')]
        d.text((X0, 66), f"{use:,.0f} track pieces asked for, {cap:,.0f} there ({100 * use / cap:.0f} %); {100 * full / tot:.0f} % of the cells over their limit", INK, font(20)); print(out, use, cap, over, full / tot)
    for k, b in inst:
        if k == 'pin': d.rectangle([v + e for v, e in zip(box(b), (-1, -1, 1, 1))], (0, 150, 100))
    d.rectangle([X0, Y0, X0 + w, Y0 + h], None, INK, 2); y = Y0 + h + 24; x = X0
    for c, t in items + [((0, 150, 100), 'pins')]:
        d.rectangle([x, y, x + 24, y + 24], c, INK); d.text((x + 32, y), t, INK, font(20)); x += 60 + d.textlength(t, font(20))
    n = next(s for s in (10, 20, 50, 100, 200) if s * S > 120); d.line([X0, y + 60, X0 + n * S, y + 60], INK, 4); d.text((X0 + n * S + 12, y + 48), f'{n} um', INK, font(20)); im.save(out, dpi=(150, 150))


main()
