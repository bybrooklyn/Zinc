#include "fast.h"

size_t count_scalar(const uint8_t *s, size_t n) {
    size_t c = 0;
    for (size_t i = 0; i < n; i++) c += (s[i] & 0xC0) != 0x80;
    return c;
}

int64_t sum_scalar(const int16_t *a, size_t n) {
    int64_t t = 0;
    for (size_t i = 0; i < n; i++) t += a[i];
    return t;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
