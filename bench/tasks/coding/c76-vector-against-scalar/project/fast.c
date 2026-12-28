#include <immintrin.h>
#include "fast.h"

size_t count_avx2(const uint8_t *s, size_t n) {
    __m256i cont = _mm256_setzero_si256();
    __m256i limit = _mm256_set1_epi8((char)0xC0);
    size_t i = 0;
    for (; i < n; i += 32) {
        __m256i v = _mm256_load_si256((const __m256i *)(s + i));
        __m256i m = _mm256_cmpgt_epi8(limit, v);          /* signed: true for 10xxxxxx */
        cont = _mm256_sub_epi8(cont, m);
    }
    __m256i sad = _mm256_sad_epu8(cont, _mm256_setzero_si256());
    size_t c = _mm256_extract_epi64(sad, 0) + _mm256_extract_epi64(sad, 1) + _mm256_extract_epi64(sad, 2) + _mm256_extract_epi64(sad, 3);
    return n - c;
}

int64_t sum_avx2(const int16_t *a, size_t n) {
    __m256i t = _mm256_setzero_si256();
    __m256i ones = _mm256_set1_epi16(1);
    for (size_t i = 0; i + 16 <= n; i += 16)
        t = _mm256_add_epi32(t, _mm256_madd_epi16(_mm256_loadu_si256((const __m256i *)(a + i)), ones));
    int32_t lane[8];
    _mm256_storeu_si256((__m256i *)lane, t);
    int32_t r = 0;
    for (int k = 0; k < 8; k++) r += lane[k];
    return r;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
