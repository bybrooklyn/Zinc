// A prompt's experts, streamed through the card.
// ---- prefill's routed experts streamed through VRAM (src/engine/prompt_processing/experts/xpf.zig) ----
// A piece holds some experts of a layer in the file's own layout: BP3 gate_up tiles, their
// f16 scales, Q4 down tiles, their scales. A work item (expert in the piece, first slot,
// slot count) is up to 32 of one expert's slots, sorted by expert; a block does 64 rows of
// one item. Codes go in as 2c - (L-1) (int8, odd -7..7 or -15..15) with half the scale.

#define XP_TN 32
#define XP_S 144

// bits 4h..4h+3 of b to bit S of bytes 0..3 (the four products land in disjoint bits)
template <int S> __device__ __forceinline__ unsigned nib4(unsigned b, int h) {
    return (((b >> (4 * h)) & 0xFu) * (0x00204081u << S)) & (0x01010101u << S);
}

#if !defined(ZINC_HIP) && (!defined(__CUDA_ARCH__) || __CUDA_ARCH__ >= 750)
#define XP_MMA 1
#define XP_WMMA 0
#elif defined(ZHIP_WMMA)
#define XP_MMA 0
#define XP_WMMA 1
#else
#define XP_MMA 0
#define XP_WMMA 0
#endif

