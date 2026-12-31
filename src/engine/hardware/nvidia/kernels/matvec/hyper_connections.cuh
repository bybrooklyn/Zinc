// The hyper-connections' up projection and mix.
// k_rank_act_q, mvs_q8q8_256_16 (the up projection, rank 256 -> 4 streams of H) and k_mix_q in one
// launch (hc = 4). Block g owns outputs 64g..64g+63 of every stream: rows k * H + 64g + 0..63,
// 16 threads a row, so the sums are mvs_q8q8_256_16's and the outputs k_mix_q's, bit for bit.
// k_hc_up_mix_ref is the original three-phase form, kept test-only as the bit-exact oracle.
extern "C" __global__ void __launch_bounds__(1024) k_hc_up_mix_ref(const unsigned char *w, const float *r, const float *normed, float *out,
                                                                  signed char *xq, float *xs, unsigned H, float inv_hc) {
    __shared__ __align__(16) signed char sq[256];
    __shared__ float ss[4], sg[4][64], sn[4][64];
    constexpr size_t RB = (256 + 256 / 32 + 15) & ~15u;
    const unsigned t = threadIdx.x & 15, rr = threadIdx.x >> 4, base = blockIdx.x * 64;
    int4 v[4];
    float s[4];
#pragma unroll
    for (unsigned k = 0; k < 4; k++) {
        const unsigned char *row = w + (size_t)(k * H + base + rr) * RB;
        v[k] = ((const int4 *)row)[t];
        s[k] = __half2float(((const __half *)(row + 256))[t / 4]);
    }
    float nv[4]; // the mixed values, loaded while the weights come
    if (t == 0) {
#pragma unroll
        for (unsigned k = 0; k < 4; k++) nv[k] = normed[k * H + base + rr];
    }
    if (threadIdx.x < 128) { // the rank's int8 copy: a warp per 64, as put64q
        unsigned lane = threadIdx.x & 31, b0 = (threadIdx.x >> 5) * 64;
        float a = siluf(r[b0 + lane] * inv_hc), b = siluf(r[b0 + 32 + lane] * inv_hc);
        float m = fmaxf(fabsf(a), fabsf(b));
        for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
        float iv = m > 0.f ? 127.f / m : 0.f;
        sq[b0 + lane] = (signed char)__float2int_rn(a * iv);
        sq[b0 + 32 + lane] = (signed char)__float2int_rn(b * iv);
        if (lane == 0) ss[b0 / 64] = m / 127.f;
    }
    __syncthreads();
    const int4 a = ((const int4 *)sq)[t];
    const float sx = ss[t / 4];
#pragma unroll
    for (unsigned k = 0; k < 4; k++) {
        int d = __dp4a(v[k].x, a.x, 0);
        d = __dp4a(v[k].y, a.y, d);
        d = __dp4a(v[k].z, a.z, d);
        d = __dp4a(v[k].w, a.w, d);
        float acc = 0.f;
        acc += s[k] * sx * (float)d;
        for (int o = 8; o > 0; o >>= 1) acc += __shfl_down_sync(0xffffffffu, acc, o);
        if (t == 0) {
            sg[k][rr] = sigm(acc);
            sn[k][rr] = nv[k];
        }
    }
    __syncthreads();
    if (threadIdx.x < 32) {
        unsigned lane = threadIdx.x;
        float s0 = 0.f, s1 = 0.f;
        for (unsigned k = 0; k < 4; k++) {
            s0 += sg[k][lane] * sn[k][lane];
            s1 += sg[k][lane + 32] * sn[k][lane + 32];
        }
        put64q(out, xq, xs, base, lane, s0 / 4, s1 / 4);
    }
}

