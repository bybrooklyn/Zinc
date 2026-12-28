// Prefill's routed experts for wide layers (bpx.Layer.wide): the prompt kernels read each expert's own bytes in VRAM,
// one launch per format group. tcq3r and tcq4 halves go to matvec_mix80.cu's tile (included as it is); bp2, q6 and q8s
// have the tile here. Compute 8.0+.
#include "matvec_mix80.cu"

// The trellises: matvec_mix80.cu's tile with sc_stride 0, its scales found behind the half's tiles
template <bool DOWN>
__device__ __forceinline__ void xwTrellis(const unsigned char *w, const uint4 *work, const signed char *xq, const float *xs, const unsigned *order,
                                          unsigned k, float *out, unsigned rows, unsigned cols) {
    const uint4 it = work[blockIdx.y];
    const unsigned bits = (it.x >> (DOWN ? 30 : 31)) & 1u ? 4u : 3u;
    const unsigned char *sc = w + (size_t)(DOWN ? it.z >> 8 : it.w) * 128 + (size_t)rows * cols / 8 * bits;
    xmTile80<DOWN>(w, sc, work, xq, xs, order, k, out, rows, cols, 0);
}

extern "C" __global__ void __launch_bounds__(256) k_xw_gu_trel(const unsigned char *w, const uint4 *work, const signed char *xq, const float *xs,
                                                               const unsigned *order, unsigned k, float *out, unsigned rows, unsigned cols) {
    xwTrellis<false>(w, work, xq, xs, order, k, out, rows, cols);
}

extern "C" __global__ void __launch_bounds__(256) k_xw_dn_trel(const unsigned char *w, const uint4 *work, const signed char *xq, const float *xs,
                                                               float *out, unsigned rows, unsigned cols) {
    xwTrellis<true>(w, work, xq, xs, nullptr, 1, out, rows, cols);
}

template <int S> __device__ __forceinline__ unsigned nib4_80w(unsigned b, int h) {
    return (((b >> (4 * h)) & 0xFu) * (0x00204081u << S)) & (0x01010101u << S);
}

