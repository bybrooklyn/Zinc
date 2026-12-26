// The row trellises of experts to signed levels, as tcq3r.cuh and tcq4.cuh (for mix.comp and prefill.comp).
// CUDA looks a level up with prmt; here two columns' levels come from a table a workgroup makes of its format.
shared uint lut[256]; // [index of column a | index of column b << 4]: their magnitudes, a byte each
const uint MAG3[4] = uint[4](0x0F0A0601u, 0x221D1813u, 0x3B332D27u, 0x795E4E43u);
const uint MAG4[4] = uint[4](0x110C0702u, 0x26211B16u, 0x423A322Cu, 0x7F68584Cu);
void makeLut(uint fmt) {
    for (uint i = TID.x; i < 256u; i += BDIM.x) {
        uint a = i & 15u, b = i >> 4;
        uint wa = fmt == 13u ? MAG3[a >> 2] : MAG4[a >> 2], wb = fmt == 13u ? MAG3[b >> 2] : MAG4[b >> 2];
        lut[i] = bitfieldExtract(wa, int(a & 3u) * 8, 8) | bitfieldExtract(wb, int(b & 3u) * 8, 8) << 8;
    }
}
// four nibbles (the low half of n) to four magnitudes; the low bit of four nibbles to four bytes of ones
uint mags(uint n) { return lut[n & 255u] | lut[(n >> 8) & 255u] << 16; }
uint signs(uint g) {
    uint y = (g & 0x11u) | (g & 0x1100u) << 8;
    y = (y | y << 4) & 0x01010101u;
    return (y << 8) - y;
}
uint fshl(uint lo, uint hi, int s) { return hi << s | lo >> (32 - s); }
uint sel3(uint m, uint a, uint b) { return (a & m) | (b & ~m); }

// tcq4: v: 8 weights of a row (nibble k = column k), pv: the 8 before; a, b: signed levels of columns 0-3 and 4-7
void dec4(uint v, uint pv, out uint a, out uint b) {
    const uint one = 0x11111111u;
    uint h1 = (v ^ fshl(pv, v, 8) ^ fshl(pv, v, 12) ^ fshl(pv, v, 20)) & one, h0 = fshl(pv, v, 24) & one;
    uint ng = ~(v >> 3) & one; // the negative half: index bits flip
    uint n = (((v << 1) & 0x44444444u) | h1 << 1 | h0 | (v << 1 & 0x88888888u)) ^ (ng << 4) - ng;
    uint sa = signs(ng), sb = signs(ng >> 16);
    a = (mags(n) ^ sa) + (sa & 0x01010101u); // (levels are 2..127: no carry between bytes)
    b = (mags(n >> 16) ^ sb) + (sb & 0x01010101u);
}

// tcq3r's path word before column 0, out of a row's scale; the scale itself
uint start3(uint sc) {
    uint s = sc >> 15 | (sc & 31u) << 1, lo = s & 7u, hi = s >> 3;
    return (((lo | lo << 3 | lo << 6) & 0x111u) | ((hi | hi << 3 | hi << 6) & 0x111u) << 12) << 11;
}
// P, N, B: 32 columns' words, pp: the path word before; w[2 k], w[2 k + 1]: levels w' = +-(mag + 0.5) - 0.5 of
// columns 8 k .. 8 k + 3, 8 k + 4 .. 8 k + 7
void dec3(uint P, uint N, uint B, uint pp, out uint w[8]) {
    uint q = sel3(0x11111111u, pp >> 3, P << 1), s0 = fshl(q, P, 12) ^ N;
    uint s1 = s0 ^ fshl(q, P, 4) ^ fshl(q, P, 8) ^ fshl(q, P, 20), s2 = s0 ^ P ^ fshl(q, P, 24);
    uint a0 = sel3(0x55555555u, s0, s1 << 1), a1 = sel3(0x55555555u, s0 >> 1, s1);
    uint b0 = sel3(0x55555555u, s2, B << 1), b1 = sel3(0x55555555u, s2 >> 1, B);
    uint n[4] = uint[4](sel3(0x33333333u, a0, b0 << 2), sel3(0x33333333u, a1, b1 << 2), sel3(0x33333333u, a0 >> 2, b0), sel3(0x33333333u, a1 >> 2, b1));
    [[unroll]] for (int k = 0; k < 4; k++) {
        uint g = (N >> k) & 0x11111111u;
        w[2 * k] = mags(n[k]) ^ signs(g);
        w[2 * k + 1] = mags(n[k] >> 16) ^ signs(g >> 16);
    }
}
