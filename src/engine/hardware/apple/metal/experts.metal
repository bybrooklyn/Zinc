// Routed experts straight from the experts file's tiles (BP2, BP3, Q4, Q8: 8 rows x 128, an
// f16 scale a row and group), bit for bit the CPU's (moe.expertBp, the gemv oracles): int8
// activations rounded half away with a scale per 64, one integer dot per 64 columns, then
// (as ws)(dot - zp sum) folded in group order into two sums. As xexact.cuh, but the matrices
// are read where the file is mapped: there is no VRAM copy on unified memory.

// ---- the matrices ----
// Dots without integer multiplies or conversions, which run at a fraction of the float rate:
// a code c OR'd into the bits of the half 1024.0 is 1024 + c, a nibble at bits 4-7 is
// 1024 + 16 c, two columns a 32-bit operation. A term's sums stay below 2^24, so the float
// multiply-adds are exact, and 1024 times the activations' sum comes off at the end.

#define MX_ONE 0x64006400u // two halves of 1024.0
#define MX_LO(u) as_type<half4>(ushort4(u))
#define MX_HI(u) as_type<half4>(ushort4((u) >> 16))

static inline float mx_dot(half4 c, float4 x, float acc) {
    acc = fma(float(c.x), x.x, acc);
    acc = fma(float(c.y), x.y, acc);
    acc = fma(float(c.z), x.z, acc);
    return fma(float(c.w), x.w, acc);
}
static inline float4 mx_mac(half4 c, float x, float4 acc) { return fma(float4(c), float4(x), acc); }

// Columns whose codes land in lo (1024 + c); the others land in hi (1024 + 16 c).
template <uint F> static inline bool mx_in_lo(uint col) { return F == 8 || (F == 4 ? (col & 1) == 0 : (col & 4) == 0); }

