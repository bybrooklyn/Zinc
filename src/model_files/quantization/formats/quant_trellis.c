/* Test: a 3- or 4-bit trellis (64 states, 16 or 32 levels in 4 subsets, an 8-bit log scale per 64 weights)
 * for GPTQ, 16 rows x 128 columns a call. The values go on the q8s grid (gptq.trellis); quant_tcq4.c is the real
 * 4-bit file's encoder. AVX-512 only. */
#ifdef __AVX512F__
#include <stdlib.h>
#include <immintrin.h>
#include <math.h>
#include <stddef.h>
#include <string.h>

#include "quant_bp3.h"
#include "quant_tcq4.h"

enum { M = 64, K = 128 };
/* unit rms, fitted to the trellis's own choices on Gaussian data */
static const float lv3[16] = {-2.44097f, -1.77536f, -1.33382f, -1.01318f, -0.74497f, -0.52593f, -0.30041f, -0.11154f, 0.11154f, 0.30041f, 0.52593f, 0.74497f, 1.01318f, 1.33382f, 1.77536f, 2.44097f};
static const float lv4[32] = {-3.04142f, -2.48543f, -2.11683f, -1.82454f, -1.58160f, -1.37972f, -1.20567f, -1.05307f, -0.90740f, -0.77869f, -0.64614f, -0.52718f, -0.40349f, -0.29061f, -0.17379f, -0.05838f, 0.05838f, 0.17379f, 0.29061f, 0.40349f, 0.52718f, 0.64614f, 0.77869f, 0.90740f, 1.05307f, 1.20567f, 1.37972f, 1.58160f, 1.82454f, 2.11683f, 2.48543f, 3.04142f};
static int sub(int s) { return (2 * (__builtin_popcount(s & 0x16) & 1) + ((s >> 5) & 1)) & 3; }
static float qlog(float s) { return exp2f(roundf(log2f(s) * 32) / 32); }

/* x, q [128][16]; v [128]: Viterbi with column weights v and the scale rms * sf, on nl levels lv. */
static void viterbi(const float *lv, int nl, const float *x, const float *v, float sf, float *q) {
    _Alignas(64) float t[2][16];
    for (int h = 0; h < 2; h++) for (int r = 0; r < 16; r++) {
        float a = 1e-20f, b = 1e-20f;
        for (int k = h * 64; k < h * 64 + 64; k++) { a += v[k] * x[k * 16 + r] * x[k * 16 + r]; b += v[k]; }
        t[h][r] = qlog(sqrtf(a / b) * sf + 1e-12f);
    }
    __m512 cost[M], nx[M], val[K][4];
    __mmask16 tb[K][M];
    int S[M];
    for (int s = 0; s < M; s++) { S[s] = sub(s); cost[s] = _mm512_setzero_ps(); }
    for (int k = 0; k < K; k++) {
        const __m512 X = _mm512_loadu_ps(x + k * 16), T = _mm512_load_ps(t[k / 64]), W = _mm512_set1_ps(v[k]);
        __m512 d[4];
        for (int a = 0; a < 4; a++) {
            __m512 b = _mm512_setzero_ps(), e = _mm512_set1_ps(1e30f);
            for (int i = a; i < nl; i += 4) {
                const __m512 l = _mm512_mul_ps(T, _mm512_set1_ps(lv[i]));
                __m512 z = _mm512_sub_ps(X, l);
                z = _mm512_mul_ps(z, z);
                b = _mm512_mask_mov_ps(b, _mm512_cmp_ps_mask(z, e, _CMP_LT_OQ), l);
                e = _mm512_min_ps(e, z);
            }
            val[k][a] = b;
            d[a] = _mm512_mul_ps(e, W);
        }
        for (int n = 0; n < M; n++) {
            const int p0 = n >> 1, p1 = p0 + M / 2, b = (n & 1) * 2;
            const __m512 c0 = _mm512_add_ps(cost[p0], d[(S[p0] + b) & 3]), c1 = _mm512_add_ps(cost[p1], d[(S[p1] + b) & 3]);
            tb[k][n] = _mm512_cmp_ps_mask(c1, c0, _CMP_LT_OQ);
            nx[n] = _mm512_min_ps(c0, c1);
        }
        memcpy(cost, nx, sizeof cost);
    }
    _Alignas(64) float cs[M][16];
    memcpy(cs, cost, sizeof cs);
    for (int r = 0; r < 16; r++) {
        int s = 0;
        for (int i = 1; i < M; i++) if (cs[i][r] < cs[s][r]) s = i;
        for (int k = K - 1; k >= 0; k--) {
            const int p = (s >> 1) + ((tb[k][s] >> r & 1) ? M / 2 : 0);
            _Alignas(64) float l[16];
            _mm512_store_ps(l, val[k][(S[p] + (s & 1) * 2) & 3]);
            q[k * 16 + r] = l[r];
            s = p;
        }
    }
}

