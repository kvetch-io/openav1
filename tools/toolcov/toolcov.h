/* openav1: which coding tools a stream uses, counted by the decoder itself (tools/tool_coverage.py). One thread only. */
#ifndef DAV1D_SRC_TOOLCOV_H
#define DAV1D_SRC_TOOLCOV_H
#include <stdint.h>

enum { TC_IX = 1024 };
#define TC_GROUPS(X) \
    X(obu) X(shown_again) X(frame) X(frame_type) X(flag) X(seq) X(level) X(tiles) X(superres) X(ref_scale) \
    X(seg_feature) X(filter_mode) X(tx_mode) X(gm_type) X(qm_level) X(base_q) X(lf_level) X(lf_sharp) X(cdef_damping) \
    X(cdef_strengths) X(cdef_y) X(cdef_uv) X(cdef_unit) X(lr_frame) X(lr_unit_size) X(lr_unit) X(sgr_set) \
    X(partition) X(block) X(skip) X(segment) X(dq_sb) X(y_mode) X(y_angle) X(uv_mode) X(uv_angle) X(cfl) X(pal_y) X(pal_uv) X(pal_block) \
    X(filter_intra) X(ibc) X(ref) X(ref_pair) X(mode1) X(mode2) X(drl) X(compound) X(wedge) X(ii) X(ii_block) X(motion) \
    X(gm_block) X(scaled_block) X(filter2d) X(mv_frac) X(mv_size) X(mv_out) X(small_chroma) X(tx_intra) X(tx_inter) X(tx_type) X(tx_size_type) \
    X(tx_zero) X(tx_qm) X(tx_split)
#define X(g) TC_##g,
enum { TC_GROUPS(X) TC_N };
#undef X

typedef struct { uint64_t n; uint32_t frames, last; } dav1d_tc_cell;
extern dav1d_tc_cell dav1d_tc[TC_N][TC_IX];
extern uint32_t dav1d_tc_frame;                 /* number of the frame being decoded, from 1 */

static inline void tc(const int group, const unsigned ix) {
    dav1d_tc_cell *const c = &dav1d_tc[group][ix < TC_IX ? ix : TC_IX - 1];
    c->n++;
    if (c->last != dav1d_tc_frame) { c->last = dav1d_tc_frame; c->frames++; }
}

struct Dav1dTaskContext; struct Dav1dFrameContext; struct Av1Block;
void dav1d_tc_block(const struct Dav1dTaskContext *t, const struct Av1Block *b, int bs, int has_chroma);
void dav1d_tc_picture(const struct Dav1dFrameContext *f);      /* after a frame's last tile */
#endif
