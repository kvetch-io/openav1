/* key_frames.c: the timeline of the reconstruction stage's transform-block FSM over one frame's census (K60-274,
 * docs/key-frames.md), called by tools/key_frames.py. All events are taken as offered in time (no parser, no motion
 * compensation): what comes out is the stage's own work.
 *
 * Two machines. serial: rtl/recon_top.sv as built (one block from R_SETUP to its add), with the options that keep that
 * order. ahead: the next block's edges are loaded (stage L) while the block before is predicted and added (stage P).
 * Neighbour samples carry the clock from which a read may be issued, so a block waits for the block it depends on. */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
typedef int64_t L;
#define MAXU 1040                                   /* 4x4 units a side of a plane, with room */
enum { P_AHEAD, P_LG, P_LSRC, P_LPAR, P_TAIL, P_FLY, P_FWD, P_IPOV, P_SPLIT, P_SMALL, P_CORNER, P_ADDREAD, P_AG, P_RP, NPARM };
/* P_LG left samples a read; P_LSRC 0 frame memory, 1 tagged store (hit: LG a clock, miss: one a clock), 2 row store (4);
 * P_LPAR the left groups have a port of their own; P_TAIL clocks from the last issue to R_IP_W (3 today); P_FLY the
 * residual is added to the prediction as it leaves the predictor; P_FWD samples of the block before are caught from the write
 * bus; P_IPOV clocks the next prediction's start overlaps the end of this one; P_SPLIT the edge filter runs beside the
 * pixels of the block before; P_SMALL largest w, h loaded ahead; P_AG above samples a read;
 * P_RP 1: a block is dequantised while the one before is transformed, 3: only blocks up to 16x16 are,
 * 2: residuals cost nothing (a bound) */
typedef struct { L n; const int32_t *pl, *x, *y, *w, *h, *pred, *pal, *inter, *coded, *nnz, *bf, *na, *nl, *setup, *pix, *cfll, *cflw,
                 *itx, *hl, *ha, *dconly; } B;
static L rt[3][MAXU][MAXU / 4 * 4], bt[3][MAXU][MAXU / 4 * 4];
static int32_t tagx[3][MAXU], wr[3][MAXU][MAXU];
static L mx(L a, L b) { return a > b ? a : b; }
/* out: 0 setup 1 edge 2 ip 3 cfl_l 4 cfl_w 5 resid 6 add 7 add_last.. 8 pal 9 wait for bookkeeping 10 total;
 * 11 left groups 12 .. hit 13 P waits for edges 14 P waits for the predictor / the write port 15 P waits for the residual */