// step s (8 columns, activations xa xb) of rows 0-3 of half hr of tile t
template <uint F> static inline void mx_step(device const uchar *t, uint s, uint hr, float4 xa, float4 xb, thread float4 &lo, thread float4 &hi) {
    const uint n0 = 0x000F000Fu, n1 = 0x00F000F0u;
    if (F == 8) { // a byte a code
        const uint b0 = 0x00FF00FFu;
        uint4 v = *(device const uint4 *)(t + 64 * s + 32 * hr), u = *(device const uint4 *)(t + 64 * s + 32 * hr + 16);
        // rows in pairs: v = (row 0: columns 0-3, 4-7; row 1: ...), even columns then odd
        uint4 e = (v & b0) | MX_ONE, o = ((v >> 8) & b0) | MX_ONE, e2 = (u & b0) | MX_ONE, o2 = ((u >> 8) & b0) | MX_ONE;
        half4 el = MX_LO(e), eh = MX_HI(e), ol = MX_LO(o), oh = MX_HI(o), e2l = MX_LO(e2), e2h = MX_HI(e2), o2l = MX_LO(o2), o2h = MX_HI(o2);
        lo.x = mx_dot(half4(el.y, ol.y, eh.y, oh.y), xb, mx_dot(half4(el.x, ol.x, eh.x, oh.x), xa, lo.x));
        lo.y = mx_dot(half4(el.w, ol.w, eh.w, oh.w), xb, mx_dot(half4(el.z, ol.z, eh.z, oh.z), xa, lo.y));
        lo.z = mx_dot(half4(e2l.y, o2l.y, e2h.y, o2h.y), xb, mx_dot(half4(e2l.x, o2l.x, e2h.x, o2h.x), xa, lo.z));
        lo.w = mx_dot(half4(e2l.w, o2l.w, e2h.w, o2h.w), xb, mx_dot(half4(e2l.z, o2l.z, e2h.z, o2h.z), xa, lo.w));
    } else if (F == 4) { // nibble k of a row's word is column k: even columns in lo, odd in hi
        uint4 v = *(device const uint4 *)(t + 32 * s + 16 * hr), u = v >> 8;
        uint4 a = (v & n0) | MX_ONE, b = (v & n1) | MX_ONE, c = (u & n0) | MX_ONE, d = (u & n1) | MX_ONE;
        lo = mx_mac(MX_LO(a), xa.x, lo);
        lo = mx_mac(MX_LO(c), xa.z, lo);
        lo = mx_mac(MX_HI(a), xb.x, lo);
        lo = mx_mac(MX_HI(c), xb.z, lo);
        hi = mx_mac(MX_LO(b), xa.y, hi);
        hi = mx_mac(MX_LO(d), xa.w, hi);
        hi = mx_mac(MX_HI(b), xb.y, hi);
        hi = mx_mac(MX_HI(d), xb.w, hi);
    } else { // bit planes, a byte a row: gathered into nibbles, word k of c has columns k (low) and k + 4
        const uint m = 0x11111111u, m2 = 0x22222222u, m4 = 0x44444444u;
        uint4 c;
        if (F == 3) {
            uint3 p = uint3(*(device const packed_uint3 *)(t + 24 * s + 12 * hr));
            c.x = (p.x & m) | ((p.y & m) << 1) | ((p.z & m) << 2);
            c.y = ((p.x >> 1) & m) | (p.y & m2) | ((p.z & m2) << 1);
            c.z = ((p.x >> 2) & m) | ((p.y >> 1) & m2) | (p.z & m4);
            c.w = ((p.x >> 3) & m) | ((p.y >> 2) & m2) | ((p.z >> 1) & m4);
        } else {
            uint2 p = *(device const uint2 *)(t + 16 * s + 8 * hr);
            c.x = (p.x & m) | ((p.y & m) << 1);
            c.y = ((p.x >> 1) & m) | (p.y & m2);
            c.z = ((p.x >> 2) & m) | ((p.y >> 1) & m2);
            c.w = ((p.x >> 3) & m) | ((p.y >> 2) & m2);
        }
        uint4 u = c >> 8; // rows 1 and 3
        uint4 a = (c & n0) | MX_ONE, b = (c & n1) | MX_ONE, a1 = (u & n0) | MX_ONE, b1 = (u & n1) | MX_ONE;
        lo.x = mx_dot(MX_LO(a), xa, lo.x);
        lo.y = mx_dot(MX_LO(a1), xa, lo.y);
        lo.z = mx_dot(MX_HI(a), xa, lo.z);
        lo.w = mx_dot(MX_HI(a1), xa, lo.w);
        hi.x = mx_dot(MX_LO(b), xb, hi.x);
        hi.y = mx_dot(MX_LO(b1), xb, hi.y);
        hi.z = mx_dot(MX_HI(b), xb, hi.z);
        hi.w = mx_dot(MX_HI(b1), xb, hi.w);
    }
}

#define MX_COLS 4096 // widest matrix

// xq as halves in shared memory, and each term's sums: columns of lo, columns of hi
template <uint F> static inline void mx_load(device const char *xq, uint cols, threadgroup half4 *xh, threadgroup float2 *sums, uint t, uint n) {
    for (uint j = t; j < cols / 8; j += n) {
        device const char4 *p = (device const char4 *)(xq + 8 * j);
        half4 a = half4(p[0]), b = half4(p[1]);
        xh[2 * j] = a;
        xh[2 * j + 1] = b;
        float2 s = 0.f;
        for (uint c = 0; c < 4; c++) {
            if (mx_in_lo<F>(c)) s.x += float(a[c]); else s.y += float(a[c]);
            if (mx_in_lo<F>(4 + c)) s.x += float(b[c]); else s.y += float(b[c]);
        }
        s += simd_shuffle_xor(s, ushort(1));
        s += simd_shuffle_xor(s, ushort(2));
        s += simd_shuffle_xor(s, ushort(4));
        if ((j & 7) == 0) sums[j / 8] = s;
    }
}

