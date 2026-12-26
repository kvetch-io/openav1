#!/usr/bin/env python3
"""set_filter_hdr.py <in.ivf> <out.ivf> [--frame N key=value ...]...: write other loop filter and CDEF parameters into the
frame headers of a stream; every other header bit and all tile data stay as they are (AV1-23).

N counts coded frames from 0 (shown-again frames not counted); N = "all" is every frame. Keys, each a comma list:
  level=Y0,Y1,U,V  sharp=S  refd=<8 reference deltas>  moded=<2 mode deltas>  damping=3..6
  ystr=<packed luma strengths>  uvstr=<packed chroma strengths>      (packed: primary * 4 + secondary, as many as the frame has)
The result is a valid stream but not what its encoder meant: the pictures drift from the encoder's, and the reference for
them is a decoder (dav1d), not the encoder. The number of CDEF strengths is fixed, since the tile data counts on it.
Low-overhead OBUs in IVF, one frame header an OBU (what aomenc writes). The output is parsed again before it is written."""
import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tb"))
import obu_parser as op                                                  # noqa: E402

OBU_FRAME_HEADER, OBU_FRAME = 3, 6
FIELDS = dict(level="loop_filter_level", sharp="loop_filter_sharpness", refd="loop_filter_ref_deltas", moded="loop_filter_mode_deltas",
              damping="cdef_damping", ystr="cdef_y_strengths", uvstr="cdef_uv_strengths")


class Marking(op.Decoder):
    """The parser, noting where the two parameter groups and the header end (bit positions in the reader)."""
    def loop_filter_params(self, br, h):
        a = br.pos; super().loop_filter_params(br, h); h.lf_bits = (a, br.pos)

    def cdef_params(self, br, h):
        a = br.pos; super().cdef_params(br, h); h.cdef_bits_at = (a, br.pos)

    def uncompressed_header(self, br):
        super().uncompressed_header(br); self.cur.end_bit = br.pos


def bits(v, n):
    return [(v >> (n - 1 - i)) & 1 for i in range(n)]


def new_bits(h, planes, want):
    """(loop filter bits, CDEF bits) of header h with the wanted fields; None where the frame carries no such group."""
    g = {k: list(getattr(h, f)) if isinstance(getattr(h, f), list) else [getattr(h, f)] for k, f in FIELDS.items()}
    lf = cd = None
    if any(k in want for k in ("level", "sharp", "refd", "moded")):
        assert h.lf_bits[0] != h.lf_bits[1], "this frame has no loop filter parameters (lossless or intra block copy)"
        g.update({k: v for k, v in want.items() if k in ("level", "sharp", "refd", "moded")})
        lf = bits(g["level"][0], 6) + bits(g["level"][1], 6)
        if planes > 1 and (g["level"][0] or g["level"][1]):
            lf += bits(g["level"][2], 6) + bits(g["level"][3], 6)
        lf += bits(g["sharp"][0], 3) + [h.loop_filter_delta_enabled]
        if h.loop_filter_delta_enabled:                                  # every delta written out: no frame's values rest on another's
            lf += [1]
            for v in g["refd"] + g["moded"]:
                lf += [1] + bits(v & 0x7F, 7)
        else:
            assert "refd" not in want and "moded" not in want, "the frame has its deltas off"
    if any(k in want for k in ("damping", "ystr", "uvstr")):
        assert h.cdef_bits_at[0] != h.cdef_bits_at[1], "this frame has no CDEF parameters"
        g.update({k: v for k, v in want.items() if k in ("damping", "ystr", "uvstr")})
        n = 1 << h.cdef_bits
        assert len(g["ystr"]) >= n and len(g["uvstr"]) >= n, f"the frame has {n} strengths"
        cd = bits(g["damping"][0] - 3, 2) + bits(h.cdef_bits, 2)
        for i in range(n):
            cd += bits(g["ystr"][i], 6) + (bits(g["uvstr"][i], 6) if planes > 1 else [])
    return lf, cd


def leb128(n):
    out = bytearray()
    while True:
        out.append((n & 0x7F) | (0x80 if n > 0x7F else 0)); n >>= 7
        if not n:
            return bytes(out)