L run(const B *b, const int32_t *p, L *o)
{
    L t = 0, xfree = 0, dfree = 0, mifree = 0, bk = 0, last_take = -1, consumed1 = 0, consumed2 = 0;
    L pfree = 0, afteradd = 0, lpix1 = -1, lpix2 = -1, le = 0, end = 0;
    L busy[8][2]; int nb = 0;
    memset(rt, 0, sizeof rt); memset(bt, 0, sizeof bt); memset(tagx, 0xff, sizeof tagx); memset(o, 0, 16 * sizeof *o);
    memset(busy, 0, sizeof busy);
    for (L i = 0; i < b->n; i++) {
        int pl = b->pl[i], w = b->w[i], h = b->h[i], ux = b->x[i] / 4, uy = b->y[i] / 4, uw = w / 4, uh = h / 4;
        int coded = b->coded[i], pred = b->pred[i];
        L T;                                        /* R_SETUP's clock */
        if (p[P_AHEAD]) {
            int small = w <= p[P_SMALL] && h <= p[P_SMALL];
            T = mx(le + 1, bk + 1);
            T = mx(T, (small ? lpix2 : lpix1) + 1);
        } else T = t;
        /* bookkeeping: the area's flags uh clocks, the size record waits for the writer */
        L mi = mx(T + 1, mifree); mifree = mi + 2 + uh; bk = mx(T + uh, mi + 1);
        /* residual path: starts when the event is at the head and the path is free */
        L ready = 0;
        if (coded) {
            L xs = mx(last_take + (b->bf[i] ? 1 : 0), p[P_RP] && (p[P_RP] < 3 || (w <= 16 && h <= 16)) ? dfree : xfree);
            if (b->pal[i]) xs = mx(xs, T + w * h + 1);
            L is = mx(mx(xs + b->nnz[i] + 4, consumed2), xfree);
            ready = is + b->itx[i]; xfree = ready; dfree = is;
            if (p[P_RP] == 2) ready = 0;
        }
        last_take = T;
        o[0]++;
        /* ---- edges: issue clocks */
        L land = T;                                 /* the last clock before R_IP_W may begin */
        if (pred) {
            L c = T + 1, cl = T + 1, lastf = 0;     /* next free issue clock of the frame memory's port, of the store's */
            int na = b->na[i], nl = b->nl[i], ag = p[P_AG];
#define PORT(c) do { for (int q = 0; q < 8; q++) if ((c) >= busy[q][0] && (c) < busy[q][1]) { (c) = busy[q][1]; q = -1; } } while (0)
            for (int k = 0; k < na; k += ag) {
                L rdy = 0;
                if (b->ha[i]) { for (int u = k / 4; u < (k + ag) / 4 && u < na / 4; u++) if (ux + u < MAXU) rdy = mx(rdy, bt[pl][uy - 1][ux + u]); }
                else if (b->hl[i]) rdy = rt[pl][uy][ux - 1];
                if (p[P_FWD] && rdy) rdy -= 2;
                c = mx(c, rdy); if (p[P_AHEAD]) PORT(c);
                lastf = c; c++;
            }
            int lg = p[P_LG], hit = 1;
            if (p[P_LSRC] == 1) { for (int u = 0; u < nl / 4; u++) if (uy + u >= MAXU || tagx[pl][uy + u] != b->x[i]) hit = 0; if (!b->hl[i]) hit = 1; }
            if (p[P_LSRC] == 1 && !hit) lg = 1;
            int own = p[P_LPAR] && hit;             /* the group comes from the store, beside the frame memory's port */
            for (int k = 0; k < nl; k += lg) {
                L rdy = 0;
                if (b->hl[i]) { for (int u = k / 4; u <= (k + lg - 1) / 4 && u < nl / 4; u++) if (uy + u < MAXU) rdy = mx(rdy, rt[pl][uy + u][ux - 1]); }
                else if (b->ha[i]) rdy = bt[pl][uy - 1][ux];
                if (p[P_FWD] && rdy) rdy -= 2;
                if (own) { cl = mx(cl, rdy); lastf = mx(lastf, cl); cl++; }
                else { c = mx(c, rdy); if (p[P_AHEAD]) PORT(c); lastf = mx(lastf, c); c++; }
                o[11]++; o[12] += hit;
            }
            if (p[P_CORNER]) { if (p[P_AHEAD]) PORT(c); lastf = mx(lastf, c); c++; }      /* always older than the block before last's end */
            land = lastf + p[P_TAIL];
            o[1] += land - T;
            le = mx(c, own ? cl : 0) - 1;
        } else le = T;
        /* ---- prediction */
        L start = land + 1, lastw = land, e;        /* e: last clock of the prediction states */
        if (p[P_AHEAD]) { L s = mx(start, pfree - (pred ? (afteradd && p[P_IPOV] > 1 ? 1 : p[P_IPOV]) : 0)); if (s > start) o[14] += s - start; else o[13] += start - pfree; start = s; }
        e = start - 1;
        if (b->pal[i]) { e = start + w * h; o[8] += w * h + 1; lastw = e; }
        else if (pred) {
            L p0 = start + 3 + b->setup[i];
            if (p[P_SPLIT] && p[P_AHEAD]) p0 = mx(land + 4 + b->setup[i], mx(afteradd ? pfree + 2 : pfree - 2, lpix1 + 1));
            int n = b->pix[i];
            if (p[P_FLY] && coded && !b->cfll[i]) { if (ready + 1 > p0) { o[5] += ready + 1 - p0; o[15] += ready + 1 - p0; p0 = ready + 1; } }
            e = p0 + n + 1; o[2] += e - start + 1;
            lpix2 = lpix1; lpix1 = p0 + n - 1; lastw = e;
            int rowc = n / h; if (rowc < 1) rowc = 1;
            int late = p[P_FLY] && coded;
            if (b->cfll[i]) {
                L c0 = e + 1, c1 = e + b->cfll[i];
                busy[nb][0] = c0; busy[nb][1] = c1 + 1; nb = (nb + 1) & 7;
                e = c1;
                if (p[P_FLY] && coded && ready > e) { o[5] += ready - e; e = ready; }
                int cw = b->cflw[i]; L q0 = e + cw - (cw - 5);      /* the pixels are the last cw - 5 clocks */
                int rc = (cw - 5) / h;
                for (int u = 0; u < uh; u++) if (uy + u < MAXU) rt[pl][uy + u][ux + uw - 1] = q0 + (4 * u + 4) * rc + late + 1;
                for (int u = 0; u < uw; u++) if (ux + u < MAXU) bt[pl][uy + uh - 1][ux + u] = e + cw + late + 1;
                e += cw; o[3] += b->cfll[i]; o[4] += cw; lastw = e;
            } else {
                for (int u = 0; u < uh; u++) if (uy + u < MAXU) rt[pl][uy + u][ux + uw - 1] = p0 + 1 + (4 * u + 4) * rowc + late + 1;
                for (int u = 0; u < uw; u++) if (ux + u < MAXU) bt[pl][uy + uh - 1][ux + u] = e + late + 1;
            }
            lastw += late;
        }
        /* ---- residual and add */
        int fly = p[P_FLY] && coded && pred;
        afteradd = coded && !fly;
        if (fly) { consumed2 = consumed1; consumed1 = e; pfree = e + 1; if (!p[P_AHEAD]) { L op = mx(e, bk); o[9] += op - e; t = op + 1; } }
        else if (coded) {
            L as = e + 1;
            if (ready > e) { as = ready + 1; o[5] += ready - e; }
            int runs = w > 16 ? w / 16 : 1, n = h * runs;
            if (p[P_ADDREAD]) { busy[nb][0] = as; busy[nb][1] = as + n; nb = (nb + 1) & 7; }
            e = as + n - 1; o[6] += n; consumed2 = consumed1; consumed1 = e + 1;
            for (int u = 0; u < uh; u++) if (uy + u < MAXU) rt[pl][uy + u][ux + uw - 1] = as + (4 * u + 4) * runs - 1 + 4 + 1;
            for (int u = 0; u < uw; u++) if (ux + u < MAXU) bt[pl][uy + uh - 1][ux + u] = e + 4 + 1;
            lastw = e + 4;
            pfree = e + 1;
            o[7] += 3; { L op = mx(e + 3, bk); o[9] += op - e - 3; if (!p[P_AHEAD]) t = op + 1; }
        } else {
            pfree = e + 1;
            if (!p[P_AHEAD]) { o[5]++; L op = mx(e + 1, bk); o[9] += op - e - 1; t = op + 1; }
        }
        if (!pred && !coded) { lpix2 = lpix1; }
        if (!b->inter[i] || coded) for (int u = 0; u < uh; u++) if (uy + u < MAXU) tagx[pl][uy + u] = b->x[i] + w;
        end = mx(end, mx(lastw, le));
        if (!p[P_AHEAD]) end = mx(end, t);
    }
    o[10] = p[P_AHEAD] ? end : t;
    return o[10];
}
/* who wrote the neighbours: l[] / a[] = how many records back the newest writer of the samples read is (0: none in this
 * frame's records), over the samples a prediction reads on that side */
void writers(const B *b, int32_t *l, int32_t *a)
{
    memset(wr, 0, sizeof wr);
    for (L i = 0; i < b->n; i++) {
        int pl = b->pl[i], ux = b->x[i] / 4, uy = b->y[i] / 4, uw = b->w[i] / 4, uh = b->h[i] / 4, m;
        l[i] = a[i] = 0;
        if (b->pred[i]) {
            if (b->hl[i]) { m = 0; for (int u = 0; u < b->nl[i] / 4; u++) if (uy + u < MAXU && wr[pl][uy + u][ux - 1] > m) m = wr[pl][uy + u][ux - 1]; l[i] = m ? (int32_t)(i + 1 - m) : 0; }
            if (b->ha[i]) { m = 0; for (int u = 0; u < b->na[i] / 4; u++) if (ux + u < MAXU && wr[pl][uy - 1][ux + u] > m) m = wr[pl][uy - 1][ux + u]; a[i] = m ? (int32_t)(i + 1 - m) : 0; }
        }
        for (int v = 0; v < uh; v++) for (int u = 0; u < uw; u++) if (uy + v < MAXU && ux + u < MAXU) wr[pl][uy + v][ux + u] = (int32_t)(i + 1);
    }
}