// k_hc_up_mix_ref, restructured without changing any summation order: every load (weights,
// scales, the rank values the quantizers need, normed) is issued before any shuffle or expf, the
// weights stream through __ldcs (read once), all 16 dp4a land before the four shuffle reductions
// (interleaved step by step, the same tree per k), and each row's t == 0 thread accumulates the
// k-ordered mix sum in a register -- warp 0 then only stores sm[] through put64q.
// 512 threads, one pass: each thread also does the row 32 above its own (rr and rr + 32),
// on the same warps; the quantizer warps and put64q are the originals, and every per-row
// shuffle is over the same 16 lanes, so bit for bit the same. 512 threads fit two blocks
// an SM on 20-SM Pascal, so 32 blocks run in one wave (was 1.6).
extern "C" __global__ void __launch_bounds__(512, 2) k_hc_up_mix(const unsigned char *w, const float *r, const float *normed, float *out,
                                                                   signed char *xq, float *xs, unsigned H, float inv_hc) {
    __shared__ __align__(16) signed char sq[256];
    __shared__ float ss[4], sm[64];
    constexpr size_t RB = (256 + 256 / 32 + 15) & ~15u;
    const unsigned t = threadIdx.x & 15, rr = threadIdx.x >> 4, base = blockIdx.x * 64;
    float nv[2][4];
    if (t == 0) {
#pragma unroll
        for (unsigned k = 0; k < 4; k++) { nv[0][k] = normed[k * H + base + rr]; nv[1][k] = normed[k * H + base + rr + 32]; }
    }
    float q0 = 0.f, q1 = 0.f;
    if (threadIdx.x < 128) {
        unsigned lane = threadIdx.x & 31, b0 = (threadIdx.x >> 5) * 64;
        q0 = r[b0 + lane];
        q1 = r[b0 + 32 + lane];
    }
    int4 v[2][4];
    float s[2][4];
#pragma unroll
    for (unsigned p = 0; p < 2; p++)
#pragma unroll
        for (unsigned k = 0; k < 4; k++) {
            const unsigned char *row = w + (size_t)(k * H + base + rr + p * 32) * RB;
#if defined(__clang__) || defined(ZINC_HIP)
            v[p][k] = ((const int4 *)row)[t];
#else
            v[p][k] = __ldcs(((const int4 *)row) + t);
#endif
            s[p][k] = __half2float(((const __half *)(row + 256))[t / 4]);
        }
    if (threadIdx.x < 128) {
        unsigned lane = threadIdx.x & 31, b0 = (threadIdx.x >> 5) * 64;
        float a = siluf(q0 * inv_hc), b = siluf(q1 * inv_hc);
        float m = fmaxf(fabsf(a), fabsf(b));
        for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
        float iv = m > 0.f ? 127.f / m : 0.f;
        sq[b0 + lane] = (signed char)__float2int_rn(a * iv);
        sq[b0 + 32 + lane] = (signed char)__float2int_rn(b * iv);
        if (lane == 0) ss[b0 / 64] = m / 127.f;
    }
    __syncthreads();
    const int4 a = ((const int4 *)sq)[t];
    const float sx = ss[t / 4];
    float acc[2][4];
#pragma unroll
    for (unsigned p = 0; p < 2; p++) {
        int d[4];
#pragma unroll
        for (unsigned k = 0; k < 4; k++) {
            d[k] = __dp4a(v[p][k].x, a.x, 0);
            d[k] = __dp4a(v[p][k].y, a.y, d[k]);
            d[k] = __dp4a(v[p][k].z, a.z, d[k]);
            d[k] = __dp4a(v[p][k].w, a.w, d[k]);
        }
#pragma unroll
        for (unsigned k = 0; k < 4; k++) acc[p][k] = __fmul_rn(__fmul_rn(s[p][k], sx), (float)d[k]);
    }
    for (int o = 8; o > 0; o >>= 1) {
#pragma unroll
        for (unsigned p = 0; p < 2; p++)
#pragma unroll
            for (unsigned k = 0; k < 4; k++) acc[p][k] = __fadd_rn(acc[p][k], __shfl_down_sync(0xffffffffu, acc[p][k], o));
    }
    if (t == 0) {
#pragma unroll
        for (unsigned p = 0; p < 2; p++) {
            float m = 0.f;
#pragma unroll
            for (unsigned k = 0; k < 4; k++) m = __fmaf_rn(sigm(acc[p][k]), nv[p][k], m);
            sm[rr + p * 32] = m;
        }
    }
    __syncthreads();
    if (threadIdx.x < 32) {
        unsigned lane = threadIdx.x;
        put64q(out, xq, xs, base, lane, sm[lane] / 4, sm[lane + 32] / 4);
    }
}

__device__ __forceinline__ float ldcg_f32(const float *p) {
#if defined(ZINC_HIP)
    return *p;
#else
    float v;
    asm volatile("ld.global.cg.f32 %0, [%1];" : "=f"(v) : "l"(p));
    return v;
#endif
}

