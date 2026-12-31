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
<<<<<<< ours

// PLE core for one token (ple.zig core()), one block per stream s (grid = hc), blockDim 1024.
// streams [hc*H]: residual streams, updated in place. key [hc*H]: the token's key, overwritten.
// value [H]: the token's value. key1p, query1p, conv1p [hc*H]: effective norm weights (1+w).
// convw [hc*H*K]: depthwise taps, channel ch's tap k at ch*K+k (tap K-1 is the current frame).
// scratch [hc*H]: working buffer. ring [frames*hc*H]: conv history, frame pos is written.
// pos: the ring frame this token writes (the caller's position before the token). frames: ring
// length in frames. H: hidden size. hc: streams. K: conv taps. dil: conv dilation. eps: rms eps.
// The ring position is not advanced here; the caller does that.
__device__ __forceinline__ void ple_core_impl(float *streams, float *key, const float *value, const float *key1p, const float *query1p, const float *conv1p, const float *convw, float *scratch, float *ring, unsigned pos, unsigned frames, unsigned H, unsigned hc, unsigned K, unsigned dil, float eps) {
    const unsigned s = blockIdx.x;
    const unsigned base = s * H;
    const unsigned H4 = H * hc;
    float ss = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) ss += key[base + i] * key[base + i];
    float inv = 1.0f / sqrtf(blockSum(ss) / (float)H + eps);
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) key[base + i] = key[base + i] * inv * key1p[base + i];

    ss = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) ss += streams[base + i] * streams[base + i];
    inv = 1.0f / sqrtf(blockSum(ss) / (float)H + eps);
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) scratch[base + i] = streams[base + i] * inv * query1p[base + i];

    float d = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) d += key[base + i] * scratch[base + i];
    float gate = blockSum(d) * (1.0f / sqrtf((float)H));
    float mag = sqrtf(fmaxf(fabsf(gate), 1e-6f));
    gate = gate > 0.f ? mag : (gate < 0.f ? -mag : 0.f);
    float sg = 1.0f / (1.0f + expf(-gate));
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) key[base + i] = sg * value[i];

    ss = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) ss += key[base + i] * key[base + i];
    inv = 1.0f / sqrtf(blockSum(ss) / (float)H + eps);
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) scratch[base + i] = key[base + i] * inv * conv1p[base + i];

    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) {
        const unsigned ch = base + i;
        float acc = convw[ch * K + K - 1] * scratch[ch];
        for (unsigned k = 0; k + 1 < K; k++) {
            const unsigned age = (K - 1 - k) * dil;
            const unsigned slot = (pos + frames - age) % frames;
            acc += convw[ch * K + k] * ring[(size_t)slot * H4 + ch];
        }
        const float sil = acc * (1.0f / (1.0f + expf(-acc)));
        streams[ch] += key[ch] + sil;
        ring[(size_t)pos * H4 + ch] = scratch[ch];
    }
}

extern "C" __global__ void __launch_bounds__(1024) k_ple_core(float *streams, float *key, const float *value, const float *key1p, const float *query1p, const float *conv1p, const float *convw, float *scratch, float *ring, unsigned pos, unsigned frames, unsigned H, unsigned hc, unsigned K, unsigned dil, float eps) {
    ple_core_impl(streams, key, value, key1p, query1p, conv1p, convw, scratch, ring, pos, frames, H, hc, K, dil, eps);
}

// Same as k_ple_core, reading ring position from device memory so CUDA graphs stay unbroken.
extern "C" __global__ void __launch_bounds__(1024) k_ple_core_p(float *streams, float *key, const float *value, const float *key1p, const float *query1p, const float *conv1p, const float *convw, float *scratch, float *ring, const unsigned *pos_ptr, unsigned frames, unsigned H, unsigned hc, unsigned K, unsigned dil, float eps) {
    ple_core_impl(streams, key, value, key1p, query1p, conv1p, convw, scratch, ring, pos_ptr[0], frames, H, hc, K, dil, eps);
}

