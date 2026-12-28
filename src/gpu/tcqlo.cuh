// The low-rate row trellises (src/quant/quant_tcqlo.h) on CUDA. As tcq3r.cuh: a lane takes a row and 32 columns, a shift
// by a nibble is a step along the path, two rounds of swaps turn the four index planes into words of eight indices, and
// prmt looks the magnitudes up in two registers. A lane needs no other lane's state but the P word before its columns.
// Levels are w' = +-(mag + 0.5) - 0.5, so the zero point is -0.5 and the float terms equal the CPU's exactly.
#include "tcq4.cuh" // xePrmt

__device__ __forceinline__ unsigned xloSel(unsigned m, unsigned a, unsigned b) { return (a & m) | (b & ~m); }
// the path word before column 0: P[-1 - j] at bit 31 - 4 j
__device__ __forceinline__ unsigned xloStart(unsigned sc) {
    unsigned o = 0;
#pragma unroll
    for (int j = 0; j < 8; j++) o |= (sc >> (8 + j) & 1u) << (31 - 4 * j);
    return o;
}
__device__ __forceinline__ float xloScale(unsigned sc) { return __half2float(__ushort_as_half((unsigned short)((sc & 0xFFu) << 7))); }

template <unsigned TAP>
__device__ __forceinline__ unsigned xloParity(unsigned P, unsigned q) {
    unsigned s = (TAP & 1u) ? P : 0u;
#pragma unroll
    for (int j = 1; j < 8; j++)
        if (TAP >> j & 1u) s ^= __funnelshift_l(q, P, 4 * j);
    return (TAP >> 8 & 1u) ? s ^ q : s;
}

// R15: the 1.5-bit rate. P: the unit's path word, u: its pick word (at 1.5 bits already shifted to its half), pp: the
// path word before it; w[2 k], w[2 k + 1]: the signed levels of columns 8 k .. 8 k + 3, 8 k + 4 .. 8 k + 7
template <bool R15>
__device__ __forceinline__ void xloDec(unsigned P, unsigned u, unsigned pp, unsigned *w) {
    const unsigned q = xloSel(0x11111111u, pp >> 3, P << 1); // the eight columns before each block's
    unsigned S0, S1, S2, pos;
    if (!R15) {
        S0 = xloParity<0x1a4u>(P, q) ^ ~u, S1 = xloParity<0x02eu>(P, q) ^ ~u, S2 = xloParity<0x121u>(P, q) ^ ~u;
        pos = u;
    } else {
        const unsigned E = 0x0F0F0F0Fu; // the even columns' nibbles
        S0 = xloParity<0x09cu>(P, q), S1 = xloParity<0x0eau>(P, q), S2 = xloParity<0x1f1u>(P, q);
        pos = xloSel(E, u, S2);
        const unsigned fe = ~u & E, flip = fe | (~S2 & ~E);
        S0 ^= flip, S1 ^= flip, S2 = (S2 ^ fe) & E;
    }
    const unsigned a0 = xloSel(0x55555555u, S0, S1 << 1), a1 = xloSel(0x55555555u, S0 >> 1, S1);
    const unsigned b0 = xloSel(0x55555555u, S2, pos << 1), b1 = xloSel(0x55555555u, S2 >> 1, pos);
    const unsigned n[4] = { xloSel(0x33333333u, a0, b0 << 2), xloSel(0x33333333u, a1, b1 << 2), xloSel(0x33333333u, a0 >> 2, b0), xloSel(0x33333333u, a1 >> 2, b1) };
#pragma unroll
    for (int k = 0; k < 4; k++) {
#pragma unroll
        for (int h = 0; h < 2; h++) {
            const unsigned x = n[k] >> (16 * h), idx = x & 0x7777u;
            unsigned m;
            if (!R15) m = xePrmt(0x241D0C07u, 0x7E554432u, idx); // {7, 12, 29, 36}, {50, 68, 85, 126}
            else m = (xePrmt(0x26181305u, 0x7E504736u, idx) & 0x00FF00FFu)    // {5, 19, 24, 38}, {54, 71, 80, 126}
                     | (xePrmt(0x6936210Bu, 0x6936210Bu, idx) & 0xFF00FF00u); // {11, 33, 54, 105}
            // magnitude mag means the level mag + 0.5 - 0.5 = mag, or -(mag + 0.5) - 0.5 = ~mag
            const unsigned neg = xePrmt(0x8000u, 0u, ((x >> 3) & 0x1111u) | 0x8888u); // a nibble 8: 0, 9: ones
            w[2 * k + h] = m ^ (neg ^ 0xFFFFFFFFu);
        }
    }
}

