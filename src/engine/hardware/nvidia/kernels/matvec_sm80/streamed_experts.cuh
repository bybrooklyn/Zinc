// A prompt's experts, streamed through the card.
// ---- prefill routed experts on sm_80+ int8 mma m16n8k32 + cp.async double buffering ----

#define XP80_TN 32
#define XP80_S 144

template <int S> __device__ __forceinline__ unsigned nib4_80(unsigned b, int h) {
    return (((b >> (4 * h)) & 0xFu) * (0x00204081u << S)) & (0x01010101u << S);
}

// FMT: the weights' format, 3 BP3, 4 Q4, 6 Q6 (a Q4 sub-tile of the low nibbles, then a BP2
// sub-tile of the high 2 bits: 768 B a tile; xmat.zig), 14 the 4-bit trellis (Q4's tiles)
template <int FMT, bool STRIDED>
__device__ __forceinline__ void xpTile80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                         const signed char *xq, const float *xs, const unsigned *order, unsigned k,
                                         float *out, unsigned rows, unsigned cols, size_t slot_stride) {
    const unsigned TB = (FMT == 14 ? 4 : FMT) * 128, NT = 8 * TB / 16;
    __shared__ __align__(16) unsigned char raw[2][8 * (FMT == 6 ? 768 : 512)];
    __shared__ __align__(16) signed char sW[64 * XP80_S];
    __shared__ __align__(16) signed char sX[2][XP80_TN * XP80_S];
    __shared__ unsigned sws[2][64]; // f16 scale as u16 in low bits (via cp.async or load)
    __shared__ float sxs[2][2 * XP80_TN];
    __shared__ unsigned srow[XP80_TN];
    uint4 it = work[blockIdx.y];
    unsigned tid = threadIdx.x, lane = tid & 31, wp = tid >> 5;
    unsigned ng = cols / 128, rt0 = blockIdx.x * 8;
    const unsigned char *m = w + (size_t)it.x * (STRIDED ? slot_stride : (size_t)(rows / 8) * ng * TB);
    const unsigned short *ms = STRIDED
        ? (const unsigned short *)((const unsigned char *)sc + (size_t)it.x * slot_stride)
        : sc + (size_t)it.x * rows * ng;
    if (tid < XP80_TN) srow[tid] = tid < it.z ? (order ? order[it.y + tid] / k : it.y + tid) : 0xffffffffu;
    __syncthreads();
    auto load = [&](unsigned g, int s) {
        if (tid < NT) {
            const unsigned char *src = m + ((size_t)(rt0 + tid / (TB / 16)) * ng + g) * TB + (tid % (TB / 16)) * 16;
            cpa16(raw[s] + tid * 16, src, true);
        }
        if (NT > 256 && tid + 256 < NT) {
            unsigned c = tid + 256;
            const unsigned char *src = m + ((size_t)(rt0 + c / (TB / 16)) * ng + g) * TB + (c % (TB / 16)) * 16;
            cpa16(raw[s] + c * 16, src, true);
        }
        unsigned t = tid >> 3;
        bool ok = srow[t] != 0xffffffffu;
        const signed char *xsrc = ok ? (xq + (size_t)srow[t] * cols + g * 128 + (tid & 7) * 16) : xq;
        cpa16(sX[s] + t * XP80_S + (tid & 7) * 16, xsrc, ok);
        if (tid < 64) {
            sws[s][tid] = ms[((size_t)(rt0 + (tid >> 3)) * ng + g) * 8 + (tid & 7)];
        } else if (tid < 64 + 2 * XP80_TN) {
            unsigned j = tid - 64;
            bool okx = srow[j >> 1] != 0xffffffffu;
            cpa4(&sxs[s][j], okx ? (xs + (size_t)srow[j >> 1] * (cols / 64) + g * 2 + (j & 1)) : xs, okx);
        }
    };
    float acc[2][4];
#pragma unroll
    for (int j = 0; j < 2; j++) acc[j][0] = acc[j][1] = acc[j][2] = acc[j][3] = 0.f;
    load(0, 0);
    cpaCommit();
    unsigned wr = (wp & 3) * 16, wt = (wp >> 2) * 16;
    unsigned la = ((lane & 7) + 8 * ((lane >> 3) & 1)) * XP80_S + 16 * (lane >> 4);
    unsigned lb = ((lane & 7) + 8 * (lane >> 4)) * XP80_S + 16 * ((lane >> 3) & 1);
    for (unsigned g = 0; g < ng; g++) {
        int s = g & 1;
        if (g + 1 < ng) load(g + 1, s ^ 1);
        cpaCommit();
        cpaWait<1>();
        __syncthreads();
#pragma unroll
        for (unsigned i = tid; i < 64 * 16; i += 256) {
            unsigned r = i >> 4, sc_i = i & 15, rt = r >> 3, rr = r & 7, lo, hi;
            if (FMT == 3) {
                const unsigned char *p = raw[s] + rt * 384 + sc_i * 24 + (rr >> 2) * 12 + (rr & 3);
                unsigned b0 = p[0], b1 = p[4], b2 = p[8];
                lo = ((nib4_80<1>(b0, 0) | nib4_80<2>(b1, 0) | nib4_80<3>(b2, 0)) + 0x79797979u) ^ 0x80808080u;
                hi = ((nib4_80<1>(b0, 1) | nib4_80<2>(b1, 1) | nib4_80<3>(b2, 1)) + 0x79797979u) ^ 0x80808080u;
            } else if (FMT == 6) { // 2c - 63: the low nibbles as Q4, bits 4 and 5 from the BP2 planes
                const unsigned char *t = raw[s] + rt * 768;
                unsigned v = *(const unsigned *)(t + sc_i * 32 + rr * 4);
                unsigned a = v & 0x0F0F0F0Fu, b = (v >> 4) & 0x0F0F0F0Fu;
                const unsigned char *p = t + 512 + sc_i * 16 + (rr >> 2) * 8 + (rr & 3);
                unsigned b0 = p[0], b1 = p[4];
                unsigned c0 = __byte_perm(a, b, 0x5140) | nib4_80<4>(b0, 0) | nib4_80<5>(b1, 0);
                unsigned c1 = __byte_perm(a, b, 0x7362) | nib4_80<4>(b0, 1) | nib4_80<5>(b1, 1);
                lo = ((c0 << 1) + 0x41414141u) ^ 0x80808080u;
                hi = ((c1 << 1) + 0x41414141u) ^ 0x80808080u;
            } else if (FMT == 14) { // the step before comes from the same tile, cyclic
                const unsigned *v = (const unsigned *)(raw[s] + rt * 512 + rr * 4);
                xeTcq4Dec(v[sc_i * 8], v[((sc_i + 15) & 15) * 8], lo, hi);
            } else {
                unsigned v = *(const unsigned *)(raw[s] + rt * 512 + sc_i * 32 + rr * 4);
                unsigned a = v & 0x0F0F0F0Fu, b = (v >> 4) & 0x0F0F0F0Fu;
                lo = ((__byte_perm(a, b, 0x5140) << 1) + 0x71717171u) ^ 0x80808080u;
                hi = ((__byte_perm(a, b, 0x7362) << 1) + 0x71717171u) ^ 0x80808080u;
            }
            *(uint2 *)(sW + r * XP80_S + sc_i * 8) = make_uint2(lo, hi);
        }
        __syncthreads();
        float ws0 = (FMT == 14 ? 1.f : 0.5f) * __half2float(__ushort_as_half((unsigned short)sws[s][wr + (lane >> 2)]));
        float ws1 = (FMT == 14 ? 1.f : 0.5f) * __half2float(__ushort_as_half((unsigned short)sws[s][wr + 8 + (lane >> 2)]));
#pragma unroll
        for (int h = 0; h < 2; h++) {
            int ci[2][4] = {};
#pragma unroll
            for (int kk = 0; kk < 2; kk++) {
                unsigned fa[4], fb[4];
                ldsm4(fa, sW + wr * XP80_S + h * 64 + kk * 32 + la);
                ldsm4(fb, sX[s] + wt * XP80_S + h * 64 + kk * 32 + lb);
                mma16832(ci[0], fa, fb[0], fb[1]);
                mma16832(ci[1], fa, fb[2], fb[3]);
            }
#pragma unroll
            for (int j = 0; j < 2; j++) {
                float x0 = sxs[s][(wt + 8 * j + 2 * (lane & 3)) * 2 + h];
                float x1 = sxs[s][(wt + 8 * j + 2 * (lane & 3) + 1) * 2 + h];
                acc[j][0] += i2f(ci[j][0]) * ws0 * x0;
                acc[j][1] += i2f(ci[j][1]) * ws0 * x1;
                acc[j][2] += i2f(ci[j][2]) * ws1 * x0;
                acc[j][3] += i2f(ci[j][3]) * ws1 * x1;
            }
        }
        __syncthreads();
    }
#pragma unroll
    for (int j = 0; j < 2; j++)
#pragma unroll
        for (int e = 0; e < 4; e++) {
            unsigned t = wt + 8 * j + 2 * (lane & 3) + (e & 1);
            unsigned row = blockIdx.x * 64 + wr + (lane >> 2) + 8 * (e >> 1);
            if (t < it.z) out[(size_t)(it.y + t) * rows + row] = acc[j][e];
        }
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_gu_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                const signed char *xq, const float *xs, const unsigned *order,
                                                                unsigned k, float *out, unsigned rows, unsigned cols) {
    xpTile80<3, false>(w, sc, work, xq, xs, order, k, out, rows, cols, 0);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_dn_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                const signed char *xq, const float *xs, float *out,
                                                                unsigned rows, unsigned cols) {
    xpTile80<4, false>(w, sc, work, xq, xs, nullptr, 1, out, rows, cols, 0);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_gu_res_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                    const signed char *xq, const float *xs, const unsigned *order,
                                                                    unsigned k, float *out, unsigned rows, unsigned cols,
                                                                    unsigned long long slot_stride) {
    xpTile80<3, true>(w, sc, work, xq, xs, order, k, out, rows, cols, (size_t)slot_stride);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_dn_res_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                    const signed char *xq, const float *xs, float *out,
                                                                    unsigned rows, unsigned cols, unsigned long long slot_stride) {
    xpTile80<4, true>(w, sc, work, xq, xs, nullptr, 1, out, rows, cols, (size_t)slot_stride);
}

