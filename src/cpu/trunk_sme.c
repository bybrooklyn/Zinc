/* The NEON side of the SME int8 dots (sme_dots.S): operands into its layout, and the float
 * arithmetic on its int32 dots, in the order of trunk_neon.c and neon_body.h, so the bits are theirs.
 * A group is 64 columns: 16 steps of 128 bytes, 4 columns of 32 rows (or tokens) each. */
#if defined(__aarch64__)
#include <arm_neon.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#pragma STDC FP_CONTRACT OFF

enum { GROUP = 2048, DOTS = 1024 }; /* bytes of a group's operand; int32 of its dots */

/* 4 rows (or tokens) of cols int8 into quad 0..7 of the 32 */
void zinc_sme_pack4(const int8_t *a, const int8_t *b, const int8_t *c, const int8_t *d, size_t cols, int8_t *dst, size_t quad) {
    for (size_t g = 0; g < cols / 64; g++)
        for (size_t i = 0; i < 4; i++) {
            const size_t at = g * 64 + i * 16;
            uint32x4_t r0 = vld1q_u32((const uint32_t *)(a + at)), r1 = vld1q_u32((const uint32_t *)(b + at));
            uint32x4_t r2 = vld1q_u32((const uint32_t *)(c + at)), r3 = vld1q_u32((const uint32_t *)(d + at));
            uint64x2_t p = vreinterpretq_u64_u32(vtrn1q_u32(r0, r1)), q = vreinterpretq_u64_u32(vtrn2q_u32(r0, r1));
            uint64x2_t s = vreinterpretq_u64_u32(vtrn1q_u32(r2, r3)), t = vreinterpretq_u64_u32(vtrn2q_u32(r2, r3));
            int8_t *o = dst + g * GROUP + i * 4 * 128 + quad * 16;
            vst1q_s8(o, vreinterpretq_s8_u64(vzip1q_u64(p, s)));
            vst1q_s8(o + 128, vreinterpretq_s8_u64(vzip1q_u64(q, t)));
            vst1q_s8(o + 256, vreinterpretq_s8_u64(vzip2q_u64(p, s)));
            vst1q_s8(o + 384, vreinterpretq_s8_u64(vzip2q_u64(q, t)));
        }
}

/* rows <= 32 of the trunk's matrix: wp[ng][2048], and their scales ws[ng][32] */
void zinc_sme_pack_q8(const uint8_t *w, size_t stride, size_t rows, size_t cols, int8_t *wp, float *ws) {
    static const int8_t none[16384];
    for (size_t q = 0; q < 8; q++) {
        const int8_t *r[4];
        for (size_t i = 0; i < 4; i++) r[i] = 4 * q + i < rows ? (const int8_t *)w + (4 * q + i) * stride : none;
        zinc_sme_pack4(r[0], r[1], r[2], r[3], cols, wp, q);
    }
    for (size_t g = 0; g < cols / 64; g++)
        for (size_t r = 0; r < 32; r++) {
            uint16_t h = 0;
            if (r < rows) memcpy(&h, w + r * stride + cols + 2 * g, 2);
            __fp16 f;
            memcpy(&f, &h, 2);
            ws[g * 32 + r] = f;
        }
}

/* where zinc_sme_dots put row i of tile t */
static inline const int32_t *tile_row(const int32_t *d, size_t t, size_t i) {
    const size_t v = i * 4 + t;
    return d + ((v % 16) * 4 + v / 16) * 16;
}

/* y[tok * ystride + r] for rows < 32 and tokens < ntok <= 32 * npairs; xs[npairs][ng][32] */
void zinc_sme_trunk_combine(const int32_t *dots, const float *ws, const float *xs, size_t ng, size_t npairs, size_t rows, size_t ntok, float *y, size_t ystride) {
    for (size_t p = 0; p < npairs; p++)
        for (size_t t = 0; t < 4; t++) {
            const size_t rb = t / 2, tb = t % 2, tok = 32 * p + 16 * tb;
            if (tok >= ntok) continue;
            for (size_t i = 0; i < 16 && rb * 16 + i < rows; i++) {
                const size_t r = rb * 16 + i;
                float32x4_t l[4][4];
                for (size_t a = 0; a < 4; a++)
                    for (size_t j = 0; j < 4; j++) l[a][j] = vdupq_n_f32(0);
                for (size_t g = 0; g < ng; g++) {
                    const int32_t *d = tile_row(dots + (p * ng + g) * DOTS, t, i);
                    const float *x = xs + (p * ng + g) * 32 + 16 * tb;
                    const float32x4_t w = vdupq_n_f32(ws[g * 32 + r]);
                    float32x4_t *a = l[g & 3];
                    for (size_t j = 0; j < 4; j++)
                        a[j] = vaddq_f32(a[j], vmulq_f32(vmulq_f32(w, vld1q_f32(x + 4 * j)), vcvtq_f32_s32(vld1q_s32(d + 4 * j))));
                }
                for (size_t j = 0; j < 4 && tok + 4 * j < ntok; j++) {
                    float o[4];
                    vst1q_f32(o, vaddq_f32(vaddq_f32(l[0][j], l[1][j]), vaddq_f32(l[2][j], l[3][j])));
                    for (size_t k = 0; k < 4 && tok + 4 * j + k < ntok; k++) y[(tok + 4 * j + k) * ystride + r] = o[k];
                }
            }
        }
}

