// Expert kernels for wide layers (bpx.Layer.wide): whole experts in bp2, tcq3r, tcq4 or q6 side by side. One launch a
// half as for a uniform layer: a block is one hit's 32 rows, so it reads its expert's format and takes that format's
// rows (xexact.cuh's, and matvec_mix.cu's for tcq3r, both as they are). A module of its own: the others stay as they are.
#include "matvec_mix.cu"

__device__ __forceinline__ unsigned rotMix(unsigned x) {
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    x ^= x >> 16;
    return x;
}
__device__ __forceinline__ float rotSign(unsigned seed, unsigned i) { return (rotMix(seed + i * 0x9E3779B9u) & 1u) ? -1.f : 1.f; }

#if defined(__clang__) // (as matvec.cu has it for xexact.cuh)
typedef unsigned zu2 __attribute__((ext_vector_type(2)));
#else
typedef uint2 zu2;
#endif

#define XE_ROWS_ONLY
#include "xexact.cuh"

// A slot's number (map null) or a resident layer's expert: the slot, and in bits 30, 31 its class
// (0 bp2, 1 tcq3r, 2 tcq4, 3 q6). a0 .. a3, one a class: where its tiles (low half) and scales lie from the slot's start.
#define XZ_ID(v, map) ((map) ? (map)[v] : (v))

// k_xe_mv, the expert's format read per hit
extern "C" __global__ void __launch_bounds__(256) k_xz_mv(const unsigned char *pool, const unsigned *slots, const unsigned *count,
                                                          unsigned long long stride,
                                                          unsigned long long a0, unsigned long long a1, unsigned long long a2,
                                                          unsigned long long a3, const signed char *xq, const float *xs, unsigned long long xstride, float *out, unsigned rows,
                                                          unsigned cols, unsigned L, const unsigned *map) {
    __shared__ float tm[8][XE_RW * 33];
    __shared__ __align__(16) unsigned sA[1][512];
    __shared__ float sSc[1][32], sSum[1][32];
    const unsigned i = blockIdx.y, w = threadIdx.x / 32;
    if (i >= count[0]) return;
    const unsigned id = XZ_ID(slots[i], map), c = id >> 30;
    const unsigned long long at[4] = { a0, a1, a2, a3 };
    const unsigned char *m = pool + (size_t)(id & XM_IDX) * stride;
    const unsigned char *tl = m + (unsigned)at[c];
    const unsigned short *sc = (const unsigned short *)(m + (unsigned)(at[c] >> 32));
    const signed char *a8 = xq + i * xstride;
    const float *as = xs + i * (xstride / 64);
    float *o = out + (size_t)i * rows;
    if (c == 1) { // tcq3r: a warp a tile of 8 rows, so four warps do the block's 32
        xmPrep(a8, as, cols, sA[0], sSc[0], sSum[0]);
        __syncthreads();
        float *const os[1] = { o };
        if (w < 4) xmTile<1>(tl, sc, 13, rows, cols, 1, sA, sSc, sSum, os);
        return;
    }
    const unsigned row0 = (blockIdx.x * 8 + w) * XE_RW;
    if (row0 >= rows) return;
    float *T = tm[w];
    if (c == 0) xeRowsL<2>(tl, sc, a8, as, o, rows, cols, 1.5f, L, row0, T);
    else if (c == 2) xeRowsL<14>(tl, sc, a8, as, o, rows, cols, 0.f, L, row0, T);
    else xeRowsL<6>(tl, sc, a8, as, o, rows, cols, 31.5f, L, row0, T);
}

// k_xe_mv_grp, the expert's format read per group
extern "C" __global__ void __launch_bounds__(256) k_xz_mv_grp(const unsigned char *pool, const unsigned *grp, unsigned long long stride,
                                                              unsigned long long a0, unsigned long long a1, unsigned long long a2,
                                                              unsigned long long a3, const signed char *xq, const float *xs,
                                                              unsigned long long xrow_stride, unsigned long long xhit_stride,
                                                              float *out, unsigned out_row_stride, unsigned rows, unsigned cols,
                                                              unsigned L, const unsigned *map) {
    __shared__ float tm[8][XE_RW * 33];
    __shared__ __align__(16) unsigned sA[4][512];
    __shared__ float sSc[4][32], sOff[4][32];
    const unsigned g = blockIdx.y, w = threadIdx.x / 32;
    if (g >= grp[0]) return;
    const unsigned *gd = grp + 1 + g * 18;
    const unsigned id = XZ_ID(gd[0], map), c = id >> 30, cnt = gd[1];
    const unsigned long long at[4] = { a0, a1, a2, a3 };
    const unsigned char *m = pool + (size_t)(id & XM_IDX) * stride;
    const unsigned char *tl = m + (unsigned)at[c];
    const unsigned short *sc = (const unsigned short *)(m + (unsigned)(at[c] >> 32));
    if (c == 1) {
        for (unsigned p0 = 0; p0 < cnt; p0 += 2) {
            const unsigned np = min(2u, cnt - p0);
            float *o[2] = {};
#pragma unroll
            for (unsigned u = 0; u < 2; u++) {
                if (u >= np) continue;
                const unsigned pair = gd[2 + p0 + u], r = pair >> 4, hi = pair & 15u;
                const size_t x = (size_t)r * xrow_stride + (size_t)hi * xhit_stride;
                xmPrep(xq + x, xs + x / 64, cols, sA[u], sSc[u], sOff[u]);
                o[u] = out + (size_t)r * out_row_stride + (size_t)hi * rows;
            }
            __syncthreads();
            if (w < 4) xmTile<2>(tl, sc, 13, rows, cols, np, sA, sSc, sOff, o);
            __syncthreads();
        }
        return;
    }
    const unsigned row0 = (blockIdx.x * 8 + w) * XE_RW;
    float *T = tm[w];
    if (c == 0) xeMvGrpRun<2>(tl, sc, gd, cnt, xq, xs, xrow_stride, xhit_stride, out, out_row_stride, rows, cols, 1.5f, L, row0, T, sA, sSc, sOff);
    else if (c == 2) xeMvGrpRun<14>(tl, sc, gd, cnt, xq, xs, xrow_stride, xhit_stride, out, out_row_stride, rows, cols, 0.f, L, row0, T, sA, sSc, sOff);
    else xeMvGrpRun<6>(tl, sc, gd, cnt, xq, xs, xrow_stride, xhit_stride, out, out_row_stride, rows, cols, 31.5f, L, row0, T, sA, sSc, sOff);
}
