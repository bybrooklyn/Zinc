// What the attention kernels share: the norm with rope, and the K/V and index key formats of
// src/engine/kv_cache (BF16, nvfp4.zig, int8kv.zig, fp8.zig). As matvec.cu's ad_* functions: the CPU's order
// and its bytes, so no fused multiply-adds and one thread sums a row. The encoders and the norm
// take a whole threadgroup: t its thread, bd its size, x, y and out in threadgroup memory.
enum { AD_BF16, AD_NV4, AD_I8 }; // K and V rows

static inline ushort ad_bf16(float f) {
    uint b = as_type<uint>(f);
    return ushort((b + 0x7fffu + ((b >> 16) & 1u)) >> 16);
}

static inline void ad_put32(threadgroup uchar *p, float f) {
    uint u = as_type<uint>(f);
    for (uint k = 0; k < 4; k++) p[k] = uchar(u >> (8 * k));
}

static inline float ad_get32(device const uchar *p) {
    return as_type<float>(uint(p[0]) | uint(p[1]) << 8 | uint(p[2]) << 16 | uint(p[3]) << 24);
}

// math.rmsNorm(y, w), then math.rotate on y[0..rot). y was just filled; one: a shared float
static void ad_norm_rope(threadgroup float *y, device const float *w, uint n, uint rot, float eps, device const float *cs, device const float *sn,
                         threadgroup float *one, uint t, uint bd) {
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (t == 0) {
        float ss = 0.f;
        for (uint i = 0; i < n; i++) ss = ss + y[i] * y[i];
        one[0] = 1.f / sqrt(ss / float(n) + eps);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float inv = one[0];
    for (uint i = t; i < n; i += bd) y[i] = (y[i] * inv) * w[i];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint half_ = rot / 2;
    for (uint i = t; i < half_; i += bd) {
        float a = y[i], b = y[i + half_];
        y[i] = a * cs[i] - b * sn[i];
        y[i + half_] = b * cs[i] + a * sn[i];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
}

static uint ad_e4m3(float x) {
    if (isnan(x)) return 0x7F;
    uint s = signbit(x) ? 0x80 : 0;
    float a = fabs(x);
    if (a >= 448.f) return s | 0x7E;
    if (a < 0.015625f) return s | uint(rint(a * 512.f)); // below 2^-6: steps of 2^-9
    int e = int(as_type<uint>(a) >> 23) - 127;
    return s | uint((e + 6) * 8 + int(rint(a * as_type<float>(uint(130 - e) << 23))));
}

static inline float ad_e4m3f(uint b) {
    uint e = (b >> 3) & 15u, m = b & 7u;
    uint u = e == 0u ? as_type<uint>(float(m) * 0.001953125f) : (e == 15u && m == 7u) ? 0x7fc00000u : (((e + 120u) << 23) | (m << 20));
    return as_type<float>(u | ((b & 0x80u) << 24));
}

static inline uint ad_e2m1(float x) {
    if (isnan(x)) return 0;
    float a = fabs(x);
    uint m = a <= 0.25f ? 0 : a < 0.75f ? 1 : a <= 1.25f ? 2 : a < 1.75f ? 3 : a <= 2.5f ? 4 : a < 3.5f ? 5 : a <= 5.f ? 6 : 7;
    return (signbit(x) ? 8 : 0) | m;
}

static inline float ad_e2m1f(uint c) {
    uint e = (c >> 1) & 3u, mb = c & 1u;
    uint b = e != 0u ? ((e + 126u) << 23 | mb << 22) : mb * (126u << 23);
    return as_type<float>(b | (c & 8u) << 28);
}

// nvfp4.encodeRow: n/2 bytes of codes, n/16 block scales, the row's scale
static void ad_nv4_row(threadgroup const float *x, uint n, threadgroup uchar *out, threadgroup float *one, uint t, uint bd) {
    if (t == 0) {
        float m = 0.f;
        for (uint i = 0; i < n; i++)
            if (isfinite(x[i])) m = fmax(m, fabs(x[i]));
        one[0] = m / 2688.f;
        ad_put32(out + n / 2 + n / 16, one[0]);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float g = one[0];
    for (uint b = t; b < n / 16; b += bd) {
        threadgroup const float *xs = x + b * 16;
        float bm = 0.f;
        for (uint i = 0; i < 16; i++)
            if (!isnan(xs[i])) bm = fmax(bm, fabs(xs[i]));
        uint sb = g > 0.f ? ad_e4m3(bm / (6.f * g)) : 0;
        float ds = ad_e4m3f(sb) * g;
        for (uint j = 0; j < 8; j++) {
            uint lo = ds > 0.f ? ad_e2m1(xs[2 * j] / ds) : 0;
            uint hi = ds > 0.f ? ad_e2m1(xs[2 * j + 1] / ds) : 0;
            out[b * 8 + j] = uchar(lo | hi << 4);
        }
        out[n / 2 + b] = uchar(sb);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
}

// int8kv.encodeRow: n codes, then a scale per 32 (n <= 256; one: 8 shared floats)
static void ad_i8_row(threadgroup const float *x, uint n, threadgroup uchar *out, threadgroup float *one, uint t, uint bd) {
    for (uint g = t; g < n / 32; g += bd) {
        float m = 0.f;
        for (uint i = 0; i < 32; i++)
            if (isfinite(x[g * 32 + i])) m = fmax(m, fabs(x[g * 32 + i]));
        one[g] = m / 127.f;
        ad_put32(out + n + g * 4, one[g]);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint i = t; i < n; i += bd) {
        float s = one[i / 32];
        int c = 0;
        if (!isnan(x[i]) && s > 0.f) c = int(fmin(fmax(rint(x[i] / s), -127.f), 127.f));
        out[i] = uchar(c & 0xff);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
}

// fp8.IdxRow.encodeF32: n codes, the row's scale
static void ad_fp8_row(threadgroup const float *x, uint n, threadgroup uchar *out, threadgroup float *one, uint t, uint bd) {
    if (t == 0) {
        float m = 0.f;
        for (uint i = 0; i < n; i++)
            if (isfinite(x[i])) m = fmax(m, fabs(x[i]));
        one[0] = m / 448.f;
        ad_put32(out + n, one[0]);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float s = one[0];
    for (uint i = t; i < n; i += bd) out[i] = uchar(s > 0.f ? ad_e4m3(x[i] / s) : 0);
    threadgroup_barrier(mem_flags::mem_threadgroup);
}

// a lane's E = hd/32 <= 8 values of K or V head row r into f (the rest 0); back comes a scale the
// values still lack. rb = 2 hd, nvfp4.rowBytes(hd) or int8kv.rowBytes(hd)
template <int F> static inline float ad_lane(device const uchar *r, uint hd, uint lane, uint E, thread float *f) {
    uint i0 = lane * E;
    if (F == AD_BF16) {
        device const ushort *p = (device const ushort *)r + i0;
        for (uint e = 0; e < 8; e++) f[e] = e < E ? bf(p[e]) : 0.f;
        return 1.f;
    }
    if (F == AD_I8) {
        device const char *p = (device const char *)r;
        float s = 0.f;
        for (uint e = 0; e < 8; e++) {
            uint i = i0 + e;
            if (e < E && (e == 0 || i % 32 == 0)) s = ad_get32(r + hd + i / 32 * 4); // (hd = 96: a lane crosses two scales)
            f[e] = e < E ? float(p[i]) * s : 0.f;
        }
        return 1.f;
    }
    device const uchar *sc = r + hd / 2;
    for (uint e = 0; e < 8; e++) {
        uint i = i0 + e;
        f[e] = e < E ? ad_e2m1f(uint(r[i / 2]) >> (4 * (i & 1))) * ad_e4m3f(sc[i / 16]) : 0.f;
    }
    return ad_get32(sc + hd / 16);
}

// The encoders alone, a threadgroup a row: f32 keys of D into the FP8 rows the prep writes, and
// for the tests NVFP4 and int8 rows of n values.
kernel void k_attn_key8(device const float *src [[buffer(0)]], device uchar *dst [[buffer(1)]], constant uint &D [[buffer(2)]], IDX) {
    threadgroup float y[1024];
    threadgroup uint enc[257];
    threadgroup float one[8];
    for (uint i = tid.x; i < D; i += bdim.x) y[i] = src[size_t(bid.x) * D + i];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    threadgroup uchar *e = (threadgroup uchar *)enc;
    ad_fp8_row(y, D, e, one, tid.x, bdim.x);
    for (uint i = tid.x; i < D + 4; i += bdim.x) dst[size_t(bid.x) * (D + 4) + i] = e[i];
}

kernel void k_nv4_rows(device const float *src [[buffer(0)]], device uchar *dst [[buffer(1)]], constant uint &n [[buffer(2)]], IDX) {
    threadgroup float y[256];
    threadgroup uint enc[72];
    threadgroup float one[8];
    for (uint i = tid.x; i < n; i += bdim.x) y[i] = src[size_t(bid.x) * n + i];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    threadgroup uchar *e = (threadgroup uchar *)enc;
    ad_nv4_row(y, n, e, one, tid.x, bdim.x);
    uint rb = n / 2 + n / 16 + 4;
    for (uint i = tid.x; i < rb; i += bdim.x) dst[size_t(bid.x) * rb + i] = e[i];
}

kernel void k_i8_rows(device const float *src [[buffer(0)]], device uchar *dst [[buffer(1)]], constant uint &n [[buffer(2)]], IDX) {
    threadgroup float y[256];
    threadgroup uint enc[72];
    threadgroup float one[8];
    for (uint i = tid.x; i < n; i += bdim.x) y[i] = src[size_t(bid.x) * n + i];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    threadgroup uchar *e = (threadgroup uchar *)enc;
    ad_i8_row(y, n, e, one, tid.x, bdim.x);
    uint rb = n + n / 8;
    for (uint i = tid.x; i < rb; i += bdim.x) dst[size_t(bid.x) * rb + i] = e[i];
}

// NVFP4 head rows straight to F16 or BF16 (prefill's K/V)
kernel void k_nv4_to_16(device const uchar *src [[buffer(0)]], device ushort *dst [[buffer(1)]], constant ulong &n_rows [[buffer(2)]],
                        constant uint &hd [[buffer(3)]], constant uint &to_f16 [[buffer(4)]], IDX) {
    ulong idx = ulong(bid.x) * bdim.x + tid.x;
    uint hh = hd / 2, rb = hh + hd / 16 + 4;
    if (idx >= n_rows * hh) return;
    ulong r = idx / hh;
    uint j = uint(idx - r * hh);
    device const uchar *row = src + r * rb;
    float sc = ad_e4m3f(row[hh + j / 8]) * ad_get32(row + hh + hd / 16);
    uint b = row[j];
    for (uint k = 0; k < 2; k++) {
        float v = ad_e2m1f(b >> (4 * k)) * sc;
        dst[r * hd + 2 * j + k] = to_f16 != 0 ? as_type<ushort>(half(fmin(fmax(v, -65504.f), 65504.f))) : ad_bf16(v);
    }
}