/* The experts' 4-bit tiles (quant_q4.h) widened to int8. A tile is 8 rows of 128 columns, 16 steps of
 * 32 bytes (rows 0-7, 4 bytes each: low nibble the even column). rt0: the first of 4 row tiles. */
void zinc_sme_pack_q4(const uint8_t *nibbles, size_t ng4, size_t rt0, size_t nrt, int8_t *wp) {
    const uint8x16_t m = vdupq_n_u8(0x0F);
    for (size_t rt = 0; rt < 4; rt++)
        for (size_t G = 0; G < ng4; G++) {
            const uint8_t *t = nibbles + ((rt0 + rt) * ng4 + G) * 512;
            for (size_t s = 0; s < 16; s++) {
                int8_t *o = wp + (2 * G + s / 8) * GROUP + (s % 8) * 2 * 128 + rt * 2 * 16;
                for (size_t q = 0; q < 2; q++) {
                    uint8x16_t v = rt < nrt ? vld1q_u8(t + s * 32 + q * 16) : vdupq_n_u8(0);
                    uint8x16_t lo = vandq_u8(v, m), hi = vshrq_n_u8(v, 4);
                    uint32x4_t a = vreinterpretq_u32_u8(vzip1q_u8(lo, hi)), b = vreinterpretq_u32_u8(vzip2q_u8(lo, hi));
                    vst1q_s8(o + q * 16, vreinterpretq_s8_u32(vuzp1q_u32(a, b)));
                    vst1q_s8(o + 128 + q * 16, vreinterpretq_s8_u32(vuzp2q_u32(a, b)));
                }
            }
        }
}

/* y[tok][row0 + r] as the Q4 gemm: per half (as ws) (dot - zp sum), y = y_0 + y_1.
 * scales, zeros (or null): [n_row_tiles][ng4][8]; xs, xm (the sums, as float): [npairs][2 ng4][32] */
void zinc_sme_q4_combine(const int32_t *dots, const uint16_t *scales, const uint16_t *zeros, size_t ng4, size_t row0, size_t rows, const float *xs, const float *xm, size_t npairs, size_t ntok, float *const *y) {
    const size_t ng = 2 * ng4;
    for (size_t p = 0; p < npairs; p++)
        for (size_t t = 0; t < 4; t++) {
            const size_t rb = t / 2, tb = t % 2, tok = 32 * p + 16 * tb;
            if (tok >= ntok) continue;
            for (size_t i = 0; i < 16 && rb * 16 + i < rows; i++) {
                const size_t r = rb * 16 + i, rt = (row0 + r) / 8;
                float32x4_t a[2][4];
                for (size_t h = 0; h < 2; h++)
                    for (size_t j = 0; j < 4; j++) a[h][j] = vdupq_n_f32(0);
                for (size_t g = 0; g < ng; g++) {
                    const int32_t *d = tile_row(dots + (p * ng + g) * DOTS, t, i);
                    const size_t si = (rt * ng4 + g / 2) * 8 + (row0 + r) % 8, at = (p * ng + g) * 32 + 16 * tb;
                    __fp16 sb, zb = 0;
                    memcpy(&sb, scales + si, 2);
                    if (zeros) memcpy(&zb, zeros + si, 2);
                    const float ws = sb, zp = zeros ? (float)zb : 7.5f;
                    for (size_t j = 0; j < 4; j++) {
                        float32x4_t off = vmulq_n_f32(vld1q_f32(xm + at + 4 * j), zp);
                        float32x4_t v = vsubq_f32(vcvtq_f32_s32(vld1q_s32(d + 4 * j)), off);
                        a[g & 1][j] = vaddq_f32(a[g & 1][j], vmulq_f32(vmulq_n_f32(vld1q_f32(xs + at + 4 * j), ws), v));
                    }
                }
                for (size_t j = 0; j < 4 && tok + 4 * j < ntok; j++) {
                    float o[4];
                    vst1q_f32(o, vaddq_f32(a[0][j], a[1][j]));
                    for (size_t k = 0; k < 4 && tok + 4 * j + k < ntok; k++) y[tok + 4 * j + k][row0 + r] = o[k];
                }
            }
        }
}
#endif
typedef int zinc_trunk_sme_not_empty;
