/* What the AVX2 expert kernels share (gemv_avx2.c one token, gemm_avx2.c several): scaling a
 * half group's dots as the oracles do, storing a tile's rows, reading a step of one. */
#pragma once
#if defined(__AVX2__) && defined(__F16C__)
#include <immintrin.h>
#include <stddef.h>
#include <stdint.h>

static inline __m256 apply_half(__m256 y, __m256i dots, const uint16_t *sc, const uint16_t *ze,
                                float as, float zp, int32_t sum) {
    const __m256 ws = _mm256_cvtph_ps(_mm_loadu_si128((const __m128i *)sc));
    const __m256 gs = _mm256_mul_ps(_mm256_set1_ps(as), ws);
    __m256 off;
    if (ze)
        off = _mm256_mul_ps(_mm256_cvtph_ps(_mm_loadu_si128((const __m128i *)ze)), _mm256_set1_ps((float)sum));
    else
        off = _mm256_mul_ps(_mm256_set1_ps(zp), _mm256_set1_ps((float)sum));
    return _mm256_add_ps(y, _mm256_mul_ps(gs, _mm256_sub_ps(_mm256_cvtepi32_ps(dots), off)));
}

static inline void store8(__m256 y, float *out, size_t r0, size_t rows) {
    if (r0 + 8 <= rows) {
        _mm256_storeu_ps(out + r0, y);
    } else {
        float tmp[8];
        _mm256_storeu_ps(tmp, y);
        for (size_t k = 0; r0 + k < rows; k++) out[r0 + k] = tmp[k];
    }
}

/* 8 activations in every row's place */
static inline __m256i act8(const int8_t *a) {
    return _mm256_broadcastq_epi64(_mm_loadl_epi64((const __m128i *)a));
}

/* epi16 pair sums of rows [0,1 | 4,5] and [2,3 | 6,7] to one epi32 a row, in order */
static inline __m256i half_sums(__m256i a, __m256i b) {
    const __m256i ones = _mm256_set1_epi16(1);
    return _mm256_hadd_epi32(_mm256_madd_epi16(a, ones), _mm256_madd_epi16(b, ones));
}

/* A BP2/BP3 step's plane bytes, rows 0-3 in the low lane, 4-7 in the high. BP3: 4p+r and
 * 12+4p+r, from the loads at sub and sub + 8 (nothing past the step is read). BP2: 4p+r and
 * 8+4p+r, one load. */
static inline __m256i bp_step(const uint8_t *sub, int nb) {
    const __m128i l0 = _mm_loadu_si128((const __m128i *)sub);
    return nb == 3 ? _mm256_inserti128_si256(_mm256_castsi128_si256(l0), _mm_loadu_si128((const __m128i *)(sub + 8)), 1)
                   : _mm256_broadcastsi128_si256(l0);
}
#endif
