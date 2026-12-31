// The 3-bit row trellis (F 13, src/model_files/quantization/formats/quant_tcq3r.h) to signed levels w' = +-(mag + 0.5) - 0.5, so its zero point is
// -0.5 and the float terms equal the CPU's (code - 127.5) ones exactly. One call takes 32 columns of a row: three words,
// whose nibbles hold columns j, j + 8, j + 16, j + 24, so a step along the path is a funnel shift by a nibble, and two
// rounds of swaps turn the four index planes into four words of eight indices. The 16 magnitudes sit in four registers
// that prmt indexes: an index bit 3 that is set gives 0 bytes (its sign mode, magnitudes are below 128), so the two halves
// of the table are looked up apart and or-ed.
#include "tcq4.cuh" // xePrmt

// P[-6] .. P[-1] out of a row's scale u16 as the path word before column 0: nibbles 2 .. 7, lane 3
__device__ __forceinline__ unsigned x3Start(unsigned sc) {
    unsigned s = (sc >> 15) | (sc & 31u) << 1, lo = s & 7u, hi = s >> 3;
    return (((lo | lo << 3 | lo << 6) & 0x111u) | ((hi | hi << 3 | hi << 6) & 0x111u) << 12) << 11;
}
__device__ __forceinline__ float x3Scale(unsigned sc) { return __half2float(__ushort_as_half((unsigned short)(sc & 0x7FE0u))); }

__device__ __forceinline__ unsigned x3Sel(unsigned m, unsigned a, unsigned b) { return (a & m) | (b & ~m); }

// P, N, B: the unit's words, pp: the path word before it; w[2 k], w[2 k + 1]: columns 8 k .. 8 k + 3, 8 k + 4 .. 8 k + 7
__device__ __forceinline__ void x3Dec(unsigned P, unsigned N, unsigned B, unsigned pp, unsigned *w) {
    const unsigned q = x3Sel(0x11111111u, pp >> 3, P << 1); // the eight columns before each block's
    const unsigned s0 = __funnelshift_l(q, P, 12) ^ N;      // the group, turned over for negative levels
    const unsigned s1 = s0 ^ __funnelshift_l(q, P, 4) ^ __funnelshift_l(q, P, 8) ^ __funnelshift_l(q, P, 20);
    const unsigned s2 = s0 ^ P ^ __funnelshift_l(q, P, 24);
    const unsigned a0 = x3Sel(0x55555555u, s0, s1 << 1), a1 = x3Sel(0x55555555u, s0 >> 1, s1);
    const unsigned b0 = x3Sel(0x55555555u, s2, B << 1), b1 = x3Sel(0x55555555u, s2 >> 1, B);
    const unsigned n[4] = { x3Sel(0x33333333u, a0, b0 << 2), x3Sel(0x33333333u, a1, b1 << 2), x3Sel(0x33333333u, a0 >> 2, b0), x3Sel(0x33333333u, a1 >> 2, b1) };
#pragma unroll
    for (int k = 0; k < 4; k++) {
        const unsigned m = n[k] ^ 0x88888888u, g = x3Sel(0x11111111u, N >> k, 0x88888888u);
#pragma unroll
        for (int h = 0; h < 2; h++) {
            const int sh = 16 * h;
            const unsigned v = xePrmt(0x0F0A0601u, 0x221D1813u, n[k] >> sh) | xePrmt(0x3B332D27u, 0x795E4E43u, m >> sh);
            w[2 * k + h] = v ^ xePrmt(0x8000u, 0u, g >> sh); // a sign nibble 9 is a byte of ones
        }
    }
}
