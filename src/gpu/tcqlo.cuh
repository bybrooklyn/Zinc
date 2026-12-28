// The low-rate row trellises (src/quant/quant_tcqlo.h) on CUDA. As tcq3r.cuh: a lane takes a row and 32 columns, a shift
// by a nibble is a step along the path, two rounds of swaps turn the four index planes into words of eight indices, and
// prmt looks the magnitudes up in two registers. A lane needs no other lane's state but the P word before its columns.
// Levels are w' = +-(mag + 0.5) - 0.5, so the zero point is -0.5 and the float terms equal the CPU's exactly.
#include "tcq4.cuh" // xePrmt

__device__ __forceinline__ unsigned xloSel(unsigned m, unsigned a, unsigned b) { return (a & m) | (b & ~m); }
// the path word before column 0: P[-1 - j] at bit 31 - 4 j
__device__ __forceinline__ unsigned xloStart(unsigned sc) {
    unsigned o = __brev(sc) >> 16 & 0xFFu; // state bit j at bit 7 - j, spread to bit 4 (7 - j) + 3
    o = (o | o << 12) & 0x000F000Fu;
    o = (o | o << 6) & 0x03030303u;
    return ((o | o << 3) & 0x11111111u) << 3;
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

// RATE: quant_tcqlo.h's. P: the unit's path word; u: its pick word (at 1.5 bits shifted to its half), h: at 2.5 bits the
// high pick word, shifted so; pp: the path word before it; w[2 k], w[2 k + 1]: the signed levels of columns
// 8 k .. 8 k + 3, 8 k + 4 .. 8 k + 7
template <int RATE>
__device__ __forceinline__ void xloDec(unsigned P, unsigned u, unsigned h, unsigned pp, unsigned *w) {
    const unsigned q = xloSel(0x11111111u, pp >> 3, P << 1); // the eight columns before each block's
    const unsigned E = 0x0F0F0F0Fu;                          // the even columns' nibbles
    unsigned S0, S1, S2, S3 = 0u, pos;                       // S: the magnitude's index, pos: the level is positive
    if (RATE == 0) {
        S0 = xloParity<0x1a4u>(P, q), S1 = xloParity<0x02eu>(P, q), S2 = xloParity<0x121u>(P, q);
        pos = u;
    } else if (RATE == 1) {
        S0 = xloParity<0x09cu>(P, q), S1 = xloParity<0x0eau>(P, q), S2 = xloParity<0x1f1u>(P, q);
        pos = xloSel(E, u, S2); // odd columns have no pick: S2 is the sign, and the index has two bits
    } else {
        S0 = xloParity<0x07au>(P, q), S1 = xloParity<0x0f4u>(P, q), S2 = xloParity<0x125u>(P, q);
        pos = xloSel(E, h, u);
        S3 = (u ^ ~h) & E;
    }
    // below zero the magnitudes run backwards
    S0 ^= ~pos, S1 ^= ~pos;
    S2 = RATE == 1 ? (S2 ^ ~u) & E : S2 ^ ~pos;
    const unsigned a0 = xloSel(0x55555555u, S0, S1 << 1), a1 = xloSel(0x55555555u, S0 >> 1, S1);
    const unsigned b0 = xloSel(0x55555555u, S2, S3 << 1), b1 = xloSel(0x55555555u, S2 >> 1, S3);
    const unsigned n[4] = { xloSel(0x33333333u, a0, b0 << 2), xloSel(0x33333333u, a1, b1 << 2), xloSel(0x33333333u, a0 >> 2, b0), xloSel(0x33333333u, a1 >> 2, b1) };
#pragma unroll
    for (int k = 0; k < 4; k++) {
        const unsigned s = xloSel(0x11111111u, pos >> k, 0x88888888u); // a nibble 8 or 9: the sign's byte of 0 or ones
#pragma unroll
        for (int j = 0; j < 2; j++) {
            const unsigned x = n[k] >> (16 * j);
            unsigned m;
            if (RATE == 0) m = xePrmt(0x241D0C07u, 0x7E554432u, x); // {7, 12, 29, 36}, {50, 68, 85, 126}
            else if (RATE == 1)
                m = (xePrmt(0x26181305u, 0x7E504736u, x) & 0x00FF00FFu)    // {5, 19, 24, 38}, {54, 71, 80, 126}
                    | (xePrmt(0x6936210Bu, 0x6936210Bu, x) & 0xFF00FF00u); // {11, 33, 54, 105}
            else // sixteen magnitudes as x3Dec: index bit 3 set gives 0 bytes, so the halves are looked up apart
                m = ((xePrmt(0x120A0802u, 0x271F1D16u, x) | xePrmt(0x4438352Cu, 0x7E615847u, x ^ 0x8888u)) & 0x00FF00FFu)
                    | (xePrmt(0x23150F03u, 0x6E4E3B2Cu, x) & 0xFF00FF00u); // {3, 15, 21, 35}, {44, 59, 78, 110}
            // magnitude mag means the level mag + 0.5 - 0.5 = mag, or -(mag + 0.5) - 0.5 = ~mag
            w[2 * k + j] = m ^ ~xePrmt(0x8000u, 0u, s >> (16 * j));
        }
    }
}

// Row tile rt (ng tiles of 128 columns, loaded CH ahead: ng is a multiple of it) of one matrix on np <= NP tokens.
// Lane 8 U + r: row r, columns 32 U .. 32 U + 31 of every tile. sA: a token's activations, 32 words a tile; sSc, sSum:
// their scale and sum per 64. (matvec_mix.cu's xmRun3, so it takes its place beside the other formats.)
template <int RATE, int CH, int NP>
__device__ __forceinline__ void xloRun(const unsigned char *tiles, const unsigned short *scales, unsigned ng, unsigned rt, unsigned np,
                                       const unsigned (*sA)[512], const float (*sSc)[32], const float (*sSum)[32], float *const *out) {
    constexpr unsigned TB = RATE == 1 ? 192u : RATE == 2 ? 320u : 256u;
    const unsigned lane = threadIdx.x & 31, r = lane & 7, U = lane >> 3;
    const unsigned *tb = (const unsigned *)(tiles + (size_t)rt * ng * TB) + r;
    const unsigned short *sb = scales + (size_t)rt * ng * 8 + r;
    struct { unsigned p, u, h, s; } cur[CH], nxt[CH];
#define XLO_LOAD(T, g0) \
    _Pragma("unroll") for (int i = 0; i < CH; i++) { \
        const unsigned *q = tb + (TB / 4) * ((g0) + i); \
        T[i].p = __ldcs(q + 8 * U), T[i].u = __ldcs(q + 8 * (4 + (RATE == 1 ? U >> 1 : U))), T[i].h = RATE == 2 ? __ldcs(q + 8 * (8 + (U >> 1))) : 0u, T[i].s = sb[8 * ((g0) + i)]; \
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
            xloDec<RATE>(cur[i].p, RATE == 1 && (U & 1) ? cur[i].u >> 4 : cur[i].u, (U & 1) ? cur[i].h >> 4 : cur[i].h, U ? up : xloStart(cur[i].s), w);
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