// Batched PLE norms + gated value + conv-in norm for n tokens (prefill_dev.zig).
// Grid (n, hc), block 256: keeps H <= 2048 values in registers (8 floats/thread).
extern "C" __global__ void __launch_bounds__(256) k_ple_norms_n(const float *streams, float *key, const float *value,
                                                                const float *key1p, const float *query1p, const float *conv1p,
                                                                float *cin, unsigned H, unsigned hc, float eps) {
    const unsigned t = blockIdx.x, s = blockIdx.y;
    const size_t H4 = (size_t)H * hc;
    const size_t base = (size_t)t * H4 + (size_t)s * H;
    const size_t woff = (size_t)s * H;
    const size_t voff = (size_t)t * H;
    if (H <= 2048) {
        float kv[8], qv[8];
        float ssk = 0.f, ssq = 0.f;
#pragma unroll
        for (unsigned e = 0; e < 8; e++) {
            unsigned i = threadIdx.x + 256 * e;
            float k = i < H ? key[base + i] : 0.f;
            float q = i < H ? streams[base + i] : 0.f;
            kv[e] = k;
            qv[e] = q;
            ssk += k * k;
            ssq += q * q;
        }
        float inv_k = 1.f / sqrtf(blockSum(ssk) / (float)H + eps);
        float inv_q = 1.f / sqrtf(blockSum(ssq) / (float)H + eps);
        float d = 0.f;
#pragma unroll
        for (unsigned e = 0; e < 8; e++) {
            unsigned i = threadIdx.x + 256 * e;
            if (i < H) d += (kv[e] * inv_k * key1p[woff + i]) * (qv[e] * inv_q * query1p[woff + i]);
        }
        float gate = blockSum(d) * (1.f / sqrtf((float)H));
        float mag = sqrtf(fmaxf(fabsf(gate), 1e-6f));
        gate = gate > 0.f ? mag : (gate < 0.f ? -mag : 0.f);
        float sg = 1.f / (1.f + expf(-gate));
        float ssv = 0.f;
#pragma unroll
        for (unsigned e = 0; e < 8; e++) {
            unsigned i = threadIdx.x + 256 * e;
            float v = i < H ? sg * value[voff + i] : 0.f;
            kv[e] = v;
            if (i < H) key[base + i] = v;
            ssv += v * v;
        }
        float inv_c = 1.f / sqrtf(blockSum(ssv) / (float)H + eps);
#pragma unroll
        for (unsigned e = 0; e < 8; e++) {
            unsigned i = threadIdx.x + 256 * e;
            if (i < H) cin[base + i] = kv[e] * inv_c * conv1p[woff + i];
        }
        return;
    }
    float ssk = 0.f, ssq = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) {
        float k = key[base + i], q = streams[base + i];
        ssk += k * k;
        ssq += q * q;
    }
    float inv_k = 1.f / sqrtf(blockSum(ssk) / (float)H + eps);
    float inv_q = 1.f / sqrtf(blockSum(ssq) / (float)H + eps);
    float d = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x)
        d += (key[base + i] * inv_k * key1p[woff + i]) * (streams[base + i] * inv_q * query1p[woff + i]);
    float gate = blockSum(d) * (1.f / sqrtf((float)H));
    float mag = sqrtf(fmaxf(fabsf(gate), 1e-6f));
    gate = gate > 0.f ? mag : (gate < 0.f ? -mag : 0.f);
    float sg = 1.f / (1.f + expf(-gate));
    float ssv = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) {
        float v = sg * value[voff + i];
        key[base + i] = v;
        ssv += v * v;
    }
    float inv_c = 1.f / sqrtf(blockSum(ssv) / (float)H + eps);
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) cin[base + i] = key[base + i] * inv_c * conv1p[woff + i];
}

