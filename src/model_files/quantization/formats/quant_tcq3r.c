/* The 3-bit row trellis encoder for quant_tcq3r.h's format, 16 rows x 128 columns a call: the scale from Viterbi passes
 * without feedback, then 64 paths that each carry GPTQ's feedback. AVX-512 (nothing here without it); safe from many
 * threads at once: its tables are fixed, its buffers on the stack. */
#ifdef __AVX512F__
#include "quant_tcq3r.h"
#include "quant_bp3.h"

#include <immintrin.h>
#include <math.h>
#include <string.h>

enum { M = 64, K = 128 };
enum { NG = 8, NL = 32 };
/* v(i) of quant_tcq3r.h: -(mag[15 - i] + 0.5), then mag[i - 16] + 0.5 */
static const float lv[NL] = {
    -121.5f, -94.5f, -78.5f, -67.5f, -59.5f, -51.5f, -45.5f, -39.5f, -34.5f, -29.5f, -24.5f, -19.5f, -15.5f, -10.5f, -6.5f, -1.5f,
    1.5f, 6.5f, 10.5f, 15.5f, 19.5f, 24.5f, 29.5f, 34.5f, 39.5f, 45.5f, 51.5f, 59.5f, 67.5f, 78.5f, 94.5f, 121.5f,
};
static int grp(int p, int b) { return ((p >> 2 & 1) | (__builtin_popcount(p & 0x17) & 1) << 1 | (__builtin_popcount(p & 0x24) & 1) << 2) ^ 4 * b; }

/* group g's nearest level to z (in units of the scale) and its number in the group */
static inline __m512 near4(int g, __m512 z, __m512i *ix) {
    const float *l = lv + g;
#define MID(a) _mm512_cmp_ps_mask(z, _mm512_set1_ps(.5f * (l[(a) * NG] + l[((a) + 1) * NG])), _CMP_GT_OQ)
    const __mmask16 m0 = MID(0), m1 = MID(1), m2 = MID(2);
#undef MID
    *ix = _mm512_mask_mov_epi32(_mm512_mask_mov_epi32(_mm512_maskz_set1_epi32(m0, 1), m1, _mm512_set1_epi32(2)), m2, _mm512_set1_epi32(3));
    const __m512 a = _mm512_mask_mov_ps(_mm512_set1_ps(l[0]), m0, _mm512_set1_ps(l[NG]));
    return _mm512_mask_mov_ps(_mm512_mask_mov_ps(a, m1, _mm512_set1_ps(l[2 * NG])), m2, _mm512_set1_ps(l[3 * NG]));
}

/* One pass, start and end free. c null: no feedback. q, code [K][16]; er a row's error, start its state before column 0. */
static void pass(const float *x, const float *w, const float *c, size_t d, const float *v, __m512 T, float *q, uint8_t *code, float *er, int *start) {
    /* 1.6 MB on the stack: as thread-local data every thread of the program would pay for it */
    _Alignas(64) float left[M][K][16], val[K][M][16], cs[M][16];
    __m512i pick[K][M];
    __mmask16 tb[K][M];
    const __m512 I = _mm512_div_ps(_mm512_set1_ps(1), T);
    int slot[M], ns[M];
    __m512 cost[M], nx[M];
    for (int s = 0; s < M; s++) {
        cost[s] = _mm512_setzero_ps(), slot[s] = s;
        if (c) memcpy(left[s], x, sizeof left[s]);
    }
    for (int k = 0; k < K; k++) {
        const __m512 W = _mm512_set1_ps(v[k]), wk = _mm512_load_ps(w + k * 16), x0 = _mm512_load_ps(x + k * 16);
        /* states p and p + 32 lead to 2p and 2p + 1, which take over their two slots */
        for (int p = 0; p < M / 2; p++) {
            const int p1 = p + M / 2;
            float *A = left[slot[p]][0], *B = left[slot[p1]][0];
            const __m512 xa = c ? _mm512_load_ps(A + k * 16) : x0, xb = c ? _mm512_load_ps(B + k * 16) : x0;
            __m512 e[2];
            __mmask16 m[2];
            for (int o = 0; o < 2; o++) {
                __m512i ia, ib;
                const __m512 qa = _mm512_mul_ps(T, near4(grp(p, o), _mm512_mul_ps(xa, I), &ia)), qb = _mm512_mul_ps(T, near4(grp(p1, o), _mm512_mul_ps(xb, I), &ib));
                const __m512 da = _mm512_sub_ps(xa, qa), db = _mm512_sub_ps(xb, qb);
                const __m512 ca = _mm512_fmadd_ps(_mm512_mul_ps(da, da), W, cost[p]), cb = _mm512_fmadd_ps(_mm512_mul_ps(db, db), W, cost[p1]);
                tb[k][2 * p + o] = m[o] = _mm512_cmp_ps_mask(cb, ca, _CMP_LT_OQ);
                nx[2 * p + o] = _mm512_min_ps(ca, cb);
                const __m512 u = _mm512_mask_mov_ps(qa, m[o], qb);
                _mm512_store_ps(val[k][2 * p + o], u);
                pick[k][2 * p + o] = _mm512_mask_mov_epi32(ia, m[o], ib);
                e[o] = _mm512_sub_ps(wk, u);
            }
            if (c)
                for (int j = k + 1; j < K; j++) {
                    const __m512 cj = _mm512_set1_ps(c[k * d + j]), a = _mm512_load_ps(A + j * 16), b = _mm512_load_ps(B + j * 16);
                    _mm512_store_ps(A + j * 16, _mm512_fmadd_ps(e[0], cj, _mm512_mask_mov_ps(a, m[0], b)));
                    _mm512_store_ps(B + j * 16, _mm512_fmadd_ps(e[1], cj, _mm512_mask_mov_ps(a, m[1], b)));
                }
            ns[2 * p] = slot[p], ns[2 * p + 1] = slot[p1];
        }
        memcpy(cost, nx, sizeof cost);
        memcpy(slot, ns, sizeof slot);
    }
    memcpy(cs, cost, sizeof cs);
    for (int r = 0; r < 16; r++) {
        int s = 0;
        for (int i = 1; i < M; i++) if (cs[i][r] < cs[s][r]) s = i;
        er[r] = cs[s][r];
        for (int k = K - 1; k >= 0; k--) {
            q[k * 16 + r] = val[k][s][r];
            code[k * 16 + r] = (uint8_t)(((int *)&pick[k][s])[r] << 1 | (s & 1));
            s = (s >> 1) + ((tb[k][s] >> r & 1) ? M / 2 : 0);
        }
        start[r] = s;
    }
}

