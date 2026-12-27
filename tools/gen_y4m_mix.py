#!/usr/bin/env python3
"""gen_y4m_mix.py <out.y4m> [--w 256] [--h 128] [--frames 4] [--cell 16] [--new 0.4] [--noise 10] [--first-noise N] [--mono] [--seed 1] [--split N]: pictures in which
intra and inter blocks stand side by side (K60-274). A textured picture shifts by a few samples a frame, with noise of its own in
every frame (so inter blocks have many coefficients); a share of the cells gets new content in every frame, smooth ramps an encoder
predicts from their edges (intra blocks right behind inter blocks)."""
import argparse
import numpy as np
a = argparse.ArgumentParser(description=__doc__); a.add_argument("out")
for k, v in (("w", 256), ("h", 128), ("frames", 4), ("cell", 16), ("seed", 1), ("split", 0)): a.add_argument("--" + k, type=int, default=v)
for k, v in (("new", 0.4), ("noise", 10.0), ("first-noise", -1.0)): a.add_argument("--" + k, type=float, default=v)
a.add_argument("--mono", action="store_true"); a = a.parse_args(); r = np.random.default_rng(a.seed)
def tex(h, w, amp): return 128 + np.kron(r.normal(0, amp, (h // 4 + 1, w // 4 + 1)), np.ones((4, 4)))[:h, :w]
P = [tex(a.h, a.w + 64, 30)] + [tex(a.h // 2, a.w // 2 + 32, 18) for _ in (0, 1)]
with open(a.out, "wb") as f:
    f.write(f"YUV4MPEG2 W{a.w} H{a.h} F30:1 Ip A1:1 C420jpeg\n".encode())
    for n in range(a.frames):
        new = r.random((a.h // a.cell, a.w // a.cell)) < (a.new if n else 0); f.write(b"FRAME\n")
        for i, p in enumerate(P):
            s = 1 if i else 0; h, w, c = a.h >> s, a.w >> s, a.cell >> s; d = (3 * n * 2) >> s
            q = p[:h, d:d + w] + r.normal(0, a.first_noise if n == 0 and a.first_noise >= 0 else a.noise, (h, w))
            for y, x in zip(*np.nonzero(new)):
                gy, gx = r.normal(0, 60 / c, 2)
                q[y * c:y * c + c, x * c:x * c + c] = r.uniform(60, 196) + gy * np.arange(c)[:, None] + gx * np.arange(c) + r.normal(0, a.noise / 3, (c, c))
                if a.split and not i: q[y * c:y * c + c, x * c:x * c + c] += np.kron(r.normal(0, 22, (c // a.split,) * 2), np.ones((a.split,) * 2))   # luma in small transforms
            f.write((np.full((h, w), 128) if i and a.mono else np.clip(np.rint(q), 0, 255)).astype("u1").tobytes())