/* z in units of the scale: the nearest of 8 sorted levels lv, mid the 7 middles between them. */
static inline __m512 nearest(const float *mid, const float *lv, __m512 z) {
    const __m512 m = _mm512_castps256_ps512(_mm256_loadu_ps(mid)), l = _mm512_castps256_ps512(_mm256_loadu_ps(lv));
    const __m512i one = _mm512_set1_epi32(1);
    __m512i i = _mm512_maskz_set1_epi32(_mm512_cmp_ps_mask(z, _mm512_set1_ps(mid[3]), _CMP_GT_OQ), 4);
    i = _mm512_mask_add_epi32(i, _mm512_cmp_ps_mask(z, _mm512_permutexvar_ps(_mm512_add_epi32(i, one), m), _CMP_GT_OQ), i, _mm512_set1_epi32(2));
    i = _mm512_mask_add_epi32(i, _mm512_cmp_ps_mask(z, _mm512_permutexvar_ps(i, m), _CMP_GT_OQ), i, one);
    return _mm512_permutexvar_ps(i, l);
}

/* One pass with GPTQ's feedback: each of the 64 paths keeps its own targets for the columns still to come, with the
 * errors it made. x targets, w weights, q values [128][16]; c [128][stride d]; sf: a scale factor a row; er: each
 * row's weighted error. */
/* 64-byte aligned, kept for the thread's life. */
static void *own(size_t n) {
    void *p = _mm_malloc(n, 64);
    if (!p) abort();
    return p;
}

