/* openav1: see toolcov.h. Written as JSON to $TOOLCOV_OUT when the process ends. */
#include "config.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "common/intops.h"
#include "src/internal.h"
#include "common/frame.h"
#include "src/levels.h"
#include "src/tables.h"
#include "src/toolcov.h"

dav1d_tc_cell dav1d_tc[TC_N][TC_IX];
uint32_t dav1d_tc_frame = 1;
static struct { int w, h, rw, n; } sizes[256];
static int n_sizes;
static FILE *by_frame;                          /* $TOOLCOV_FRAMES: a line a frame, for how predictions from another picture size spread */
static uint64_t fr_blocks, fr_scaled, fr_luma, fr_scaled_luma;    /* inter blocks, those with a scaled reference; luma samples predicted, those from a scaled one (two lists count twice) */
static const char *const names[] = {
#define X(g) #g,
    TC_GROUPS(X)
#undef X
};

static void put(void) {
    const char *const path = getenv("TOOLCOV_OUT");
    FILE *const o = path ? fopen(path, "w") : NULL;
    if (!o) return;
    fprintf(o, "{\"frames\": %u,\n\"sizes\": [", dav1d_tc_frame - 1);
    for (int i = 0; i < n_sizes; i++)
        fprintf(o, "%s[%d, %d, %d, %d]", i ? ", " : "", sizes[i].w, sizes[i].h, sizes[i].rw, sizes[i].n);
    fprintf(o, "]");
    for (int g = 0; g < TC_N; g++) {
        fprintf(o, ",\n\"%s\": {", names[g]);
        for (int i = 0, k = 0; i < TC_IX; i++)
            if (dav1d_tc[g][i].n)
                fprintf(o, "%s\"%d\": [%llu, %u]", k++ ? ", " : "", i, (unsigned long long) dav1d_tc[g][i].n, dav1d_tc[g][i].frames);
        fprintf(o, "}");
    }
    fprintf(o, "}\n");
    fclose(o);
}

static __attribute__((constructor)) void start(void) {
    const char *const path = getenv("TOOLCOV_FRAMES");
    atexit(put);
    if (path && (by_frame = fopen(path, "w")))
        fprintf(by_frame, "frame,type,shown,spatial_layer,width,height,inter_blocks,scaled_blocks,luma_predicted,luma_scaled,references_of_another_size\n");
}

static int log2_class(int v) { v = abs(v); int c = 0; while (v) { c++; v >>= 1; } return c; }

static void vector(const Dav1dTaskContext *const t, const mv m, const int bw4, const int bh4) {
    const Dav1dFrameContext *const f = t->f;
    const int fr = (m.x | m.y) & 7;
    tc(TC_mv_frac, !fr ? 0 : !(fr & 3) ? 1 : !(fr & 1) ? 2 : 3);           /* whole, half, quarter, eighth */
    tc(TC_mv_size, imax(log2_class(m.x >> 3), log2_class(m.y >> 3)));       /* bits of the larger part in whole samples */
    const int x = t->bx * 4 + (m.x >> 3), y = t->by * 4 + (m.y >> 3), w = f->cur.p.w, h = f->cur.p.h;
    if (x < 0 || y < 0 || x + bw4 * 4 > w || y + bh4 * 4 > h) tc(TC_mv_out, 0);                    /* partly outside */
    if (x + bw4 * 4 <= 0 || y + bh4 * 4 <= 0 || x >= w || y >= h) tc(TC_mv_out, 1);                /* wholly outside */
}

