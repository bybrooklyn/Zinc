/* Test: a 3- or 4-bit trellis (64 states, 16 or 32 levels in 4 subsets, an 8-bit log scale per 64 weights)
 * for GPTQ, 16 rows x 128 columns a call. The values go on the q8s grid (gptq.trellis); quant_tcq4.c is the real
 * 4-bit file's encoder. AVX-512 only. */
#ifdef __AVX512F__
#include <immintrin.h>
#include <math.h>
#include <stddef.h>
#include <string.h>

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

/* bits: 3 or 4. t: targets [16][128] (earlier groups' errors applied); w: weights [16 rows, stride d]; c: C at
 * this group (stride d), or null: no feedback; v: V_jj^2. out [16][128] gets the values. Returns the weighted error. */
float zinc_trellis_group(int bits, const float *t, const float *w, const float *c, size_t d, const float *v, float *out) {
    static const float sf[3] = {0.95f, 1.0f, 1.05f};
    _Alignas(64) float x[K * 16], xp[K * 16], wt[K * 16], q[K * 16];
    float best[16], bsf = 1.0f, btot = 1e38f;
    for (int r = 0; r < 16; r++) { best[r] = 1e38f; for (int k = 0; k < K; k++) { x[k * 16 + r] = t[r * K + k]; wt[k * 16 + r] = w[r * d + k]; } }
    memcpy(xp, x, sizeof xp);
    for (int pass = 0; pass < (c ? 7 : 3); pass++) {
        const float f = pass < 3 ? sf[pass] : bsf;
        if (pass < 3 && !c) memcpy(xp, x, sizeof xp);
        viterbi(bits == 3 ? lv3 : lv4, 2 << bits, xp, v, f, q);
        /* the true targets under these errors, and the exact cost */
        __m512 err = _mm512_setzero_ps();
        memcpy(xp, x, sizeof xp);
        for (int j = 0; j < K; j++) {
            const __m512 Q = _mm512_load_ps(q + j * 16), D = _mm512_sub_ps(_mm512_load_ps(xp + j * 16), Q);
            err = _mm512_fmadd_ps(_mm512_mul_ps(D, D), _mm512_set1_ps(v[j]), err);
            if (c) {
                const __m512 E = _mm512_sub_ps(_mm512_load_ps(wt + j * 16), Q);
                for (int k = j + 1; k < K; k++) _mm512_store_ps(xp + k * 16, _mm512_fmadd_ps(E, _mm512_set1_ps(c[j * d + k]), _mm512_load_ps(xp + k * 16)));
            }
        }
        _Alignas(64) float er[16];
        _mm512_store_ps(er, err);
        const float tot = _mm512_reduce_add_ps(err);
        if (pass < 3 && tot < btot) { btot = tot; bsf = f; }
        for (int r = 0; r < 16; r++) if (er[r] < best[r]) { best[r] = er[r]; for (int k = 0; k < K; k++) out[r * K + k] = q[k * 16 + r]; }
    }
    float s = 0;
    for (int r = 0; r < 16; r++) s += best[r];
    return s;
}
#endif
