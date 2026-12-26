#!/usr/bin/env python3
"""gen_y4m_foliage.py <out.y4m> --w W --h H [--frames 8 --seed 1 --leaf 5 --cover 1.2 --speed 1.0 --pan 0.7 --noise 1.5
--contrast 1.0 --blur 0 --twigs 0 --sky 0 --flat ...]: a picture as busy as leaves against a sky, generated, for encoder
test streams (AV1-23). 4:2:0, 8 bit (--ten: 10). tools/gen_foliage_streams.sh has the options of the streams in streams/inter.

Thousands of small shaded ellipses at three depths lie over a smooth sky. Each depth pans at its own rate, each ellipse
sways on its own, and every frame gets new noise. So an encoder finds small blocks, many motion vectors, compound
prediction with difference weights, and residuals in every superblock row. The generated pictures the other streams
come from (gen_y4m_motion.py's smooth shapes, gen_y4m_diamonds.py) are too calm for that in a tall narrow picture.
--flat puts smooth or still rectangles beside the leaves, for large and for skipped blocks. Nothing in it comes from a photograph or a film."""
import argparse
import numpy as np

ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument("out"); ap.add_argument("--w", type=int, required=True); ap.add_argument("--h", type=int, required=True)
ap.add_argument("--frames", type=int, default=8); ap.add_argument("--seed", type=int, default=1)
ap.add_argument("--leaf", type=float, default=5.0, help="mean half length of an ellipse, pixels")
ap.add_argument("--cover", type=float, default=1.2, help="ellipse area over picture area, all depths")
ap.add_argument("--speed", type=float, default=1.0, help="sway, pixels"); ap.add_argument("--pan", type=float, default=0.7, help="pan of the nearest depth, pixels a frame")
ap.add_argument("--noise", type=float, default=1.5); ap.add_argument("--contrast", type=float, default=1.0)
ap.add_argument("--blur", type=float, default=0.0, help="softness of the lens, 0 to 1: weight of a 3x3 mean"); ap.add_argument("--twigs", type=int, default=0, help="straight dark lines, on the nearest depth")
ap.add_argument("--sky", type=float, default=0.0, help="0 to 1: how much thinner the leaves are at the top than at the bottom")
ap.add_argument("--flat", action="append", default=[], metavar="X0,Y0,X1,Y1,GLOW,GRAIN", help="a rectangle without leaves and without new noise: a smooth sky whose brightness and colour drift by GLOW a frame, with a fixed grain of GRAIN (a wall)")
ap.add_argument("--ten", action="store_true", help="write 10-bit samples: the 8-bit picture times four")
a = ap.parse_args()
rng = np.random.default_rng(a.seed)
W, H, M = a.w, a.h, 24                                       # M: margin around the picture that leaves may come in from
n = int(a.cover * (W + 2 * M) * (H + 2 * M) / (np.pi * a.leaf * a.leaf * 0.5))
depth = np.sort(rng.integers(0, 3, n))                       # far first
L = dict(x=rng.uniform(-M, W + M, n), y=rng.uniform(-M, H + M, n), r=a.leaf * rng.uniform(0.5, 1.6, n), k=rng.uniform(0.35, 0.7, n),
         th=rng.uniform(0, np.pi, n), lum=np.array([70, 58, 48])[depth] + a.contrast * rng.normal(0, 16, n), sh=a.contrast * rng.uniform(-14, 14, n),
         u=rng.normal(118, 4, n), v=rng.normal(122, 4, n), ph=rng.uniform(0, 2 * np.pi, n), w=rng.uniform(0.3, 1.1, n), am=a.speed * rng.uniform(0.2, 1.6, n))
