/* The 4-bit trellis (quant_tcq4.h) on AVX2, bit for bit the oracle, a gemv and the batched gemm: xeTcq4Dec's arithmetic
 * (engine/hardware/nvidia/kernels/tcq4.cuh) on 8 rows at once, the 16 magnitudes in one shuffle table. */
#include "../../../../model_files/quantization/formats/quant_bp3.h"
#include "../../../../model_files/quantization/formats/quant_tcq4.h"

void zinc_gemv_tcq4_avx2(const ZincTcq4Matrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y);
void zinc_gemm_tcq4_avx2(const ZincTcq4Matrix *m, size_t nt, const int8_t *const *aq, const int32_t *const *sum, const float *const *scale, float *const *y);

#if defined(__AVX2__) && defined(__F16C__)
#include "trellis_avx2.h"

/* One step (8 rows x 8 columns), v its words and pv those of the step before: signed levels, [even, odd columns] */
static inline __attribute__((always_inline)) void step(__m256i v, __m256i pv, __m256i mag, __m256i w[2]) {
    const __m256i one = _mm256_set1_epi32(0x11111111), low = _mm256_set1_epi8(15), zero = _mm256_setzero_si256();
#define X _mm256_xor_si256
#define A _mm256_and_si256
#define BACK(n) X(_mm256_slli_epi32(v, 4 * (n)), _mm256_srli_epi32(pv, 32 - 4 * (n))) /* the nibbles n columns back */
    const __m256i h1 = A(X(X(v, BACK(2)), X(BACK(3), BACK(5))), one), h0 = A(BACK(6), one);
    const __m256i n1 = _mm256_andnot_si256(_mm256_srli_epi32(v, 3), one);                    /* the negative half: index bits flip */
    const __m256i idx = _mm256_or_si256(_mm256_slli_epi32(_mm256_or_si256(A(v, _mm256_set1_epi32(0x66666666)), h1), 1), h0);
    const __m256i i = X(idx, _mm256_sub_epi32(_mm256_slli_epi32(n1, 4), n1)); /* n1 * 15; its top nibble's borrow is right mod 2^32 */
    const __m256i se = _mm256_cmpgt_epi8(zero, _mm256_slli_epi32(n1, 7)), so = _mm256_cmpgt_epi8(zero, _mm256_slli_epi32(n1, 3));
#undef BACK
    w[0] = _mm256_sub_epi8(X(_mm256_shuffle_epi8(mag, A(i, low)), se), se);
    w[1] = _mm256_sub_epi8(X(_mm256_shuffle_epi8(mag, A(_mm256_srli_epi32(i, 4), low)), so), so);
#undef A
#undef X
}

void zinc_gemm_tcq4_avx2(const ZincTcq4Matrix *m, size_t nt, const int8_t *const *aq, const int32_t *const *sum, const float *const *scale, float *const *y) {
    enum { TG = 16, NT = 64 }; /* 2048 columns, xmat's callers' 64 tokens */
    (void)sum; /* levels are signed here: the integer dots are the oracle's dot - 128 sum */
    const size_t ng = m->n_groups;
    if (ng > TG || nt > NT) {
        for (size_t t = 0; t < nt; t++) zinc_gemv_tcq4_oracle(m, aq[t], sum[t], scale[t], y[t]);
        return;
    }
    _Alignas(64) int8_t act[NT][TG * 128];
    _Alignas(16) uint8_t mg[16];
    for (int i = 0; i < 16; i++) mg[i] = (uint8_t)(zinc_tcq4_table[16 + i] - 128);
    const __m256i mag = _mm256_broadcastsi128_si256(_mm_load_si128((const __m128i *)mg));
    for (size_t t = 0; t < nt; t++) order(aq[t], ng * 128, act[t]);
    for (size_t rt = 0; rt < m->n_row_tiles; rt++) {
        __m256 y0[NT], y1[NT];
        for (size_t t = 0; t < nt; t++) y0[t] = y1[t] = _mm256_setzero_ps();
        for (size_t g = 0; g < ng; g++) {
            const uint8_t *p = m->tiles + (rt * ng + g) * ZINC_TCQ4_TILE_BYTES;
            const __m256 ws = _mm256_cvtph_ps(_mm_loadu_si128((const __m128i *)(m->scales_f16 + (rt * ng + g) * 8)));
            __m256i w[4][8], pv = _mm256_loadu_si256((const __m256i *)(p + 480));
            for (size_t s = 0; s < 16; s++) {
                const __m256i v = _mm256_loadu_si256((const __m256i *)(p + 32 * s));
                step(v, pv, mag, w[s / 4] + 2 * (s % 4));
                pv = v;
            }
            for (size_t t = 0; t < nt; t++) {
                const int8_t *x = act[t] + g * 128;
                const __m256i d[2] = {dot2(dot2(_mm256_setzero_si256(), w[0], x), w[1], x + 32), dot2(dot2(_mm256_setzero_si256(), w[2], x + 64), w[3], x + 96)};
                y0[t] = _mm256_add_ps(y0[t], _mm256_mul_ps(_mm256_mul_ps(_mm256_set1_ps(scale[t][2 * g]), ws), _mm256_cvtepi32_ps(d[0])));
                y1[t] = _mm256_add_ps(y1[t], _mm256_mul_ps(_mm256_mul_ps(_mm256_set1_ps(scale[t][2 * g + 1]), ws), _mm256_cvtepi32_ps(d[1])));
            }
        }
        for (size_t t = 0; t < nt; t++) store8(y[t], rt * 8, m->rows, _mm256_add_ps(y0[t], y1[t]));
    }
}
void zinc_gemv_tcq4_avx2(const ZincTcq4Matrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y) {
    zinc_gemm_tcq4_avx2(m, 1, &aq, &sum_a, &act_scale, &out_y);
}
#else
void zinc_gemv_tcq4_avx2(const ZincTcq4Matrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y) {
    zinc_gemv_tcq4_oracle(m, aq, sum_a, act_scale, out_y);
}
void zinc_gemm_tcq4_avx2(const ZincTcq4Matrix *m, size_t nt, const int8_t *const *aq, const int32_t *const *sum, const float *const *scale, float *const *y) {
    for (size_t t = 0; t < nt; t++) zinc_gemv_tcq4_oracle(m, aq[t], sum[t], scale[t], y[t]);
}
#endif