// Row tile rt (ng tiles of 128 columns, loaded CH ahead: ng is a multiple of it) of one matrix on np <= NP tokens.
// Lane 8 U + r: row r, columns 32 U .. 32 U + 31 of every tile. sA: a token's activations, 32 words a tile; sSc, sSum:
// their scale and sum per 64. (matvec_mix.cu's xmRun3, so it takes its place beside the other formats.)
template <bool R15, int CH, int NP>
__device__ __forceinline__ void xloRun(const unsigned char *tiles, const unsigned short *scales, unsigned ng, unsigned rt, unsigned np,
                                       const unsigned (*sA)[512], const float (*sSc)[32], const float (*sSum)[32], float *const *out) {
    constexpr unsigned TB = R15 ? 192u : 256u;
    const unsigned lane = threadIdx.x & 31, r = lane & 7, U = lane >> 3;
    const unsigned *tb = (const unsigned *)(tiles + (size_t)rt * ng * TB) + r;
    const unsigned short *sb = scales + (size_t)rt * ng * 8 + r;
    struct { unsigned p, u, s; } cur[CH], nxt[CH];
#define XLO_LOAD(T, g0) \
    _Pragma("unroll") for (int i = 0; i < CH; i++) { \
        const unsigned *q = tb + (TB / 4) * ((g0) + i); \
        T[i].p = __ldcs(q + 8 * U), T[i].u = __ldcs(q + 8 * (4 + (R15 ? U >> 1 : U))), T[i].s = sb[8 * ((g0) + i)]; \
    }
    XLO_LOAD(cur, 0)
    float acc[NP] = {};
    for (unsigned g0 = 0; g0 < ng; g0 += CH) {
        const bool more = g0 + CH < ng;
        if (more) XLO_LOAD(nxt, g0 + CH)
#pragma unroll
        for (int i = 0; i < CH; i++) {
            const unsigned g = g0 + i;
            const unsigned up = __shfl_sync(0xffffffffu, cur[i].p, (lane + 24) & 31);
            unsigned w[8];
            xloDec<R15>(cur[i].p, R15 && (U & 1) ? cur[i].u >> 4 : cur[i].u, U ? up : xloStart(cur[i].s), w);
            const float ws = xloScale(cur[i].s);
            const unsigned t = 2 * g + (U >> 1);
#pragma unroll
            for (int v = 0; v < NP; v++) {
                if ((unsigned)v >= np) continue;
                const uint4 *a = (const uint4 *)&sA[v][32 * g + 8 * U];
                const uint4 a0 = a[0], a1 = a[1];
                int d = __dp4a((int)w[0], (int)a0.x, 0);
                d = __dp4a((int)w[1], (int)a0.y, d), d = __dp4a((int)w[2], (int)a0.z, d), d = __dp4a((int)w[3], (int)a0.w, d);
                d = __dp4a((int)w[4], (int)a1.x, d), d = __dp4a((int)w[5], (int)a1.y, d), d = __dp4a((int)w[6], (int)a1.z, d), d = __dp4a((int)w[7], (int)a1.w, d);
                d += __shfl_xor_sync(0xffffffffu, d, 8);
                acc[v] = __fadd_rn(acc[v], __fmul_rn(__fmul_rn(sSc[v][t], ws), __fsub_rn(__int2float_rn(d), __fmul_rn(-0.5f, sSum[v][t]))));
            }
        }
        if (more)
#pragma unroll
            for (int i = 0; i < CH; i++) cur[i] = nxt[i];
    }
#undef XLO_LOAD
#pragma unroll
    for (int v = 0; v < NP; v++) {
        if ((unsigned)v >= np) continue;
        const float o = __shfl_xor_sync(0xffffffffu, acc[v], 16);
        if (lane < 8) out[v][rt * 8 + r] = __fadd_rn(acc[v], o);
    }
}