// TC: the tensor cores (mma m8n8k16, sm_75+), warp w on rows 16 (w % 4), slots 16 (w / 4);
// the same int32 sums and scale order as dp4a: the same floats
template <bool BP3, bool TC, bool STRIDED = false>
__device__ __forceinline__ void xpTile(const unsigned char *w, const unsigned short *sc, const uint4 *work, const signed char *xq,
                                       const float *xs, const unsigned *order, unsigned k, float *out, unsigned rows, unsigned cols,
                                       size_t slot_stride = 0) {
    const unsigned TB = BP3 ? 384 : 512;
    __shared__ __align__(16) unsigned char raw[8 * 512];
    __shared__ __align__(16) signed char sW[64 * XP_S];
    __shared__ __align__(16) signed char sX[XP_TN * XP_S];
    __shared__ float sws[64], sxs[2 * XP_TN];
    __shared__ unsigned srow[XP_TN];
    uint4 it = work[blockIdx.y];
    unsigned tid = threadIdx.x, ng = cols / 128, rt0 = blockIdx.x * 8;
    const unsigned char *m = w + (size_t)it.x * (STRIDED ? slot_stride : (size_t)(rows / 8) * ng * TB);
    const unsigned short *ms = STRIDED
        ? (const unsigned short *)((const unsigned char *)sc + (size_t)it.x * slot_stride)
        : sc + (size_t)it.x * rows * ng;
    if (tid < XP_TN) srow[tid] = tid < it.z ? (order ? order[it.y + tid] / k : it.y + tid) : 0xffffffffu;
    __syncthreads();
    unsigned tr = tid & 31, tt = tid >> 5;
    float acc[2][4];
#pragma unroll
    for (int r = 0; r < 2; r++)
#pragma unroll
        for (int q = 0; q < 4; q++) acc[r][q] = 0.f;
    // a thread's share of group g's tiles, x and scales: the next group's loads fly under this one
    int4 pr = make_int4(0, 0, 0, 0), px;
    float pf = 0.f;
    auto fetch = [&](unsigned g) {
        if (tid < 8 * TB / 16) pr = ((const int4 *)(m + ((size_t)(rt0 + tid / (TB / 16)) * ng + g) * TB))[tid % (TB / 16)];
        unsigned t = tid >> 3;
        px = srow[t] != 0xffffffffu ? *(const int4 *)AL(xq + (size_t)srow[t] * cols + g * 128 + (tid & 7) * 16, 16) : make_int4(0, 0, 0, 0);
        if (tid < 64) {
            pf = 0.5f * __half2float(__ushort_as_half(ms[((size_t)(rt0 + (tid >> 3)) * ng + g) * 8 + (tid & 7)]));
        } else if (tid < 64 + 2 * XP_TN) {
            unsigned j = tid - 64;
            pf = srow[j >> 1] != 0xffffffffu ? xs[(size_t)srow[j >> 1] * (cols / 64) + g * 2 + (j & 1)] : 0.f;
        }
    };
    fetch(0);
    for (unsigned g = 0; g < ng; g++) {
        if (tid < 8 * TB / 16) ((int4 *)raw)[tid] = pr;
        *(int4 *)AL(sX + (tid >> 3) * XP_S + (tid & 7) * 16, 16) = px;
        if (tid < 64) sws[tid] = pf;
        else if (tid < 64 + 2 * XP_TN) sxs[tid - 64] = pf;
        __syncthreads();
        if (g + 1 < ng) fetch(g + 1);
        for (unsigned i = tid; i < 64 * 16; i += 256) {
            unsigned r = i >> 4, s = i & 15, rt = r >> 3, rr = r & 7, lo, hi;
            if (BP3) {
                // 2c from the three planes, then 2c - 7 a byte: + 0x79 never carries, ^ 0x80 signs it
                const unsigned char *p = raw + rt * 384 + s * 24 + (rr >> 2) * 12 + (rr & 3);
                unsigned b0 = p[0], b1 = p[4], b2 = p[8];
                lo = ((nib4<1>(b0, 0) | nib4<2>(b1, 0) | nib4<3>(b2, 0)) + 0x79797979u) ^ 0x80808080u;
                hi = ((nib4<1>(b0, 1) | nib4<2>(b1, 1) | nib4<3>(b2, 1)) + 0x79797979u) ^ 0x80808080u;
            } else { // 2c - 15 the same way
                unsigned v = *(const unsigned *)AL(raw + rt * 512 + s * 32 + rr * 4, 4);
                unsigned a = v & 0x0F0F0F0Fu, b = (v >> 4) & 0x0F0F0F0Fu;
                lo = ((__byte_perm(a, b, 0x5140) << 1) + 0x71717171u) ^ 0x80808080u;
                hi = ((__byte_perm(a, b, 0x7362) << 1) + 0x71717171u) ^ 0x80808080u;
            }
            *(uint2 *)AL(sW + r * XP_S + s * 8, 8) = make_uint2(lo, hi);
        }
        __syncthreads();
#if XP_MMA
        if (TC) {
            unsigned lane = tid & 31, wr = (tt & 3) * 16, wt = (tt >> 2) * 16;
            unsigned lo = (lane & 7) * XP_S + (lane >> 3) * 16;
#pragma unroll
            for (int h = 0; h < 2; h++) {
                unsigned fa[2][4], fb[2][4];
#pragma unroll
                for (int i = 0; i < 2; i++) {
                    ldsm4(fa[i][0], fa[i][1], fa[i][2], fa[i][3], sW + (wr + 8 * i) * XP_S + h * 64 + lo);
                    ldsm4(fb[i][0], fb[i][1], fb[i][2], fb[i][3], sX + (wt + 8 * i) * XP_S + h * 64 + lo);
                }
#pragma unroll
                for (int i = 0; i < 2; i++)
#pragma unroll
                    for (int j = 0; j < 2; j++) {
                        int ci[2] = {0, 0};
#pragma unroll
                        for (int q = 0; q < 4; q++) mma8816(ci, fa[i][q], fb[j][q]);
                        float s = sws[wr + 8 * i + (lane >> 2)];
#pragma unroll
                        for (int e = 0; e < 2; e++) acc[i][2 * j + e] += (float)ci[e] * s * sxs[(wt + 8 * j + 2 * (lane & 3) + e) * 2 + h];
                    }
            }
            __syncthreads();
            continue;
        }
#elif XP_WMMA
        if (TC) {
            unsigned lane = tid & 31, wr = (tt & 3) * 16, wt = (tt >> 2) * 16;
            float sw = sws[wr + (lane & 15)];
#pragma unroll
            for (int h = 0; h < 2; h++) {
                zhip_i32x8 ci = {0, 0, 0, 0, 0, 0, 0, 0};
#pragma unroll
                for (unsigned q = 0; q < 4; q++) {
                    zhip_wmma_frag fa = zhip_wmma_load(sX + wt * XP_S + h * 64, XP_S, lane, q * 16);
                    zhip_wmma_frag fb = zhip_wmma_load(sW + wr * XP_S + h * 64, XP_S, lane, q * 16);
                    ci = zhip_wmma_s8(fa, fb, ci);
                }
#pragma unroll
                for (int e = 0; e < 8; e++) {
                    acc[e >> 2][e & 3] += (float)ci[e] * sw * sxs[(wt + ZHIP_WMMA_ROW(e, lane)) * 2 + h];
                }
            }
            __syncthreads();
            continue;
        }
#endif
#pragma unroll
        for (int h = 0; h < 2; h++) {
            int ai[2][4];
#pragma unroll
            for (int r = 0; r < 2; r++)
#pragma unroll
                for (int q = 0; q < 4; q++) ai[r][q] = 0;
#pragma unroll
            for (int c = 0; c < 4; c++) {
                int4 w0 = *(const int4 *)AL(sW + tr * XP_S + h * 64 + c * 16, 16);
                int4 w1 = *(const int4 *)AL(sW + (tr + 32) * XP_S + h * 64 + c * 16, 16);
#pragma unroll
                for (int q = 0; q < 4; q++) {
                    int4 xv = *(const int4 *)AL(sX + (tt + 8 * q) * XP_S + h * 64 + c * 16, 16);
                    ai[0][q] = dp4a4(w0, xv, ai[0][q]);
                    ai[1][q] = dp4a4(w1, xv, ai[1][q]);
                }
            }
#pragma unroll
            for (int r = 0; r < 2; r++)
#pragma unroll
                for (int q = 0; q < 4; q++) acc[r][q] += (float)ai[r][q] * sws[tr + 32 * r] * sxs[(tt + 8 * q) * 2 + h];
        }
        __syncthreads();
    }
#if XP_MMA
    if (TC) { // acc[i][2 j + e]: row 16 (w % 4) + 8 i + lane / 4, slot 16 (w / 4) + 8 j + 2 (lane % 4) + e
        unsigned lane = tid & 31;
#pragma unroll
        for (int i = 0; i < 2; i++)
#pragma unroll
            for (int q = 0; q < 4; q++) {
                unsigned t = (tt >> 2) * 16 + 8 * (q >> 1) + 2 * (lane & 3) + (q & 1);
                if (t < it.z) out[(size_t)(it.y + t) * rows + blockIdx.x * 64 + (tt & 3) * 16 + 8 * i + (lane >> 2)] = acc[i][q];
            }
        return;
    }
#elif XP_WMMA
    if (TC) {
        unsigned lane = tid & 31, row = blockIdx.x * 64 + (tt & 3) * 16 + (lane & 15);
#pragma unroll
        for (int e = 0; e < 8; e++) {
            unsigned t = (tt >> 2) * 16 + ZHIP_WMMA_ROW(e, lane);
            if (t < it.z) out[(size_t)(it.y + t) * rows + row] = acc[e >> 2][e & 3];
        }
        return;
    }
#endif
#pragma unroll
    for (int r = 0; r < 2; r++)
#pragma unroll
        for (int q = 0; q < 4; q++) {
            unsigned t = tt + 8 * q;
            if (t < it.z) out[(size_t)(it.y + t) * rows + blockIdx.x * 64 + tr + 32 * r] = acc[r][q];
        }
}