// 4 blocks per 64-element group (128 blocks x 256 threads at H=2048) to saturate 48-128+ SMs,
// bit-identical to k_hc_up_mix; cnt[H/64] is zeroed once and self-resets to 0 on the 4th block
extern "C" __global__ void __launch_bounds__(256) k_hc_up_mix4(const unsigned char *w, const float *r, const float *normed, float *out,
                                                               signed char *xq, float *xs, unsigned *cnt, unsigned H, float inv_hc) {
    __shared__ __align__(16) signed char sq[256];
    __shared__ float ss[4];
    __shared__ unsigned is_last;
    constexpr size_t RB = (256 + 256 / 32 + 15) & ~15u;
    const unsigned t = threadIdx.x & 15, rr = threadIdx.x >> 4;
    const unsigned grp = blockIdx.x >> 2, base = blockIdx.x * 16;
    float nv[4];
    if (t == 0) {
#pragma unroll
        for (unsigned k = 0; k < 4; k++) nv[k] = normed[k * H + base + rr];
    }
    float q0 = 0.f, q1 = 0.f;
    if (threadIdx.x < 128) {
        unsigned lane = threadIdx.x & 31, b0 = (threadIdx.x >> 5) * 64;
        q0 = r[b0 + lane];
        q1 = r[b0 + 32 + lane];
    }
    int4 v[4];
    float s[4];
#pragma unroll
    for (unsigned k = 0; k < 4; k++) {
        const unsigned char *row = w + (size_t)(k * H + base + rr) * RB;
#if defined(__clang__) || defined(ZINC_HIP)
        v[k] = ((const int4 *)row)[t];
#else
        v[k] = __ldcs(((const int4 *)row) + t);
#endif
        s[k] = __half2float(((const __half *)(row + 256))[t / 4]);
    }
    if (threadIdx.x < 128) {
        unsigned lane = threadIdx.x & 31, b0 = (threadIdx.x >> 5) * 64;
        float a = siluf(q0 * inv_hc), b = siluf(q1 * inv_hc);
        float m = fmaxf(fabsf(a), fabsf(b));
        for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
        float iv = m > 0.f ? 127.f / m : 0.f;
        sq[b0 + lane] = (signed char)__float2int_rn(a * iv);
        sq[b0 + 32 + lane] = (signed char)__float2int_rn(b * iv);
        if (lane == 0) ss[b0 / 64] = m / 127.f;
    }
    __syncthreads();
    const int4 a = ((const int4 *)sq)[t];
    const float sx = ss[t / 4];
    int d[4];
#pragma unroll
    for (unsigned k = 0; k < 4; k++) {
        d[k] = __dp4a(v[k].x, a.x, 0);
        d[k] = __dp4a(v[k].y, a.y, d[k]);
        d[k] = __dp4a(v[k].z, a.z, d[k]);
        d[k] = __dp4a(v[k].w, a.w, d[k]);
    }
    float acc[4];
#pragma unroll
    for (unsigned k = 0; k < 4; k++) acc[k] = __fmul_rn(__fmul_rn(s[k], sx), (float)d[k]);
    for (int o = 8; o > 0; o >>= 1) {
#pragma unroll
        for (unsigned k = 0; k < 4; k++) acc[k] = __fadd_rn(acc[k], __shfl_down_sync(0xffffffffu, acc[k], o));
    }
    if (t == 0) {
        float m = 0.f;
#pragma unroll
        for (unsigned k = 0; k < 4; k++) m = __fmaf_rn(sigm(acc[k]), nv[k], m);
        out[base + rr] = m / 4.f;
    }
    __syncthreads();
    __threadfence();
    if (threadIdx.x == 0) is_last = (atomicAdd(cnt + grp, 1u) == 3u) ? 1u : 0u;
    __syncthreads();
    if (is_last && threadIdx.x < 32) {
        unsigned lane = threadIdx.x, gb = grp * 64;
        if (lane == 0) cnt[grp] = 0u;
        float a0 = ldcg_f32(out + gb + lane), b0 = ldcg_f32(out + gb + 32 + lane);
        float m = fmaxf(fabsf(a0), fabsf(b0));
        for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
        float iv = m > 0.f ? 127.f / m : 0.f;
        xq[gb + lane] = (signed char)__float2int_rn(a0 * iv);
        xq[gb + 32 + lane] = (signed char)__float2int_rn(b0 * iv);
        if (lane == 0) xs[grp] = m / 127.f;
    }
}