void dav1d_tc_block(const Dav1dTaskContext *const t, const Av1Block *const b, const int bs, const int has_chroma) {
    const Dav1dFrameContext *const f = t->f;
    const Dav1dFrameHeader *const h = f->frame_hdr;
    const int bw4 = dav1d_block_dimensions[bs][0], bh4 = dav1d_block_dimensions[bs][1];
    const int inter_frame = IS_INTER_OR_SWITCH(h);
    const int kind = b->intra ? inter_frame : inter_frame ? 2 : 3;          /* intra in intra / inter frame, inter, block copy */
    tc(TC_block, kind * 32 + bs);
    tc(TC_skip, b->skip);
    if (h->segmentation.enabled) tc(TC_segment, b->seg_id);
    if (h->delta.q.present && !((t->bx | t->by) & (31 >> !f->seq_hdr->sb128)))
        tc(TC_dq_sb, (t->ts->last_qidx != h->quant.yac) + 2 * !!t->ts->last_delta_lf.u32);
    if (b->intra) {
        tc(TC_y_mode, b->y_mode);
        if (b->y_mode == FILTER_PRED) tc(TC_filter_intra, b->y_angle);
        else if (b->y_angle) tc(TC_y_angle, b->y_mode * 8 + b->y_angle + 3);
        if (has_chroma) {
            tc(TC_uv_mode, b->uv_mode);
            if (b->uv_mode == CFL_PRED) tc(TC_cfl, bs);
            else if (b->uv_angle) tc(TC_uv_angle, b->uv_mode * 8 + b->uv_angle + 3);
        }
        if (b->pal_sz[0]) { tc(TC_pal_y, b->pal_sz[0]); tc(TC_pal_block, bs); }
        if (has_chroma && b->pal_sz[1]) tc(TC_pal_uv, b->pal_sz[1]);
        return;
    }
    if (kind == 3) {
        tc(TC_ibc, 0);
        if (has_chroma && f->cur.p.layout != DAV1D_PIXEL_LAYOUT_I444 && b->mv[0].x & 15) tc(TC_ibc, 1);
        return;
    }
    const int comp = b->comp_type != COMP_INTER_NONE, big = imin(bw4, bh4) >= 2;
    tc(TC_ref, b->ref[0]);
    if (b->inter_mode != (b->comp_type != COMP_INTER_NONE ? (int) GLOBALMV_GLOBALMV : (int) GLOBALMV)) tc(TC_drl, b->drl_idx);     /* not set for global motion */
    tc(TC_filter2d, b->filter2d);
    if (has_chroma && f->cur.p.layout == DAV1D_PIXEL_LAYOUT_I420 && !big) tc(TC_small_chroma, bs);
    if (comp) {
        tc(TC_ref_pair, b->ref[0] * 8 + b->ref[1]);
        tc(TC_mode2, b->skip_mode ? 15 : b->inter_mode);
        tc(TC_compound, b->comp_type * 32 + bs);
        if (b->comp_type == COMP_INTER_WEDGE) tc(TC_wedge, b->wedge_idx + 16 * b->mask_sign);
        if (b->comp_type == COMP_INTER_SEG) tc(TC_wedge, 64 + b->mask_sign);
    } else {
        tc(TC_mode1, b->inter_mode);
        if (b->interintra_type) {
            tc(TC_ii, b->interintra_type * 4 + b->interintra_mode); tc(TC_ii_block, (b->interintra_type - 1) * 32 + bs);
            if (b->interintra_type == INTER_INTRA_WEDGE) tc(TC_wedge, 32 + b->wedge_idx);
        }
        if (b->motion_mode) tc(TC_motion, b->motion_mode * 32 + bs);
        if (b->motion_mode == MM_WARP) tc(TC_motion, 96 + (t->warpmv.type > DAV1D_WM_TYPE_TRANSLATION));   /* 96: no usable matrix, plain prediction */
    }
    if (b->tx_split0 || b->tx_split1) tc(TC_tx_split, bs);
    int scaled = 0, warp = 0;
    for (int i = 0; i <= comp; i++) {
        const int r = b->ref[i], s = f->svc[r][0].scale || f->svc[r][1].scale;
        scaled |= s;
        fr_luma += bw4 * bh4 * 16; if (s) fr_scaled_luma += bw4 * bh4 * 16;
        warp |= big && !s && !h->force_integer_mv && h->gmv[r].type > DAV1D_WM_TYPE_TRANSLATION &&
                b->inter_mode == (comp ? (int) GLOBALMV_GLOBALMV : (int) GLOBALMV) && !b->skip_mode;
        if (!(b->motion_mode == MM_WARP && !comp)) vector(t, b->mv[i], bw4, bh4);
    }
    if (warp) tc(TC_gm_block, bs);
    if (scaled) tc(TC_scaled_block, comp * 32 + bs);
    fr_blocks++; fr_scaled += scaled;
}

static void value(const int group, const int v) { tc(group, v < 0 ? 0 : v); }

