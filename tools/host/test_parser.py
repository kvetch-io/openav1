#!/usr/bin/env python3
"""The OBU parser (tb/obu_parser.py) on damaged streams (docs/damaged-streams.md, AV1-21): the only exception is StreamError;
with recover=True there is none, a frame is in the lists whole or not at all, one broken unit costs the frames that need it
and nothing behind the next key frame, and the headers stay paired with their frames. No simulator:
python3 tools/host/test_parser.py"""
import random
import sys
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "tb"), str(ROOT / "tools")]
import obu_parser as op     # noqa: E402
import gen_stream as G      # noqa: E402


def units(ivf):
    out, off = [], int.from_bytes(ivf[6:8], "little")
    while off < len(ivf):
        n = int.from_bytes(ivf[off:off + 4], "little")
        out.append(ivf[off + 12:off + 12 + n]); off += 12 + n
    return out


def ivf(tus):
    return b"DKIF" + bytes([0, 0, 32, 0]) + bytes(24) + b"".join(len(t).to_bytes(4, "little") + bytes(8) + t for t in tus)


def annexb(tus):
    """The same OBUs length-delimited, a frame unit a temporal unit."""
    def leb(n):
        out = b""
        while True:
            out += bytes([n & 127 | (128 if n > 127 else 0)]); n >>= 7
            if not n:
                return out
    out = b""
    for t in tus:
        fu, off = b"", 0
        while off < len(t):
            br = op.BitReader(t, off + 1); n = br.leb128(); end = br.byte_pos() + n
            obu = bytes([t[off] & ~2]) + t[br.byte_pos():end]
            fu += leb(len(obu)) + obu; off = end
        fu = leb(len(fu)) + fu
        out += leb(len(fu)) + fu
    return out


def parse(data, recover=True, annex=False):
    d = op.Decoder(recover=recover)
    (d.feed_annexb if annex else d.feed_ivf)(data)
    return d


def whole(d):
    """What decode.py and HostDecoder.decode_frames_inter take for granted."""
    heads = [h for h in d.frame_headers if not h.show_existing_frame]
    assert len(heads) == len(d.frames), "headers and frames out of step"
    for h, idx in zip(heads, d.frames):
        got = [(d.tiles[t][0].tile_row, d.tiles[t][0].tile_col) for t in idx]
        assert got == [(r, c) for r in range(h.TileRows) for c in range(h.TileCols)], got
        assert all(len(d.tiles[t][1]) for t in idx) and d.tiles[idx[0]][0].order_hint == h.order_hint
    assert sum(map(len, d.frames)) == len(d.tiles)
    assert None not in d.shown_frames()


def data_of(d):
    return [[d.tiles[t][1] for t in idx] for idx in d.frames]


def expect(fn, text):
    try:
        fn()
    except op.StreamError as e:
        assert text in str(e), e
    else:
        raise AssertionError(f"accepted: {text}")


def main():
    inter = Path(ROOT / "streams/inter/mf_small_8bit.ivf").read_bytes()
    clips = [inter] + [G.generate(s, dict(fmt="420", bd=bd, w=192, h=128, sb128=False, tiles=True, screen=False, lossless=False, frames=2))[0]
                       for s, bd in ((2, 8), (6, 10))]
    n = dict(flips=0, refused=0, lost=0)
    for clip in clips:
        tus = units(clip)
        for annex in (False, True):
            wrap = annexb if annex else ivf
            good = parse(wrap(tus), recover=False, annex=annex)
            whole(good); assert data_of(good) == data_of(parse(clip, recover=False))
            for k in range(600):
                r = random.Random(k)
                t = [bytearray(x) for x in tus]
                u = r.randrange(len(t))
                # half of the flips in a unit's first bytes: the headers are short, the tile data is not looked at here
                t[u][r.randrange(min(len(t[u]), 60 if k & 1 else len(t[u])))] ^= 1 << r.randrange(8)
                bad = wrap([bytes(x) for x in t] + tus)          # damaged once, then whole
                n["flips"] += 1
                try:
                    whole(parse(bad, recover=False, annex=annex))
                except op.StreamError:
                    n["refused"] += 1
                d = parse(bad, annex=annex)
                whole(d)
                assert data_of(d)[-len(good.frames):] == data_of(good), "the damage reached past a key frame"
                n["lost"] += 2 * len(good.frames) - len(d.frames)
            raw = wrap(tus)
            for k in range(60):                                  # the file ends early; a length field (Annex B: any) is wrong
                r = random.Random(k)
                whole(parse(raw[:r.randrange(32, len(raw))], annex=annex))
                b = bytearray(raw); b[r.randrange(32, len(raw)) if annex or k & 1 else 32 + r.randrange(4)] = r.randrange(256)
                whole(parse(bytes(b), annex=annex))

    # one unit lost: the frames before it are as they were, those behind it that refer to it are named and gone
    tus = units(inter)
    good = parse(inter)
    cut = [t if i != 1 else t[:len(t) // 2] for i, t in enumerate(tus)]
    d = parse(ivf(cut + tus))
    whole(d)
    assert data_of(d)[0] == data_of(good)[0] and data_of(d)[-len(tus):] == data_of(good) and d.errors[0][0] == 1, d.errors

    # the slot rules: the sequence says one thing, the slots hold another
    def second(change):
        d = op.Decoder(); d.feed_temporal_unit(tus[0]); change(d); d.feed_temporal_unit(tus[1])
    w, h = good.cur.FrameWidth, good.cur.FrameHeight
    def size(rw, rh):
        return lambda d: (setattr(d, "RefUpscaledWidth", [rw] * 8), setattr(d, "RefFrameHeight", [rh] * 8))
    for rw, rh in ((2 * w, 2 * h), ((w + 15) // 16, (h + 15) // 16)):
        second(size(rw, rh))
    for rw, rh in ((2 * w + 1, h), (w, 2 * h + 1), ((w + 15) // 16 - 1, h), (w, (h + 15) // 16 - 1)):
        expect(lambda: second(size(rw, rh)), "more than twice or less than a sixteenth")
    expect(lambda: second(lambda d: setattr(d, "SavedBitDepth", [10] * 8)), "another bit depth")
    expect(lambda: second(lambda d: setattr(d, "SavedNumPlanes", [1] * 8)), "chroma format")
    expect(lambda: second(lambda d: setattr(d, "held", [False] * 8)), "holds no frame")
    expect(lambda: parse(ivf(tus[1:]), recover=False), "before the first sequence header")
    print(f"OK: {{test_parser: {n['flips']} bit flips, {n['refused']} refused, {n['lost']} frames lost}}")


if __name__ == "__main__":
    main()
