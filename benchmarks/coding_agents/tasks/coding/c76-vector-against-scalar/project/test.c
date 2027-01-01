#include <stdio.h>
#include <string.h>
#include "fast.h"

static _Alignas(32) uint8_t text[64] = "caf\xc3\xa9 and more text, more text, more text, more text.....";
static int16_t a[32] = {1, 2, 3};

int main(void) {
    printf("count %zu %zu\n", count_scalar(text, 64), count_avx2(text, 64));
    printf("sum %lld %lld\n", (long long)sum_scalar(a, 32), (long long)sum_avx2(a, 32));
    return 0;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
