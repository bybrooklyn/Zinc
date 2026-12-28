/* The low-rate row trellises (quant_tcqlo.h) on AVX-512 (VBMI), bit for bit the oracle, which runs elsewhere. As
 * gemv_tcq3r.c: 16 rows at once, a column step of the path in all rows by one shift; the four index planes turn into
 * index words by two rounds of swaps, 8 columns a row, a nibble each, and even and odd columns meet activations put in
 * the order 0 2 4 6 1 3 5 7. */
#include "../quant/quant_bp3.h"
#include "../quant/quant_tcqlo.h"

void zinc_gemv_tcqlo_avx512(const ZincTcqloMatrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y);
void zinc_gemv_tcqlo_oracle(const ZincTcqloMatrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y);

#define MAXG 64 /* groups a row (8192 columns) */

#if defined(__AVX512F__) && defined(__AVX512BW__) && defined(__AVX512VNNI__) && defined(__AVX512VBMI__) && defined(__AVX512VBMI2__) && defined(__F16C__)
#include "trellis_avx2.h"

/* the u8 code (w = code - 127.5) of the index nibble G | u << 3 (bit 4: the pick's high bit), for the columns with nu
 * picks; the bits a column does not have repeat the table */
static inline __m512i table(int rate, unsigned nu) {
    uint8_t t[64];
    const uint8_t *mag = zinc_tcqlo_mags(rate, nu);
    for (unsigned i = 0; i < 64; i++) {
        const unsigned at = i & (8 * nu - 1), half = 4 * nu;
        t[i] = (uint8_t)(at >= half ? 128 + mag[at - half] : 127 - mag[half - 1 - at]);
    }
    return _mm512_loadu_si512(t);
}

#define SEL(m, x, y) _mm512_ternarylogic_epi32(m, x, y, 0xCA) /* m ? x : y */

/* parity of the path bits tap picks: P, the eight columns before (Q) */
static inline __attribute__((always_inline)) __m512i parity(__m512i P, __m512i Q, unsigned tap) {
    __m512i s = _mm512_setzero_si512();
#define F(j) if (tap >> (j) & 1u) s = _mm512_xor_si512(s, _mm512_shldi_epi32(P, Q, 4 * (j)))
    if (tap & 1u) s = P;
    F(1); F(2); F(3); F(4); F(5); F(6); F(7);
    if (tap >> 8 & 1u) s = _mm512_xor_si512(s, Q);
#undef F
    return s;
}

/* rows 0-7 of the tile at a, 8-15 at b, columns 32 U .. + 31: codes [block][even, odd columns], 16 rows x 4 columns
 * each; pp: the path words before */
static inline __attribute__((always_inline)) void unit(const uint8_t *a, const uint8_t *b, const int rate, size_t U, __m512i *pp,
                                                       __m512i teven, __m512i todd, __m512i w[8]) {
#define LD(q) _mm512_inserti64x4(_mm512_castsi256_si512(_mm256_loadu_si256((const __m256i *)(a + 32 * (q)))), _mm256_loadu_si256((const __m256i *)(b + 32 * (q))), 1)
    const __m512i P = LD(U);
    __m512i u = LD(rate == ZINC_TCQLO_15 ? 4 + U / 2 : 4 + U), h = _mm512_setzero_si512();
    if (rate == ZINC_TCQLO_25) h = LD(8 + U / 2);
#undef LD
    if (rate == ZINC_TCQLO_15 && (U & 1)) u = _mm512_srli_epi32(u, 4);
    if (rate == ZINC_TCQLO_25 && (U & 1)) h = _mm512_srli_epi32(h, 4);
    const __m512i one = _mm512_set1_epi32(0x11111111), five = _mm512_set1_epi32(0x55555555), three = _mm512_set1_epi32(0x33333333);
    const __m512i Q = SEL(one, _mm512_srli_epi32(*pp, 3), _mm512_slli_epi32(P, 1)); /* the eight columns before each block's */
    *pp = P;
    static const unsigned tap[3][3] = {{ZINC_TCQLO_TAPS_2}, {ZINC_TCQLO_TAPS_15}, {ZINC_TCQLO_TAPS_25}};
    const __m512i S0 = parity(P, Q, tap[rate][0]), S1 = parity(P, Q, tap[rate][1]), S2 = parity(P, Q, tap[rate][2]);
    const __m512i a0 = SEL(five, S0, _mm512_slli_epi32(S1, 1)), a1 = SEL(five, _mm512_srli_epi32(S0, 1), S1);
    const __m512i b0 = SEL(five, S2, _mm512_slli_epi32(u, 1)), b1 = SEL(five, _mm512_srli_epi32(S2, 1), u);
    const __m512i n[4] = {SEL(three, a0, _mm512_slli_epi32(b0, 2)), SEL(three, a1, _mm512_slli_epi32(b1, 2)), SEL(three, _mm512_srli_epi32(a0, 2), b0), SEL(three, _mm512_srli_epi32(a1, 2), b1)};
#pragma GCC unroll 4
    for (int k = 0; k < 4; k++) {
        /* a byte's low nibble is an even column, its high nibble the odd one after it. vpermb reads 6 bits of a byte
         * and the tables repeat every 16, so nothing is masked */
        __m512i even = n[k];
        /* 2.5 bits: column 8 k + j's high pick bit, at 4 j + k, to bit 4 of its byte */
        if (rate == ZINC_TCQLO_25) even = SEL(_mm512_set1_epi32(0x0F0F0F0F), n[k], _mm512_sllv_epi32(h, _mm512_set1_epi32(4 - k)));
        w[2 * k] = _mm512_permutexvar_epi8(even, teven);
        w[2 * k + 1] = _mm512_permutexvar_epi8(_mm512_srli_epi32(n[k], 4), todd);
    }
}