// A lane takes one term (64 columns) of four rows, a simdgroup L terms of W = 32 / L row
// quartets; the terms meet in T, and lanes fold them in group order, a (row, half) each.
template <uint F> static inline void mx_rows(device const uchar *data, device const half4 *sc, device const char *xq, device const float *as,
                                             device float *out, uint rows, uint cols, uint tile, float zp, threadgroup half4 *xh,
                                             threadgroup float2 *sums, threadgroup float *T, uint bx, uint t, uint n) {
    mx_load<F>(xq, cols, xh, sums, t, n);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint lane = t & 31, sg = t / 32, nt = cols / 64, ng = cols / 128;
    uint L = nt <= 8 ? 8 : nt <= 16 ? 16 : 32, W = 32 / L, q0 = (bx * (n / 32) + sg) * W;
    if (q0 * 4 >= rows) return; // the whole simdgroup, and no wider barrier follows
    threadgroup float *P = T + sg * 128;
    uint q = q0 + lane / L, tm = lane % L, rt = q / 2, hr = q & 1;
    uint fq = lane >> 3, fr = lane & 3, fh = (lane >> 2) & 1;
    float acc = 0.f;
    for (uint t0 = 0; t0 < nt; t0 += L) {
        uint k = t0 + tm, g = k / 2, h = k & 1;
        float4 term = 0.f;
        if (k < nt && q * 4 < rows) {
            device const uchar *tl = data + (size_t(rt) * ng + g) * tile;
            float4 lo = 0.f, hi = 0.f;
            for (uint s = 0; s < 8; s++) mx_step<F>(tl, 8 * h + s, hr, float4(xh[16 * k + 2 * s]), float4(xh[16 * k + 2 * s + 1]), lo, hi);
            float2 sm = sums[k];
            float4 dots = (lo - 1024.f * sm.x) + (hi - 1024.f * sm.y) * 0.0625f;
            float4 gs = as[k] * float4(sc[(size_t(rt) * ng + g) * 2 + hr]);
            float4 tv = dots - zp * (sm.x + sm.y);
            term = gs * tv;
        }
        for (uint r = 0; r < 4; r++) P[lane * 4 + r] = term[r];
        simdgroup_barrier(mem_flags::mem_threadgroup);
        if (fq < W)
            for (uint j = fh; j < L && t0 + j < nt; j += 2) acc = acc + P[(fq * L + j) * 4 + fr];
        simdgroup_barrier(mem_flags::mem_threadgroup);
    }
    float other = simd_shuffle_xor(acc, ushort(4));
    uint r = (q0 + fq) * 4 + fr;
    if (fq < W && fh == 0 && r < rows) out[r] = acc + other;
}

// The routed experts of a layer (grid.y = place in the list; past count[0]: nothing): expert e's
// tiles at data + e dstride, its scales at sc + e sstride (bytes); place i's activations at
// xq + i xstride (0: shared), their scales at xs + i xstride / 64; out [i][rows]. 256 threads,
// grid.x = rows over 32 W (xwrap.zig's shape). fmt: 2, 3, 4 or 8.
kernel void k_mx_sel(device const uchar *data [[buffer(0)]], device const uchar *sc [[buffer(1)]], constant ulong &dstride [[buffer(2)]],
                     constant ulong &sstride [[buffer(3)]], device const uint *sel [[buffer(4)]], device const uint *count [[buffer(5)]],
                     device const char *xq [[buffer(6)]], device const float *xs [[buffer(7)]], constant ulong &xstride [[buffer(8)]],
                     device float *out [[buffer(9)]], constant uint &rows [[buffer(10)]], constant uint &cols [[buffer(11)]],
                     constant uint &fmt [[buffer(12)]], IDX) {
    threadgroup half4 xh[MX_COLS / 4];
    threadgroup float2 sums[MX_COLS / 64];
    threadgroup float T[1024];
    uint i = bid.y;
    if (i >= count[0]) return;
    device const uchar *d = data + size_t(sel[i]) * dstride;
    device const half4 *s = (device const half4 *)(sc + size_t(sel[i]) * sstride);
    device const char *a = xq + size_t(i) * xstride;
    device const float *as = xs + size_t(i) * (xstride / 64);
    device float *o = out + size_t(i) * rows;
    if (fmt == 2) mx_rows<2>(d, s, a, as, o, rows, cols, 256, 1.5f, xh, sums, T, bid.x, tid.x, bdim.x);
    else if (fmt == 3) mx_rows<3>(d, s, a, as, o, rows, cols, 384, 3.5f, xh, sums, T, bid.x, tid.x, bdim.x);
    else if (fmt == 4) mx_rows<4>(d, s, a, as, o, rows, cols, 512, 7.5f, xh, sums, T, bid.x, tid.x, bdim.x);
    else if (fmt == 8) mx_rows<8>(d, s, a, as, o, rows, cols, 1024, 127.f, xh, sums, T, bid.x, tid.x, bdim.x);
}

