#include <stddef.h>
#include <stdint.h>

/* How many UTF-8 code points begin in s[0..n). A code point begins at every byte that is not 10xxxxxx. */
size_t count_scalar(const uint8_t *s, size_t n);
size_t count_avx2(const uint8_t *s, size_t n);

/* Sum of the n samples. The exact sum; n can be hundreds of millions. */
int64_t sum_scalar(const int16_t *a, size_t n);
int64_t sum_avx2(const int16_t *a, size_t n);
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
