#!/usr/bin/env python3
"""gen_y4m_big_small.py <out.y4m> [--w 256] [--h 128] [--frames 2] [--seed 1] [--fine 1]: monochrome pictures of 64x64 squares, by turns a smooth ramp (one
transform block 64 wide) and 4x4 cells of random level (4x4 transforms): a 4x4 is reconstructed right behind a block 64 wide (K60-274, step n).
--fine 1: each 4x4 cell has a slope of its own as well, which no larger transform holds. Monochrome, because chroma would stand between the two."""
import argparse
import numpy as np
a = argparse.ArgumentParser(description=__doc__); a.add_argument("out")
for k, v in (("w", 256), ("h", 128), ("frames", 2), ("seed", 1), ("fine", 0)): a.add_argument("--" + k, type=int, default=v)
a = a.parse_args(); r = np.random.default_rng(a.seed); y, x = np.mgrid[0:a.h, 0:a.w]
with open(a.out, "wb") as f:
    f.write(b"YUV4MPEG2 W%d H%d F30:1 Ip A1:1 C420jpeg\n" % (a.w, a.h))
    for t in range(a.frames):
        ramp = 60 + 0.4 * x + 0.3 * y + 8 * t
        cell = np.kron(r.integers(40, 216, (a.h // 4 + 1, a.w // 4 + 1)), np.ones((4, 4)))[:a.h, :a.w]
        if a.fine:
            gx, gy = (np.kron(r.integers(-30, 31, (a.h // 4 + 1, a.w // 4 + 1)), np.ones((4, 4)))[:a.h, :a.w] for _ in range(2))
            cell = cell + gx * (x % 4 - 1.5) + gy * (y % 4 - 1.5)
        p = np.where(((x // 64 + t) % 2) == 0, ramp, cell).clip(0, 255).astype(np.uint8)
        f.write(b"FRAME\n" + p.tobytes() + bytes([128]) * (2 * ((a.w + 1) // 2) * ((a.h + 1) // 2)))
