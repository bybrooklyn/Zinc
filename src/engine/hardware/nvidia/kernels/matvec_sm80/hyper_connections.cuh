// The hyper-connections' up projection and mix, for prompts.
// ---- fused prefill hyper-connection up GEMM + sigmoid mix + optional int8 quant ----
__device__ __forceinline__ float siluf80(float x) { return x * (1.f / (1.f + __expf(-x))); }

// 64-byte row XOR swizzle: 8 consecutive rows hit all 8 disjoint 4-bank slices in ldmatrix
__device__ __forceinline__ unsigned swz64(unsigned r, unsigned c16) {
    return (r << 6) + ((c16 ^ ((r >> 1) & 3u)) << 4);
}

// Block owns 64 output channels j0..j0+63 x 64 tokens t0..t0+63 across all 4 hyper streams
// (hc = 4, cols = 256): rank is activated+quantized once into sX and reused across 4 streams;
// normed is read directly via 32-byte-sector-aligned __ldg (zero sN smem -> 3 blocks/SM).
extern "C" __global__ void __launch_bounds__(256, 2) mm_hc_up_mix_tc80(const unsigned char *w, const float *rank, const float *normed,
                                                                       float *out, signed char *xq, float *xs, unsigned H, unsigned n, float inv_hc) {
    __shared__ __align__(16) union {
        struct {
            signed char sX[4][64 * 64];
            signed char sW[2][64 * 64];
            unsigned sws[2][64];
            float sxs[4][64];
        } p1;
        float sOut[64][65];
    } sm;
    unsigned tid = threadIdx.x, lane = tid & 31, wp = tid >> 5;
    unsigned nj = H / 64, pid = blockIdx.x;
    unsigned j0 = (pid % nj) * 64, t0 = (pid / nj) * 64;
    // Phase 1: silu(rank * inv_hc) -> int8 per 64 into swizzled sm.p1.sX[g], reused across 4 streams
    for (unsigned idx = wp; idx < 256; idx += 8) {
        unsigned lt = idx >> 2, g = idx & 3;
        unsigned t = t0 + lt;
        unsigned sw = ((lt >> 1) & 3u) << 4;
        if (t < n) {
            const float *rp = rank + (size_t)t * 256 + g * 64;
            float a = siluf80(rp[lane] * inv_hc), b = siluf80(rp[32 + lane] * inv_hc);
            float m = fmaxf(fabsf(a), fabsf(b));
            for (int sh = 16; sh > 0; sh >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, sh));
            float iv = m > 0.f ? 127.f / m : 0.f;
            sm.p1.sX[g][lt * 64 + (lane ^ sw)] = (signed char)__float2int_rn(a * iv);
            sm.p1.sX[g][lt * 64 + ((32 + lane) ^ sw)] = (signed char)__float2int_rn(b * iv);
            if (lane == 0) sm.p1.sxs[g][lt] = m / 127.f;
        } else {
            sm.p1.sX[g][lt * 64 + (lane ^ sw)] = 0;
            sm.p1.sX[g][lt * 64 + ((32 + lane) ^ sw)] = 0;
            if (lane == 0) sm.p1.sxs[g][lt] = 0.f;
        }
    }
    __syncthreads();
    constexpr size_t RB = (256 + 256 / 32 + 15) & ~15u;
    unsigned wr = (wp & 3) * 16, wt = (wp >> 2) * 32;
    unsigned ar = wr + (lane & 7) + 8 * ((lane >> 3) & 1), ac0 = lane >> 4;
    unsigned br0 = wt + (lane & 7) + 8 * (lane >> 4), bc0 = (lane >> 3) & 1;
    unsigned br1 = br0 + 16;
    float mix[4][4];
#pragma unroll
    for (int j = 0; j < 4; j++)
#pragma unroll
        for (int e = 0; e < 4; e++) mix[j][e] = 0.f;
    auto loadW8 = [&](unsigned rbase, unsigned g, int s) {
        unsigned r = tid >> 2, c16 = tid & 3;
        cpa16(sm.p1.sW[s] + swz64(r, c16), w + (size_t)(rbase + r) * RB + g * 64 + c16 * 16, true);
        if (tid < 64) cpa4(&sm.p1.sws[s][tid], w + (size_t)(rbase + tid) * RB + 256 + (g & ~1u) * 2, true);
    };
    loadW8(j0, 0, 0);
    cpaCommit();
    unsigned lr0 = wr + (lane >> 2), lr1 = lr0 + 8;
