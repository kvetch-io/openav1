#!/usr/bin/env python3
"""gen_y4m_scene.py <out.y4m> <width> <height> <frames> [--split] [--noise S] [--seed N] [--bd 8|10]: a drawn scene, free of anybody's rights: soft
relief of several octaves, hard edges at all angles, fine gratings and text-like marks, sensor noise, panning slowly, with a few
moving discs. Made for loop restoration at 4K (K60-257), where the freely licensed clips at hand have none.
--split: only the left half has the scene; the right half is one flat colour without noise, so that a filter has all its work left."""
import argparse
import numpy as np


def octave(rng, w, h, cell):
    g = rng.standard_normal((h // cell + 3, w // cell + 3)).astype(np.float32)
    y, x = np.arange(h, dtype=np.float32) / cell, np.arange(w, dtype=np.float32) / cell
    yi, xi = y.astype(int), x.astype(int); fy, fx = y - yi, x - xi
    fy, fx = (fy * fy * (3 - 2 * fy))[:, None], (fx * fx * (3 - 2 * fx))[None]
    a, b = g[yi][:, xi] * (1 - fx) + g[yi][:, xi + 1] * fx, g[yi + 1][:, xi] * (1 - fx) + g[yi + 1][:, xi + 1] * fx
    return a * (1 - fy) + b * fy


def main():
    p = argparse.ArgumentParser(); p.add_argument("out"); p.add_argument("w", type=int); p.add_argument("h", type=int); p.add_argument("n", type=int)
    p.add_argument("--split", action="store_true"); p.add_argument("--noise", type=float, default=3.0); p.add_argument("--seed", type=int, default=1); p.add_argument("--bd", type=int, default=8)
    a = p.parse_args(); rng = np.random.default_rng(a.seed); W, H = a.w + 8 * a.n + 16, a.h + 4 * a.n + 16
    base = 118 + sum(octave(rng, W, H, c) * s for c, s in ((512, 26), (128, 14), (32, 8), (8, 5), (3, 3)))
    yy, xx = np.mgrid[0:H, 0:W].astype(np.float32)
    for k in range(60):                                      # polygons' edges and gratings, a patch each
        cx, cy, r, t = rng.uniform(0, W), rng.uniform(0, H), rng.uniform(40, 40 + a.h / 5), rng.uniform(0, np.pi)
        m = (abs(xx - cx) < r) & (abs(yy - cy) < r); d = (xx - cx) * np.cos(t) + (yy - cy) * np.sin(t)
        base += np.where(m, (18 * np.sign(d) if k % 3 else 14 * np.sign(np.sin(d * rng.uniform(0.4, 1.6)))), 0)
    cb, cr = 128 + octave(rng, W, H, 256) * 14 + octave(rng, W, H, 24) * 5, 128 + octave(rng, W, H, 200) * 12 + octave(rng, W, H, 16) * 5
    k = 1 << (a.bd - 8); dt = "<u2" if a.bd > 8 else "u1"
    with open(a.out, "wb") as f:
        f.write(f"YUV4MPEG2 W{a.w} H{a.h} F30:1 Ip A1:1 C420{'p10 XYSCSS=420P10' if a.bd > 8 else 'jpeg'}\n".encode())
        for n in range(a.n):
            oy, ox = 2 * n, 5 * n; P = [q[oy:oy + a.h, ox:ox + a.w].copy() for q in (base, cb, cr)]
            for i in range(5):                               # the moving discs
                x0, y0, r = (a.w * (0.1 + 0.18 * i) + 9 * n * (i - 2)), a.h * (0.2 + 0.15 * i) + 6 * n, a.h / (9 + 3 * i)
                P[0][(xx[:a.h, :a.w] - x0) ** 2 + (yy[:a.h, :a.w] - y0) ** 2 < r * r] += 30
            P[0] += rng.standard_normal((a.h, a.w)).astype(np.float32) * a.noise
            P[1:] = [q[::2, ::2] + rng.standard_normal((a.h // 2, a.w // 2)).astype(np.float32) * a.noise * 0.6 for q in P[1:]]
            if a.split:
                for q, v in zip(P, (110, 120, 134)): q[:, q.shape[1] // 2:] = v
            f.write(b"FRAME\n")
            for q in P: f.write(np.clip(np.rint(q * k), 0, 256 * k - 1).astype(dt).tobytes())


main()
