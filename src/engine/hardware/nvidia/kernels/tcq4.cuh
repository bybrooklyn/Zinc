#pragma once
// The 4-bit trellis (F 14, src/model_files/quantization/formats/quant_tcq4.h) in Q4's tiles, to signed levels: zp is 0 and the integer dots equal
// the CPU's (dot - 128 sum) exactly. No table in memory: level index k (5 bits) is -level[k ^ 31], and the 16 positive
// levels sit in four registers that prmt indexes, 4 columns at a time.
__device__ __forceinline__ unsigned xePrmt(unsigned a, unsigned b, unsigned sel) {
    unsigned r;
    asm("prmt.b32 %0, %1, %2, %3;" : "=r"(r) : "r"(a), "r"(b), "r"(sel));
    return r;
}
// sel: 4 nibbles (index bits 0-2), hi and neg: 4 nibbles of 8 (bit clear) or 9 (bit set): prmt's sign mode spreads them
__device__ __forceinline__ unsigned xeTcq4Four(unsigned sel, unsigned hi, unsigned neg) {
    unsigned lo8 = xePrmt(0x110C0702u, 0x26211B16u, sel), hi8 = xePrmt(0x423A322Cu, 0x7F68584Cu, sel);
    unsigned mh = xePrmt(0x8000u, 0u, hi), mn = xePrmt(0x8000u, 0u, neg);
    unsigned m = (lo8 & ~mh) | (hi8 & mh);
    return (m ^ mn) + (mn & 0x01010101u); // levels are 2..127: no carry between bytes
}
// v: 8 weights of a row (nibble k = column k), pv: the 8 before; a, b: columns 0-3 and 4-7
__device__ __forceinline__ void xeTcq4Dec(unsigned v, unsigned pv, unsigned &a, unsigned &b) {
    const unsigned one = 0x11111111u;
    unsigned h1 = (v ^ __funnelshift_l(pv, v, 8) ^ __funnelshift_l(pv, v, 12) ^ __funnelshift_l(pv, v, 20)) & one;
    unsigned h0 = __funnelshift_l(pv, v, 24) & one;
    unsigned ng = ~(v >> 3) & one;                                   // the negative half: index bits flip
    unsigned sel = (((v << 1) & 0x44444444u) | h1 << 1 | h0) ^ (ng * 7u);
    unsigned hi = (((v >> 2) & one) ^ ng) | 0x88888888u;
    ng |= 0x88888888u;
    a = xeTcq4Four(sel, hi, ng);
    b = xeTcq4Four(sel >> 16, hi >> 16, ng >> 16);
}
