// y = W x for one token, or Y[t] = W X[t] for a batch. W row-major [rows, cols] in bf16, f16 or f32; x, y f32.
// Rebuild matvec.ptx with `zig build ptx`.
#ifdef ZINC_HIP // hipRTC (hip.zig): AMD, or the portable fallbacks under nvrtc
#include "zinc_hip_compat.h"
#else
#include <cuda_fp16.h>
#define zvsub4 __vsub4
#endif

#if defined(__clang__) && !defined(ZINC_HIP) // the sm_61 build: clang's libdevice lacks __dp4a's body (all uses are signed)
__device__ __forceinline__ int zdp4a(int a, int b, int c) {
    int d;
    asm("dp4a.s32.s32 %0, %1, %2, %3;" : "=r"(d) : "r"(a), "r"(b), "r"(c));
    return d;
}
#define __dp4a zdp4a
#endif
// clang (the sm_61 build) aligns *(int4 *)(sW + i) as sW's char, not as int4: a byte at a
// time unless AL says 16. A uint4 copied memory to memory goes as two 8-byte halves, a zu4
// as one 16-byte load. ZI inlines what clang would call and nvcc inlines (a call keeps the
// caller's arrays on the stack). nvcc vectorizes all of these (mv_spec_test checks sm_61's).
#if defined(__clang__) && !defined(ZINC_HIP)
#define AL(p, n) __builtin_assume_aligned((p), (n))
typedef unsigned zu4 __attribute__((ext_vector_type(4)));
typedef unsigned zu2 __attribute__((ext_vector_type(2)));
#define ZI __attribute__((always_inline))
#else
#define AL(p, n) (p)
typedef uint4 zu4;
typedef uint2 zu2;
#define ZI
#endif
#include "matvec/multiply.cuh"
#include "matvec/trunk_step.cuh"
#include "matvec/int8_multiply.cuh"
#include "mv_spec.cuh"
#include "mm_skinny.cuh"
#include "gdn_tree.cuh"

#include "matvec/gdn_chunk.cuh"
#include "matvec/expert_routing.cuh"
#include "matvec/joined_steps.cuh"
#include "matvec/hyper_connections.cuh"
#include "matvec/shared_expert.cuh"
#include "matvec/gdn_step.cuh"
#include "matvec/prompt_multiply.cuh"
#include "matvec/attention_step.cuh"
#include "matvec/attention_rounds.cuh"
#include "matvec/expert_inputs.cuh"
#include "xexact.cuh"

#include "matvec/streamed_experts.cuh"
#ifndef ZINC_HIP // tensor-core vision tower: NVIDIA only
#include "vision.cu"
#endif

#include "matvec/prompt_attention.cuh"
#include "matvec/dflash.cuh"
#include "dspine2.cuh"
#include "matvec/round_routing.cuh"
#include "matvec/gdn_keep.cuh"

// The three below are k_ple_norms_n, _conv_n and _ring_n for a drafted round, with the bits of
// the processor's step (ple.zig core): sums in index order, every operation rounded, the
// processor's e^x, and the ring position read from VRAM (a graph's launches stay the same).
// expv.zig one (musl's expf)
__device__ __forceinline__ float plExp(float x) {
    if (x != x) return x;
    if (x >= 88.722839f) return __int_as_float(0x7f800000);
    if (x <= -103.972084f) return 0.f;
    const float m = fabsf(x);
    if (m <= 0x1p-13f) return __fadd_rn(1.f, x);
    int k = 0;
    if (m > __int_as_float(0x3eb17218)) {
        k = x < 0.f ? -1 : 1;
        if (m > __int_as_float(0x3f851592)) k = (int)__fadd_rn(__fmul_rn(1.4426950216e+0f, x), x < 0.f ? -0.5f : 0.5f);
    }
    const float fk = (float)k;
    const float hi = __fsub_rn(x, __fmul_rn(fk, 6.9314575195e-1f));
    const float lo = __fmul_rn(fk, 1.4286067653e-6f);
    const float r = __fsub_rn(hi, lo);
    const float rr = __fmul_rn(r, r);
    const float c = __fsub_rn(r, __fmul_rn(rr, __fadd_rn(1.6666625440e-1f, __fmul_rn(rr, -2.7667332906e-3f))));
    const float y = __fadd_rn(1.f, __fadd_rn(__fsub_rn(__fdiv_rn(__fmul_rn(r, c), __fsub_rn(2.f, c)), lo), hi));
    if (m < 87.f) return __int_as_float(__float_as_int(y) + (int)((unsigned)k << 23));
    return ldexpf(y, k);
}

__device__ __forceinline__ float plSigm(float x) { return __fdiv_rn(1.f, __fadd_rn(1.f, plExp(-x))); }