// gate_up as Q4 (gu4) or Q6 (gu6), down as Q6 (dn6); down Q4 is k_xpf_dn_tc80
extern "C" __global__ void __launch_bounds__(256) k_xpf_gu4_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                 const signed char *xq, const float *xs, const unsigned *order,
                                                                 unsigned k, float *out, unsigned rows, unsigned cols) {
    xpTile80<4, false>(w, sc, work, xq, xs, order, k, out, rows, cols, 0);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_gu4_res_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                     const signed char *xq, const float *xs, const unsigned *order,
                                                                     unsigned k, float *out, unsigned rows, unsigned cols,
                                                                     unsigned long long slot_stride) {
    xpTile80<4, true>(w, sc, work, xq, xs, order, k, out, rows, cols, (size_t)slot_stride);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_gu6_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                 const signed char *xq, const float *xs, const unsigned *order,
                                                                 unsigned k, float *out, unsigned rows, unsigned cols) {
    xpTile80<6, false>(w, sc, work, xq, xs, order, k, out, rows, cols, 0);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_gu6_res_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                     const signed char *xq, const float *xs, const unsigned *order,
                                                                     unsigned k, float *out, unsigned rows, unsigned cols,
                                                                     unsigned long long slot_stride) {
    xpTile80<6, true>(w, sc, work, xq, xs, order, k, out, rows, cols, (size_t)slot_stride);
}


