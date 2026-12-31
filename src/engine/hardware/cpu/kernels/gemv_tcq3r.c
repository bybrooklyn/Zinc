/* The 3-bit row trellis (quant_tcq3r.h) on x86: AVX-512 (VBMI) and AVX2, one gemv and the batched gemm each, bit for bit
 * the oracle. A tile's words hold a bit of 32 columns, one u32 a row, so a vector takes a column step of the path in all
 * rows at once; a nibble holds columns j, j + 8, j + 16, j + 24, so four bit planes turn into four index words by two
 * rounds of swaps. An index word is 8 columns a row, a nibble each: even and odd columns meet activations put in the
 * order 0 2 4 6 1 3 5 7. */
#include "../../../../model_files/quantization/formats/quant_bp3.h"
#include "../../../../model_files/quantization/formats/quant_tcq3r.h"

void zinc_gemv_tcq3r_avx512(const ZincTcq3rMatrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y);
void zinc_gemv_tcq3r_avx2(const ZincTcq3rMatrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y);
void zinc_gemm_tcq3r_avx512(const ZincTcq3rMatrix *m, size_t nt, const int8_t *const *aq, const int32_t *const *sum, const float *const *scale, float *const *y);
void zinc_gemm_tcq3r_avx2(const ZincTcq3rMatrix *m, size_t nt, const int8_t *const *aq, const int32_t *const *sum, const float *const *scale, float *const *y);
void zinc_gemv_tcq3r_oracle(const ZincTcq3rMatrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y);

#define MAXG 64 /* groups a row (8192 columns) */

#if defined(__AVX2__) && defined(__F16C__)
#include "trellis_avx2.h"

/* the start states as the path word before a tile: P[-6] .. P[-1] in nibbles 2 .. 7, the lane of columns 24 .. 31 */
static inline __m256i start8(__m128i sc) {
    const __m256i s = _mm256_cvtepu16_epi32(sc);
    const __m256i sh = _mm256_sllv_epi32(_mm256_set1_epi32(1), _mm256_setzero_si256()); /* 1 */
    __m256i o = _mm256_and_si256(_mm256_srli_epi32(s, 4), _mm256_slli_epi32(sh, 11));   /* bit 15 -> nibble 2 */
    for (int i = 0; i < 5; i++) /* bit i -> nibble 3 + i */
        o = _mm256_or_si256(o, _mm256_slli_epi32(_mm256_and_si256(_mm256_srli_epi32(s, i), sh), 4 * (3 + i) + 3));
    return o;
}
static inline __m128i sbits(__m128i sc) { return _mm_and_si128(sc, _mm_set1_epi16(0x7FE0)); }
#endif

#if defined(__AVX512F__) && defined(__AVX512BW__) && defined(__AVX512VNNI__) && defined(__AVX512VBMI__) && defined(__AVX512VBMI2__) && defined(__F16C__)

/* index: N at bit 4 (bit 5 is another column's), B, S2, S1, S0 */
static inline __m512i table(void) {
    uint8_t t[64];
    for (unsigned i = 0; i < 64; i++) {
        const unsigned n = i >> 4 & 1, v = zinc_tcq3r_mag[(i & 15) ^ (n ? 7 : 0)];
        t[i] = (uint8_t)(n ? 127 - v : 128 + v);
    }
    return _mm512_loadu_si512(t);
}

