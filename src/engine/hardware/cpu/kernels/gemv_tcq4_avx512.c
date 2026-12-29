#include "../../../../model_files/quantization/formats/quant_tcq4.h"
#include "../../../../model_files/quantization/formats/quant_bp3.h"

#if defined(__AVX512F__) && defined(__AVX512BW__) && defined(__AVX512VNNI__) && defined(__AVX512VBMI__) && defined(__AVX512VBMI2__) && defined(__F16C__)
#include <immintrin.h>

#include "act64.h"

/* 32 bytes of nibbles -> 64 bytes */
static inline __m512i nib(__m256i v) {
    const __m512i w = _mm512_cvtepu8_epi16(v);
    return _mm512_ternarylogic_epi32(w, _mm512_slli_epi16(w, 4), _mm512_set1_epi16(0x0F0F), 0xA8); /* (w | w << 4) & m */
}

/* Two 8x8 steps: cur holds steps s, s + 1; prev the steps before each. acc += table[index] . act */
static inline __m512i two(__m512i cur, __m512i prev, __m512i tab, __m512i a0, __m512i a1, __m512i acc) {
    const __m512i one = _mm512_set1_epi32(0x11111111);
    /* the path bits 2, 3, 5 and 6 columns back, in each nibble's bit 0 */
    __m512i h = _mm512_ternarylogic_epi32(_mm512_shldi_epi32(cur, prev, 8), _mm512_shldi_epi32(cur, prev, 12), _mm512_shldi_epi32(cur, prev, 20), 0x96);
    const __m512i p6 = _mm512_and_si512(_mm512_shldi_epi32(cur, prev, 24), one);
    h = _mm512_and_si512(h, one);
    h = _mm512_or_si512(_mm512_add_epi32(h, h), p6);
    /* index = 2 nibble ^ history (vpermb reads 6 bits; the table repeats) */
    __m512i i0 = nib(_mm512_castsi512_si256(cur)), i1 = nib(_mm512_extracti64x4_epi64(cur, 1));
    i0 = _mm512_xor_si512(_mm512_add_epi8(i0, i0), nib(_mm512_castsi512_si256(h)));
    i1 = _mm512_xor_si512(_mm512_add_epi8(i1, i1), nib(_mm512_extracti64x4_epi64(h, 1)));
    acc = _mm512_dpbusd_epi32(acc, _mm512_permutexvar_epi8(i0, tab), a0);
    return _mm512_dpbusd_epi32(acc, _mm512_permutexvar_epi8(i1, tab), a1);
}

static inline __m512 tile(const uint8_t *p, const int64_t *a64, __m512i tab, const uint16_t *sb, __m512 as, __m512 off, __m512 y) {
    __m512i acc[2] = {_mm512_setzero_si512(), _mm512_setzero_si512()};
    __m512i last = _mm512_loadu_si512(p + 448);
    for (size_t s = 0; s < 16; s += 2) {
        const __m512i cur = _mm512_loadu_si512(p + s * 32);
        acc[s >> 3] = two(cur, _mm512_alignr_epi64(cur, last, 4), tab, _mm512_set1_epi64(a64[s]), _mm512_set1_epi64(a64[s + 1]), acc[s >> 3]);
        last = cur;
    }
    const __m512 tf = _mm512_cvtepi32_ps(fold16(acc[0], acc[1], 0));
    return _mm512_add_ps(y, _mm512_mul_ps(_mm512_mul_ps(as, ws16(sb)), _mm512_sub_ps(tf, off)));
}

void zinc_gemv_tcq4_avx512(const ZincTcq4Matrix *m, const int8_t *restrict aq, const int32_t *restrict sum_a, const float *restrict act_scale, float *restrict out_y) {
    const __m512i tab = _mm512_broadcast_i64x4(_mm256_loadu_si256((const __m256i *)zinc_tcq4_table));
    const __m512 zp = _mm512_set1_ps(128.0f);
    const size_t rows = m->rows, ng = m->n_groups;
    for (size_t rt = 0; rt < m->n_row_tiles; rt += 2) {
        const size_t two_rt = rt + 1 < m->n_row_tiles;
        __m512 y[2] = {_mm512_setzero_ps(), _mm512_setzero_ps()};
        for (size_t g = 0; g < ng; g++) {
            const int64_t *a64 = (const int64_t *)(aq + g * 128);
            const __m512 as = dup2f(act_scale + 2 * g), off = _mm512_mul_ps(zp, dup2i(sum_a + 2 * g));
            for (size_t k = 0; k <= two_rt; k++) {
                const size_t ti = (rt + k) * ng + g;
                y[k] = tile(m->tiles + ti * ZINC_TCQ4_TILE_BYTES, a64, tab, m->scales_f16 + ti * 8, as, off, y[k]);
            }
        }
        for (size_t k = 0; k <= two_rt; k++) {
            const size_t r0 = (rt + k) * 8;
            const __m256 y8 = halves(y[k]);
            if (r0 + 8 <= rows) _mm256_storeu_ps(out_y + r0, y8);
            else _mm256_mask_storeu_ps(out_y + r0, (__mmask8)((1u << (rows - r0)) - 1), y8);
        }
    }
}
#else
void zinc_gemv_tcq4_avx2(const ZincTcq4Matrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y);
void zinc_gemv_tcq4_avx512(const ZincTcq4Matrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y) {
    zinc_gemv_tcq4_avx2(m, aq, sum_a, act_scale, out_y); /* (the oracle without AVX2) */
}
#endif