void dav1d_tc_picture(const Dav1dFrameContext *const f) {
    const Dav1dFrameHeader *const h = f->frame_hdr;
    const Dav1dSequenceHeader *const s = f->seq_hdr;
    const int inter = IS_INTER_OR_SWITCH(h);
    int i;
    for (i = 0; i < n_sizes; i++)
        if (sizes[i].w == h->width[1] && sizes[i].h == h->height && sizes[i].rw == h->width[0]) break;
    if (i == n_sizes && n_sizes < 256) { sizes[i].w = h->width[1]; sizes[i].h = h->height; sizes[i].rw = h->width[0]; n_sizes++; }
    if (i < 256) sizes[i].n++;

    tc(TC_frame, 8 + 2 * s->hbd); tc(TC_frame, 32 + s->layout); tc(TC_frame, 64 + s->sb128);
    tc(TC_frame_type, h->frame_type);
    /* the numbers are the rows of FLAGS in tools/tool_coverage.py */
    const int flags[] = {
        !h->show_frame, h->error_resilient_mode, h->disable_cdf_update, !h->refresh_context, h->allow_screen_content_tools,
        inter && h->force_integer_mv, h->frame_size_override, h->primary_ref_frame == DAV1D_PRIMARY_REF_NONE, h->allow_intrabc,
        inter && h->frame_ref_short_signaling, inter && h->hp, inter && h->switchable_motion_mode, inter && h->use_ref_frame_mvs, inter && h->switchable_comp_refs,
        inter && h->skip_mode_enabled, inter && h->warp_motion, h->reduced_txtp_set, h->all_lossless, h->quant.qm, h->segmentation.enabled,
        h->segmentation.enabled && h->segmentation.update_map, h->segmentation.enabled && h->segmentation.temporal, h->segmentation.enabled && h->segmentation.update_data,
        h->segmentation.enabled && h->segmentation.seg_data.preskip, h->delta.q.present, h->delta.lf.present, h->delta.lf.multi,
        h->loopfilter.mode_ref_delta_enabled, h->film_grain.data.num_y_points || h->film_grain.data.num_uv_points[0] || h->film_grain.data.num_uv_points[1],
        h->tiling.uniform, h->quant.ydc_delta || h->quant.udc_delta || h->quant.uac_delta || h->quant.vdc_delta || h->quant.vac_delta,
        h->quant.udc_delta != h->quant.vdc_delta || h->quant.uac_delta != h->quant.vac_delta, h->width[1] & 7 || h->height & 7, h->width[1] & 1 || h->height & 1,
        !inter && h->refresh_frame_flags != 0xff && h->frame_type == DAV1D_FRAME_TYPE_KEY, h->tiling.update != 0,
        h->have_render_size && (h->render_width != h->width[1] || h->render_height != h->height),
    };
    for (i = 0; i < (int) (sizeof(flags) / sizeof(*flags)); i++) if (flags[i]) tc(TC_flag, i);
    if (h->segmentation.enabled) {
        int some_lossless = 0;
        for (i = 0; i < 8; i++) {
            const Dav1dSegmentationData *const d = &h->segmentation.seg_data.d[i];
            if (d->delta_q) tc(TC_seg_feature, 0);
            if (d->delta_lf_y_v) tc(TC_seg_feature, 1);
            if (d->delta_lf_y_h) tc(TC_seg_feature, 2);
            if (d->delta_lf_u) tc(TC_seg_feature, 3);
            if (d->delta_lf_v) tc(TC_seg_feature, 4);
            if (d->ref >= 0) tc(TC_seg_feature, 5);
            if (d->skip) tc(TC_seg_feature, 6);
            if (d->globalmv) tc(TC_seg_feature, 7);
            some_lossless |= h->segmentation.lossless[i];
        }
        if (some_lossless && !h->all_lossless) tc(TC_seg_feature, 8);
    }
    const int seq[] = { s->still_picture, s->reduced_still_picture_header, s->filter_intra, s->intra_edge_filter, s->inter_intra, s->masked_compound, s->warped_motion,
        s->dual_filter, s->order_hint, s->jnt_comp, s->ref_frame_mvs, s->super_res, s->cdef, s->restoration, s->film_grain_present, s->num_operating_points > 1,
        s->timing_info_present, s->decoder_model_info_present, s->frame_id_numbers_present, s->separate_uv_delta_q, s->color_range };
    for (i = 0; i < (int) (sizeof(seq) / sizeof(*seq)); i++) if (seq[i]) tc(TC_seq, i);
    tc(TC_level, s->operating_points[0].tier * 512 + s->operating_points[0].major_level * 10 + s->operating_points[0].minor_level);
    tc(TC_tiles, (imin(h->tiling.cols, 15) << 6) + imin(h->tiling.rows, 63));
    if (h->super_res.enabled) tc(TC_superres, h->super_res.width_scale_denominator);
    if (inter) {
        tc(TC_filter_mode, h->subpel_filter_mode);
        for (i = 0; i < 7; i++) {
            const int rw = f->refp[i].p.p.w, rh = f->refp[i].p.p.h;
            tc(TC_gm_type, h->gmv[i].type);
            if (h->gmv[i].type > DAV1D_WM_TYPE_TRANSLATION && !f->gmv_warp_allowed[i]) tc(TC_gm_type, 8);
            if (rw != h->width[0] || rh != h->height)          /* a larger or a smaller reference, by eighths of the frame's width */
                tc(TC_ref_scale, imin(rw * 8 / h->width[0], 63));
        }
    }
    value(TC_tx_mode, h->txfm_mode); value(TC_base_q, h->quant.yac);
    if (h->quant.qm) { tc(TC_qm_level, h->quant.qm_y); tc(TC_qm_level, 16 + h->quant.qm_u); tc(TC_qm_level, 32 + h->quant.qm_v); }
    if (h->loopfilter.level_y[0] || h->loopfilter.level_y[1]) {
        tc(TC_lf_sharp, h->loopfilter.sharpness);
        for (i = 0; i < 2; i++) if (h->loopfilter.level_y[i]) tc(TC_lf_level, i * 64 + h->loopfilter.level_y[i]);
        if (h->loopfilter.level_u) tc(TC_lf_level, 128 + h->loopfilter.level_u);
        if (h->loopfilter.level_v) tc(TC_lf_level, 192 + h->loopfilter.level_v);
    }
    if (s->cdef && !h->all_lossless && !h->allow_intrabc) {
        const int k = 1 << h->cdef.n_bits;
        int y = 0, uv = 0;
        for (i = 0; i < k; i++) { y |= h->cdef.y_strength[i]; uv |= h->cdef.uv_strength[i]; }
        if (y || uv) {
            tc(TC_cdef_damping, h->cdef.damping); tc(TC_cdef_strengths, k);
            for (i = 0; i < k; i++) {
                if (h->cdef.y_strength[i]) tc(TC_cdef_y, h->cdef.y_strength[i]);
                if (h->cdef.uv_strength[i]) tc(TC_cdef_uv, h->cdef.uv_strength[i]);
            }
            for (int r = 0; r < (f->bh + 15) >> 4; r++)
                for (int c = 0; c < (f->bw + 15) >> 4; c++)
                    tc(TC_cdef_unit, f->lf.mask[(r >> 1) * f->sb128w + (c >> 1)].cdef_idx[(r & 1) * 2 + (c & 1)] != -1);
        }
    }
    for (int p = 0; p < 3; p++)
        if (h->restoration.type[p]) {
            tc(TC_lr_frame, p * 4 + h->restoration.type[p]);
            tc(TC_lr_unit_size, p * 16 + h->restoration.unit_size[!!p]);
        }
    if (by_frame) {
        int other = 0;
        for (i = 0; inter && i < 7; i++) other += f->refp[i].p.p.w != h->width[0] || f->refp[i].p.p.h != h->height;
        fprintf(by_frame, "%u,%d,%d,%d,%d,%d,%llu,%llu,%llu,%llu,%d\n", dav1d_tc_frame - 1, h->frame_type, h->show_frame, h->spatial_id, h->width[1], h->height,
                (unsigned long long) fr_blocks, (unsigned long long) fr_scaled, (unsigned long long) fr_luma, (unsigned long long) fr_scaled_luma, other);
    }
    fr_blocks = fr_scaled = fr_luma = fr_scaled_luma = 0;
    dav1d_tc_frame++;
}
