#!/usr/bin/env python3
"""xcheck_inter.py <stream.ivf|.obu> <ref.yuv>: the Python models alone decode every frame of an inter stream (syntax,
prediction, deblocking, CDEF, super-resolution, restoration: the reference of test_dec_host_inter) and each shown picture
is compared with a decoder's raw output, sample by sample. tools/xcheck_frame.py is the same for intra streams (AV1-23).

The .yuv is planar, 16 bit little endian above 8 bit, frames in output order, all of one size:
  dav1d -q --filmgrain 0 -i <stream> -o <ref.yuv>
Pure Python: seconds to minutes a frame. Exit 1 on any difference."""
import array
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tb"))
import dec_host_tb as TH                                                 # noqa: E402
import obu_parser as op                                                  # noqa: E402
import seq_model as sm                                                   # noqa: E402
import test_dec_top as TD                                                # noqa: E402


def pictures(path):
    """The model's picture of every decoded frame, in decoding order: (header, planes cut to the picture)."""
    d = op.parse_file(path); seq = sm.SequenceState(); store = {}; hdrs = iter(d.frame_headers)
    for tiles in d.frames:
        for ph in hdrs:
            if not ph.show_existing_frame:
                break
            seq.show_existing(ph)
            if ph.frame_type == 0:                                       # a key frame shown again fills every slot (7.21)
                store = {i: store[ph.frame_to_show_map_idx] for i in range(8)}
        ctx = seq.start_frame(ph); frame = {"refs": store}; decs = []; ends = []
        for k, ti in enumerate(tiles):
            dec = TD.RecFrame(*d.tiles[ti], frame, ctx=ctx); dec.decode_tile(); decs.append(dec)
            ends.append(sm.TileSummary(dec, keep_cdf=(k == ph.context_update_tile_id)))
        h = d.tiles[tiles[0]][0]; planes = TH.model_filters(h, decs, frame["planes"])
        seq.end_frame(ph, ends, frame_cdfs=ctx.cdfs)
        for i in range(8):
            if (ph.refresh_frame_flags >> i) & 1:
                store[i] = dict(planes=planes, upscaled_width=ph.UpscaledWidth, frame_height=ph.FrameHeight, hdr=h)
        size = [(ph.UpscaledWidth, ph.FrameHeight)] + [((ph.UpscaledWidth + h.subsampling_x) >> h.subsampling_x, (ph.FrameHeight + h.subsampling_y) >> h.subsampling_y)] * 2
        yield h, [[row[:w] for row in p[:n]] for p, (w, n) in zip(planes[:h.NumPlanes], size)]


def main(stream, yuv):
    pics = []
    for h, p in pictures(stream):
        pics.append(p); print(f"frame {len(pics) - 1} decoded", flush=True)
    raw = Path(yuv).read_bytes(); a = array.array("H" if h.BitDepth > 8 else "B"); a.frombytes(raw); at = bad = 0
    shown = op.parse_file(stream).shown_frames()
    for n, k in enumerate(shown):
        diff = 0; first = None
        for pl, plane in enumerate(pics[k]):
            for y, row in enumerate(plane):
                ref = a[at:at + len(row)]; at += len(row)
                if list(ref) != list(row):
                    for x, (r, m) in enumerate(zip(ref, row)):
                        if r != m:
                            diff += 1; first = first or (pl, y, x, m, r)
        bad += diff
        print(f"picture {n} (frame {k}): " + (f"{diff} samples differ, first (plane, y, x, model, reference) {first}" if diff else "identical"))
    assert at == len(a), f"the reference holds {len(a)} samples, the model's pictures {at}"
    print(f"{'DIFFERENT' if bad else 'OK'}: {len(shown)} pictures of {stream}, {bad} samples differ")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:3]))
