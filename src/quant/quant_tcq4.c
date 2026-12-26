/* The 4-bit trellis encoder for quant_tcq4.h's format: tail-biting Viterbi over 64 states, 16 rows x 128 columns a call.
 * AVX-512 (nothing here without it). */
#ifdef __AVX512F__
#include "quant_tcq4.h"
#include "quant_bp3.h"

#include <immintrin.h>
#include <math.h>
#include <string.h>

enum { M = 64, K = 128 };
static int sub(int s) { return (2 * (__builtin_popcount(s & 0x16) & 1) + ((s >> 5) & 1)) & 3; }

typedef struct { __m512 val[K][4], d[K][4]; __m512i idx[K][4]; } Near;

/* x [128][16], column weights v, scales T: each subset's nearest level, its index in the subset and its cost */
static void nearest(const float *x, const float *v, __m512 T, Near *n) {
    for (int k = 0; k < K; k++) for (int a = 0; a < 4; a++) {
        __m512 b = _mm512_setzero_ps(), e = _mm512_set1_ps(1e30f);
        __m512i ix = _mm512_setzero_si512();
        for (int i = 0; i < 8; i++) {
            const __m512 l = _mm512_mul_ps(T, _mm512_set1_ps((float)zinc_tcq4_table[i * 4 + a] - 128.0f));
            __m512 z = _mm512_sub_ps(_mm512_loadu_ps(x + k * 16), l);
            z = _mm512_mul_ps(z, z);
            const __mmask16 m = _mm512_cmp_ps_mask(z, e, _CMP_LT_OQ);
            b = _mm512_mask_mov_ps(b, m, l);
            ix = _mm512_mask_mov_epi32(ix, m, _mm512_set1_epi32(i));
            e = _mm512_min_ps(e, z);
        }
        n->val[k][a] = b, n->idx[k][a] = ix, n->d[k][a] = _mm512_mul_ps(e, _mm512_set1_ps(v[k]));
    }
}

/* One pass; start: each row's start (and end) state, or null: free. end gets the end states. */
static void viterbi(const Near *n, const int *start, int *end, float *q, uint8_t *nib) {
    __m512 cost[M], nx[M];
    __mmask16 tb[K][M];
    int S[M];
    for (int s = 0; s < M; s++) {
        _Alignas(64) float c[16];
        S[s] = sub(s);
        for (int r = 0; r < 16; r++) c[r] = start && start[r] != s ? 1e30f : 0.0f;
        cost[s] = _mm512_load_ps(c);
    }
    for (int k = 0; k < K; k++) {
        for (int s = 0; s < M; s++) {
            const int p0 = s >> 1, p1 = p0 + M / 2, b = (s & 1) * 2;
            const __m512 c0 = _mm512_add_ps(cost[p0], n->d[k][(S[p0] + b) & 3]), c1 = _mm512_add_ps(cost[p1], n->d[k][(S[p1] + b) & 3]);
            tb[k][s] = _mm512_cmp_ps_mask(c1, c0, _CMP_LT_OQ);
            nx[s] = _mm512_min_ps(c0, c1);
        }
        memcpy(cost, nx, sizeof cost);
    }
    _Alignas(64) float cs[M][16];
    memcpy(cs, cost, sizeof cs);
    for (int r = 0; r < 16; r++) {
        int s = start ? start[r] : 0;
        if (!start) for (int i = 1; i < M; i++) if (cs[i][r] < cs[s][r]) s = i;
        end[r] = s;
        if (!start) continue;
        for (int k = K - 1; k >= 0; k--) {
            const int p = (s >> 1) + ((tb[k][s] >> r & 1) ? M / 2 : 0), a = (S[p] + (s & 1) * 2) & 3;
            _Alignas(64) float l[16];
            _Alignas(64) int ix[16];
            _mm512_store_ps(l, n->val[k][a]);
            _mm512_store_si512(ix, n->idx[k][a]);
            q[k * 16 + r] = l[r];
            nib[k * 16 + r] = (uint8_t)(ix[r] << 1 | (s & 1));
            s = p;
        }
    }
}

