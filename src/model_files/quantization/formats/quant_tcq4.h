#ifndef ZINC_QUANT_TCQ4_H
#define ZINC_QUANT_TCQ4_H

#include <stddef.h>
#include <stdint.h>

/*
 * 4-bit trellis in Q4's tiles (8 rows x 128 columns, 512 bytes, step s at s * 32, row r's word at r * 4, column j
 * of the step in nibble j) and Q4's scales (one f16 per row and 128 columns).
 * Nibble k of a row's group (k = 0..127, history wraps: tail-biting): bit 0 is the path bit P[k], bits 1-3 pick one of
 * 8 levels in a subset. Level index = nibble's bits 1-3 at bits 2-4, P[k]^P[k-2]^P[k-3]^P[k-5] at bit 1, P[k-6] at bit 0.
 * w = scale (table[index] - 128).
 */
#define ZINC_TCQ4_TILE_BYTES 512u
#define ZINC_TCQ4_UNIT 41.757f /* table units per unit-rms level */

static const uint8_t zinc_tcq4_table[32] = {1, 24, 40, 52, 62, 70, 78, 84, 90, 95, 101, 106, 111, 116, 121, 126, 130, 135, 140, 145, 150, 155, 161, 166, 172, 178, 186, 194, 204, 216, 232, 255};

typedef struct {
    size_t rows, cols, n_groups, n_row_tiles;
    const uint8_t *tiles;
    const uint16_t *scales_f16;
} ZincTcq4Matrix;

void zinc_gemv_tcq4_oracle(const ZincTcq4Matrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y);
void zinc_gemv_tcq4_avx512(const ZincTcq4Matrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y);

float zinc_tcq4_encode(const float *t, const float *w, const float *c, size_t d, const float *v, uint8_t *codes, uint16_t *scales, float *e);

/* One row's group as table entries (0..255), from its tile. */
static inline void zinc_tcq4_row(const uint8_t *tile, size_t rr, uint8_t out[128]) {
    uint8_t n[128];
    for (size_t k = 0; k < 128; k++) n[k] = (tile[(k >> 3) * 32 + rr * 4 + ((k & 7) >> 1)] >> ((k & 1) * 4)) & 15;
    for (size_t k = 0; k < 128; k++) {
        const unsigned p = n[k] ^ n[(k + 126) & 127] ^ n[(k + 125) & 127] ^ n[(k + 123) & 127];
        out[k] = zinc_tcq4_table[(n[k] >> 1) << 2 | (p & 1) << 1 | (n[(k + 122) & 127] & 1)];
    }
}
#endif
