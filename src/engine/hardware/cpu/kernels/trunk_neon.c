/* The int8 trunk times int8 activations (engine/hardware/cpu/trunk8.zig): a row is cols int8, then cols/64 f16
 * scales, padded; the activations have a scale per 64 too. As the GPU does it (matvec.cu,
 * rowPartQ8Q8): an exact integer dot per 64 columns, then (ws * xs) * dot, group g added in lane
 * g & 3 of four, the lanes at the end as (0 + 1) + (2 + 3). trunk8.zig's plain loop gives the same bits. */
#if defined(__aarch64__)
#include <arm_neon.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#pragma STDC FP_CONTRACT OFF
#pragma clang attribute push(__attribute__((target("dotprod"))), apply_to = function)

static inline float32x4_t half4(const uint8_t *p) {
    return vcvt_f32_f16(vreinterpret_f16_u8(vld1_u8(p)));
}

static inline int32x4_t dot64(const int8_t *w, const int8_t *x) {
    int32x4_t d = vdotq_s32(vdupq_n_s32(0), vld1q_s8(w), vld1q_s8(x));
    d = vdotq_s32(d, vld1q_s8(w + 16), vld1q_s8(x + 16));
    d = vdotq_s32(d, vld1q_s8(w + 32), vld1q_s8(x + 32));
    return vdotq_s32(d, vld1q_s8(w + 48), vld1q_s8(x + 48));
}

/* y[r] for rows of one token; cols a multiple of 64 */
void zinc_trunk_dot(const uint8_t *w, size_t stride, size_t rows, size_t cols, const int8_t *xq, const float *xs, float *y) {
    const size_t ng = cols / 64;
    for (size_t r = 0; r < rows; r++) {
        const uint8_t *row = w + r * stride;
        const int8_t *p = (const int8_t *)row;
        float32x4_t acc = vdupq_n_f32(0);
        size_t g = 0;
        for (; g + 4 <= ng; g += 4) {
            const int8_t *a = p + g * 64, *b = xq + g * 64;
            int32x4_t d = vpaddq_s32(vpaddq_s32(dot64(a, b), dot64(a + 64, b + 64)), vpaddq_s32(dot64(a + 128, b + 128), dot64(a + 192, b + 192)));
            acc = vaddq_f32(acc, vmulq_f32(vmulq_f32(half4(row + cols + 2 * g), vld1q_f32(xs + g)), vcvtq_f32_s32(d)));
        }
        float l[4];
        vst1q_f32(l, acc);
        for (; g < ng; g++) {
            uint8_t s[8] = { row[cols + 2 * g], row[cols + 2 * g + 1] };
            l[g & 3] += (vgetq_lane_f32(half4(s), 0) * xs[g]) * (float)vaddvq_s32(dot64(p + g * 64, xq + g * 64));
        }
        y[r] = (l[0] + l[1]) + (l[2] + l[3]);
    }
}
#pragma clang attribute pop

#pragma clang attribute push(__attribute__((target("dotprod,i8mm"))), apply_to = function)

enum { MAX_COLS = 16384 };

/* Two tokens a and b as the matrix product wants them: 8 bytes of a, 8 of b, ...; the scales as a, b, a, b */
void zinc_trunk_pair(const int8_t *a, const int8_t *b, const float *as, const float *bs, size_t cols, int8_t *xp, float *xs) {
    for (size_t c = 0; c < cols; c += 16) {
        int64x2_t p = vreinterpretq_s64_s8(vld1q_s8(a + c)), q = vreinterpretq_s64_s8(vld1q_s8(b + c));
        vst1q_s8(xp + 2 * c, vreinterpretq_s8_s64(vzip1q_s64(p, q)));
        vst1q_s8(xp + 2 * c + 16, vreinterpretq_s8_s64(vzip2q_s64(p, q)));
    }
    for (size_t g = 0; g < cols / 64; g++) xs[4 * g] = xs[4 * g + 2] = as[g], xs[4 * g + 1] = xs[4 * g + 3] = bs[g];
}

