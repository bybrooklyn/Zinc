
// ZINC_METAL_PROF's yardstick: the same arithmetic after every token, no memory but one word at the end, so its
// time says how fast the GPU's clock runs.
kernel void k_prof_clock(device float *out [[buffer(0)]], constant uint &n [[buffer(1)]], IDX) {
    float a = float(tid.x) * 1e-3f, b = float(bid.x) * 1e-3f;
    for (uint i = 0; i < n; i++) {
        a = fma(a, 0.999f, b);
        b = fma(b, 0.998f, a * 1e-3f);
    }
    if (bid.x == 0 && tid.x == 0) out[0] = a + b;
}
