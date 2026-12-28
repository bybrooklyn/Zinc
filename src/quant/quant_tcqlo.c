/* The encoder of quant_tcqlo.h's formats, 16 rows x 128 columns a call: 256 paths that each carry GPTQ's feedback
 * (as quant_tcq3r.c), a few scales tried. AVX-512 (nothing here without it). */
#ifdef __AVX512F__
#include "quant_tcqlo.h"
#include "quant_bp3.h"

#include <immintrin.h>
#include <math.h>
#include <stdlib.h>

enum { M = 256, K = 128 };

typedef struct {
    float left[M][K][16]; /* a path's targets for the columns still to come */
    __m512i pick[K][M];
    __mmask16 tb[K][M];
} Work;

/* One pass, start and end free. c null: no feedback. q, code [K][16]; er a row's error, start its state before column 0. */
static void pass(Work *wk_, int rate, const float *x, const float *w, const float *c, size_t d, const float *v, __m512 T,
                 float *q, uint8_t *code, float *er, int *start) {
    int gr[2 * M], slot[M], ns[M];
    __m512 cost[M], nx[M];
    for (int W = 0; W < 2 * M; W++) gr[W] = (int)zinc_tcqlo_group(rate, (unsigned)W);
    for (int s = 0; s < M; s++) {
        cost[s] = _mm512_setzero_ps(), slot[s] = s;
        if (c) memcpy(wk_->left[s], x, sizeof wk_->left[s]);
    }
    for (int k = 0; k < K; k++) {
        const int nu = (int)zinc_tcqlo_nu(rate, (size_t)k);
        const __m512 W0 = _mm512_set1_ps(v[k]), wk = _mm512_load_ps(w + k * 16), x0 = _mm512_load_ps(x + k * 16);
        __m512 L[8][4];
        for (int g = 0; g < 8; g++)
            for (int u = 0; u < nu; u++) L[g][u] = _mm512_mul_ps(T, _mm512_set1_ps(zinc_tcqlo_level(rate, (size_t)k, (unsigned)g, (unsigned)u)));
        /* states p and p + M / 2 lead to 2p and 2p + 1, which take over their two slots */
        for (int p = 0; p < M / 2; p++) {
            const int p1 = p + M / 2;
            float *A = wk_->left[slot[p]][0], *B = wk_->left[slot[p1]][0];
            const __m512 xa = c ? _mm512_loadu_ps(A + k * 16) : x0, xb = c ? _mm512_loadu_ps(B + k * 16) : x0;
            __m512 e[2];
            __mmask16 m[2];
            for (int o = 0; o < 2; o++) {
                const int n = 2 * p + o, ga = gr[o | p << 1], gb = gr[o | p1 << 1];
                __m512 qa = L[ga][0], qb = L[gb][0], da = _mm512_sub_ps(xa, qa), db = _mm512_sub_ps(xb, qb);
                __m512i ua = _mm512_setzero_si512(), ub = ua;
                da = _mm512_mul_ps(da, da), db = _mm512_mul_ps(db, db);
                for (int u = 1; u < nu; u++) { /* the lowest pick wins a tie */
                    __m512 za = _mm512_sub_ps(xa, L[ga][u]), zb = _mm512_sub_ps(xb, L[gb][u]);
                    za = _mm512_mul_ps(za, za), zb = _mm512_mul_ps(zb, zb);
                    const __mmask16 ma = _mm512_cmp_ps_mask(za, da, _CMP_LT_OQ), mb = _mm512_cmp_ps_mask(zb, db, _CMP_LT_OQ);
                    da = _mm512_min_ps(da, za), db = _mm512_min_ps(db, zb);
                    qa = _mm512_mask_mov_ps(qa, ma, L[ga][u]), qb = _mm512_mask_mov_ps(qb, mb, L[gb][u]);
                    ua = _mm512_mask_set1_epi32(ua, ma, u), ub = _mm512_mask_set1_epi32(ub, mb, u);
                }
                const __m512 ca = _mm512_fmadd_ps(da, W0, cost[p]), cb = _mm512_fmadd_ps(db, W0, cost[p1]);
                wk_->tb[k][n] = m[o] = _mm512_cmp_ps_mask(cb, ca, _CMP_LT_OQ);
                nx[n] = _mm512_min_ps(ca, cb);
                wk_->pick[k][n] = _mm512_mask_mov_epi32(ua, m[o], ub);
                e[o] = _mm512_sub_ps(wk, _mm512_mask_mov_ps(qa, m[o], qb));
            }
            if (c)
                for (int j = k + 1; j < K; j++) {
                    const __m512 cj = _mm512_set1_ps(c[(size_t)k * d + j]), a = _mm512_loadu_ps(A + j * 16), b = _mm512_loadu_ps(B + j * 16);
                    _mm512_storeu_ps(A + j * 16, _mm512_fmadd_ps(e[0], cj, _mm512_mask_mov_ps(a, m[0], b)));
                    _mm512_storeu_ps(B + j * 16, _mm512_fmadd_ps(e[1], cj, _mm512_mask_mov_ps(a, m[1], b)));
                }
            ns[2 * p] = slot[p], ns[2 * p + 1] = slot[p1];
        }
        memcpy(cost, nx, sizeof cost);
        memcpy(slot, ns, sizeof slot);
    }
    _Alignas(64) float cs[M][16];
    memcpy(cs, cost, sizeof cs);
    for (int r = 0; r < 16; r++) {
        int s = 0;
        for (int i = 1; i < M; i++) if (cs[i][r] < cs[s][r]) s = i;
        er[r] = cs[s][r];
        for (int k = K - 1; k >= 0; k--) {
            const int p = (s >> 1) + ((wk_->tb[k][s] >> r & 1) ? M / 2 : 0);
            const unsigned u = (unsigned)((const int *)&wk_->pick[k][s])[r];
            q[k * 16 + r] = T[r] * zinc_tcqlo_level(rate, (size_t)k, (unsigned)gr[(s & 1) | p << 1], u);
            code[k * 16 + r] = (uint8_t)(u << 1 | (unsigned)(s & 1));
            s = p;
        }
        start[r] = s;
    }
}