static void feedback(const float *lv, int nl, const float *x, const float *w, const float *c, size_t d, const float *v, const float *sf, const float *fix, const int *st, int *end, float *q, float *er) {
    /* a path's targets (at slot[state]); its value. A megabyte: allocated by the threads that quantize, not held by every one */
    static _Thread_local float (*left)[K][16], (*val)[M][16];
    if (!left) left = own(sizeof(float[M][K][16]));
    if (!val) val = own(sizeof(float[K][M][16]));
    static _Thread_local __mmask16 (*tb)[M];
    if (!tb) tb = own(sizeof(__mmask16[K][M]));
    _Alignas(64) float t[2][16], inv[2][16], cs[M][16];
    float sl[4][8] = {0}, mid[4][8];
    for (int a = 0; a < 4; a++) {
        for (int i = 0; i < 8; i++) mid[a][i] = INFINITY;
        for (int i = 0; i < nl / 4; i++) {
            sl[a][i] = lv[a + 4 * i];
            if (i > 0) mid[a][i - 1] = 0.5f * (sl[a][i - 1] + sl[a][i]);
        }
    }
    for (int h = 0; h < 2; h++) for (int r = 0; r < 16; r++) {
        float a = 1e-20f, b = 1e-20f;
        for (int k = h * 64; k < h * 64 + 64; k++) { a += v[k] * x[k * 16 + r] * x[k * 16 + r]; b += v[k]; }
        t[h][r] = fix ? fix[r] : qlog(sqrtf(a / b) * sf[r] + 1e-12f);
        inv[h][r] = 1 / t[h][r];
    }
    int slot[M], ns[M], S[M];
    __m512 cost[M], nx[M];
    for (int s = 0; s < M; s++) { S[s] = sub(s); slot[s] = s; for (int r = 0; r < 16; r++) cs[s][r] = st && st[r] != s ? 1e30f : 0.0f; cost[s] = _mm512_load_ps(cs[s]); memcpy(left[s], x, sizeof left[s]); }
    for (int k = 0; k < K; k++) {
        const __m512 T = _mm512_load_ps(t[k / 64]), I = _mm512_load_ps(inv[k / 64]), W = _mm512_set1_ps(v[k]), wk = _mm512_load_ps(w + k * 16);
        /* states p and p + 32 lead to 2p and 2p + 1, which take over their two slots */
        for (int p = 0; p < M / 2; p++) {
            const int p1 = p + M / 2;
            float *A = left[slot[p]][0], *B = left[slot[p1]][0];
            const __m512 xa = _mm512_load_ps(A + k * 16), xb = _mm512_load_ps(B + k * 16);
            __m512 e[2];
            __mmask16 m[2];
            for (int o = 0; o < 2; o++) {
                const int a = (S[p] + 2 * o) & 3, b = (S[p1] + 2 * o) & 3;
                const __m512 qa = _mm512_mul_ps(T, nearest(mid[a], sl[a], _mm512_mul_ps(xa, I))), qb = _mm512_mul_ps(T, nearest(mid[b], sl[b], _mm512_mul_ps(xb, I)));
                const __m512 da = _mm512_sub_ps(xa, qa), db = _mm512_sub_ps(xb, qb);
                const __m512 ca = _mm512_fmadd_ps(_mm512_mul_ps(da, da), W, cost[p]), cb = _mm512_fmadd_ps(_mm512_mul_ps(db, db), W, cost[p1]);
                tb[k][2 * p + o] = m[o] = _mm512_cmp_ps_mask(cb, ca, _CMP_LT_OQ);
                nx[2 * p + o] = _mm512_min_ps(ca, cb);
                const __m512 u = _mm512_mask_mov_ps(qa, m[o], qb);
                _mm512_store_ps(val[k][2 * p + o], u);
                e[o] = _mm512_sub_ps(wk, u);
            }
            for (int j = k + 1; j < K; j++) {
                const __m512 cj = _mm512_set1_ps(c[k * d + j]), a = _mm512_load_ps(A + j * 16), b = _mm512_load_ps(B + j * 16);
                _mm512_store_ps(A + j * 16, _mm512_fmadd_ps(e[0], cj, _mm512_mask_mov_ps(a, m[0], b)));
                _mm512_store_ps(B + j * 16, _mm512_fmadd_ps(e[1], cj, _mm512_mask_mov_ps(a, m[1], b)));
            }
            ns[2 * p] = slot[p];
            ns[2 * p + 1] = slot[p1];
        }
        memcpy(cost, nx, sizeof cost);
        memcpy(slot, ns, sizeof slot);
    }
    memcpy(cs, cost, sizeof cs);
    for (int r = 0; r < 16; r++) {
        int s = 0;
        for (int i = 1; i < M; i++) if (cs[i][r] < cs[s][r]) s = i;
        if (st) s = st[r];
        if (end) end[r] = s;
        er[r] = cs[s][r];
        for (int k = K - 1; k >= 0; k--) {
            q[k * 16 + r] = val[k][s][r];
            s = (s >> 1) + ((tb[k][s] >> r & 1) ? M / 2 : 0);
        }
    }
}

/* bits: 3 or 4. t: targets [16][128] (earlier groups' errors applied); w: weights [16 rows, stride d]; c: C at
 * this group (stride d), or null: no feedback; v: V_jj^2. out [16][128] gets the values. Returns the weighted error. */