#pragma unroll 1
    for (unsigned st = 0; st < 4; st++) {
        unsigned rbase = st * H + j0;
        float gacc[4][4];
#pragma unroll
        for (int j = 0; j < 4; j++)
#pragma unroll
            for (int e = 0; e < 4; e++) gacc[j][e] = 0.f;
#pragma unroll
        for (unsigned g = 0; g < 4; g++) {
            int s = g & 1;
            cpaWait<0>();
            __syncthreads();
            if (g + 1 < 4) {
                loadW8(rbase, g + 1, s ^ 1);
                cpaCommit();
            } else if (st + 1 < 4) {
                loadW8((st + 1) * H + j0, 0, 0);
                cpaCommit();
            }
            int ci[4][4] = {};
#pragma unroll
            for (int k = 0; k < 2; k++) {
                unsigned fa[4], fb[2][4];
                ldsm4(fa, sm.p1.sW[s] + swz64(ar, ac0 + 2 * k));
                ldsm4(fb[0], sm.p1.sX[g] + swz64(br0, bc0 + 2 * k));
                ldsm4(fb[1], sm.p1.sX[g] + swz64(br1, bc0 + 2 * k));
#pragma unroll
                for (int j = 0; j < 4; j++) mma16832(ci[j], fa, fb[j >> 1][2 * (j & 1)], fb[j >> 1][2 * (j & 1) + 1]);
            }
            unsigned sh = (g & 1) * 16;
            float s0 = __half2float(__ushort_as_half((unsigned short)(sm.p1.sws[s][wr + (lane >> 2)] >> sh)));
            float s1 = __half2float(__ushort_as_half((unsigned short)(sm.p1.sws[s][wr + 8 + (lane >> 2)] >> sh)));
#pragma unroll
            for (int j = 0; j < 4; j++) {
                float x0 = sm.p1.sxs[g][wt + 8 * j + 2 * (lane & 3)];
                float x1 = sm.p1.sxs[g][wt + 8 * j + 2 * (lane & 3) + 1];
                gacc[j][0] += i2f(ci[j][0]) * s0 * x0;
                gacc[j][1] += i2f(ci[j][1]) * s0 * x1;
                gacc[j][2] += i2f(ci[j][2]) * s1 * x0;
                gacc[j][3] += i2f(ci[j][3]) * s1 * x1;
            }
        }
#pragma unroll
        for (int j = 0; j < 4; j++) {
            unsigned ta = t0 + wt + 8 * j + 2 * (lane & 3);
            unsigned tb = ta + 1;
            size_t ba = ((size_t)ta * 4 + st) * H + j0;
            size_t bb = ((size_t)tb * 4 + st) * H + j0;
            float n00 = ta < n ? __ldg(normed + ba + lr0) : 0.f;
            float n01 = tb < n ? __ldg(normed + bb + lr0) : 0.f;
            float n10 = ta < n ? __ldg(normed + ba + lr1) : 0.f;
            float n11 = tb < n ? __ldg(normed + bb + lr1) : 0.f;
            mix[j][0] += (1.f / (1.f + __expf(-gacc[j][0]))) * n00;
            mix[j][1] += (1.f / (1.f + __expf(-gacc[j][1]))) * n01;
            mix[j][2] += (1.f / (1.f + __expf(-gacc[j][2]))) * n10;
            mix[j][3] += (1.f / (1.f + __expf(-gacc[j][3]))) * n11;
        }
    }
    __syncthreads();
#pragma unroll
    for (int j = 0; j < 4; j++)
#pragma unroll
        for (int e = 0; e < 4; e++) {
            unsigned lt = wt + 8 * j + 2 * (lane & 3) + (e & 1);
            unsigned lr = wr + (lane >> 2) + 8 * (e >> 1);
            sm.sOut[lt][lr] = mix[j][e] * 0.25f;
        }
    __syncthreads();
    unsigned sub = lane & 15, hlt = lane >> 4, c4 = sub * 4;
#pragma unroll
    for (unsigned dt = 0; dt < 64; dt += 16) {
        unsigned lt = dt + wp * 2 + hlt;
        unsigned t = t0 + lt;
        bool ok = t < n;
        float4 v = ok ? make_float4(sm.sOut[lt][c4], sm.sOut[lt][c4 + 1], sm.sOut[lt][c4 + 2], sm.sOut[lt][c4 + 3]) : make_float4(0.f, 0.f, 0.f, 0.f);
        size_t base = (size_t)t * H + j0;
        if (ok) *(float4 *)(out + base + c4) = v;
        if (xq) {
            float m = fmaxf(fmaxf(fabsf(v.x), fabsf(v.y)), fmaxf(fabsf(v.z), fabsf(v.w)));
#pragma unroll
            for (int sh = 8; sh > 0; sh >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, sh));
            if (ok) {
                float iv = m > 0.f ? 127.f / m : 0.f;
                unsigned q4 = ((unsigned)(signed char)__float2int_rn(v.x * iv) & 0xffu) |
                              (((unsigned)(signed char)__float2int_rn(v.y * iv) & 0xffu) << 8) |
                              (((unsigned)(signed char)__float2int_rn(v.z * iv) & 0xffu) << 16) |
                              (((unsigned)(signed char)__float2int_rn(v.w * iv) & 0xffu) << 24);
                *(unsigned *)(xq + base + c4) = q4;
                if (sub == 0) xs[(size_t)t * (H / 64) + (j0 / 64)] = m / 127.f;
            }
        }
    }
}
