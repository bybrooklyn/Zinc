// Routed experts in slots (xown_gpu.zig): chunks of memory anywhere, `per` slots of `stride` bytes in each. The
// table of chunks holds GPU addresses that the CPU wrote (a residency set keeps them mapped); a slot
// number is chunk * per + place, ~0 for none. The arithmetic is k_mx_sel's (experts.metal).
struct XsChunk {
    device const uchar *at;
};

// Where the chosen experts are: table = k_route's [n | sel], where [experts] = slot or -1. out: three lists of
// K slots: those there; the same again, which the CPU completes; and none, which the CPU makes the ones it read.
kernel void k_xs_find(device const uint *table [[buffer(0)]], device const int *where [[buffer(1)]], device uint *out [[buffer(2)]],
                      constant uint &K [[buffer(3)]], IDX) {
    uint i = bid.x * bdim.x + tid.x;
    if (i >= K) return;
    int s = i < table[0] ? where[table[1 + i]] : -1;
    uint v = s >= 0 ? uint(s) : ~0u;
    out[i] = v;
    out[K + i] = v;
    out[2 * K + i] = ~0u;
}

// k_mx_sel with place i's expert in slot[i] (~0: nothing to do): tiles od, scales os bytes into it
kernel void k_mx_slot(device const XsChunk *chunk [[buffer(0)]], device const uint *slot [[buffer(1)]], constant uint &per [[buffer(2)]],
                      constant ulong &stride [[buffer(3)]], constant uint &od [[buffer(4)]], constant uint &os [[buffer(5)]],
                      device const char *xq [[buffer(6)]], device const float *xs [[buffer(7)]], constant ulong &xstride [[buffer(8)]],
                      device float *out [[buffer(9)]], constant uint &rows [[buffer(10)]], constant uint &cols [[buffer(11)]],
                      constant uint &fmt [[buffer(12)]], IDX) {
    threadgroup half4 xh[MX_COLS / 4];
    threadgroup float2 sums[MX_COLS / 64];
    threadgroup float T[1024];
    uint i = bid.y, v = slot[i];
    if (v == ~0u) return;
    device const uchar *b = chunk[v / per].at + size_t(v % per) * stride;
    device const uchar *d = b + od;
    device const half4 *s = (device const half4 *)(b + os);
    device const char *a = xq + size_t(i) * xstride;
    device const float *as = xs + size_t(i) * (xstride / 64);
    device float *o = out + size_t(i) * rows;
    if (fmt == 2) mx_rows<2>(d, s, a, as, o, rows, cols, 256, 1.5f, xh, sums, T, bid.x, tid.x, bdim.x);
    else if (fmt == 3) mx_rows<3>(d, s, a, as, o, rows, cols, 384, 3.5f, xh, sums, T, bid.x, tid.x, bdim.x);
    else if (fmt == 4) mx_rows<4>(d, s, a, as, o, rows, cols, 512, 7.5f, xh, sums, T, bid.x, tid.x, bdim.x);
    else if (fmt == 8) mx_rows<8>(d, s, a, as, o, rows, cols, 1024, 127.f, xh, sums, T, bid.x, tid.x, bdim.x);
}