float zinc_trellis_group(int bits, const float *t, const float *w, const float *c, size_t d, const float *v, float *out) {
    static const float sf[3] = {0.95f, 1.0f, 1.05f};
    const float *lv = bits == 3 ? lv3 : lv4;
    const int nl = 2 << bits;
    _Alignas(64) float x[K * 16], wt[K * 16], q[K * 16];
    float best[16], bsf[16], s = 0;
    for (int r = 0; r < 16; r++) { best[r] = INFINITY; bsf[r] = 1; for (int k = 0; k < K; k++) { x[k * 16 + r] = t[r * K + k]; wt[k * 16 + r] = w[r * d + k]; } }
    for (int i = 0; i < 3; i++) { /* each row's best scale without feedback */
        viterbi(lv, nl, x, v, sf[i], q);
        for (int r = 0; r < 16; r++) {
            float e = 0;
            for (int k = 0; k < K; k++) { const float z = x[k * 16 + r] - q[k * 16 + r]; e += v[k] * z * z; }
            if (e >= best[r]) continue;
            best[r] = e, bsf[r] = sf[i];
            if (!c) for (int k = 0; k < K; k++) out[r * K + k] = q[k * 16 + r];
        }
    }
    if (c) {
        feedback(lv, nl, x, wt, c, d, v, bsf, 0, 0, 0, q, best);
        for (int r = 0; r < 16; r++) for (int k = 0; k < K; k++) out[r * K + k] = q[k * 16 + r];
    }
    for (int r = 0; r < 16; r++) s += best[r];
    return s;
}

/* The same feedback in the real file's format (quant_tcq4.h: its levels, one f16 scale per 128, tail-biting). The scale
 * and a first end state come from zinc_tcq4_encode without feedback; tries > 1: also from the end state that the
 * feedback itself picks. codes [16][128] get table entries (0..255), scales [16] the f16 T: w = T (entry - 128). */
float zinc_trellis4_real(int tries, const float *t, const float *w, const float *c, size_t d, const float *v, float *out, uint8_t *codes, uint16_t *scales) {
    static _Thread_local float *e0;
    if (!e0) e0 = own(16 * 2048 * sizeof(float));
    uint8_t nib[16 * K];
    float s = zinc_tcq4_encode(t, t, 0, K, v, nib, scales, e0), lv[32];
    _Alignas(64) float x[K * 16], wt[K * 16], q[K * 16], T[16];
    float best[16], er[16];
    int st[2][16];
    for (int i = 0; i < 32; i++) lv[i] = (float)zinc_tcq4_table[i] - 128.0f;
    for (int r = 0; r < 16; r++) {
        T[r] = quarry_f16_to_f32(scales[r]);
        st[0][r] = 0;
        for (int j = 0; j < 6; j++) st[0][r] |= (nib[r * K + K - 1 - j] & 1) << j;
        best[r] = INFINITY;
        for (int k = 0; k < K; k++) { x[k * 16 + r] = t[r * K + k]; wt[k * 16 + r] = w[r * d + k]; out[r * K + k] = t[r * K + k] - e0[r * K + k]; }
        if (T[r] == 0) T[r] = 1e-12f; /* a zero row: every level is 0 in the file */
    }
    if (c) {
        if (tries > 1) feedback(lv, 32, x, wt, c, d, v, 0, T, 0, st[1], q, er);
        for (int i = 0; i < (tries > 1 ? 2 : 1); i++) {
            feedback(lv, 32, x, wt, c, d, v, 0, T, st[i], 0, q, er);
            for (int r = 0; r < 16; r++) if (er[r] < best[r]) {
                best[r] = er[r];
                for (int k = 0; k < K; k++) out[r * K + k] = q[k * 16 + r];
            }
        }
        s = 0;
        for (int r = 0; r < 16; r++) s += best[r];
    }
    for (int r = 0; r < 16; r++) for (int k = 0; k < K; k++) codes[r * K + k] = (uint8_t)lrintf(out[r * K + k] / T[r] + 128.0f);
    return s;
}
#endif
