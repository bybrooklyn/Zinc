// Routed experts wherever they lie (xgpu.zig): an expert is four addresses, its gate_up tiles and scales and its
// down tiles and scales, that the CPU wrote (a residency set keeps the memory mapped); all zero: not here.
// The arithmetic is k_mx_sel's (experts.metal).
struct XlExpert {
    device const uchar *at[4];
};

// Where the chosen experts are: table = k_route's [n | sel], where [experts], out: three lists of K experts:
// those there; the same again, which the CPU completes; and none, which the CPU makes the ones it read.
// grid.y = rows, a table and three lists each
kernel void k_xl_find(device const uint *table [[buffer(0)]], device const uint4 *where [[buffer(1)]], device uint4 *out [[buffer(2)]],
                      constant uint &K [[buffer(3)]], IDX) {
    uint i = bid.x * bdim.x + tid.x;
    if (i >= K) return;
    table += size_t(bid.y) * (1 + K);
    out += size_t(bid.y) * 6 * K;
    uint4 a = uint4(0u), b = uint4(0u);
    if (i < table[0]) {
        a = where[2 * table[1 + i]];
        b = where[2 * table[1 + i] + 1];
    }
    out[2 * i] = a;
    out[2 * i + 1] = b;
    out[2 * (K + i)] = a;
    out[2 * (K + i) + 1] = b;
    out[2 * (2 * K + i)] = uint4(0u);
    out[2 * (2 * K + i) + 1] = uint4(0u);
}

// k_mx_sel with place i's expert from a list (not here: nothing to do); down: its second half. `share` places after
// each other take one input: a token's experts its x, and each its own activations (1).
// grid.z = rows: their lists lie three apart, inputs and outputs one after another
kernel void k_xl_mx(device const XlExpert *list [[buffer(0)]], constant uint &down [[buffer(1)]], device const char *xq [[buffer(2)]],
                    device const float *xs [[buffer(3)]], constant ulong &xstride [[buffer(4)]], device float *out [[buffer(5)]],
                    constant uint &rows [[buffer(6)]], constant uint &cols [[buffer(7)]], constant uint &fmt [[buffer(8)]],
                    constant uint &share [[buffer(9)]], IDX) {
    threadgroup half4 xh[MX_COLS / 4];
    threadgroup float2 sums[MX_COLS / 64];
    threadgroup float T[1024];
    uint i = bid.z * gdim.y + bid.y;
    list += size_t(bid.z) * 3 * gdim.y + bid.y;
    device const uchar *d = list->at[2 * down];
    if (!d) return;
    device const half4 *s = (device const half4 *)list->at[2 * down + 1];
    device const char *a = xq + size_t(i / share) * xstride;
    device const float *as = xs + size_t(i / share) * (xstride / 64);
    device float *o = out + size_t(i) * rows;
    if (fmt == 2) mx_rows<2>(d, s, a, as, o, rows, cols, 256, 1.5f, xh, sums, T, bid.x, tid.x, bdim.x);
    else if (fmt == 3) mx_rows<3>(d, s, a, as, o, rows, cols, 384, 3.5f, xh, sums, T, bid.x, tid.x, bdim.x);
    else if (fmt == 4) mx_rows<4>(d, s, a, as, o, rows, cols, 512, 7.5f, xh, sums, T, bid.x, tid.x, bdim.x);
    else if (fmt == 8) mx_rows<8>(d, s, a, as, o, rows, cols, 1024, 127.f, xh, sums, T, bid.x, tid.x, bdim.x);
}
