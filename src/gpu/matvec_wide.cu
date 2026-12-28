// Expert kernels for wide layers (bpx.Layer.wide): expert halves in bp2, tcq3r, tcq4, q6 or q8s side by side. One launch a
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

// A slot's number (map null) or a resident layer's expert: the slot, and in bits 26 to 31 the formats of its halves
// (gate_up in bits 29 to 31, down in 26 to 28; bpx.wideClass: 0 bp2, 1 tcq3r, 2 tcq4, 3 q6, 4 q8s). An expert lies
// with both halves at their own widths: gate_up's tiles and scales, then down's, each region 16-aligned.
#define XZ_ID(v, map) ((map) ? (map)[v] : (v))
#define XZ_IDX 0x03FFFFFFu
__device__ __forceinline__ size_t xzA16(size_t n) { return (n + 15) & ~(size_t)15; }
__device__ __forceinline__ unsigned xzBits(unsigned c) { return c == 0 ? 2u : c == 1 ? 3u : c == 2 ? 4u : c == 3 ? 6u : 8u; }

// Half (0 gate_up, 1 down) of the expert at m: its tiles and scales, its format's code. The half is rows x cols;
// down's rows and cols are the hidden size and the inner one, so gate_up before it is 2 cols x rows.
__device__ __forceinline__ unsigned xzHalf(const unsigned char *m, unsigned id, unsigned half, unsigned rows, unsigned cols,
                                           const unsigned char *&tl, const unsigned short *&sc) {
    const unsigned gc = id >> 29, c = half ? (id >> 26) & 7u : gc;
    if (half) m += xzA16((size_t)2 * cols * rows / 8 * xzBits(gc)) + xzA16((size_t)2 * cols * (rows / 128) * 2);
    tl = m;
    sc = (const unsigned short *)(m + xzA16((size_t)rows * cols / 8 * xzBits(c)));
    return c;
}

// The rows of one expert in format c (not tcq3r), with that format's zero point
__device__ __forceinline__ void xzRows(unsigned c, const unsigned char *tl, const unsigned short *sc, const signed char *a8, const float *as,
                                       float *o, unsigned rows, unsigned cols, unsigned L, unsigned row0, float *T) {
    if (c == 0) xeRowsL<2>(tl, sc, a8, as, o, rows, cols, 1.5f, L, row0, T);
    else if (c == 2) xeRowsL<14>(tl, sc, a8, as, o, rows, cols, 0.f, L, row0, T);
    else if (c == 3) xeRowsL<6>(tl, sc, a8, as, o, rows, cols, 31.5f, L, row0, T);
    else xeRowsL<8>(tl, sc, a8, as, o, rows, cols, 127.5f, L, row0, T);
}

// k_xe_mv, the expert's format read per hit
extern "C" __global__ void __launch_bounds__(256) k_xz_mv(const unsigned char *pool, const unsigned *slots, const unsigned *count,
                                                          unsigned long long stride, unsigned half, const signed char *xq,
                                                          const float *xs, unsigned long long xstride, float *out, unsigned rows,
                                                          unsigned cols, unsigned L, const unsigned *map) {
    __shared__ float tm[8][XE_RW * 33];
    __shared__ __align__(16) unsigned sA[1][512];
    __shared__ float sSc[1][32], sSum[1][32];
    const unsigned i = blockIdx.y, w = threadIdx.x / 32;
    if (i >= count[0]) return;
    const unsigned id = XZ_ID(slots[i], map);
    const unsigned char *tl;
    const unsigned short *sc;
    const unsigned c = xzHalf(pool + (size_t)(id & XZ_IDX) * stride, id, half, rows, cols, tl, sc);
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
    xzRows(c, tl, sc, a8, as, o, rows, cols, L, row0, tm[w]);
}

#define XZ_GRP_ARGS const unsigned char *pool, const unsigned *grp, unsigned long long stride, unsigned half, const signed char *xq, const float *xs, \
                    unsigned long long xrow_stride, unsigned long long xhit_stride, float *out, unsigned out_row_stride, unsigned rows, unsigned cols, \
                    unsigned L, const unsigned *map
// The group of this block, its expert's half (tl, sc) and format (c); none: return
#define XZ_GRP_HEAD \
    const unsigned g = blockIdx.y; \
    if (g >= grp[0]) return; \
    const unsigned *gd = grp + 1 + g * 18; \
    const unsigned id = XZ_ID(gd[0], map), cnt = gd[1]; \
    const unsigned char *tl; \
    const unsigned short *sc; \
    const unsigned c = xzHalf(pool + (size_t)(id & XZ_IDX) * stride, id, half, rows, cols, tl, sc)

// k_xe_mv_grp over the groups whose expert is in bp2, q6 or q8s, the format read per group (k_xz_tp_grp has the others)
extern "C" __global__ void __launch_bounds__(256) k_xz_mv_grp(XZ_GRP_ARGS) {
    __shared__ float tm[8][XE_RW * 33];
    __shared__ __align__(16) unsigned sA[4][512];
    __shared__ float sSc[4][32], sOff[4][32];
    XZ_GRP_HEAD;
    if (c == 1 || c == 2) return;
    const unsigned w = threadIdx.x / 32, row0 = (blockIdx.x * 8 + w) * XE_RW;
    float *T = tm[w];
#define XZ_GRP(F, zp) xeMvGrpRun<F>(tl, sc, gd, cnt, xq, xs, xrow_stride, xhit_stride, out, out_row_stride, rows, cols, zp, L, row0, T, sA, sSc, sOff)
    if (c == 0) XZ_GRP(2, 1.5f);
    else if (c == 3) XZ_GRP(6, 31.5f);
    else XZ_GRP(8, 127.5f);
#undef XZ_GRP
}

// The groups in the trellis formats, a warp a tile of 8 rows: tcq3r as k_xm_mv_grp, tcq4 as k_xe_tpt4 (at other
// widths as k_xm_mv_grp)
extern "C" __global__ void __launch_bounds__(128) k_xz_tp_grp(XZ_GRP_ARGS) {
    __shared__ __align__(16) unsigned sA[4][512];
    __shared__ float sSc[4][32], sOff[4][32];
    XZ_GRP_HEAD;
    if (c == 2 && (cols == 2048 || cols == 1024 || cols == 512 || cols == 256)) {
#define XZ_TP(NG) xeTpRun<14, NG>(tl, sc, gd, cnt, xq, xs, xrow_stride, xhit_stride, out, out_row_stride, rows, 0.f, sA, sSc, sOff)
        if (cols == 2048) XZ_TP(16);
        else if (cols == 1024) XZ_TP(8);
        else if (cols == 512) XZ_TP(4);
        else XZ_TP(2);
#undef XZ_TP
        return;
    }
    if (c != 1 && c != 2) return;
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
        xmTile<2>(tl, sc, c == 1 ? 13 : 14, rows, cols, np, sA, sSc, sOff, o);
        __syncthreads();
    }
}