/* rows 0-7 of the unit at a, 8-15 at b: codes [block][even, odd columns], 16 rows x 4 columns each; pp: the path words before */
static inline __attribute__((always_inline)) void unit(const uint8_t *a, const uint8_t *b, __m512i *pp, __m512i tab, __m512i w[8]) {
#define LD(o) _mm512_inserti64x4(_mm512_castsi256_si512(_mm256_loadu_si256((const __m256i *)(a + (o)))), _mm256_loadu_si256((const __m256i *)(b + (o))), 1)
    const __m512i P = LD(0), N = LD(32), B = LD(64);
#undef LD
    const __m512i one = _mm512_set1_epi32(0x11111111), five = _mm512_set1_epi32(0x55555555), three = _mm512_set1_epi32(0x33333333), low = _mm512_set1_epi32(0x0F0F0F0F);
#define SEL(m, x, y) _mm512_ternarylogic_epi32(m, x, y, 0xCA) /* m ? x : y */
    const __m512i Q = SEL(one, _mm512_srli_epi32(*pp, 3), _mm512_slli_epi32(P, 1)); /* the eight columns before each block's */
    *pp = P;
#define F(n) _mm512_shldi_epi32(P, Q, 4 * (n))
    const __m512i S0 = F(3), S1 = _mm512_ternarylogic_epi32(_mm512_xor_si512(S0, F(1)), F(2), F(5), 0x96), S2 = _mm512_ternarylogic_epi32(P, S0, F(6), 0x96);
#undef F
    const __m512i a0 = SEL(five, S0, _mm512_slli_epi32(S1, 1)), a1 = SEL(five, _mm512_srli_epi32(S0, 1), S1);
    const __m512i b0 = SEL(five, S2, _mm512_slli_epi32(B, 1)), b1 = SEL(five, _mm512_srli_epi32(S2, 1), B);
    const __m512i n[4] = {SEL(three, a0, _mm512_slli_epi32(b0, 2)), SEL(three, a1, _mm512_slli_epi32(b1, 2)), SEL(three, _mm512_srli_epi32(a0, 2), b0), SEL(three, _mm512_srli_epi32(a1, 2), b1)};
#define K(k) \
    w[2 * k] = _mm512_permutexvar_epi8(SEL(low, n[k], _mm512_slli_epi32(N, 4 - k)), tab); \
    w[2 * k + 1] = _mm512_permutexvar_epi8(SEL(low, _mm512_srli_epi32(n[k], 4), _mm512_srli_epi32(N, k)), tab)
    K(0); K(1); K(2); K(3);
#undef K
#undef SEL
}

/* 16 rows' u16s: their scales, their start words */
static inline __m512 scale16(const uint16_t *a, const uint16_t *b, __m512i *pp) {
    const __m128i x = _mm_loadu_si128((const __m128i *)a), y = _mm_loadu_si128((const __m128i *)b);
    *pp = _mm512_inserti64x4(_mm512_castsi256_si512(start8(x)), start8(y), 1);
    return _mm512_cvtph_ps(_mm256_set_m128i(sbits(y), sbits(x)));
}

static inline __m512 term(__m512 y, __m512i dot, __m512 ws, float as, int32_t sum) {
    const __m512 d = _mm512_sub_ps(_mm512_cvtepi32_ps(dot), _mm512_set1_ps(127.5f * (float)sum));
    return _mm512_add_ps(y, _mm512_mul_ps(_mm512_mul_ps(_mm512_set1_ps(as), ws), d));
}

static inline void store16(float *o, size_t r0, size_t rows, __m512 y) {
    const size_t n = rows - r0;
    _mm512_mask_storeu_ps(o + r0, n >= 16 ? 0xFFFF : (__mmask16)((1u << n) - 1), y);
}

#define DOT(acc, w, act) \
    for (int i_ = 0; i_ < 8; i_++) acc = _mm512_dpbusd_epi32(acc, (w)[i_], _mm512_set1_epi32(((const int32_t *)(act))[i_]))

void zinc_gemv_tcq3r_avx512(const ZincTcq3rMatrix *m, const int8_t *restrict aq, const int32_t *restrict sum_a, const float *restrict act_scale, float *restrict out_y) {
    const size_t ng = m->n_groups, nrt = m->n_row_tiles;
    if (ng > MAXG) return zinc_gemv_tcq3r_oracle(m, aq, sum_a, act_scale, out_y);
    _Alignas(64) int8_t act[MAXG * 128];
    order(aq, ng * 128, act);
    const __m512i tab = table();
    for (size_t rt = 0; rt < nrt; rt += 2) {
        const size_t rb = rt + 1 < nrt ? rt + 1 : rt; /* a lone last tile runs twice, its second half is not stored */
        __m512 y0 = _mm512_setzero_ps(), y1 = y0;
        for (size_t g = 0; g < ng; g++) {
            const uint8_t *a = m->tiles + (rt * ng + g) * ZINC_TCQ3R_TILE_BYTES, *b = m->tiles + (rb * ng + g) * ZINC_TCQ3R_TILE_BYTES;
            __m512i pp, w[8], d0 = _mm512_setzero_si512(), d1 = d0;
            const __m512 ws = scale16(m->scales_f16 + (rt * ng + g) * 8, m->scales_f16 + (rb * ng + g) * 8, &pp);
            for (size_t U = 0; U < 4; U++) {
                unit(a + 96 * U, b + 96 * U, &pp, tab, w);
                if (U < 2) { DOT(d0, w, act + g * 128 + 32 * U); } else { DOT(d1, w, act + g * 128 + 32 * U); }
            }
            y0 = term(y0, d0, ws, act_scale[2 * g], sum_a[2 * g]);
            y1 = term(y1, d1, ws, act_scale[2 * g + 1], sum_a[2 * g + 1]);
        }
        store16(out_y, rt * 8, rt + 1 < nrt ? m->rows : (m->rows < rt * 8 + 8 ? m->rows : rt * 8 + 8), _mm512_add_ps(y0, y1));
    }
}

