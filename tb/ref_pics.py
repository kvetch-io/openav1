"""A stream's pictures against an independent decoder's (TS_REF_CHECK=1, or =<stream>[,..], in test_dec_host_inter): the RTL is compared with our model frame by frame, so
a fault both share would pass. The shown pictures go here against dav1d's (refout/<stream>.yuv, or TS_REF_DIR; tools/regress.sh), or, where there are none,
against the md5 of the Argon set (without film grain first, as tb/test_dec_top.py)."""
import hashlib, os, struct
from pathlib import Path


def size(hdr):
    """the bytes of packed()"""
    n = 0
    for p in range(hdr.NumPlanes):
        sx, sy = (hdr.subsampling_x, hdr.subsampling_y) if p else (0, 0); n += ((hdr.UpscaledWidth + sx) >> sx) * ((hdr.FrameHeight + sy) >> sy)
    return n * (1 if hdr.BitDepth == 8 else 2)


def check_some(path, shown, pics, sizes):
    """With TS_FRAMES: the frames in pics alone, against dav1d's pictures at their places; sizes: decoded frame -> size(). Returns the frames compared."""
    path = Path(path); yuv = Path(os.environ.get("TS_REF_DIR") or Path(__file__).resolve().parent.parent / "refout") / (path.stem + ".yuv")
    total = sum(sizes[k] for k in shown); assert yuv.stat().st_size == total, f"{yuv}: {yuv.stat().st_size} bytes, the stream's pictures have {total}"
    assert pics and all(k in shown for k in pics), f"{path.name}: of frames {sorted(pics)} not every one is shown: nothing to compare with the reference"
    for k in sorted(pics):
        at = sum(sizes[j] for j in shown[:shown.index(k)])
        with open(yuv, "rb") as f: f.seek(at); got = f.read(len(pics[k]))
        assert got == pics[k], f"{path.name}: frame {k} (picture {shown.index(k)}) differs from dav1d's: {sum(a != b for a, b in zip(got, pics[k]))} of {len(pics[k])} bytes"
    return sorted(pics)


def packed(hdr, planes):
    """one decoded frame as dav1d writes it: planar, the shown size, 8-bit bytes or 16-bit LE"""
    out = []
    for p in range(hdr.NumPlanes):
        sx, sy = (hdr.subsampling_x, hdr.subsampling_y) if p else (0, 0); w, h = (hdr.UpscaledWidth + sx) >> sx, (hdr.FrameHeight + sy) >> sy
        assert len(planes[p]) >= h and len(planes[p][0]) >= w, f"plane {p}: {len(planes[p][0])}x{len(planes[p])}, {w}x{h} shown"
        for y in range(h):
            row = [int(v) for v in planes[p][y][:w]]; out.append(bytes(row) if hdr.BitDepth == 8 else struct.pack("<%dH" % w, *row))
    return b"".join(out)


def check(path, shown, pics):
    """shown: decoded frame of every output picture (obu_parser shown_frames); pics: decoded frame -> packed(). Returns what it was compared with."""
    path = Path(path); yuv = Path(os.environ.get("TS_REF_DIR") or Path(__file__).resolve().parent.parent / "refout") / (path.stem + ".yuv")
    assert shown and all(k in pics for k in shown), f"{path.name}: pictures {sorted(set(shown) - set(pics))} were not decoded: nothing to compare with the reference"
    if yuv.exists():
        ref = yuv.read_bytes(); at = 0
        for o, k in enumerate(shown):
            n = len(pics[k]); got = ref[at:at + n]
            assert got == pics[k], f"{path.name}: picture {o} (frame {k}) differs from dav1d's: {sum(a != b for a, b in zip(got, pics[k]))} of {n} bytes, {len(got)} there"
            at += n
        assert at == len(ref), f"{path.name}: {at} bytes of pictures, dav1d has {len(ref)}"
        return f"dav1d's pictures ({yuv.name})"
    for sub in ("md5_no_film_grain", "md5_ref"):
        f = path.resolve().parent.parent / sub / (path.stem + ".md5")
        if f.exists():
            want = f.read_text().split()[0]; got = hashlib.md5(b"".join(pics[k] for k in shown)).hexdigest()
            assert got == want, f"{path.name}: md5 of the {len(shown)} pictures {got}, the reference {want} ({sub})"
            return f"the Argon set's {sub}"
    raise AssertionError(f"{path.name}: TS_REF_CHECK, and neither {yuv} nor an md5 of the set")
