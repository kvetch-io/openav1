#!/usr/bin/env python3
"""gen_y4m_cfl.py <out.y4m> [--w 128] [--h 96] [--bits 8|10] [--noise N] [--seed S]: one 4:2:0 picture for the chroma-from-luma
read-back case (K60-274): luma is noise at two scales, U follows it and V opposes it, each with noise of its own. An encoder held
to 32x32 blocks and a low quantiser then codes U and V as chroma-from-luma blocks of 16x16 with most coefficients set, and V's
residual, which starts when U's transform ends, comes long after V's prediction could start."""
import argparse
import numpy as np
a = argparse.ArgumentParser(description=__doc__); a.add_argument("out")
for k, v in (("w", 128), ("h", 96), ("bits", 8), ("noise", 14), ("seed", 1)): a.add_argument("--" + k, type=int, default=v)
a = a.parse_args(); r = np.random.default_rng(a.seed); s = 1 << (a.bits - 8)
y = 128 + np.kron(r.normal(0, 22, (a.h // 4, a.w // 4)), np.ones((4, 4))) + r.normal(0, a.noise, (a.h, a.w))
d = y.reshape(a.h // 2, 2, a.w // 2, 2).mean((1, 3)) - 128
p = [y] + [128 + g * d + r.normal(0, a.noise, d.shape) for g in (0.7, -0.6)]
with open(a.out, "wb") as f:
    f.write(f"YUV4MPEG2 W{a.w} H{a.h} F30:1 Ip A1:1 C420{'p10 XYSCSS=420P10' if a.bits == 10 else 'jpeg'}\nFRAME\n".encode())
    for x in p: f.write(np.clip(np.rint(x * s), 0, (1 << a.bits) - 1).astype("<u2" if a.bits == 10 else "u1").tobytes())