void zinc_gemm_tcq3r_avx512(const ZincTcq3rMatrix *m, size_t nt, const int8_t *const *aq, const int32_t *const *sum, const float *const *scale, float *const *y) {
    enum { TG = 16, NT = 64 }; /* 2048 columns, xmat's callers' 64 tokens */
    const size_t ng = m->n_groups, nrt = m->n_row_tiles;
    if (ng > TG || nt > NT || nt < 2) {
        for (size_t t = 0; t < nt; t++) zinc_gemv_tcq3r_avx512(m, aq[t], sum[t], scale[t], y[t]);
        return;
    }
    _Alignas(64) int8_t act[NT][TG * 128];
    for (size_t t = 0; t < nt; t++) order(aq[t], ng * 128, act[t]);
    const __m512i tab = table();
    for (size_t rt = 0; rt < nrt; rt += 2) {
        const size_t rb = rt + 1 < nrt ? rt + 1 : rt;
        __m512 y0[NT], y1[NT];
        for (size_t t = 0; t < nt; t++) y0[t] = y1[t] = _mm512_setzero_ps();
        for (size_t g = 0; g < ng; g++) {
            const uint8_t *a = m->tiles + (rt * ng + g) * ZINC_TCQ3R_TILE_BYTES, *b = m->tiles + (rb * ng + g) * ZINC_TCQ3R_TILE_BYTES;
            __m512i pp, w[4][8];
            const __m512 ws = scale16(m->scales_f16 + (rt * ng + g) * 8, m->scales_f16 + (rb * ng + g) * 8, &pp);
            for (size_t U = 0; U < 4; U++) unit(a + 96 * U, b + 96 * U, &pp, tab, w[U]);
            for (size_t t = 0; t < nt; t++) {
                const int8_t *x = act[t] + g * 128;
                __m512i d0 = _mm512_setzero_si512(), d1 = d0;
                DOT(d0, w[0], x); DOT(d0, w[1], x + 32); DOT(d1, w[2], x + 64); DOT(d1, w[3], x + 96);
                y0[t] = term(y0[t], d0, ws, scale[t][2 * g], sum[t][2 * g]);
                y1[t] = term(y1[t], d1, ws, scale[t][2 * g + 1], sum[t][2 * g + 1]);
            }
        }
        for (size_t t = 0; t < nt; t++) store16(y[t], rt * 8, rt + 1 < nrt ? m->rows : (m->rows < rt * 8 + 8 ? m->rows : rt * 8 + 8), _mm512_add_ps(y0[t], y1[t]));
    }
}
#else
void zinc_gemv_tcq3r_avx512(const ZincTcq3rMatrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y) {
    zinc_gemv_tcq3r_avx2(m, aq, sum_a, act_scale, out_y);
}
void zinc_gemm_tcq3r_avx512(const ZincTcq3rMatrix *m, size_t nt, const int8_t *const *aq, const int32_t *const *sum, const float *const *scale, float *const *y) {
    zinc_gemm_tcq3r_avx2(m, nt, aq, sum, scale, y);
}
#endif

#if defined(__AVX2__) && defined(__F16C__)
/* One tile's unit (8 rows): signed levels w' = +-(mag + 0.5) - 0.5, [block][even, odd columns]; pp as above */
static inline __attribute__((always_inline)) void unit2(const uint8_t *p, __m256i *pp, __m256i w[8]) {
    const __m256i P = _mm256_loadu_si256((const __m256i *)p), N = _mm256_loadu_si256((const __m256i *)(p + 32)), B = _mm256_loadu_si256((const __m256i *)(p + 64));
    const __m256i one = _mm256_set1_epi32(0x11111111), five = _mm256_set1_epi32(0x55555555), three = _mm256_set1_epi32(0x33333333), low = _mm256_set1_epi8(15), zero = _mm256_setzero_si256();
    const __m256i mag = _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *)zinc_tcq3r_mag));
#define X _mm256_xor_si256
#define SEL(m, x, y) X(y, _mm256_and_si256(m, X(x, y)))
#define L_(x, n) _mm256_slli_epi32(x, n)
#define R_(x, n) _mm256_srli_epi32(x, n)
    const __m256i Q = SEL(one, R_(*pp, 3), L_(P, 1));
    *pp = P;
#define F(n) X(L_(P, 4 * (n)), R_(Q, 32 - 4 * (n)))
    const __m256i f3 = F(3), S0 = X(f3, N), S1 = X(X(S0, F(1)), X(F(2), F(5))), S2 = X(X(P, S0), F(6)), Bm = B; /* S ^ N: the magnitude's index */