/* the f16 with five mantissa bits nearest to s */
static uint16_t f16m5(float s) { return (uint16_t)((quarry_f32_to_f16(s) + 16) & 0x7FE0); }

/* t: targets [16][128] (earlier groups' errors applied); w: weights [16 rows, stride d]; c: GPTQ's C at this group
 * (stride d), or null: no feedback; v: column weights. tries: scales run with the feedback, around the best without it
 * (odd; 5 takes 3 % less error than 1). codes [16][128] get u << 1 | P, scales (stride ss) the u16s with the start state:
 * codes for zinc_tcq3r_pack; e (stride d) w - q. Returns the weighted error. */
float zinc_tcq3r_encode(int tries, const float *t, const float *w, const float *c, size_t d, const float *v, uint8_t *codes, uint16_t *scales, size_t ss, float *e);
float zinc_tcq3r_encode(int tries, const float *t, const float *w, const float *c, size_t d, const float *v, uint8_t *codes, uint16_t *scales, size_t ss, float *e) {
    static const float sf[4] = {0.94f, 0.98f, 1.02f, 1.06f};
    _Alignas(64) float x[K * 16], wt[K * 16], q[K * 16], T[16];
    float rms[16], bsf[16], best[16], er[16], s = 0;
    uint8_t cd[K * 16];
    uint16_t h[16];
    int st[16];
    for (int r = 0; r < 16; r++) {
        float a = 0, b = 1e-30f;
        for (int k = 0; k < K; k++) { x[k * 16 + r] = t[r * K + k]; wt[k * 16 + r] = w[r * d + k]; a += v[k] * t[r * K + k] * t[r * K + k]; b += v[k]; }
        rms[r] = sqrtf(a / b) / ZINC_TCQ3R_UNIT, best[r] = INFINITY, bsf[r] = 1;
    }
    for (int f = 0; f < 4 + (c ? tries : 0); f++) {
        const int fb = f >= 4;
        if (f == 4) for (int r = 0; r < 16; r++) best[r] = INFINITY;
        for (int r = 0; r < 16; r++) {
            h[r] = f16m5(rms[r] * (fb ? bsf[r] * (1 + 0.04f * (float)(f - 4 - tries / 2)) : sf[f]));
            T[r] = quarry_f16_to_f32(h[r]);
            if (T[r] == 0) T[r] = 1e-12f; /* a zero row: every level is 0 in the file */
        }
        pass(x, wt, fb ? c : 0, d, v, _mm512_load_ps(T), q, cd, er, st);
        for (int r = 0; r < 16; r++) if (er[r] < best[r]) {
            best[r] = er[r];
            if (!fb) bsf[r] = sf[f];
            if (!fb && c) continue; /* only the scale */
            scales[r * ss] = zinc_tcq3r_scale(h[r], (unsigned)st[r]);
            for (int k = 0; k < K; k++) codes[r * K + k] = cd[k * 16 + r], e[r * d + k] = wt[k * 16 + r] - (h[r] ? q[k * 16 + r] : 0);
        }
    }
    for (int r = 0; r < 16; r++) s += best[r];
    return s;
}
#endif