// ---- activations ----

// math.zig expX: Cody-Waite, Cephes polynomial, 2^k by bits; x clamped to [-87, 88]
#define XE_F(bits) as_type<float>(uint(bits))
static inline float xe_exp(float x) {
    if (x != x) return x;
    x = x > 88.f ? 88.f : x;
    x = x < -87.f ? -87.f : x;
    float kf = (x * XE_F(0x3fb8aa3b) + 12582912.f) - 12582912.f;
    float r = (x - kf * XE_F(0x3f318000)) - kf * XE_F(0xb95e8083);
    float p = XE_F(0x39506967);
    p = p * r + XE_F(0x3ab743ce);
    p = p * r + XE_F(0x3c088908);
    p = p * r + XE_F(0x3d2aa9c1);
    p = p * r + XE_F(0x3e2aaaaa);
    p = p * r + 0.5f;
    float y = (p * (r * r) + r) + 1.f;
    return y * as_type<float>((int(kf) + 127) << 23);
}
static inline float xe_silu(float x) { return x * (1.f / (1.f + xe_exp(-x))); }

// roundf(v * inv) clamped to +-127, as quant_bp3.c
// a simdgroup's 64 values (a, b: lane, 32 + lane) into q and their scale, times k
static inline void xe_quant64(float a, float b, device char *q, device float *qs, uint lane, float k) {
    float m = simd_max(fmax(fabs(a), fabs(b)));
    float inv = m == 0.f ? 0.f : 127.f / m;
    q[lane] = act_round(a * inv);
    q[32 + lane] = act_round(b * inv);
    if (lane == 0) *qs = k == 1.f ? m / 127.f : (m / 127.f) * k;
}

// x [cols] as zinc_quantize_act_g64 does it (a simdgroup a 64)
kernel void k_xe_quant(device const float *x [[buffer(0)]], device char *xq [[buffer(1)]], device float *xs [[buffer(2)]],
                       constant uint &cols [[buffer(3)]], IDX) {
    uint g = bid.x * (bdim.x / 32) + tid.x / 32, lane = tid.x & 31;
    if (g * 64 >= cols) return;
    xe_quant64(x[g * 64 + lane], x[g * 64 + 32 + lane], xq + g * 64, xs + g, lane, 1.f);
}

// silu(gate) * up of each expert (grid.y), int8 per 64; grid.z = rows of so many, a list with its count each
kernel void k_xe_act(device const float *gu [[buffer(0)]], device const uint *count [[buffer(1)]], device char *aq [[buffer(2)]],
                     device float *as [[buffer(3)]], constant uint &I [[buffer(4)]], IDX) {
    uint i = bid.y, g = bid.x * (bdim.x / 32) + tid.x / 32, lane = tid.x & 31;
    if (i >= count[size_t(bid.z) * (1 + gdim.y)] || g * 64 >= I) return;
    i += bid.z * gdim.y;
    device const float *p = gu + size_t(i) * 2 * I + g * 64;
    float v0 = xe_silu(p[lane]) * p[I + lane], v1 = xe_silu(p[32 + lane]) * p[I + 32 + lane];
    xe_quant64(v0, v1, aq + size_t(i) * I + g * 64, as + size_t(i) * (I / 64) + g, lane, 1.f);
}

// ---- rotated experts (rot.zig): signs, Walsh-Hadamard, int8 per 64 ----