// Batched PLE causal depthwise conv + residual add into streams for n tokens (8 tokens/CTA caches convw in registers).
extern "C" __global__ void __launch_bounds__(256) k_ple_conv_n(float *streams, const float *key, const float *cin,
                                                               const float *convw, const float *ring, unsigned next0,
                                                               unsigned frames, unsigned H4, unsigned K, unsigned dil, unsigned n) {
    const unsigned ch = blockIdx.x * blockDim.x + threadIdx.x;
    if (ch >= H4) return;
    const unsigned t0 = blockIdx.y * 8;
    const unsigned t1 = t0 + 8 < n ? t0 + 8 : n;
    float w[16];
    const float *cw = convw + (size_t)ch * K;
    for (unsigned k = 0; k < K; k++) w[k] = cw[k];
    for (unsigned t = t0; t < t1; t++) {
        const size_t idx = (size_t)t * H4 + ch;
        float acc = w[K - 1] * cin[idx];
        for (unsigned k = 0; k + 1 < K; k++) {
            const unsigned age = (K - 1 - k) * dil;
            const float v = age <= t
                ? cin[(size_t)(t - age) * H4 + ch]
                : ring[(size_t)(((next0 + t) % frames + frames - age) % frames) * H4 + ch];
            acc += w[k] * v;
        }
        streams[idx] += key[idx] + acc * (1.f / (1.f + expf(-acc)));
    }
}

// Advance resident VRAM PLE ring with the last min(n, frames) rows of cin.
// grid = ((H4 + 255) / 256, min(n, frames), 1), block = (256, 1, 1).
extern "C" __global__ void __launch_bounds__(256) k_ple_ring_n(const float *cin, float *ring, unsigned next0,
                                                               unsigned frames, unsigned H4, unsigned n) {
    const unsigned ch = blockIdx.x * blockDim.x + threadIdx.x;
    if (ch >= H4) return;
    const unsigned keep = n < frames ? n : frames;
    const unsigned t = (n - keep) + blockIdx.y;
    const unsigned slot = (next0 + t) % frames;
    ring[(size_t)slot * H4 + ch] = cin[(size_t)t * H4 + ch];
}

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

// Expand compact BF16 embeddings [n][H] to F32 hc streams [n][hc][H] in VRAM.
extern "C" __global__ void __launch_bounds__(256) k_embed_bf16_expand(const unsigned short *src, float *streams,
                                                                      unsigned H, unsigned hc, unsigned n) {
    const unsigned j = blockIdx.x * blockDim.x + threadIdx.x;
    const unsigned t = blockIdx.y;
    if (j >= H || t >= n) return;
    unsigned u = (unsigned)src[(size_t)t * H + j] << 16;
    float v = __uint_as_float(u);
    float *dst = streams + (size_t)t * hc * H + j;
    for (unsigned s = 0; s < hc; s++) dst[(size_t)s * H] = v;
}

// Expand compact F32 embeddings [n][H] to hc streams [n][hc][H] in VRAM.
extern "C" __global__ void __launch_bounds__(256) k_embed_f32_expand(const float *src, float *streams,
                                                                     unsigned H, unsigned hc, unsigned n) {
    const unsigned j = blockIdx.x * blockDim.x + threadIdx.x;
    const unsigned t = blockIdx.y;
    if (j >= H || t >= n) return;
    float v = src[(size_t)t * H + j];
    float *dst = streams + (size_t)t * hc * H + j;
    for (unsigned s = 0; s < hc; s++) dst[(size_t)s * H] = v;
}