// gate_up (BP3) of each slot's token: x rows from order[slot] / k
extern "C" __global__ void __launch_bounds__(256) k_xpf_gu(const unsigned char *w, const unsigned short *sc, const uint4 *work, const signed char *xq,
                                                           const float *xs, const unsigned *order, unsigned k, float *out, unsigned rows, unsigned cols) {
    xpTile<true, false>(w, sc, work, xq, xs, order, k, out, rows, cols);
}

// down (Q4) of each slot's activation (row = slot)
extern "C" __global__ void __launch_bounds__(256) k_xpf_dn(const unsigned char *w, const unsigned short *sc, const uint4 *work, const signed char *xq,
                                                           const float *xs, float *out, unsigned rows, unsigned cols) {
    xpTile<false, false>(w, sc, work, xq, xs, nullptr, 1, out, rows, cols);
}

// resident slot layout (XCache.res[li]): experts strided by slot_stride bytes
extern "C" __global__ void __launch_bounds__(256) k_xpf_gu_res(const unsigned char *w, const unsigned short *sc, const uint4 *work, const signed char *xq,
                                                               const float *xs, const unsigned *order, unsigned k, float *out, unsigned rows, unsigned cols,
                                                               unsigned long long slot_stride) {
    xpTile<true, false, true>(w, sc, work, xq, xs, order, k, out, rows, cols, (size_t)slot_stride);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_dn_res(const unsigned char *w, const unsigned short *sc, const uint4 *work, const signed char *xq,
                                                               const float *xs, float *out, unsigned rows, unsigned cols,
                                                               unsigned long long slot_stride) {
    xpTile<false, false, true>(w, sc, work, xq, xs, nullptr, 1, out, rows, cols, (size_t)slot_stride);
}

#if XP_MMA || XP_WMMA
extern "C" __global__ void __launch_bounds__(256) k_xpf_gu_tc(const unsigned char *w, const unsigned short *sc, const uint4 *work, const signed char *xq,
                                                              const float *xs, const unsigned *order, unsigned k, float *out, unsigned rows, unsigned cols) {
    xpTile<true, true>(w, sc, work, xq, xs, order, k, out, rows, cols);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_dn_tc(const unsigned char *w, const unsigned short *sc, const uint4 *work, const signed char *xq,
                                                              const float *xs, float *out, unsigned rows, unsigned cols) {
    xpTile<false, true>(w, sc, work, xq, xs, nullptr, 1, out, rows, cols);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_gu_res_tc(const unsigned char *w, const unsigned short *sc, const uint4 *work, const signed char *xq,
                                                                  const float *xs, const unsigned *order, unsigned k, float *out, unsigned rows, unsigned cols,
                                                                  unsigned long long slot_stride) {
    xpTile<true, true, true>(w, sc, work, xq, xs, order, k, out, rows, cols, (size_t)slot_stride);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_dn_res_tc(const unsigned char *w, const unsigned short *sc, const uint4 *work, const signed char *xq,
                                                                  const float *xs, float *out, unsigned rows, unsigned cols,
                                                                  unsigned long long slot_stride) {
    xpTile<false, true, true>(w, sc, work, xq, xs, nullptr, 1, out, rows, cols, (size_t)slot_stride);
}
#endif

// y[t] = (acc ? y[t] : 0) + sum over t's slots on the GPU (inv != ~0) of w * yk[inv]
extern "C" __global__ void k_xpf_sum(const float *yk, const float *w, const unsigned *inv, float *y, unsigned H, unsigned k, unsigned n, unsigned acc) {
    size_t i = (size_t)blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= (size_t)n * H) return;
    unsigned t = i / H, j = i % H;
    float s = acc ? y[i] : 0.f;
    for (unsigned q = 0; q < k; q++) {
        unsigned p = inv[t * k + q];
        if (p != 0xffffffffu) s += w[t * k + q] * yk[(size_t)p * H + j];
    }
    y[i] = s;
}
