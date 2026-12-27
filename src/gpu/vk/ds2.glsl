// What DSpine2's kernels share. Seven rows (the anchor and six slots) of 2048.
#define DS2_B 7u
#define DS2_H 2048u
#define DS2_LIST 2052u // target positions a layer reads at most, and one
#define NEG_INF uintBitsToFloat(0xff800000u)
#define F32_AT(p, i) F32((p) + uint64_t(i) * 4).v[0]
#define U32_AT(p, i) U32((p) + uint64_t(i) * 4).v[0]
#define U16_AT(p, i) U16((p) + uint64_t(i) * 2).v[0]

// Sum and max over the workgroup (whole warps, at most 32), the warps' sums added in order.
shared float ds2_part[32];
float ds2Sum(float v) {
    v = warpSum(v);
    if ((TID.x & 31u) == 0u) ds2_part[TID.x / 32u] = v;
    barrier();
    float s = 0.f;
    for (uint w = 0u; w < BDIM.x / 32u; w++) s += ds2_part[w];
    barrier();
    return s;
}
float ds2Max(float v) {
    v = warpMax(v);
    if ((TID.x & 31u) == 0u) ds2_part[TID.x / 32u] = v;
    barrier();
    float s = ds2_part[0];
    for (uint w = 1u; w < BDIM.x / 32u; w++) s = max(s, ds2_part[w]);
    barrier();
    return s;
}