// A round's cached layer routed on the GPU (xround.zig). From k_route_rows' table and weights
// (n rows, table [r (1 + k)], w [r k]) and the layer's cache map (expert -> slot, ~0u: none),
// round_x.tables' bytes: T [r 9] the hit count, then each hit's slot; O [r 9] the routed count
// (weight 0 is skipped), then per routed pair its hit index or 0x80000000 | the CPU's index
// (over all rows, in order); W [r 8] the routed weights; *nm the CPU's count. To mapped host
// memory: plog [n k] expert | routed << 16 | hit << 17, then the n k weights; x ([n][H]) into
// hx if anything missed; last *flag = 1 (all hit) or 2. One block (n <= 32, n k <= 256).
extern "C" __global__ void k_xroute_tab(const unsigned *table, const float *wts, unsigned n, unsigned k, const unsigned *map,
                                        unsigned *T, unsigned *O, float *W, unsigned *nm, unsigned *plog,
                                        const float *x, float *hx, unsigned H, volatile unsigned *flag) {
    __shared__ unsigned fl[256], sl[256], rm[32], rb[33];
    unsigned t = threadIdx.x, P = n * k;
    for (unsigned p = t; p < P; p += blockDim.x) {
        unsigned e = table[(p / k) * (1 + k) + 1 + p % k];
        float w = wts[p];
        unsigned routed = w != 0.f, s = routed ? map[e] : 0xffffffffu;
        unsigned hit = routed && s != 0xffffffffu;
        fl[p] = routed | hit << 1, sl[p] = s;
        plog[p] = e | routed << 16 | hit << 17;
        plog[P + p] = __float_as_uint(w);
    }
    __syncthreads();
    if (t < n) {
        unsigned m = 0;
        for (unsigned j = 0; j < k; j++) m += fl[t * k + j] == 1;
        rm[t] = m;
    }
    __syncthreads();
    if (t == 0) {
        unsigned b = 0;
        for (unsigned r = 0; r < n; r++) rb[r] = b, b += rm[r];
        *nm = rb[32] = b;
    }
    __syncthreads();
    if (t < n) {
        unsigned *Tr = T + t * 9, *Or = O + t * 9;
        float *Wr = W + t * 8;
        for (unsigned i = 0; i < 9; i++) Tr[i] = 0, Or[i] = 0;
        for (unsigned i = 0; i < 8; i++) Wr[i] = 0.f;
        unsigned h = 0, o = 0, m = 0;
        for (unsigned j = 0; j < k; j++) {
            unsigned p = t * k + j, f = fl[p];
            if (!(f & 1)) continue;
            Wr[o] = wts[p];
            if (f & 2) {
                Tr[1 + h] = sl[p];
                Or[1 + o] = h++;
            } else Or[1 + o] = 0x80000000u | (rb[t] + m++);
            o++;
        }
        Tr[0] = h;
        Or[0] = o;
    }
    unsigned miss = rb[32];
    if (miss)
        for (unsigned i = t; i < n * H; i += blockDim.x) hx[i] = x[i];
    __threadfence_system();
    __syncthreads();
    if (t == 0) *flag = miss ? 2 : 1;
}

// Before the sum that reads the CPU's rows (one thread): with misses (*nm) wait for the host's
// *go, at most ns nanoseconds. *late = 1 when the host did not come: what follows is then
// wrong, and the host, which reads late before it uses the round, runs the round again.
extern "C" __global__ void k_xroute_gate(const unsigned *nm, const volatile unsigned *go, volatile unsigned *late, unsigned long long ns) {
    if (!*nm) return;
#if defined(ZINC_HIP) && !defined(__CUDACC_RTC__)
    unsigned long long t0 = wall_clock64() * 10;
#else
    unsigned long long t0, t;
    asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t0));
#endif
    while (*go == 0) {
#if defined(ZINC_HIP) && !defined(__CUDACC_RTC__)
        unsigned long long t = wall_clock64() * 10;
#else
#if __CUDA_ARCH__ >= 700
        __nanosleep(256);
#endif
        asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t));
#endif
        if (t - t0 > ns) {
            *late = 1;
            break;
        }
    }
    __threadfence_system();
}
=======
#include "matvec/round_routing.cuh"
#include "matvec/gdn_keep.cuh"
>>>>>>> ava