static inline uint xe_mix(uint x) {
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    x ^= x >> 16;
    return x;
}
static inline float xe_sign(uint seed, uint i) { return (xe_mix(seed + i * 0x9E3779B9u) & 1u) ? -1.f : 1.f; }

#define XE_ROT 2048 // longest input

// s <- H s, stage by stage as rot.fwht, then int8 per 64 with the scales times 1/sqrt(n)
static inline void xe_rot_quant(threadgroup float *s, uint n, device char *q, device float *qs, uint t, uint nt) {
    for (uint h = 1; h < n; h <<= 1) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint j = t; j < n / 2; j += nt) {
            uint i = (j / h) * 2 * h + (j % h);
            float a = s[i], b = s[i + h];
            s[i] = a + b;
            s[i + h] = a - b;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float k = 1.f / sqrt(float(n));
    for (uint g = t / 32; g < n / 64; g += nt / 32) xe_quant64(s[g * 64 + (t & 31)], s[g * 64 + 32 + (t & 31)], q + g * 64, qs + g, t & 31, k);
}

// R x as int8 per 64 (one threadgroup, n <= XE_ROT); grid.x = rows
kernel void k_xe_rot_x(device const float *x [[buffer(0)]], device char *xq [[buffer(1)]], device float *xs [[buffer(2)]],
                       constant uint &n [[buffer(3)]], constant uint &seed [[buffer(4)]], IDX) {
    threadgroup float s[XE_ROT];
    x += size_t(bid.x) * n;
    for (uint i = tid.x; i < n; i += bdim.x) s[i] = x[i] * xe_sign(seed, i);
    xe_rot_quant(s, n, xq + size_t(bid.x) * n, xs + size_t(bid.x) * (n / 64), tid.x, bdim.x);
}

// k_xe_act with the activations rotated: a threadgroup an expert, I <= XE_ROT; grid.y = rows
kernel void k_xe_act_rot(device const float *gu [[buffer(0)]], device const uint *count [[buffer(1)]], device char *aq [[buffer(2)]],
                         device float *as [[buffer(3)]], constant uint &I [[buffer(4)]], constant uint &seed [[buffer(5)]], IDX) {
    threadgroup float s[XE_ROT];
    uint i = bid.x;
    if (i >= count[size_t(bid.y) * (1 + gdim.x)]) return;
    i += bid.y * gdim.x;
    device const float *p = gu + size_t(i) * 2 * I;
    for (uint j = tid.x; j < I; j += bdim.x) s[j] = (xe_silu(p[j]) * p[I + j]) * xe_sign(seed, j);
    xe_rot_quant(s, I, aq + size_t(i) * I, as + size_t(i) * (I / 64), tid.x, bdim.x);
}

// y[j] = sum in routing order of w[o] * (expert o's row j): ord null, the experts in order
// (count[0] of them); else ord [n | codes], a code expert i or 0x80000000 | CPU row i (yc). grid.y = rows, in
// order, all with as many experts as the first
kernel void k_xe_sum(device const float *yk [[buffer(0)]], device const float *yc [[buffer(1)]], device const uint *ord [[buffer(2)]],
                     device const float *w [[buffer(3)]], device const uint *count [[buffer(4)]], device float *y [[buffer(5)]],
                     constant uint &H [[buffer(6)]], NULLS, IDX) {
    uint j = bid.x * bdim.x + tid.x;
    if (j >= H) return;
    bool listed = (nulls & (1u << 2)) == 0;
    if (bid.y > 0) {
        size_t K = count[0];
        yk += bid.y * K * H;
        w += bid.y * K;
        count += bid.y * (1 + K);
        y += size_t(bid.y) * H;
    }
    uint n = listed ? ord[0] : count[0];
    float s = 0.f;
    for (uint o = 0; o < n; o++) {
        uint e = listed ? ord[1 + o] : o;
        float v = e >> 31 ? yc[size_t(e & 0x7fffffffu) * H + j] : yk[size_t(e) * H + j];
        s = s + w[o] * v;
    }
    y[j] = s;
}