/* t: targets [16][128] (earlier groups' errors applied); w: weights [16 rows, stride d]; c: GPTQ's C at this group
 * (stride d), or null: no feedback; v: column weights. codes [16][128] get the nibbles, scales [16] f16, e (stride d)
 * w - q. Returns the weighted error. */
float zinc_tcq4_encode(const float *t, const float *w, const float *c, size_t d, const float *v, uint8_t *codes, uint16_t *scales, float *e) {
    static const float sf[4] = {0.94f, 0.98f, 1.02f, 1.06f};
    _Alignas(64) float x[K * 16], xp[K * 16], wt[K * 16], q[K * 16], rms[16], best[16], bsf[16];
    uint8_t nib[K * 16];
    Near n;
    for (int r = 0; r < 16; r++) {
        float a = 0, b = 1e-30f;
        for (int k = 0; k < K; k++) { x[k * 16 + r] = t[r * K + k]; wt[k * 16 + r] = w[r * d + k]; a += v[k] * t[r * K + k] * t[r * K + k]; b += v[k]; }
        rms[r] = sqrtf(a / b) / ZINC_TCQ4_UNIT;
        best[r] = 1e38f, bsf[r] = 1.0f, scales[r] = 0;
    }
    memcpy(xp, x, sizeof xp);
    for (int pass = 0; pass < (c ? 8 : 4); pass++) {
        _Alignas(64) float T[16], er[16];
        uint16_t h[16];
        int st[16];
        for (int r = 0; r < 16; r++) { h[r] = quarry_f32_to_f16(rms[r] * (pass < 4 ? sf[pass] : bsf[r])); T[r] = quarry_f16_to_f32(h[r]); }
        nearest(xp, v, _mm512_load_ps(T), &n);
        viterbi(&n, 0, st, 0, 0);
        viterbi(&n, st, st, q, nib);
        __m512 err = _mm512_setzero_ps();
        memcpy(xp, x, sizeof xp);
        for (int j = 0; j < K; j++) { /* the true targets under these errors, and the exact cost */
            const __m512 Q = _mm512_load_ps(q + j * 16), D = _mm512_sub_ps(_mm512_load_ps(xp + j * 16), Q);
            err = _mm512_fmadd_ps(_mm512_mul_ps(D, D), _mm512_set1_ps(v[j]), err);
            if (c) {
                const __m512 E = _mm512_sub_ps(_mm512_load_ps(wt + j * 16), Q);
                for (int k = j + 1; k < K; k++) _mm512_store_ps(xp + k * 16, _mm512_fmadd_ps(E, _mm512_set1_ps(c[j * d + k]), _mm512_load_ps(xp + k * 16)));
            }
        }
        _mm512_store_ps(er, err);
        for (int r = 0; r < 16; r++) if (er[r] < best[r]) {
            best[r] = er[r], scales[r] = h[r];
            if (pass < 4) bsf[r] = sf[pass];
            for (int k = 0; k < K; k++) { codes[r * K + k] = nib[k * 16 + r]; e[r * d + k] = wt[k * 16 + r] - q[k * 16 + r]; }
        }
    }
    float s = 0;
    for (int r = 0; r < 16; r++) s += best[r];
    return s;
}

/* A row's 128 table entries back to its tile's nibbles: an entry's index holds its own pick (bits 2-4) and P[k - 6] (bit 0). */
void zinc_tcq4_nibbles(const uint8_t *entries, uint8_t *nib);
void zinc_tcq4_nibbles(const uint8_t *entries, uint8_t *nib) {
    uint8_t ix[128];
    for (int k = 0; k < 128; k++) {
        ix[k] = 0;
        for (uint8_t i = 1; i < 32; i++) if (zinc_tcq4_table[i] == entries[k]) ix[k] = i;
    }
    for (int k = 0; k < 128; k++) nib[k] = (uint8_t)((ix[k] >> 2) << 1 | (ix[(k + 6) & 127] & 1));
}
#endif
