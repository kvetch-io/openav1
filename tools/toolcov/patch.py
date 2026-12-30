#!/usr/bin/env python3
"""patch.py <dav1d checkout>: the counting hooks of tools/toolcov in a pristine dav1d (bf5a879); no trace patch in it."""
import shutil
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent


def patch(path, *pairs):
    s = path.read_text()
    for old, new in pairs:
        assert s.count(old) == 1, f"{path}: {s.count(old)} places for:\n{old}"
        s = s.replace(old, new)
    path.write_text(s)


def main(root):
    src = Path(root) / "src"
    if (src / "toolcov.h").exists():
        sys.exit("already patched")
    for f in ("toolcov.h", "toolcov.c"):
        shutil.copy(HERE / f, src / f)
    patch(src / "meson.build", ("libdav1d_sources = files(\n", "libdav1d_sources = files(\n    'toolcov.c',\n"))
    inc = '#include "src/toolcov.h"\n'
    patch(src / "decode.c", ('#include "src/warpmv.h"\n', '#include "src/warpmv.h"\n' + inc),
          ("    // update contexts\n    if (f->frame_hdr->segmentation.enabled &&\n", "    dav1d_tc_block(t, b, bs, has_chroma);\n\n    // update contexts\n    if (f->frame_hdr->segmentation.enabled &&\n"),
          ("    if (t->frame_thread.pass != 2 && (bp != PARTITION_SPLIT || bl == BL_8X8)) {\n",
           "    tc(TC_partition, bl * 16 + bp + (have_h_split && have_v_split ? 0 : 128));\n    if (t->frame_thread.pass != 2 && (bp != PARTITION_SPLIT || bl == BL_8X8)) {\n"),
          ("    if (lr->type == DAV1D_RESTORATION_WIENER) {\n", "    tc(TC_lr_unit, p * 4 + lr->type);\n    if (lr->type == DAV1D_RESTORATION_WIENER) {\n"),
          ("        lr->type += idx;\n", "        lr->type += idx; tc(TC_sgr_set, idx);\n"),
          ("            res = dav1d_decode_frame_main(f);\n", "            res = dav1d_decode_frame_main(f);\n            if (!res) dav1d_tc_picture(f);\n"))
    s = (src / "recon_tmpl.c").read_text()
    head = "static int decode_coefs(Dav1dTaskContext *const t,"
    i = s.index(head); j = s.index("\n}\n", i) + 3
    params = s[i:s.index(")", i) + 1]
    wrap = params.replace("static int decode_coefs", "static int decode_coefs_counted") + """
{
    const int eob = decode_coefs(t, a, l, tx, bs, b, intra, plane, cf, txtp, res_ctx);
    if (eob < 0) tc(TC_tx_zero, !!plane);
    else {
        tc(intra ? TC_tx_intra : TC_tx_inter, !!plane * 32 + tx);
        tc(TC_tx_type, !!plane * 32 + *txtp); tc(TC_tx_size_type, tx * 32 + *txtp);
        if (*txtp < IDTX && t->f->qm[tx][plane]) tc(TC_tx_qm, tx);
    }
    return eob;
}
"""
    s = s[:j] + "\n" + wrap + s[j:].replace("decode_coefs(", "decode_coefs_counted(")
    a = '#include "src/wedge.h"\n'; assert s.count(a) == 1
    (src / "recon_tmpl.c").write_text(s.replace(a, a + inc))
    a = "            switch (c->refs[c->frame_hdr->existing_frame_idx].p.p.frame_hdr->frame_type) {\n"
    patch(src / "obu.c", ('#include "src/thread_task.h"\n', '#include "src/thread_task.h"\n' + inc),
          (a, "            tc(TC_shown_again, c->refs[c->frame_hdr->existing_frame_idx].p.p.frame_hdr->frame_type);\n" + a),
          ("    switch (type) {\n    case DAV1D_OBU_SEQ_HDR:", "    tc(TC_obu, type + 32 * !!temporal_id + 64 * !!spatial_id);\n    switch (type) {\n    case DAV1D_OBU_SEQ_HDR:"))


if __name__ == "__main__":
    main(sys.argv[1])
