// Expert kernels for layers with 3-bit row trellis experts (tcq3r.cuh), alone or beside 4-bit ones (tcq4.cuh) in one
// layer: each expert's format goes with its slot number. A module of its own, so matvec.ptx stays as it is. Bit for bit the CPU's experts,
// as xexact.cuh. A warp takes one 8-row tile of an expert over all columns.
#include <cuda_fp16.h>
#if defined(__clang__) // the sm_61 build: clang's libdevice lacks __dp4a's body
__device__ __forceinline__ int zdp4a(int a, int b, int c) {
    int d;
    asm("dp4a.s32.s32 %0, %1, %2, %3;" : "=r"(d) : "r"(a), "r"(b), "r"(c));
    return d;
}
#define __dp4a zdp4a
#endif
#include "tcq3r.cuh"

#define XM_IDX 0x3FFFFFFFu // a slot number's bits; bit 30 is the expert's class c: its format f0 or f1 (13: tcq3r, 14: tcq4)
// and where the matrix's tiles and scales lie from the slot's start (m0, s0 or m1, s1): the classes' slots may differ in size

// A token's x [cols] i8 into shared memory: its words, its scales and sums per 64
__device__ __forceinline__ void xmPrep(const signed char *a8, const float *as, unsigned cols, unsigned *A, float *sc, float *sum) {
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

// Row tile rt (ng tiles of 128 columns, loaded CH ahead: ng is a multiple of it) of a tcq3r matrix on np <= NP tokens.
// Lane 8 U + r: row r, columns 32 U .. 32 U + 31 of every tile.
template <int CH, int NP>
__device__ __forceinline__ void xmRun3(const unsigned char *tiles, const unsigned short *scales, unsigned ng, unsigned rt, unsigned np,
                                       const unsigned (*sA)[512], const float (*sSc)[32], const float (*sSum)[32], float *const *out) {
    const unsigned lane = threadIdx.x & 31, r = lane & 7, U = lane >> 3;
    const unsigned *tb = (const unsigned *)(tiles + (size_t)rt * ng * 384) + 24 * U + r;
    const unsigned short *sb = scales + (size_t)rt * ng * 8 + r;
    struct { unsigned p, n, b, s; } cur[CH], nxt[CH];
#define XM_LOAD(T, g0) \
    _Pragma("unroll") for (int i = 0; i < CH; i++) { \
        const unsigned *q = tb + 96 * ((g0) + i); \
        T[i].p = __ldcs(q), T[i].n = __ldcs(q + 8), T[i].b = __ldcs(q + 16), T[i].s = sb[8 * ((g0) + i)]; \
    }
    XM_LOAD(cur, 0)
    float acc[NP] = {};
    for (unsigned g0 = 0; g0 < ng; g0 += CH) {
        const bool more = g0 + CH < ng;
        if (more) XM_LOAD(nxt, g0 + CH)
#pragma unroll
        for (int i = 0; i < CH; i++) {
            const unsigned g = g0 + i;
            const unsigned up = __shfl_sync(0xffffffffu, cur[i].p, (lane + 24) & 31);
            unsigned w[8];
            x3Dec(cur[i].p, cur[i].n, cur[i].b, U ? up : x3Start(cur[i].s), w);
            const float ws = x3Scale(cur[i].s);
            const unsigned t = 2 * g + (U >> 1);
#pragma unroll
            for (int u = 0; u < NP; u++) {
                if ((unsigned)u >= np) continue;
                const uint4 *a = (const uint4 *)&sA[u][32 * g + 8 * U];
                const uint4 a0 = a[0], a1 = a[1];
                int d = __dp4a((int)w[0], (int)a0.x, 0);
                d = __dp4a((int)w[1], (int)a0.y, d), d = __dp4a((int)w[2], (int)a0.z, d), d = __dp4a((int)w[3], (int)a0.w, d);
                d = __dp4a((int)w[4], (int)a1.x, d), d = __dp4a((int)w[5], (int)a1.y, d), d = __dp4a((int)w[6], (int)a1.z, d), d = __dp4a((int)w[7], (int)a1.w, d);
                d += __shfl_xor_sync(0xffffffffu, d, 8);
                acc[u] = __fadd_rn(acc[u], __fmul_rn(__fmul_rn(sSc[u][t], ws), __fsub_rn(__int2float_rn(d), __fmul_rn(-0.5f, sSum[u][t]))));
            }
        }
        if (more)
#pragma unroll
            for (int i = 0; i < CH; i++) cur[i] = nxt[i];
    }
#undef XM_LOAD
#pragma unroll
    for (int u = 0; u < NP; u++) {
        if ((unsigned)u >= np) continue;
        const float o = __shfl_xor_sync(0xffffffffu, acc[u], 16);
        if (lane < 8) out[u][rt * 8 + r] = __fadd_rn(acc[u], o);
    }
}

// The same for tcq4 (xexact.cuh's k_xe_tpt4): lane 16 h + 2 j + q reads step j of half h for rows 4 q .. 4 q + 3
template <int CH, int NP>
__device__ __forceinline__ void xmRun4(const unsigned char *tiles, const unsigned short *scales, unsigned ng, unsigned rt, unsigned np,
                                       const unsigned (*sA)[512], const float (*sSc)[32], const float (*sSum)[32], float *const *out) {
    const unsigned lane = threadIdx.x & 31, h = lane >> 4, j = (lane >> 1) & 7, b3 = (lane >> 3) & 1, b2 = (lane >> 2) & 1;
    const unsigned R = 4 * (lane & 1) + 2 * b3 + b2; // the row whose dot the lane ends up with
    const unsigned char *tb = tiles + (size_t)rt * ng * 512 + 16 * lane;
    const unsigned short *sb = scales + (size_t)rt * ng * 8 + R;
    struct { uint4 w; unsigned short s; } cur[CH], nxt[CH];
#pragma unroll
    for (int i = 0; i < CH; i++) cur[i].w = __ldcs((const uint4 *)(tb + 512 * i)), cur[i].s = sb[8 * i];
    float acc[NP] = {};
    for (unsigned g0 = 0; g0 < ng; g0 += CH) {
        const bool more = g0 + CH < ng;
        if (more)
#pragma unroll
            for (int i = 0; i < CH; i++) nxt[i].w = __ldcs((const uint4 *)(tb + 512 * (g0 + CH + i))), nxt[i].s = sb[8 * (g0 + CH + i)];
#pragma unroll
        for (int i = 0; i < CH; i++) {
            const unsigned w4[4] = { cur[i].w.x, cur[i].w.y, cur[i].w.z, cur[i].w.w };
            unsigned lo[4], hi[4];
#pragma unroll
            for (int k = 0; k < 4; k++) xeTcq4Dec(w4[k], __shfl_sync(0xffffffffu, w4[k], (lane + 30) & 31), lo[k], hi[k]);
            const float ws = __half2float(__ushort_as_half(cur[i].s));
            const unsigned t = 2 * (g0 + i) + h;
#pragma unroll
            for (int u = 0; u < NP; u++) {
                if ((unsigned)u >= np) continue;
                const uint2 a = *(const uint2 *)&sA[u][16 * t + 2 * j];
                int d[4];
#pragma unroll
                for (int k = 0; k < 4; k++) d[k] = __dp4a((int)hi[k], (int)a.y, __dp4a((int)lo[k], (int)a.x, 0));
                int k0 = b3 ? d[2] : d[0], k1 = b3 ? d[3] : d[1];
                k0 += __shfl_xor_sync(0xffffffffu, b3 ? d[0] : d[2], 8);
                k1 += __shfl_xor_sync(0xffffffffu, b3 ? d[1] : d[3], 8);
                int s = b2 ? k1 : k0;
                s += __shfl_xor_sync(0xffffffffu, b2 ? k0 : k1, 4);
                s += __shfl_xor_sync(0xffffffffu, s, 2);
                acc[u] = __fadd_rn(acc[u], __fmul_rn(__fmul_rn(sSc[u][t], ws), __int2float_rn(s)));
            }
        }
        if (more)
#pragma unroll
            for (int i = 0; i < CH; i++) cur[i] = nxt[i];
    }
#pragma unroll
    for (int u = 0; u < NP; u++) {
        if ((unsigned)u >= np) continue;
        const float o = __shfl_xor_sync(0xffffffffu, acc[u], 16);
        if (h == 0 && (lane & 2) == 0) out[u][rt * 8 + R] = __fadd_rn(acc[u], o);
    }
}

// A matrix (cols a multiple of 128, at most 2048) on np <= NP tokens in shared memory
template <int NP>
__device__ __forceinline__ void xmTile(const unsigned char *tl, const unsigned short *sc, unsigned fmt, unsigned rows, unsigned cols, unsigned np,
                                       const unsigned (*sA)[512], const float (*sSc)[32], const float (*sSum)[32], float *const *out) {
    const unsigned rt = blockIdx.x * 4 + threadIdx.x / 32, ng = cols / 128;
    if (rt * 8 >= rows) return;
    if (fmt == 13) {
        if (ng % 4 == 0) xmRun3<4, NP>(tl, sc, ng, rt, np, sA, sSc, sSum, out);
        else xmRun3<1, NP>(tl, sc, ng, rt, np, sA, sSc, sSum, out);
    } else if (fmt == 14) {
        if (ng % 4 == 0) xmRun4<4, NP>(tl, sc, ng, rt, np, sA, sSc, sSum, out);
        else xmRun4<1, NP>(tl, sc, ng, rt, np, sA, sSc, sSum, out);
    } else __trap();
}

// Slot id's class: its bit, or for a resident layer (id is the expert) by cls [experts]
__device__ __forceinline__ unsigned xmClass(unsigned id, const unsigned char *cls) { return cls ? cls[id] : id >> 30 & 1u; }

// k_xe_mv: hits i < count[0] (grid.y), 32 rows a block, hit i on x at i xstride into out + i rows. rows a multiple of 8.
extern "C" __global__ void __launch_bounds__(128) k_xm_mv(const unsigned char *pool, const unsigned *slots, const unsigned *count, unsigned long long stride,
                                                          unsigned long long m0, unsigned long long s0, unsigned long long m1, unsigned long long s1, const signed char *xq, const float *xs,
                                                          unsigned long long xstride, float *out, unsigned rows, unsigned cols, unsigned f0, unsigned f1,
                                                          const unsigned char *cls) {
    __shared__ __align__(16) unsigned sA[1][512];
    __shared__ float sSc[1][32], sSum[1][32];
    const unsigned i = blockIdx.y;
    if (i >= count[0]) return;
    xmPrep(xq + i * xstride, xs + i * (xstride / 64), cols, sA[0], sSc[0], sSum[0]);
    __syncthreads();
    const unsigned id = slots[i], c = xmClass(id, cls);
    const unsigned char *m = pool + (id & XM_IDX) * stride;
    float *const o[1] = { out + (size_t)i * rows };
    xmTile<1>(m + (c ? m1 : m0), (const unsigned short *)(m + (c ? s1 : s0)), c ? f1 : f0, rows, cols, 1, sA, sSc, sSum, o);
}

// k_xe_mv_grp: the groups of k_xe_group_rows (grid.y), an expert's tokens two at a time. (Four at a time was slower but
// where a round's rows share every expert: 242 registers against 146.)
extern "C" __global__ void __launch_bounds__(128) k_xm_mv_grp(const unsigned char *pool, const unsigned *grp, unsigned long long stride, unsigned long long m0,
                                                              unsigned long long s0, unsigned long long m1, unsigned long long s1, const signed char *xq,
                                                              const float *xs, unsigned long long xrow_stride, unsigned long long xhit_stride, float *out,
                                                              unsigned out_row_stride, unsigned rows, unsigned cols, unsigned f0, unsigned f1,
                                                              const unsigned char *cls) {
    __shared__ __align__(16) unsigned sA[2][512];
    __shared__ float sSc[2][32], sSum[2][32];
    const unsigned g = blockIdx.y;
    if (g >= grp[0]) return;
    const unsigned *gd = grp + 1 + g * 18, id = gd[0], cnt = gd[1], c = xmClass(id, cls);
    const unsigned char *m = pool + (id & XM_IDX) * stride;
    for (unsigned p0 = 0; p0 < cnt; p0 += 2) {
        const unsigned np = min(2u, cnt - p0);
        float *o[2] = {};
#pragma unroll
        for (unsigned u = 0; u < 2; u++) {
            if (u >= np) continue;
            const unsigned pair = gd[2 + p0 + u], r = pair >> 4, hi = pair & 15u;
            const size_t x = (size_t)r * xrow_stride + (size_t)hi * xhit_stride;
            xmPrep(xq + x, xs + x / 64, cols, sA[u], sSc[u], sSum[u]);
            o[u] = out + (size_t)r * out_row_stride + (size_t)hi * rows;
        }
        __syncthreads();
        xmTile<2>(m + (c ? m1 : m0), (const unsigned short *)(m + (c ? s1 : s0)), c ? f1 : f0, rows, cols, np, sA, sSc, sSum, o);
        __syncthreads();
    }
}