// k_hc_up_mix4 over q6g weights (256 cols -> 192 packed bytes + 8 scale bytes -> RB = 208)
extern "C" __global__ void __launch_bounds__(256) k_hc_up_mix4_q6(const unsigned char *w, const float *r, const float *normed, float *out,
                                                                  signed char *xq, float *xs, unsigned *cnt, unsigned H, float inv_hc) {
    __shared__ __align__(16) signed char sq[256];
    __shared__ float ss[4];
    __shared__ unsigned is_last;
    constexpr size_t RB = (256 / 4 * 3 + 256 / 32 + 15) & ~15u;
    const unsigned t = threadIdx.x & 15, rr = threadIdx.x >> 4;
    const unsigned grp = blockIdx.x >> 2, base = blockIdx.x * 16;
    float nv[4];
    if (t == 0) {
#pragma unroll
        for (unsigned k = 0; k < 4; k++) nv[k] = normed[k * H + base + rr];
    }
    float q0 = 0.f, q1 = 0.f;
    if (threadIdx.x < 128) {
        unsigned lane = threadIdx.x & 31, b0 = (threadIdx.x >> 5) * 64;
        q0 = r[b0 + lane];
        q1 = r[b0 + 32 + lane];
    }
    int4 v[4];
    float s[4];
#pragma unroll
    for (unsigned k = 0; k < 4; k++) {
        const unsigned char *row = w + (size_t)(k * H + base + rr) * RB;
        v[k] = q6Unpack16((const unsigned *)(row + 12 * t));
        s[k] = __half2float(((const __half *)(row + 192))[t / 4]);
    }
    if (threadIdx.x < 128) {
        unsigned lane = threadIdx.x & 31, b0 = (threadIdx.x >> 5) * 64;
        float a = siluf(q0 * inv_hc), b = siluf(q1 * inv_hc);
        float m = fmaxf(fabsf(a), fabsf(b));
        for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
        float iv = m > 0.f ? 127.f / m : 0.f;
        sq[b0 + lane] = (signed char)__float2int_rn(a * iv);
        sq[b0 + 32 + lane] = (signed char)__float2int_rn(b * iv);
        if (lane == 0) ss[b0 / 64] = m / 127.f;
    }
    __syncthreads();
    const int4 a = ((const int4 *)sq)[t];
    const float sx = ss[t / 4];
    int d[4];
#pragma unroll
    for (unsigned k = 0; k < 4; k++) {
        d[k] = __dp4a(v[k].x, a.x, 0);
        d[k] = __dp4a(v[k].y, a.y, d[k]);
        d[k] = __dp4a(v[k].z, a.z, d[k]);
        d[k] = __dp4a(v[k].w, a.w, d[k]);
    }
    float acc[4];
#pragma unroll
    for (unsigned k = 0; k < 4; k++) acc[k] = __fmul_rn(__fmul_rn(s[k], sx), (float)d[k]);
    for (int o = 8; o > 0; o >>= 1) {
#pragma unroll
        for (unsigned k = 0; k < 4; k++) acc[k] = __fadd_rn(acc[k], __shfl_down_sync(0xffffffffu, acc[k], o));
    }
    if (t == 0) {
        float m = 0.f;
#pragma unroll
        for (unsigned k = 0; k < 4; k++) m = __fmaf_rn(sigm(acc[k]), nv[k], m);
        out[base + rr] = m / 4.f;
    }
    __syncthreads();
    __threadfence();
    if (threadIdx.x == 0) is_last = (atomicAdd(cnt + grp, 1u) == 3u) ? 1u : 0u;
    __syncthreads();
    if (is_last && threadIdx.x < 32) {
        unsigned lane = threadIdx.x, gb = grp * 64;
        if (lane == 0) cnt[grp] = 0u;
        float a0 = ldcg_f32(out + gb + lane), b0 = ldcg_f32(out + gb + 32 + lane);
        float m = fmaxf(fabsf(a0), fabsf(b0));
        for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
        float iv = m > 0.f ? 127.f / m : 0.f;
        xq[gb + lane] = (signed char)__float2int_rn(a0 * iv);
        xq[gb + 32 + lane] = (signed char)__float2int_rn(b0 * iv);
        if (lane == 0) xs[grp] = m / 127.f;
    }
}