// one thread's sum of v[0..n) in index order
__device__ __forceinline__ float plSum(const float *v, unsigned n) {
    float s = 0.f;
    for (unsigned i = 0; i < n; i++) s = __fadd_rn(s, v[i]);
    return s;
}

__device__ __forceinline__ float plInvRms(float ss, unsigned H, float eps) {
    return __fdiv_rn(1.f, __fsqrt_rn(__fadd_rn(__fdiv_rn(ss, (float)H), eps)));
}

// grid (n, hc), block 256, H <= 2048: the threads make the products, one of them adds each sum
extern "C" __global__ void __launch_bounds__(256) k_ple_norms_x(const float *streams, float *key, const float *value,
                                                                const float *key1p, const float *query1p, const float *conv1p,
                                                                float *cin, unsigned H, unsigned hc, float eps) {
    __shared__ float a[2048], b[2048], sum[2];
    const unsigned t = blockIdx.x, s = blockIdx.y;
    const size_t base = (size_t)t * H * hc + (size_t)s * H;
    const size_t woff = (size_t)s * H;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) {
        const float k = key[base + i], q = streams[base + i];
        a[i] = __fmul_rn(k, k);
        b[i] = __fmul_rn(q, q);
    }
    __syncthreads();
    if (threadIdx.x == 0) sum[0] = plSum(a, H);
    if (threadIdx.x == 32) sum[1] = plSum(b, H);
    __syncthreads();
    const float inv_k = plInvRms(sum[0], H, eps), inv_q = plInvRms(sum[1], H, eps);
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) {
        const float k = __fmul_rn(__fmul_rn(key[base + i], inv_k), key1p[woff + i]);
        const float q = __fmul_rn(__fmul_rn(streams[base + i], inv_q), query1p[woff + i]);
        a[i] = __fmul_rn(k, q);
    }
    __syncthreads();
    if (threadIdx.x == 0) {
        float gate = __fmul_rn(plSum(a, H), __fdiv_rn(1.f, __fsqrt_rn((float)H)));
        const float mag = __fsqrt_rn(fmaxf(fabsf(gate), 1e-6f));
        gate = gate > 0.f ? mag : (gate < 0.f ? -mag : 0.f);
        sum[0] = plSigm(gate);
    }
    __syncthreads();
    const float sg = sum[0];
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) {
        const float v = __fmul_rn(sg, value[(size_t)t * H + i]);
        key[base + i] = v;
        a[i] = __fmul_rn(v, v);
    }
    __syncthreads();
    if (threadIdx.x == 0) sum[1] = plSum(a, H);
    __syncthreads();
    const float inv_c = plInvRms(sum[1], H, eps);
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) cin[base + i] = __fmul_rn(__fmul_rn(key[base + i], inv_c), conv1p[woff + i]);
}

extern "C" __global__ void __launch_bounds__(256) k_ple_conv_x(float *streams, const float *key, const float *cin,
                                                               const float *convw, const float *ring, const unsigned *next0_ptr,
                                                               unsigned frames, unsigned H4, unsigned K, unsigned dil, unsigned n) {
    const unsigned ch = blockIdx.x * blockDim.x + threadIdx.x;
    if (ch >= H4) return;
    const unsigned next0 = next0_ptr[0];
    const unsigned t0 = blockIdx.y * 8;
    const unsigned t1 = t0 + 8 < n ? t0 + 8 : n;
    float w[16];
    const float *cw = convw + (size_t)ch * K;
    for (unsigned k = 0; k < K; k++) w[k] = cw[k];
    for (unsigned t = t0; t < t1; t++) {
        const size_t idx = (size_t)t * H4 + ch;
        float acc = __fmul_rn(w[K - 1], cin[idx]);
        for (unsigned k = 0; k + 1 < K; k++) {
            const unsigned age = (K - 1 - k) * dil;
            const float v = age <= t
                ? cin[(size_t)(t - age) * H4 + ch]
                : ring[(size_t)(((next0 + t) % frames + frames - age) % frames) * H4 + ch];
            acc = __fadd_rn(acc, __fmul_rn(w[k], v));
        }
        streams[idx] = __fadd_rn(streams[idx], __fadd_rn(key[idx], __fmul_rn(acc, plSigm(acc))));
    }
}

extern "C" __global__ void __launch_bounds__(256) k_ple_ring_x(const float *cin, float *ring, const unsigned *next0_ptr,
                                                               unsigned frames, unsigned H4, unsigned n) {
    const unsigned ch = blockIdx.x * blockDim.x + threadIdx.x;
    if (ch >= H4) return;
    const unsigned keep = n < frames ? n : frames;
    const unsigned t = (n - keep) + blockIdx.y;
    const unsigned slot = (next0_ptr[0] + t) % frames;
    ring[(size_t)slot * H4 + ch] = cin[(size_t)t * H4 + ch];
}


