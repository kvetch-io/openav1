"""A 128 x 256 picture for block copies: flat but for one 32 x 32 patch of noise in the first superblock, which comes back unchanged in the
last four, at whole 8 x 8 blocks and between them. Nearly no bytes, nearly all block copies. Writes y4m: python tools/gen_y4m_copies.py out.y4m

tb/vectors/ibc_small.ivf (one frame, 287 bytes of tile data) is, with aomenc v3.3.0:
  aomenc p.y4m -o ibc_small.ivf --ivf --limit=1 --passes=1 --end-usage=q --cq-level=10 --cpu-used=1 --sb-size=64 --tune-content=screen \\
      --enable-intrabc=1 --enable-palette=0"""
import random, sys
W, H, N = 128, 256, 32
r = random.Random(5)
patch = [[r.choice((40, 100, 160, 220)) for _ in range(N // 4)] for _ in range(N // 4)]
Y = [[128] * W for _ in range(H)]
for x0, y0 in ((16, 16), (8, 136), (76, 140), (20, 200), (88, 208)):
    for y in range(N):
        for x in range(N):
            Y[y0 + y][x0 + x] = patch[y // 4][x // 4]
with open(sys.argv[1], "wb") as f:
    f.write(b"YUV4MPEG2 W%d H%d F30:1 Ip A1:1 C420jpeg\nFRAME\n" % (W, H) + b"".join(map(bytes, Y)) + bytes([128]) * (W * H // 2))
