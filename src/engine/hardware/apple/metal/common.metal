// MSL kernels for the Metal HAL, compiled at run time (newLibraryWithSource). Each keeps the
// name and parameter order of its CUDA twin in matvec.cu: buffer(i) is CUDA parameter i,
// pointers as `device T *`, scalars as `constant T &` (the HAL reads these to bind them).
// A CUDA block is a threadgroup, a warp a simdgroup (32 lanes on Apple GPUs).
#include <metal_stdlib>
using namespace metal;
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)

#define IDX uint3 bid [[threadgroup_position_in_grid]], uint3 tid [[thread_position_in_threadgroup]], \
            uint3 bdim [[threads_per_threadgroup]], uint3 gdim [[threadgroups_per_grid]]
// The last parameter of a kernel that tests pointers for null: bit i set when pointer i is (the
// HAL fills it; it is not one of CUDA's parameters).
#define NULLS constant uint &nulls [[buffer(30)]]

static inline float bf(ushort b) { return as_type<float>(uint(b) << 16); }
static inline float hf(ushort b) { return float(as_type<half>(b)); }
static inline float sigm(float x) { return 1.f / (1.f + exp(-x)); }
static inline float siluf(float x) { return x * sigm(x); }

// sum over the threadgroup (a multiple of 32 threads, at most 1024); part: 32 floats. The simdgroups' sums are
// added one after the other, as gdn.metal's step does by hand: simd_sum's own order is not documented
static inline float block_sum(float v, threadgroup float *part, uint t, uint n) {
    v = simd_sum(v);
    if ((t & 31) == 0) part[t / 32] = v;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (t == 0) {
        float s = part[0];
        for (uint i = 1; i < (n + 31) / 32; i++) s += part[i];
        part[0] = s;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float r = part[0];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    return r;
}

// an activation as int8: a half goes away from zero, as on the processor (neon_body.h), or a few numbers a
// token would be a whole step apart there and here
static inline char act_round(float x) {
    float t = trunc(x);
    if (fabs(x - t) >= 0.5f) t = t + copysign(1.f, x);
    return char(int(t < -127.f ? -127.f : t > 127.f ? 127.f : t));
}

// values a, b (base + lane, base + 32 + lane of out) and their int8 copy, one scale a 64: a simdgroup calls it
static inline void put64q(device float *out, device char *xq, device float *xs, size_t base, uint lane, float a, float b) {
    out[base + lane] = a;
    out[base + 32 + lane] = b;
    float m = simd_max(fmax(fabs(a), fabs(b)));
    float iv = m > 0.f ? 127.f / m : 0.f;
    xq[base + lane] = act_round(a * iv);
    xq[base + 32 + lane] = act_round(b * iv);
    if (lane == 0) xs[base / 64] = m / 127.f;
}