// bp2 (F = 2), q6 (F = 6) and q8s (F = 8), one tile body: matvec_sm80.cu's xpTile80 for these decodes, its work item
// with the expert's own places. A work item: x = where the half's tiles start from w, in 128-byte units, y = its first
// slot in order, z = slots, w = its scales' place: they start that many sc_stride bytes behind sc. So one kernel reads
// an expert of any size wherever it lies, in a packed resident layer or in a streamed piece.
// The int8 operand is 2 c - 3 at half a scale for bp2, 2 c - 63 at half a scale for q6; for q8s it is c - 128, and half
// of each token's 64-column sums goes on top (w = scale (c - 127.5)).
template <int F>
__device__ __forceinline__ void xwTile(const unsigned char *w, const unsigned char *sc, const uint4 *work, const signed char *xq, const float *xs,
                                       const unsigned *order, unsigned k, float *out, unsigned rows, unsigned cols, size_t sc_stride) {
    constexpr unsigned TB = F * 128, NT = 8 * TB / 16;
    __shared__ __align__(16) unsigned char raw[2][8 * TB];
    __shared__ __align__(16) signed char sW[64 * XM8_S];
    __shared__ __align__(16) signed char sX[2][XM8_TN * XM8_S];
    __shared__ float sxs[2][2 * XM8_TN], sum[2][2 * XM8_TN];
    __shared__ unsigned sws[2][64], srow[XM8_TN];
    const uint4 it = work[blockIdx.y];
    const unsigned tid = threadIdx.x, lane = tid & 31, wp = tid >> 5, nt = it.z;
    const unsigned ng = cols / 128, rt0 = blockIdx.x * 8;
    const unsigned char *m = w + (size_t)it.x * 128;
    const unsigned short *ms = (const unsigned short *)(sc + (size_t)it.w * sc_stride);
    if (tid < XM8_TN) srow[tid] = tid < nt ? (order ? order[it.y + tid] / k : it.y + tid) : 0xffffffffu;
    __syncthreads();
    auto load = [&](unsigned g, int s) {
        for (unsigned c = tid; c < NT; c += 256)
            cpa16(raw[s] + c * 16, m + ((size_t)(rt0 + c / (TB / 16)) * ng + g) * TB + (c % (TB / 16)) * 16, true);
        const unsigned t = tid >> 3;
        const bool ok = srow[t] != 0xffffffffu;
        cpa16(sX[s] + t * XM8_S + (tid & 7) * 16, ok ? xq + (size_t)srow[t] * cols + g * 128 + (tid & 7) * 16 : xq, ok);
        if (tid < 64) {
            sws[s][tid] = ms[((size_t)(rt0 + (tid >> 3)) * ng + g) * 8 + (tid & 7)];
        } else if (tid < 64 + 2 * XM8_TN) {
            const unsigned j = tid - 64;
            const bool okx = srow[j >> 1] != 0xffffffffu;
            cpa4(&sxs[s][j], okx ? xs + (size_t)srow[j >> 1] * (cols / 64) + g * 2 + (j & 1) : xs, okx);
        }
    };
    float acc[2][4] = {};
    load(0, 0);
    cpaCommit();
    const unsigned wr = (wp & 3) * 16, wt = (wp >> 2) * 16;
    const unsigned la = ((lane & 7) + 8 * ((lane >> 3) & 1)) * XM8_S + 16 * (lane >> 4);
    const unsigned lb = ((lane & 7) + 8 * (lane >> 4)) * XM8_S + 16 * ((lane >> 3) & 1);
    for (unsigned g = 0; g < ng; g++) {
        const int s = g & 1;
        if (g + 1 < ng) load(g + 1, s ^ 1);
        cpaCommit();
        cpaWait<1>();
        __syncthreads();
#pragma unroll
        for (unsigned i = tid; i < 64 * 16; i += 256) { // row r, step j (8 columns)
            const unsigned r = i >> 4, j = i & 15, rt = r >> 3, rr = r & 7;
            unsigned lo, hi;
            if (F == 2) { // a step's 16 bytes: rows 0-3's plane words, then rows 4-7's
                const unsigned char *p = raw[s] + rt * TB + j * 16 + (rr >> 2) * 8 + (rr & 3);
                const unsigned b0 = p[0], b1 = p[4];
                lo = ((nib4_80w<1>(b0, 0) | nib4_80w<2>(b1, 0)) + 0x7D7D7D7Du) ^ 0x80808080u;
                hi = ((nib4_80w<1>(b0, 1) | nib4_80w<2>(b1, 1)) + 0x7D7D7D7Du) ^ 0x80808080u;
            } else if (F == 6) { // the low nibbles as a 4-bit tile, bits 4 and 5 from the BP2 planes behind it
                const unsigned char *t = raw[s] + rt * TB;
                const unsigned v = *(const unsigned *)(t + j * 32 + rr * 4);
                const unsigned a = v & 0x0F0F0F0Fu, b = (v >> 4) & 0x0F0F0F0Fu;
                const unsigned char *p = t + 512 + j * 16 + (rr >> 2) * 8 + (rr & 3);
                const unsigned b0 = p[0], b1 = p[4];
                const unsigned c0 = __byte_perm(a, b, 0x5140) | nib4_80w<4>(b0, 0) | nib4_80w<5>(b1, 0);
                const unsigned c1 = __byte_perm(a, b, 0x7362) | nib4_80w<4>(b0, 1) | nib4_80w<5>(b1, 1);
                lo = ((c0 << 1) + 0x41414141u) ^ 0x80808080u;
                hi = ((c1 << 1) + 0x41414141u) ^ 0x80808080u;
            } else { // two 4-bit tiles: the low nibbles, then the high ones
                const unsigned at = rt * TB + j * 32 + rr * 4;
                const unsigned v = *(const unsigned *)(raw[s] + at), u = *(const unsigned *)(raw[s] + at + 512);
                const unsigned a = (v & 0x0F0F0F0Fu) | ((u & 0x0F0F0F0Fu) << 4), b = ((v >> 4) & 0x0F0F0F0Fu) | (u & 0xF0F0F0F0u);
                lo = __byte_perm(a, b, 0x5140) ^ 0x80808080u;
                hi = __byte_perm(a, b, 0x7362) ^ 0x80808080u;
            }
            *(uint2 *)(sW + r * XM8_S + j * 8) = make_uint2(lo, hi);
        }
        if (F == 8) {
            const unsigned t = tid >> 3, h = (tid >> 2) & 1;
            const int4 a = *(const int4 *)(sX[s] + t * XM8_S + (tid & 7) * 16);
            int q = __dp4a(0x01010101, a.x, __dp4a(0x01010101, a.y, __dp4a(0x01010101, a.z, __dp4a(0x01010101, a.w, 0))));
            q += __shfl_xor_sync(0xffffffffu, q, 1);
            q += __shfl_xor_sync(0xffffffffu, q, 2);
            if ((tid & 3) == 0) sum[s][2 * t + h] = 0.5f * i2f(q);
        }
        __syncthreads();
        const float scale = F == 8 ? 1.f : 0.5f;
        const float ws0 = scale * __half2float(__ushort_as_half((unsigned short)sws[s][wr + (lane >> 2)]));
        const float ws1 = scale * __half2float(__ushort_as_half((unsigned short)sws[s][wr + 8 + (lane >> 2)]));
#pragma unroll
        for (int h = 0; h < 2; h++) {
            int ci[2][4] = {};
#pragma unroll
            for (int kk = 0; kk < 2; kk++) {
                unsigned fa[4], fb[4];
                ldsm4(fa, sW + wr * XM8_S + h * 64 + kk * 32 + la);
                ldsm4(fb, sX[s] + wt * XM8_S + h * 64 + kk * 32 + lb);
                mma16832(ci[0], fa, fb[0], fb[1]);
                mma16832(ci[1], fa, fb[2], fb[3]);
            }
#pragma unroll
            for (int j = 0; j < 2; j++) {
                const unsigned t0 = 2 * (wt + 8 * j + 2 * (lane & 3)) + h, t1 = t0 + 2;
                const float x0 = sxs[s][t0], x1 = sxs[s][t1];
                const float z0 = F == 8 ? sum[s][t0] : 0.f, z1 = F == 8 ? sum[s][t1] : 0.f;
                acc[j][0] += (i2f(ci[j][0]) + z0) * ws0 * x0;
                acc[j][1] += (i2f(ci[j][1]) + z1) * ws0 * x1;
                acc[j][2] += (i2f(ci[j][2]) + z0) * ws1 * x0;
                acc[j][3] += (i2f(ci[j][3]) + z1) * ws1 * x1;
            }
        }
        __syncthreads();
    }
#pragma unroll
    for (int j = 0; j < 2; j++)
#pragma unroll
        for (int e = 0; e < 4; e++) {
            const unsigned t = wt + 8 * j + 2 * (lane & 3) + (e & 1), row = blockIdx.x * 64 + wr + (lane >> 2) + 8 * (e >> 1);
            if (t < nt) out[(size_t)(it.y + t) * rows + row] = acc[j][e];
        }
}

#define XW_KERNELS(F, gu, dn)                                                                                                                   \
    extern "C" __global__ void __launch_bounds__(256) gu(const unsigned char *w, const unsigned char *sc, const uint4 *work,                    \
                                                         const signed char *xq, const float *xs, const unsigned *order, unsigned k,             \
                                                         float *out, unsigned rows, unsigned cols, unsigned long long sc_stride) {              \
        xwTile<F>(w, sc, work, xq, xs, order, k, out, rows, cols, (size_t)sc_stride);                                                           \
    }                                                                                                                                           \
    extern "C" __global__ void __launch_bounds__(256) dn(const unsigned char *w, const unsigned char *sc, const uint4 *work,                    \
                                                         const signed char *xq, const float *xs, float *out, unsigned rows, unsigned cols,      \
                                                         unsigned long long sc_stride) {                                                        \
        xwTile<F>(w, sc, work, xq, xs, nullptr, 1, out, rows, cols, (size_t)sc_stride);                                                         \
    }
XW_KERNELS(2, k_xw_gu_bp2, k_xw_dn_bp2)
XW_KERNELS(6, k_xw_gu_q6, k_xw_dn_q6)
XW_KERNELS(8, k_xw_gu_q8s, k_xw_dn_q8s)
