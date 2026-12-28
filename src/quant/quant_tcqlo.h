#ifndef ZINC_QUANT_TCQLO_H
#define ZINC_QUANT_TCQLO_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

/*
 * Low-rate trellis along a row, version 1: 2, 1.5 and 2.5 bits a weight, tiles of 8 rows x 128 columns, one u16 per
 * row and 128 columns in Q4's place for scales. 256 states (the last 8 path bits), levels in 8 groups.
 *
 * Column k has a path bit P[k] and a pick u. With W bit j = P[k - j], j = 0 .. 8, the group is G = S0 + 2 S1 + 4 S2,
 * S_i = parity(W & TAP_i). A column has nu picks, and its 8 nu levels are i = G + 8 u:
 *   2 bits:   nu = 2.           1.5 bits: nu = 2 in even columns, 1 in odd ones.
 *   2.5 bits: nu = 4 in even columns, 2 in odd ones.
 * The levels are symmetric: +(mag[i - 4 nu] + 0.5) for i >= 4 nu, -(mag[4 nu - 1 - i] + 0.5) below, in table units,
 * with a table of 4 nu magnitudes for each rate and nu. w = scale v.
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
 *   2.5 bits: blocks 4 .. 7: u's low bit as at 2 bits; blocks 8, 9: its high bit (even columns) as at 1.5 bits.
 *             320 bytes a tile.
 */
#define ZINC_TCQLO_VERSION 1u
enum { ZINC_TCQLO_2 = 0, ZINC_TCQLO_15 = 1, ZINC_TCQLO_25 = 2 }; /* the rate */

static inline size_t zinc_tcqlo_tile_bytes(int rate) { return rate == ZINC_TCQLO_15 ? 192u : rate == ZINC_TCQLO_25 ? 320u : 256u; }
static inline unsigned zinc_tcqlo_blocks(int rate) { return (unsigned)(zinc_tcqlo_tile_bytes(rate) / 32); }
/* the picks of column k */
static inline unsigned zinc_tcqlo_nu(int rate, size_t k) {
    if (rate == ZINC_TCQLO_2) return 2;
    return (rate == ZINC_TCQLO_15 ? 2u : 4u) >> (k & 1u);
}

/* table units per unit-rms level */
static inline float zinc_tcqlo_unit(int rate) { return rate == ZINC_TCQLO_15 ? 60.19f : rate == ZINC_TCQLO_25 ? 44.13f : 55.78f; }
#define ZINC_TCQLO_TAPS_2 0x1a4u, 0x02eu, 0x121u
#define ZINC_TCQLO_TAPS_15 0x09cu, 0x0eau, 0x1f1u
#define ZINC_TCQLO_TAPS_25 0x07au, 0x0f4u, 0x125u
static const uint8_t zinc_tcqlo_mag2[8] = {7, 12, 29, 36, 50, 68, 85, 126};
static const uint8_t zinc_tcqlo_mag15[8] = {5, 19, 24, 38, 54, 71, 80, 126};
static const uint8_t zinc_tcqlo_odd15[4] = {11, 33, 54, 105};
static const uint8_t zinc_tcqlo_mag25[16] = {2, 8, 10, 18, 22, 29, 31, 39, 44, 53, 56, 68, 71, 88, 97, 126};
static const uint8_t zinc_tcqlo_odd25[8] = {3, 15, 21, 35, 44, 59, 78, 110};

/* the 4 nu magnitudes of a column with nu picks */
static inline const uint8_t *zinc_tcqlo_mags(int rate, unsigned nu) {
    if (rate == ZINC_TCQLO_2) return zinc_tcqlo_mag2;
    if (rate == ZINC_TCQLO_15) return nu == 2 ? zinc_tcqlo_mag15 : zinc_tcqlo_odd15;
    return nu == 4 ? zinc_tcqlo_mag25 : zinc_tcqlo_odd25;
}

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
    static const uint16_t tap[3][3] = {{ZINC_TCQLO_TAPS_2}, {ZINC_TCQLO_TAPS_15}, {ZINC_TCQLO_TAPS_25}};
    unsigned g = 0;
    for (int i = 0; i < 3; i++) g |= ((unsigned)__builtin_popcount(W & tap[rate][i]) & 1u) << i;
    return g;
}

/* v of column k for group G and pick u, in table units */
static inline float zinc_tcqlo_level(int rate, size_t k, unsigned G, unsigned u) {
    const unsigned nu = zinc_tcqlo_nu(rate, k), i = G + 8 * u, half = 4 * nu;
    const uint8_t *mag = zinc_tcqlo_mags(rate, nu);
    return i >= half ? (float)mag[i - half] + 0.5f : -((float)mag[half - 1 - i] + 0.5f);
}

static inline unsigned zinc_tcqlo_bit(size_t c) { return (unsigned)(4 * (c % 8) + (c % 32) / 8); }

/* c [128]: u << 1 | P (u below the column's nu) into row r of a tile */
static inline void zinc_tcqlo_pack(int rate, const uint8_t *c, size_t r, uint8_t *tile) {
    uint32_t w[10] = {0};
    for (size_t k = 0; k < 128; k++) {
        const unsigned p = c[k] & 1u, u = c[k] >> 1;
        const unsigned at = zinc_tcqlo_bit(k), half = at + 4 * (unsigned)(k / 32 % 2); /* half: in a word of 64 */
        w[k / 32] |= p << at;
        if (rate != ZINC_TCQLO_15) w[4 + k / 32] |= (u & 1u) << at;
        if (rate == ZINC_TCQLO_15 && !(k & 1u)) w[4 + k / 64] |= (u & 1u) << half;
        if (rate == ZINC_TCQLO_25 && !(k & 1u)) w[8 + k / 64] |= (u >> 1 & 1u) << half;
    }
    for (size_t q = 0; q < zinc_tcqlo_blocks(rate); q++) memcpy(tile + 32 * q + 4 * r, &w[q], 4);
}

/* The reference decoder: row rr of a tile as codes 0..255, w = scale (code - 127.5) */
static inline void zinc_tcqlo_row(int rate, const uint8_t *tile, uint16_t scale, size_t rr, uint8_t *out) {
    unsigned W = zinc_tcqlo_start(scale) << 1; /* bit j = P[k - j] */
    uint32_t w[10] = {0};
    for (size_t q = 0; q < zinc_tcqlo_blocks(rate); q++) memcpy(&w[q], tile + 32 * q + 4 * rr, 4);
    for (size_t k = 0; k < 128; k++) {
        const unsigned at = zinc_tcqlo_bit(k), half = at + 4 * (unsigned)(k / 32 % 2);
        W |= w[k / 32] >> at & 1u;
        unsigned u = 0;
        if (rate != ZINC_TCQLO_15) u = w[4 + k / 32] >> at & 1u;
        if (rate == ZINC_TCQLO_15 && !(k & 1u)) u = w[4 + k / 64] >> half & 1u;
        if (rate == ZINC_TCQLO_25 && !(k & 1u)) u |= (w[8 + k / 64] >> half & 1u) << 1;
        out[k] = (uint8_t)(127.5f + zinc_tcqlo_level(rate, k, zinc_tcqlo_group(rate, W), u));
        W = (W << 1) & 0x1FFu;
    }
}

#endif
