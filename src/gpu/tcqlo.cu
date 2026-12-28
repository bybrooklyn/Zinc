// The low-rate row trellises' own module (tcqlo.cuh): one matrix times n activation rows, for the formats' proof and
// timing until they are one more format of the expert kernels.
#include <cuda_fp16.h>
#include "tcqlo.cuh"

// A token's x [cols] i8 into shared memory: its words, its scales and sums per 64 (matvec_mix.cu's xmPrep)
__device__ __forceinline__ void xloPrep(const signed char *a8, const float *as, unsigned cols, unsigned *A, float *sc, float *sum) {
    const unsigned nt = cols / 64, lim = (nt * 8 + 31u) & ~31u;
    for (unsigned i = threadIdx.x; i < lim; i += blockDim.x) {
        const bool ok = i < nt * 8;
        const unsigned t = ok ? i >> 3 : 0, j = i & 7;
        const uint2 v = ok ? ((const uint2 *)(a8 + (size_t)t * 64))[j] : make_uint2(0u, 0u);
        int s = __dp4a(0x01010101, (int)v.y, __dp4a(0x01010101, (int)v.x, 0));
        s += __shfl_xor_sync(0xffffffffu, s, 4);
        s += __shfl_xor_sync(0xffffffffu, s, 2);
        s += __shfl_xor_sync(0xffffffffu, s, 1);
        if (!ok) continue;
        A[16 * t + 2 * j] = v.x, A[16 * t + 2 * j + 1] = v.y;
        if (j == 0) sc[t] = as[t], sum[t] = __int2float_rn(s);
    }
}

// y[i] = M x_i, i < grid.y: 32 rows a warp, 4 warps a block. rows a multiple of 8, cols of 128, at most 2048.
// rate: quant_tcqlo.h's. x at i xstride (xs: i xstride / 64), y at i rows.
extern "C" __global__ void __launch_bounds__(128) k_tcqlo_mv(const unsigned char *tiles, const unsigned short *scales, const signed char *xq,
                                                             const float *xs, unsigned long long xstride, float *out, unsigned rows,
                                                             unsigned cols, unsigned rate) {
    __shared__ __align__(16) unsigned sA[1][512];
    __shared__ float sSc[1][32], sSum[1][32];
    const unsigned i = blockIdx.y, rt = blockIdx.x * 4 + threadIdx.x / 32, ng = cols / 128;
    xloPrep(xq + i * xstride, xs + i * (xstride / 64), cols, sA[0], sSc[0], sSum[0]);
    __syncthreads();
    if (rt * 8 >= rows) return;
    float *const o[1] = { out + (size_t)i * rows };
    if (rate == 1) {
        if (ng % 4 == 0) xloRun<1, 4, 1>(tiles, scales, ng, rt, 1, sA, sSc, sSum, o);
        else xloRun<1, 1, 1>(tiles, scales, ng, rt, 1, sA, sSc, sSum, o);
    } else if (rate == 2) {
        if (ng % 4 == 0) xloRun<2, 4, 1>(tiles, scales, ng, rt, 1, sA, sSc, sSum, o);
        else xloRun<2, 1, 1>(tiles, scales, ng, rt, 1, sA, sSc, sSum, o);
    } else {
        if (ng % 4 == 0) xloRun<0, 4, 1>(tiles, scales, ng, rt, 1, sA, sSc, sSum, o);
        else xloRun<0, 1, 1>(tiles, scales, ng, rt, 1, sA, sSc, sSum, o);
    }
}
