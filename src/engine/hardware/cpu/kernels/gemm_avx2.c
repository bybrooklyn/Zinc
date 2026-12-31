/* AVX2 expert kernels for several tokens at once: a weight tile is read and unpacked to a byte
 * a code once, then each token costs two maddubs a step, its epi16 sums widened once a half
 * (codes <= 15: 8 x 2 x 15 x 128 fits). Nibble tables (gemv_avx2.c) cost a token four shuffles
 * a step, all on one port on Intel: modelled 4.0 cycles against 1.5 on Skylake, 4.5 against
 * 2.0 on Zen 2, the unpacking 6.5 and 8 (llvm-mca). Dots and scaling as gemv's: the same bits. */
#include "../../../../model_files/quantization/formats/quant_bp3.h"
#include "../../../../model_files/quantization/formats/quant_q4.h"
#include "../../../../model_files/quantization/formats/quant_q8.h"
#include "avx2_tile.h"

#if defined(__AVX2__) && defined(__F16C__)

typedef const int8_t *const *Aq;
typedef const int32_t *const *Sums;
typedef const float *const *Scales;
typedef float *const *Ys;

#define BYTES_NB 8 /* tokens a pass over the weights: their activations stay in a 32 KB L1 */
#define INLINE static inline __attribute__((always_inline))

/* A tile as bytes: step s at 64 s, 8 columns a row, rows [0,1 | 4,5] then [2,3 | 6,7]. */
INLINE void unpack(const uint8_t *tile, const int bits, uint8_t *out) {
    if (bits == 4) {
        const __m256i nib = _mm256_set1_epi8(0x0F);
        for (int s = 0; s < 16; s++) {
            const __m256i w = _mm256_loadu_si256((const __m256i *)(tile + 32 * s));
            const __m256i lo = _mm256_and_si256(w, nib), hi = _mm256_and_si256(_mm256_srli_epi16(w, 4), nib);
            _mm256_store_si256((__m256i *)(out + 64 * s), _mm256_unpacklo_epi8(lo, hi));
            _mm256_store_si256((__m256i *)(out + 64 * s + 32), _mm256_unpackhi_epi8(lo, hi));
        }
        return;
    }
    const __m256i bit = _mm256_set1_epi64x((long long)0x8040201008040201ull);
    /* row r's byte of plane p in bp_step's lanes: 4p + r, and 4p + r - 4 past `up` */
    const char up = bits == 3 ? 4 : 8;
    __m256i ix[2];
    for (int k = 0; k < 2; k++) {
        const char r = (char)(2 * k);
        ix[k] = _mm256_setr_epi8(r, r, r, r, r, r, r, r, r + 1, r + 1, r + 1, r + 1, r + 1, r + 1, r + 1, r + 1,
                                 up + r, up + r, up + r, up + r, up + r, up + r, up + r, up + r,
                                 up + r + 1, up + r + 1, up + r + 1, up + r + 1, up + r + 1, up + r + 1, up + r + 1, up + r + 1);
    }
    for (int s = 0; s < 16; s++) {
        const __m256i x = bp_step(tile + 8 * bits * s, bits);
        for (int k = 0; k < 2; k++) {
            __m256i c = _mm256_setzero_si256();
            for (int p = 0; p < bits; p++) {
                const __m256i b = _mm256_and_si256(_mm256_shuffle_epi8(x, _mm256_add_epi8(ix[k], _mm256_set1_epi8((char)(4 * p)))), bit);
                c = _mm256_or_si256(c, _mm256_and_si256(_mm256_cmpeq_epi8(b, bit), _mm256_set1_epi8((char)(1 << p))));
            }
            _mm256_store_si256((__m256i *)(out + 64 * s + 32 * k), c);
        }
    }
}

INLINE void bytes_gemm(const uint8_t *data, const uint16_t *scales, const uint16_t *zeros, size_t rows, size_t ng, size_t nrt,
                       const int bits, size_t nb, Aq aq, Sums sum, Scales scale, float zp, Ys y) {
    _Alignas(64) uint8_t codes[1024];
    const size_t tb = (size_t)bits * 128;
    for (size_t rt = 0; rt < nrt; rt++) {
        __m256 yv[BYTES_NB][2];
        for (size_t t = 0; t < nb; t++) yv[t][0] = yv[t][1] = _mm256_setzero_ps();
        for (size_t g = 0; g < ng; g++) {
            const size_t si = (rt * ng + g) * 8;
            unpack(data + (rt * ng + g) * tb, bits, codes);
            for (size_t t = 0; t < nb; t++) for (int h = 0; h < 2; h++) {
                const int8_t *x = aq[t] + g * 128 + 64 * h;
                const __m256i *c = (const __m256i *)(codes + 512 * h);
                __m256i a = _mm256_setzero_si256(), b = _mm256_setzero_si256();
                for (int s = 0; s < 8; s++) {
                    const __m256i act = act8(x + 8 * s);
                    a = _mm256_add_epi16(a, _mm256_maddubs_epi16(_mm256_load_si256(c + 2 * s), act));
                    b = _mm256_add_epi16(b, _mm256_maddubs_epi16(_mm256_load_si256(c + 2 * s + 1), act));
                }
                yv[t][h] = apply_half(yv[t][h], half_sums(a, b), scales + si, zeros ? zeros + si : 0, scale[t][2 * g + h], zp, sum[t][2 * g + h]);
            }
        }
        for (size_t t = 0; t < nb; t++) store8(_mm256_add_ps(yv[t][0], yv[t][1]), y[t], rt * 8, rows);
    }
}

void quarry_gemv_bp3_avx2(const QuarryBp3Matrix *, const int8_t *, const int32_t *, const float *, float *);
void zinc_gemv_bp2g_avx2(const QuarryBp2Matrix *, const int8_t *, const int32_t *, const float *, float *);
void zinc_gemv_q4_avx2(const ZincQ4Matrix *, const int8_t *, const int32_t *, const float *, float *);
void zinc_gemv_q8_avx2(const ZincQ8Matrix *, const int8_t *, const int32_t *, const float *, float *);

#define GEMM(name, Mat, data, bits, gemv, zp, zeros)                                                                   \
    void name(const Mat *m, size_t nt, Aq aq, Sums sum, Scales scale, Ys y) {                                         \
        for (size_t t = 0, n; t < nt; t += n) {                                                                        \
            n = nt - t < BYTES_NB ? nt - t : BYTES_NB; /* (one left over: gemv is faster than unpacking) */            \
            if (n == 1) gemv(m, aq[t], sum[t], scale[t], y[t]);                                                        \
            else bytes_gemm(m->data, m->scales_f16, zeros, m->rows, m->n_groups, m->n_row_tiles, bits, n,              \
                            aq + t, sum + t, scale + t, zp, y + t);                                                    \
        }                                                                                                              \
    }
GEMM(zinc_gemm_bp2g_avx2, QuarryBp2Matrix, planes, 2, zinc_gemv_bp2g_avx2, 1.5f, 0)
GEMM(zinc_gemm_bp3_avx2, QuarryBp3Matrix, planes, 3, quarry_gemv_bp3_avx2, 3.5f, m->zeros_f16)
GEMM(zinc_gemm_q4_avx2, ZincQ4Matrix, nibbles, 4, zinc_gemv_q4_avx2, 7.5f, m->zeros_f16)

void zinc_gemm_q8_avx2(const ZincQ8Matrix *m, size_t nt, Aq aq, Sums sum, Scales scale, Ys y) {
    for (size_t t = 0; t < nt; t++) zinc_gemv_q8_avx2(m, aq[t], sum[t], scale[t], y[t]);
}
#endif
