// Prefill's routed experts for layers with tcq3r experts, alone or beside tcq4 ones (matvec_sm80.cu's xpTile80 on the
// tensor cores, each work item with its expert's format and place). Loaded beside matvec_mix.ptx on compute 8.0+.
#include <cuda_fp16.h>
#include "sm80.cuh"
#include "tcq3r.cuh"

#define XM8_TN 32 // tokens a work item
#define XM8_S 144 // a shared-memory row: ldmatrix's rows hit distinct banks

// A work item: x = the expert's place in the piece | FOUR << 31 (gate_up is tcq4) | FOUR << 30 (down is), y = its first slot
// in order, z = slots (at most XM8_TN) | down's first tile in 128-byte units << 8, w = gate_up's, in the same units.
template <bool DOWN>
__device__ __forceinline__ void xmTile80(const unsigned char *w, const unsigned char *sc, const uint4 *work, const signed char *xq, const float *xs,
                                         const unsigned *order, unsigned k, float *out, unsigned rows, unsigned cols, size_t sc_stride) {
    __shared__ __align__(16) unsigned char raw[2][8 * 512];
    __shared__ __align__(16) signed char sW[64 * XM8_S];
    __shared__ __align__(16) signed char sX[2][XM8_TN * XM8_S];
    __shared__ float sxs[2][2 * XM8_TN], sum[2 * XM8_TN];
    __shared__ unsigned sws[2][64], srow[XM8_TN];
    const uint4 it = work[blockIdx.y];
    const unsigned tid = threadIdx.x, lane = tid & 31, wp = tid >> 5, nt = it.z & 255u;
    const bool four = (it.x >> (DOWN ? 30 : 31)) & 1u;
    const unsigned ng = cols / 128, rt0 = blockIdx.x * 8, TB = four ? 512 : 384, NL = TB / 2; // NL: 16-byte loads of 8 tiles
    const unsigned tl = four ? tid >> 5 : tid / 24, at = tid * 16 - tl * TB; // this thread's tile and bytes in it
    const unsigned char *m = w + (size_t)(DOWN ? it.z >> 8 : it.w) * 128;
    const unsigned short *ms = (const unsigned short *)(sc + (size_t)(it.x & 0xFFFFu) * sc_stride);
    if (tid < XM8_TN) srow[tid] = tid < nt ? (order ? order[it.y + tid] / k : it.y + tid) : 0xffffffffu;
    __syncthreads();
    auto load = [&](unsigned g, int s) {
        if (tid < NL) cpa16(raw[s] + tl * 512 + at, m + ((size_t)(rt0 + tl) * ng + g) * TB + at, true); // (tiles 512 apart here)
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
        if (four) { // a thread four steps (8 columns) of one row
#pragma unroll
            for (unsigned i = tid; i < 64 * 16; i += 256) {
                const unsigned r = i >> 4, j = i & 15;
                const unsigned *v = (const unsigned *)(raw[s] + (r >> 3) * 512 + (r & 7) * 4);
                unsigned lo, hi;
                xeTcq4Dec(v[j * 8], v[((j + 15) & 15) * 8], lo, hi);
                *(uint2 *)(sW + r * XM8_S + j * 8) = make_uint2(lo, hi);
            }
        } else { // a thread 32 columns of one row
            const unsigned r = tid >> 2, U = tid & 3;
            const unsigned *v = (const unsigned *)(raw[s] + (r >> 3) * 512 + (r & 7) * 4);
            unsigned d[8];
            x3Dec(v[24 * U], v[24 * U + 8], v[24 * U + 16], U ? v[24 * U - 24] : x3Start(sws[s][r]), d);
            uint4 *o = (uint4 *)(sW + r * XM8_S + U * 32);
            o[0] = make_uint4(d[0], d[1], d[2], d[3]);
            o[1] = make_uint4(d[4], d[5], d[6], d[7]);
        }
        // tcq3r's levels are half a step up (w = scale (w' + 0.5)): half of each token's 64-column sums goes on top
        {
            const unsigned t = tid >> 3, h = (tid >> 2) & 1;
            int q = 0;
            if (!four) {
                const int4 a = *(const int4 *)(sX[s] + t * XM8_S + (tid & 7) * 16);
                q = __dp4a(0x01010101, a.x, __dp4a(0x01010101, a.y, __dp4a(0x01010101, a.z, __dp4a(0x01010101, a.w, 0))));
                q += __shfl_xor_sync(0xffffffffu, q, 1);
                q += __shfl_xor_sync(0xffffffffu, q, 2);
            }
            if ((tid & 3) == 0) sum[2 * t + h] = 0.5f * i2f(q);
        }
        __syncthreads();
        const unsigned u0 = sws[s][wr + (lane >> 2)], u1 = sws[s][wr + 8 + (lane >> 2)];
        const float ws0 = four ? __half2float(__ushort_as_half((unsigned short)u0)) : x3Scale(u0);
        const float ws1 = four ? __half2float(__ushort_as_half((unsigned short)u1)) : x3Scale(u1);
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
                const float x0 = sxs[s][t0], x1 = sxs[s][t1], z0 = sum[t0], z1 = sum[t1];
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

extern "C" __global__ void __launch_bounds__(256) k_xpf_gu_mix80(const unsigned char *w, const unsigned char *sc, const uint4 *work, const signed char *xq,
                                                                 const float *xs, const unsigned *order, unsigned k, float *out, unsigned rows,
                                                                 unsigned cols, unsigned long long sc_stride) {
    xmTile80<false>(w, sc, work, xq, xs, order, k, out, rows, cols, (size_t)sc_stride);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_dn_mix80(const unsigned char *w, const unsigned char *sc, const uint4 *work, const signed char *xq,
                                                                 const float *xs, float *out, unsigned rows, unsigned cols, unsigned long long sc_stride) {
    xmTile80<true>(w, sc, work, xq, xs, nullptr, 1, out, rows, cols, (size_t)sc_stride);
}
