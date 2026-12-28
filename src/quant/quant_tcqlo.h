#ifndef ZINC_QUANT_TCQLO_H
#define ZINC_QUANT_TCQLO_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

/*
 * Low-rate trellis along a row, version 1: 2 and 1.5 bits a weight, tiles of 8 rows x 128 columns, one u16 per row
 * and 128 columns in Q4's place for scales. 256 states (the last 8 path bits), 16 levels in 8 groups.
 *
 * Column k has a path bit P[k] and a pick u (0 or 1). With W bit j = P[k - j], j = 0 .. 8, the group is
 * G = S0 + 2 S1 + 4 S2, S_i = parity(W & TAP_i).
 *   2 bits:   every column: level i = 8 u + G of the 16 levels.
 *   1.5 bits: even columns as that; odd columns have no pick: level G of 8 levels.
 * A level is +-(mag + 0.5) in table units, w = scale v. The levels of the 16: for u = 1, mag[G] + 0.5, for u = 0,
 * -(mag[7 - G] + 0.5). Of the 8: odd[(G & 3) ^ (G < 4 ? 3 : 0)] + 0.5, negative for G < 4.
 *
 * The scale's u16: bits 8-15 are the path bits before column 0 (bit 8 + j = P[-1 - j]); bits 0-7 are bits 7-14 of
 * the scale's f16 (the scale is never negative): 5 exponent and 3 mantissa bits.
 *
 * Tile: words of 32 columns, a little-endian u32 per row, column c (0..31) at bit 4 (c % 8) + c / 8, so nibble j holds
 * columns j, j + 8, j + 16, j + 24 and a shift by a nibble is a step along the path. Block q is at byte 32 q, row r's
 * word at 32 q + 4 r. Blocks 0 .. 3: P of columns 32 q .. 32 q + 31. Then the picks:
 *   2 bits:   blocks 4 .. 7: u of columns 32 (q - 4) .. + 31. 256 bytes a tile.
 *   1.5 bits: blocks 4, 5: u of the even columns of 64 (q - 4) .. + 63. Column c of the first 32 at its own place (an
 *             even nibble), of the second 32 one nibble up (bit + 4). 192 bytes a tile.
 */
#define ZINC_TCQLO_VERSION 1u
enum { ZINC_TCQLO_2 = 0, ZINC_TCQLO_15 = 1 }; /* the rate */

static inline size_t zinc_tcqlo_tile_bytes(int rate) { return rate == ZINC_TCQLO_15 ? 192u : 256u; }

#define ZINC_TCQLO_UNIT_2 55.78f /* table units per unit-rms level */
#define ZINC_TCQLO_UNIT_15 60.19f
#define ZINC_TCQLO_TAPS_2 0x1a4u, 0x02eu, 0x121u
#define ZINC_TCQLO_TAPS_15 0x09cu, 0x0eau, 0x1f1u
static const uint8_t zinc_tcqlo_mag2[8] = {7, 12, 29, 36, 50, 68, 85, 126};
static const uint8_t zinc_tcqlo_mag15[8] = {5, 19, 24, 38, 54, 71, 80, 126};
static const uint8_t zinc_tcqlo_odd15[4] = {11, 33, 54, 105};

typedef struct {
    size_t rows, cols, n_groups, n_row_tiles;
    const uint8_t *tiles;
    const uint16_t *scales;
    int rate;
    uint32_t version; /* ZINC_TCQLO_VERSION */
} ZincTcqloMatrix;

/* The u16 of a scale h (an f16's bits, low seven clear) and the state before column 0, bit j = P[-1 - j] */
static inline uint16_t zinc_tcqlo_scale(uint16_t h, unsigned state) { return (uint16_t)((h >> 7 & 0xFFu) | state << 8); }
static inline uint16_t zinc_tcqlo_scale_f16(uint16_t scale) { return (uint16_t)((scale & 0xFFu) << 7); }
static inline unsigned zinc_tcqlo_start(uint16_t scale) { return scale >> 8; }

/* the group of W */
static inline unsigned zinc_tcqlo_group(int rate, unsigned W) {
    static const uint16_t tap[2][3] = {{ZINC_TCQLO_TAPS_2}, {ZINC_TCQLO_TAPS_15}};
    unsigned g = 0;
    for (int i = 0; i < 3; i++) g |= ((unsigned)__builtin_popcount(W & tap[rate][i]) & 1u) << i;
    return g;
}

/* v of column k for group G and pick u, in table units */
static inline float zinc_tcqlo_level(int rate, size_t k, unsigned G, unsigned u) {
    if (rate == ZINC_TCQLO_15 && (k & 1u)) {
        const float m = (float)zinc_tcqlo_odd15[(G & 3u) ^ (G < 4 ? 3u : 0u)] + 0.5f;
        return G < 4 ? -m : m;
    }
    const float m = (float)(rate == ZINC_TCQLO_15 ? zinc_tcqlo_mag15 : zinc_tcqlo_mag2)[G ^ (u ? 0u : 7u)] + 0.5f;
    return u ? m : -m;
}

static inline unsigned zinc_tcqlo_bit(size_t c) { return (unsigned)(4 * (c % 8) + (c % 32) / 8); }

/* c [128]: u << 1 | P (u is ignored in odd columns at 1.5 bits) into row r of a tile */
static inline void zinc_tcqlo_pack(int rate, const uint8_t *c, size_t r, uint8_t *tile) {
    uint32_t w[8] = {0};
    for (size_t k = 0; k < 128; k++) {
        const unsigned p = c[k] & 1u, u = c[k] >> 1 & 1u;
        w[k / 32] |= p << zinc_tcqlo_bit(k);
        if (rate == ZINC_TCQLO_2) w[4 + k / 32] |= u << zinc_tcqlo_bit(k);
        else if (!(k & 1u)) w[4 + k / 64] |= u << (zinc_tcqlo_bit(k) + 4 * (k / 32 % 2));
    }
    for (size_t q = 0; q < (rate == ZINC_TCQLO_2 ? 8u : 6u); q++) memcpy(tile + 32 * q + 4 * r, &w[q], 4);
}

/* The reference decoder: row rr of a tile as codes 0..255, w = scale (code - 127.5) */
static inline void zinc_tcqlo_row(int rate, const uint8_t *tile, uint16_t scale, size_t rr, uint8_t *out) {
    unsigned W = zinc_tcqlo_start(scale) << 1; /* bit j = P[k - j] */
    uint32_t w[8] = {0};
    for (size_t q = 0; q < (rate == ZINC_TCQLO_2 ? 8u : 6u); q++) memcpy(&w[q], tile + 32 * q + 4 * rr, 4);
    for (size_t k = 0; k < 128; k++) {
        W |= w[k / 32] >> zinc_tcqlo_bit(k) & 1u;
        unsigned u = 0;
        if (rate == ZINC_TCQLO_2) u = w[4 + k / 32] >> zinc_tcqlo_bit(k) & 1u;
        else if (!(k & 1u)) u = w[4 + k / 64] >> (zinc_tcqlo_bit(k) + 4 * (k / 32 % 2)) & 1u;
        out[k] = (uint8_t)(127.5f + zinc_tcqlo_level(rate, k, zinc_tcqlo_group(rate, W), u));
        W = (W << 1) & 0x1FFu;
    }
}

#endif