extern "C" __global__ void __launch_bounds__(256) k_xpf_dn6_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                 const signed char *xq, const float *xs, float *out,
                                                                 unsigned rows, unsigned cols) {
    xpTile80<6, false>(w, sc, work, xq, xs, nullptr, 1, out, rows, cols, 0);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_dn6_res_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                     const signed char *xq, const float *xs, float *out,
                                                                     unsigned rows, unsigned cols, unsigned long long slot_stride) {
    xpTile80<6, true>(w, sc, work, xq, xs, nullptr, 1, out, rows, cols, (size_t)slot_stride);
}

// both as the 4-bit trellis
extern "C" __global__ void __launch_bounds__(256) k_xpf_gu14_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                 const signed char *xq, const float *xs, const unsigned *order,
                                                                 unsigned k, float *out, unsigned rows, unsigned cols) {
    xpTile80<14, false>(w, sc, work, xq, xs, order, k, out, rows, cols, 0);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_gu14_res_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                     const signed char *xq, const float *xs, const unsigned *order,
                                                                     unsigned k, float *out, unsigned rows, unsigned cols,
                                                                     unsigned long long slot_stride) {
    xpTile80<14, true>(w, sc, work, xq, xs, order, k, out, rows, cols, (size_t)slot_stride);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_dn14_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                 const signed char *xq, const float *xs, float *out,
                                                                 unsigned rows, unsigned cols) {
    xpTile80<14, false>(w, sc, work, xq, xs, nullptr, 1, out, rows, cols, 0);
}

extern "C" __global__ void __launch_bounds__(256) k_xpf_dn14_res_tc80(const unsigned char *w, const unsigned short *sc, const uint4 *work,
                                                                     const signed char *xq, const float *xs, float *out,
                                                                     unsigned rows, unsigned cols, unsigned long long slot_stride) {
    xpTile80<14, true>(w, sc, work, xq, xs, nullptr, 1, out, rows, cols, (size_t)slot_stride);
}