#undef F
    const __m256i a0 = SEL(five, S0, L_(S1, 1)), a1 = SEL(five, R_(S0, 1), S1), b0 = SEL(five, S2, L_(Bm, 1)), b1 = SEL(five, R_(S2, 1), Bm);
    const __m256i n[4] = {SEL(three, a0, L_(b0, 2)), SEL(three, a1, L_(b1, 2)), SEL(three, R_(a0, 2), b0), SEL(three, R_(a1, 2), b1)};
#define K(k) \
    w[2 * k] = X(_mm256_shuffle_epi8(mag, _mm256_and_si256(n[k], low)), _mm256_cmpgt_epi8(zero, L_(N, 7 - k))); \
    w[2 * k + 1] = X(_mm256_shuffle_epi8(mag, _mm256_and_si256(R_(n[k], 4), low)), _mm256_cmpgt_epi8(zero, k == 3 ? N : L_(N, 3 - (k == 3 ? 0 : k))))
    K(0); K(1); K(2); K(3);
#undef K
#undef L_
#undef R_
#undef SEL
#undef X
}

static inline __m256 term2(__m256 y, __m256i dot, __m256 ws, float as, int32_t sum) {
    const __m256 d = _mm256_sub_ps(_mm256_cvtepi32_ps(dot), _mm256_set1_ps(-0.5f * (float)sum)); /* exact: the oracle's dot - 127.5 sum */
    return _mm256_add_ps(y, _mm256_mul_ps(_mm256_mul_ps(_mm256_set1_ps(as), ws), d));
}

void zinc_gemm_tcq3r_avx2(const ZincTcq3rMatrix *m, size_t nt, const int8_t *const *aq, const int32_t *const *sum, const float *const *scale, float *const *y) {
    enum { TG = 16, NT = 64 };
    const size_t ng = m->n_groups;
    if (ng > TG || nt > NT) {
        for (size_t t = 0; t < nt; t++) zinc_gemv_tcq3r_oracle(m, aq[t], sum[t], scale[t], y[t]);
        return;
    }
    _Alignas(64) int8_t act[NT][TG * 128];
    for (size_t t = 0; t < nt; t++) order(aq[t], ng * 128, act[t]);
    for (size_t rt = 0; rt < m->n_row_tiles; rt++) {
        __m256 y0[NT], y1[NT];
        for (size_t t = 0; t < nt; t++) y0[t] = y1[t] = _mm256_setzero_ps();
        for (size_t g = 0; g < ng; g++) {
            const uint8_t *p = m->tiles + (rt * ng + g) * ZINC_TCQ3R_TILE_BYTES;
            const __m128i sc = _mm_loadu_si128((const __m128i *)(m->scales_f16 + (rt * ng + g) * 8));
            const __m256 ws = _mm256_cvtph_ps(sbits(sc));
            __m256i pp = start8(sc), w[4][8];
            for (size_t U = 0; U < 4; U++) unit2(p + 96 * U, &pp, w[U]);
            for (size_t t = 0; t < nt; t++) {
                const int8_t *x = act[t] + g * 128;
                const __m256i d0 = dot2(dot2(_mm256_setzero_si256(), w[0], x), w[1], x + 32), d1 = dot2(dot2(_mm256_setzero_si256(), w[2], x + 64), w[3], x + 96);
                y0[t] = term2(y0[t], d0, ws, scale[t][2 * g], sum[t][2 * g]);
                y1[t] = term2(y1[t], d1, ws, scale[t][2 * g + 1], sum[t][2 * g + 1]);
            }
        }
        for (size_t t = 0; t < nt; t++) store8(y[t], rt * 8, m->rows, _mm256_add_ps(y0[t], y1[t]));
    }
}
void zinc_gemv_tcq3r_avx2(const ZincTcq3rMatrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y) {
    zinc_gemm_tcq3r_avx2(m, 1, &aq, &sum_a, &act_scale, &out_y);
}
#else
void zinc_gemv_tcq3r_avx2(const ZincTcq3rMatrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y) {
    zinc_gemv_tcq3r_oracle(m, aq, sum_a, act_scale, out_y);
}
void zinc_gemm_tcq3r_avx2(const ZincTcq3rMatrix *m, size_t nt, const int8_t *const *aq, const int32_t *const *sum, const float *const *scale, float *const *y) {
    for (size_t t = 0; t < nt; t++) zinc_gemv_tcq3r_oracle(m, aq[t], sum[t], scale[t], y[t]);
}
#endif