def from_bits(b):
    return bytes(int("".join(map(str, b[i:i + 8])), 2) for i in range(0, len(b), 8))


def rewrite(data, spec):
    """The stream with the wanted headers: each OBU goes through the marking parser, then out again."""
    d = Marking(); pos = struct.unpack("<H", data[6:8])[0]; out = bytearray(data[:pos]); k = -1
    while pos < len(data):
        size, pts = struct.unpack("<IQ", data[pos:pos + 12]); tu = data[pos + 12:pos + 12 + size]; pos += 12 + size
        new = bytearray(); at = 0
        while at < len(tu):
            br = op.BitReader(tu, at); br.f(1); kind = br.f(4); ext = br.f(1); has_size = br.f(1); br.f(1 + 8 * ext)
            assert has_size, "an OBU without a size field"
            head = tu[at:br.byte_pos()]; n = br.leb128(); body = br.byte_pos(); end = body + n; payload = tu[body:end]
            seen = len(d.frame_headers); d.feed_temporal_unit(tu[at:end])
            if kind in (OBU_FRAME, OBU_FRAME_HEADER):
                assert len(d.frame_headers) == seen + 1, "a second copy of a frame header"
                h = d.frame_headers[-1]
                if not h.show_existing_frame:
                    k += 1; want = {**spec.get("all", {}), **spec.get(k, {})}
                    if want:
                        lf, cd = new_bits(h, d.seq.NumPlanes, want); z = h.end_bit
                        src = [b for byte in payload[:(z + 7) // 8] for b in bits(byte, 8)]
                        (a, b), (c, e) = h.lf_bits, h.cdef_bits_at       # both positions are in this OBU's payload
                        hd = src[:a] + (src[a:b] if lf is None else lf) + src[b:c] + (src[c:e] if cd is None else cd) + src[e:z]
                        if kind == OBU_FRAME_HEADER:
                            hd += [1]                                    # trailing_one_bit
                        hd += [0] * (-len(hd) % 8)
                        payload = from_bits(hd) + (payload[(z + 7) // 8:] if kind == OBU_FRAME else b"")
            new += head + leb128(len(payload)) + payload; at = end
        out += struct.pack("<IQ", len(new), pts) + new
    check(d, bytes(out), spec)
    return bytes(out)


def check(d, out, spec):
    """The output parses, holds the wanted values, and differs from the input in nothing else."""
    q = Marking(); q.feed_ivf(out); k = -1
    assert len(q.frame_headers) == len(d.frame_headers) and [t[-1] for t in q.tiles] == [t[-1] for t in d.tiles], "tile data changed"
    free = set(FIELDS.values()) | {"lf_bits", "cdef_bits_at", "end_bit"}
    for x, y in zip(d.frame_headers, q.frame_headers):
        for n in vars(x):
            assert n in free or vars(x)[n] == vars(y)[n], f"header field {n} changed"
        if x.show_existing_frame:
            continue
        k += 1
        for key, v in {**spec.get("all", {}), **spec.get(k, {})}.items():
            got = getattr(y, FIELDS[key]); got = got if isinstance(got, list) else [got]
            m = 1 << y.cdef_bits if key in ("ystr", "uvstr") else len(got)
            if key == "level" and not (v[0] or v[1]):
                m = 2
            assert got[:m] == v[:m], (k, key, got, v)


def main(argv):
    src, dst, rest = argv[0], argv[1], argv[2:]; spec = {}; cur = None
    while rest:
        a = rest.pop(0)
        if a == "--frame":
            n = rest.pop(0); cur = spec.setdefault(n if n == "all" else int(n), {})
        else:
            key, v = a.split("="); assert key in FIELDS, f"unknown key {key}"; cur[key] = [int(x) for x in v.split(",")]
    out = rewrite(Path(src).read_bytes(), spec); Path(dst).write_bytes(out)
    print(f"{dst}: {len(out)} bytes, {len(spec)} header settings; tile data and every other header field unchanged")


if __name__ == "__main__":
    main(sys.argv[1:])