/* the start states as the path word before a tile: P[-1 - j] at column 31 - j, bit 31 - 4 j */
static inline __m512i start16(__m512i sc) {
    __m512i o = _mm512_setzero_si512();
#pragma GCC unroll 8
    for (int j = 0; j < 8; j++) {
        const __m512i bit = _mm512_and_si512(_mm512_srlv_epi32(sc, _mm512_set1_epi32(8 + j)), _mm512_set1_epi32(1));
        o = _mm512_or_si512(o, _mm512_sllv_epi32(bit, _mm512_set1_epi32(31 - 4 * j)));
    }
    return o;
}

static inline __m512 term(__m512 y, __m512i dot, __m512 ws, float as, int32_t sum) {
    const __m512 d = _mm512_sub_ps(_mm512_cvtepi32_ps(dot), _mm512_set1_ps(127.5f * (float)sum));
    return _mm512_add_ps(y, _mm512_mul_ps(_mm512_mul_ps(_mm512_set1_ps(as), ws), d));
}

static inline __attribute__((always_inline)) void gemv(const ZincTcqloMatrix *m, const int rate, const int8_t *restrict act,
                                                       const int32_t *restrict sum_a, const float *restrict act_scale, float *restrict out_y) {
    const size_t ng = m->n_groups, nrt = m->n_row_tiles, tbytes = zinc_tcqlo_tile_bytes(rate);
    const __m512i teven = table(rate, zinc_tcqlo_nu(rate, 0)), todd = table(rate, zinc_tcqlo_nu(rate, 1));
    for (size_t rt = 0; rt < nrt; rt += 2) {
        const size_t rb = rt + 1 < nrt ? rt + 1 : rt; /* a lone last tile runs twice, its second half is not stored */
        __m512 y0 = _mm512_setzero_ps(), y1 = y0;
        for (size_t g = 0; g < ng; g++) {
            const uint8_t *a = m->tiles + (rt * ng + g) * tbytes, *b = m->tiles + (rb * ng + g) * tbytes;
            const __m512i sc = _mm512_cvtepu16_epi32(_mm256_set_m128i(_mm_loadu_si128((const __m128i *)(m->scales + (rb * ng + g) * 8)),
                                                                      _mm_loadu_si128((const __m128i *)(m->scales + (rt * ng + g) * 8))));
            const __m512 ws = _mm512_cvtph_ps(_mm512_cvtepi32_epi16(_mm512_slli_epi32(_mm512_and_si512(sc, _mm512_set1_epi32(0xFF)), 7)));
            __m512i pp = start16(sc), w[8], d0 = _mm512_setzero_si512(), d1 = d0;
            for (size_t U = 0; U < 4; U++) {
                unit(a, b, rate, U, &pp, teven, todd, w);
                const int8_t *x = act + g * 128 + 32 * U;
                for (int i = 0; i < 8; i++) {
                    const __m512i xi = _mm512_set1_epi32(((const int32_t *)x)[i]);
                    if (U < 2) d0 = _mm512_dpbusd_epi32(d0, w[i], xi);
                    else d1 = _mm512_dpbusd_epi32(d1, w[i], xi);
                }
            }
            y0 = term(y0, d0, ws, act_scale[2 * g], sum_a[2 * g]);
            y1 = term(y1, d1, ws, act_scale[2 * g + 1], sum_a[2 * g + 1]);
        }
        const size_t n = m->rows - rt * 8;
        _mm512_mask_storeu_ps(out_y + rt * 8, n >= 16 ? 0xFFFF : (__mmask16)((1u << n) - 1), _mm512_add_ps(y0, y1));
    }
}

void zinc_gemv_tcqlo_avx512(const ZincTcqloMatrix *m, const int8_t *restrict aq, const int32_t *restrict sum_a, const float *restrict act_scale, float *restrict out_y) {
    const size_t ng = m->n_groups;
    if (ng > MAXG || m->version != ZINC_TCQLO_VERSION) return zinc_gemv_tcqlo_oracle(m, aq, sum_a, act_scale, out_y);
    _Alignas(64) int8_t act[MAXG * 128];
    order(aq, ng * 128, act);
    if (m->rate == ZINC_TCQLO_15) gemv(m, ZINC_TCQLO_15, act, sum_a, act_scale, out_y);
    else if (m->rate == ZINC_TCQLO_25) gemv(m, ZINC_TCQLO_25, act, sum_a, act_scale, out_y);
    else gemv(m, ZINC_TCQLO_2, act, sum_a, act_scale, out_y);
}
#else
void zinc_gemv_tcqlo_avx512(const ZincTcqloMatrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y) {
    zinc_gemv_tcqlo_oracle(m, aq, sum_a, act_scale, out_y);
}
#endif
