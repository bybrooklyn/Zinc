#ifndef ZINC_QUANT_TCQ3R_H
#define ZINC_QUANT_TCQ3R_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

/*
 * 3-bit trellis along a row (Kind.tcq3r): tiles of 8 rows x 128 columns in 384 bytes, one u16 per row and 128 columns in
 * Q4's place for scales. 64 states, 32 levels in 8 groups of 4.
 * Column k has a path bit P[k] and a pick u (0..3). Group G = S0 + 2 S1 + 4 S2:
 *   S0 = P[k-3]   S1 = P[k-1]^P[k-2]^P[k-3]^P[k-5]   S2 = P[k]^P[k-3]^P[k-6]
 * level i = 8 u + G: v = mag[i - 16] + 0.5 for i >= 16, -(mag[15 - i] + 0.5) below; w = scale v.
 * The six path bits before column 0 (the start state) are free and lie in the scale's u16: bits 0-4 are P[-5] .. P[-1],
 * bit 15 is P[-6]; the scale itself is the f16 of the other bits (u16 & 0x7FE0: five mantissa bits, enough for a scale).
 * Stored in the tile: P; N = (i < 16); B = bit 3 of the magnitude's index. Plane p (0 P, 1 N, 2 B) of columns 32 U .. 32 U + 31, row
 * r: a little-endian u32 at byte 96 U + 32 p + 4 r, column k's bit at 4 (k % 8) + (k % 32) / 8: nibble j holds columns
 * j, j + 8, j + 16, j + 24, so a shift by a nibble is a step along the path in all four blocks at once.
 */
#define ZINC_TCQ3R_TILE_BYTES 384u
#define ZINC_TCQ3R_UNIT 45.24f /* table units per unit-rms level */

static const uint8_t zinc_tcq3r_mag[16] = {1, 6, 10, 15, 19, 24, 29, 34, 39, 45, 51, 59, 67, 78, 94, 121};

typedef struct {
    size_t rows, cols, n_groups, n_row_tiles;
    const uint8_t *tiles;
    const uint16_t *scales_f16;
} ZincTcq3rMatrix;

/* The u16 of a scale h (an f16's bits, low five clear) and the state before column 0, bit j = P[-1 - j] */
static inline uint16_t zinc_tcq3r_scale(uint16_t h, unsigned state) {
    unsigned lo = 0;
    for (unsigned j = 0; j < 5; j++) lo |= (state >> j & 1u) << (4 - j);
    return (uint16_t)((h & 0x7FE0u) | lo | (state >> 5 & 1u) << 15);
}
/* P[-6] .. P[-1] in bits 0 .. 5 */
static inline unsigned zinc_tcq3r_start(uint16_t scale) { return scale >> 15 | (scale & 31u) << 1; }

/* the group of column k; P [6 + 128]: P[-6] first */
static inline unsigned zinc_tcq3r_group(const uint8_t *P, size_t k) {
    P += k + 6;
    return P[-3] | (P[-1] ^ P[-2] ^ P[-3] ^ P[-5]) << 1 | (P[0] ^ P[-3] ^ P[-6]) << 2;
}

/* c [128]: u << 1 | P (tcq4's nibble with one pick bit less) into row r of a tile. N and B follow from u alone. */
static inline void zinc_tcq3r_pack(const uint8_t *c, size_t r, uint8_t *tile) {
    for (size_t U = 0; U < 4; U++) {
        uint32_t w[3] = {0, 0, 0};
        for (size_t q = 0; q < 32; q++) {
            const size_t b = 4 * (q % 8) + q / 8;
            const unsigned v = c[32 * U + q], u = v >> 1;
            w[0] |= (v & 1u) << b, w[1] |= (u < 2 ? 1u : 0u) << b, w[2] |= (u == 0 || u == 3 ? 1u : 0u) << b;
        }
        for (size_t p = 0; p < 3; p++) memcpy(tile + 96 * U + 32 * p + 4 * r, &w[p], 4);
    }
}

/* Row rr of a tile (scale: its u16) as codes 0..255: w = scale (code - 127.5) */
static inline void zinc_tcq3r_row(const uint8_t *tile, uint16_t scale, size_t rr, uint8_t *out) {
    uint8_t bit[3][134];
    for (size_t k = 0; k < 6; k++) bit[0][k] = zinc_tcq3r_start(scale) >> k & 1u;
    for (size_t p = 0; p < 3; p++)
        for (size_t k = 0; k < 128; k++) {
            uint32_t w;
            memcpy(&w, tile + 96 * (k / 32) + 32 * p + 4 * rr, 4);
            bit[p][6 + k] = (uint8_t)(w >> (4 * (k % 8) + (k % 32) / 8) & 1u);
        }
    for (size_t k = 0; k < 128; k++) {
        const unsigned n = bit[1][6 + k], m = (unsigned)bit[2][6 + k] << 3 | (zinc_tcq3r_group(bit[0], k) ^ (n ? 7u : 0u));
        out[k] = (uint8_t)(n ? 127 - zinc_tcq3r_mag[m] : 128 + zinc_tcq3r_mag[m]);
    }
}

#endif
