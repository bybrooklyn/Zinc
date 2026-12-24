/* What the AVX2 kernels of the row trellises (gemv_tcq3r.c, gemv_tcq4_avx2.c) share. Their decode gives a row's even columns
 * of eight in the low half of its lane's nibbles and the odd ones in the high, so the activations come in that order. */
#pragma once
#include <immintrin.h>
#include <stddef.h>
#include <stdint.h>

/* each 8 activations in the order 0 2 4 6 1 3 5 7 */
static inline void order(const int8_t *a, size_t n, int8_t *o) {
    const __m256i ix = _mm256_broadcastsi128_si256(_mm_setr_epi8(0, 2, 4, 6, 1, 3, 5, 7, 8, 10, 12, 14, 9, 11, 13, 15));
    for (size_t i = 0; i < n; i += 32) _mm256_store_si256((__m256i *)(o + i), _mm256_shuffle_epi8(_mm256_loadu_si256((const __m256i *)(a + i)), ix));
}

/* acc += w . x: 32 activations (order()) against 8 rows' signed weights, [block of 8 columns][even, odd]. |w| <= 127 and
 * |a| <= 127, so the pairs of maddubs cannot saturate. */
static inline __attribute__((always_inline)) __m256i dot2(__m256i acc, const __m256i w[8], const int8_t *x) {
    const __m256i ones = _mm256_set1_epi16(1);
    for (int i = 0; i < 8; i++) {
        const __m256i a = _mm256_set1_epi32(((const int32_t *)x)[i]);
        acc = _mm256_add_epi32(acc, _mm256_madd_epi16(_mm256_maddubs_epi16(_mm256_abs_epi8(a), _mm256_sign_epi8(w[i], a)), ones)); /* (abs apart, loaded: 10 % slower) */
    }
    return acc;
}

static inline void store8(float *o, size_t r0, size_t rows, __m256 y) {
    if (r0 + 8 <= rows) { _mm256_storeu_ps(o + r0, y); return; }
    float t[8];
    _mm256_storeu_ps(t, y);
    for (size_t k = 0; r0 + k < rows; k++) o[r0 + k] = t[k];
}