/* the f16 with three mantissa bits nearest to s */
static uint16_t f16m3(float s) { return (uint16_t)((quarry_f32_to_f16(s) + 64) & 0x7F80); }

/* t: targets [16][128] (earlier groups' errors applied); w: weights [16 rows, stride d]; c: GPTQ's C at this group
 * (stride d), or null: no feedback; v: column weights. tries (1..5): scales run, each with the feedback. codes [16][128]
 * get u << 1 | P, scales (stride ss) the u16s with the start state: what zinc_tcqlo_pack takes; e (stride d) w - q.
 * Returns the weighted error, or -1 without memory. */
float zinc_tcqlo_encode(int rate, int tries, const float *t, const float *w, const float *c, size_t d, const float *v, uint8_t *codes, uint16_t *scales, size_t ss, float *e);
float zinc_tcqlo_encode(int rate, int tries, const float *t, const float *w, const float *c, size_t d, const float *v, uint8_t *codes, uint16_t *scales, size_t ss, float *e) {
    // The scales tried, as factors of the group's RMS scale, a rate (2, 1.5, 2.5 bits): the first two are within 1% (in
    // use-weighted error on 32 expert halves) of the best of five.
    static const float sf[3][5] = {{0.9f, 1.0f, 0.85f, 0.92f, 1.08f}, {0.9f, 1.0f, 0.85f, 0.92f, 1.08f}, {0.85f, 0.95f, 1.0f, 0.9f, 0.8f}};
    Work *wk = aligned_alloc(64, (sizeof(Work) + 63) / 64 * 64);
    if (!wk) return -1;
    _Alignas(64) float x[K * 16], wt[K * 16], q[K * 16], T[16];
    float rms[16], best[16], er[16], s = 0;
    uint8_t cd[K * 16];
    uint16_t h[16];
    int st[16];
    for (int r = 0; r < 16; r++) {
        float a = 0, b = 1e-30f;
        for (int k = 0; k < K; k++) { x[k * 16 + r] = t[r * K + k]; wt[k * 16 + r] = w[r * d + k]; a += v[k] * t[r * K + k] * t[r * K + k]; b += v[k]; }
        rms[r] = sqrtf(a / b) / zinc_tcqlo_unit(rate), best[r] = INFINITY;
    }
    for (int f = 0; f < tries && f < 5; f++) {
        for (int r = 0; r < 16; r++) {
            h[r] = f16m3(rms[r] * sf[rate][f]);
            T[r] = quarry_f16_to_f32(h[r]);
        }
        pass(wk, rate, x, wt, c, d, v, _mm512_load_ps(T), q, cd, er, st);
        for (int r = 0; r < 16; r++) if (er[r] < best[r]) {
            best[r] = er[r];
            scales[r * ss] = zinc_tcqlo_scale(h[r], (unsigned)st[r]);
            for (int k = 0; k < K; k++) codes[r * K + k] = cd[k * 16 + r], e[r * d + k] = wt[k * 16 + r] - q[k * 16 + r];
        }
    }
    free(wk);
    for (int r = 0; r < 16; r++) s += best[r];
    return s;
}
#endif