L["k"] *= rng.random(n) >= a.sky * (1 - L["y"] / H)            # the leaves that the sky takes: no height, not drawn
rate = np.array([0.3, 0.6, 1.0])[depth]
T = [(rng.uniform(-M, W + M), rng.uniform(0, H), rng.uniform(0, np.pi), rng.uniform(30, 120), rng.uniform(0.7, 2.2), rng.uniform(25, 60)) for _ in range(a.twigs)]
yy, xx = np.mgrid[0:H, 0:W].astype(float)
sky = 205 - 40 * yy / H + 6 * np.sin(xx / 37.0 + 1) * np.cos(yy / 53.0)
with open(a.out, "wb") as f:
    f.write(f"YUV4MPEG2 W{W} H{H} F50:1 Ip A1:1 {'C420p10 XYSCSS=420P10' if a.ten else 'C420jpeg'}\n".encode())
    for t in range(a.frames):
        y = sky.copy(); u = np.full((H, W), 131.0); v = np.full((H, W), 126.0)
        cx = L["x"] + a.pan * rate * t + L["am"] * np.sin(L["ph"] + L["w"] * t)
        cy = L["y"] + 0.35 * a.pan * rate * t + 0.6 * L["am"] * np.cos(L["ph"] + 0.8 * L["w"] * t)
        for i in range(n):
            r = L["r"][i]; x0, x1 = max(0, int(cx[i] - r - 1)), min(W, int(cx[i] + r + 2)); y0, y1 = max(0, int(cy[i] - r - 1)), min(H, int(cy[i] + r + 2))
            if x0 >= x1 or y0 >= y1 or not L["k"][i]:
                continue
            c, s = np.cos(L["th"][i]), np.sin(L["th"][i]); dx, dy = xx[y0:y1, x0:x1] - cx[i], yy[y0:y1, x0:x1] - cy[i]
            p, q = (c * dx + s * dy) / r, (c * dy - s * dx) / (r * L["k"][i])
            m = np.clip((1 - np.sqrt(p * p + q * q)) * r * L["k"][i] + 0.5, 0, 1)                 # soft edge, one pixel
            y[y0:y1, x0:x1] += m * (L["lum"][i] + L["sh"][i] * p - y[y0:y1, x0:x1])
            u[y0:y1, x0:x1] += m * (L["u"][i] - u[y0:y1, x0:x1]); v[y0:y1, x0:x1] += m * (L["v"][i] - v[y0:y1, x0:x1])
        for x, yt, th, ln, wd, lum in T:                     # a line of length 2 ln and half width wd
            c, s = np.cos(th), np.sin(th); dx, dy = xx - x - a.pan * t, yy - yt - 0.35 * a.pan * t
            m = np.clip(wd + 0.5 - np.abs(c * dy - s * dx), 0, 1) * (np.abs(c * dx + s * dy) < ln)
            y += m * (lum - y)
        if a.blur:
            p = np.pad(y, 1, mode="edge"); mean = sum(p[i:i + H, j:j + W] for i in range(3) for j in range(3)) / 9
            y += a.blur * (mean - y)
        y += rng.normal(0, a.noise, y.shape)
        for k, (x0, y0, x1, y1, glow, grain) in enumerate(tuple(map(float, z.split(","))) for z in a.flat):
            at = np.s_[int(y0):int(y1), int(x0):int(x1)]; px, py = xx[at] - x0, yy[at] - y0
            g = grain * np.random.default_rng(a.seed + k).normal(0, 1, (3, *px.shape))
            y[at] = 150 - 0.25 * py + 0.1 * px + glow * t * np.sin(px / 41.0 + 0.5) + g[0]
            u[at] = 135 - 0.12 * py + 0.4 * glow * t * np.cos(px / 47.0) + g[1]; v[at] = 120 + 0.12 * px - 0.4 * glow * t * np.sin(py / 43.0) + g[2]
        sub = lambda z: (z[0::2, 0::2] + z[1::2, 0::2] + z[0::2, 1::2] + z[1::2, 1::2]) / 4
        f.write(b"FRAME\n")
        for z in (y, sub(u), sub(v)):
            z = np.clip(np.rint(z), 0, 255).astype(np.uint8); f.write((z.astype("<u2") * 4 if a.ten else z).tobytes())