/* y[t * ystride + r] for rows r and n tokens (n / 2 rounded up pairs; the last may hold a token of zeros) */
void zinc_trunk_mm(const uint8_t *w, size_t stride, size_t rows, size_t cols, size_t n, const int8_t *xp, const float *xs, float *y, size_t ystride) {
    _Alignas(64) int8_t wp[2 * MAX_COLS];
    _Alignas(16) float ws[4 * (MAX_COLS / 64)];
    const size_t ng = cols / 64;
    for (size_t r = 0; r < rows; r += 2) {
        const uint8_t *r0 = w + r * stride, *r1 = r + 1 < rows ? r0 + stride : r0;
        for (size_t c = 0; c < cols; c += 16) {
            int64x2_t p = vreinterpretq_s64_u8(vld1q_u8(r0 + c)), q = vreinterpretq_s64_u8(vld1q_u8(r1 + c));
            vst1q_s8(wp + 2 * c, vreinterpretq_s8_s64(vzip1q_s64(p, q)));
            vst1q_s8(wp + 2 * c + 16, vreinterpretq_s8_s64(vzip2q_s64(p, q)));
        }
        for (size_t g = 0; g < ng; g++) {
            uint8_t s[8] = { r0[cols + 2 * g], r0[cols + 2 * g + 1], r0[cols + 2 * g], r0[cols + 2 * g + 1], r1[cols + 2 * g], r1[cols + 2 * g + 1], r1[cols + 2 * g], r1[cols + 2 * g + 1] };
            vst1q_f32(ws + 4 * g, half4(s));
        }
        for (size_t t = 0; t < n; t += 2) {
            const int8_t *x = xp + t * cols;
            const float *sx = xs + t * 2 * ng;
            float32x4_t a[4] = { vdupq_n_f32(0), vdupq_n_f32(0), vdupq_n_f32(0), vdupq_n_f32(0) };
            for (size_t g = 0; g < ng; g++) {
                const int8_t *p = wp + g * 128, *q = x + g * 128;
                int32x4_t d = vmmlaq_s32(vdupq_n_s32(0), vld1q_s8(p), vld1q_s8(q));
                int32x4_t e = vmmlaq_s32(vdupq_n_s32(0), vld1q_s8(p + 16), vld1q_s8(q + 16));
                d = vmmlaq_s32(d, vld1q_s8(p + 32), vld1q_s8(q + 32));
                e = vmmlaq_s32(e, vld1q_s8(p + 48), vld1q_s8(q + 48));
                d = vmmlaq_s32(d, vld1q_s8(p + 64), vld1q_s8(q + 64));
                e = vmmlaq_s32(e, vld1q_s8(p + 80), vld1q_s8(q + 80));
                d = vmmlaq_s32(d, vld1q_s8(p + 96), vld1q_s8(q + 96));
                e = vmmlaq_s32(e, vld1q_s8(p + 112), vld1q_s8(q + 112));
                a[g & 3] = vaddq_f32(a[g & 3], vmulq_f32(vmulq_f32(vld1q_f32(ws + 4 * g), vld1q_f32(sx + 4 * g)), vcvtq_f32_s32(vaddq_s32(d, e))));
            }
            float o[4];
            vst1q_f32(o, vaddq_f32(vaddq_f32(a[0], a[1]), vaddq_f32(a[2], a[3])));
            y[t * ystride + r] = o[0];
            if (t + 1 < n) y[(t + 1) * ystride + r] = o[1];
            if (r + 1 < rows) y[t * ystride + r + 1] = o[2];
            if (r + 1 < rows && t + 1 < n) y[(t + 1) * ystride + r + 1] = o[3];
        }
    }
}
#pragma clang attribute pop
#endif
typedef int zinc_trunk_neon_not_empty;
