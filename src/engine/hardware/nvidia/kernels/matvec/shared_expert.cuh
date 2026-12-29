// The shared expert's activation and down projection.
// k_silu_mul_q then mvs_q8q8_512_32 (the shared expert's down projection) in one launch: each
// block quantizes silu(g) * u itself (8 warps, a group of 64 each), then its 8 rows' sums are
// mvs_q8q8_512_32's, bit for bit.
extern "C" __global__ void __launch_bounds__(256) k_mv_silu_q8_512(const unsigned char *w, const float *g, const float *u, float *y,
                                                                   unsigned rows) {
    __shared__ __align__(16) signed char sq[512];
    __shared__ float ss[8];
    constexpr size_t RB = (512 + 512 / 32 + 15) & ~15u;
    const unsigned t = threadIdx.x & 31, rr = threadIdx.x >> 5, row = blockIdx.x * 8 + rr;
    const unsigned char *r = w + (size_t)(row < rows ? row : rows - 1) * RB;
    const int4 v = ((const int4 *)r)[t];
    const float s = __half2float(((const __half *)(r + 512))[t / 4]);
    const unsigned b0 = rr * 64;
    const float a0 = siluf(g[b0 + t]) * u[b0 + t], a1 = siluf(g[b0 + 32 + t]) * u[b0 + 32 + t];
    float m = fmaxf(fabsf(a0), fabsf(a1));
    for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
    const float iv = m > 0.f ? 127.f / m : 0.f;
    sq[b0 + t] = (signed char)__float2int_rn(a0 * iv);
    sq[b0 + 32 + t] = (signed char)__float2int_rn(a1 * iv);
    if (t == 0) ss[rr] = m / 127.f;
    __syncthreads();
    const int4 a = ((const int4 *)sq)[t];
    const float sx = ss[t / 4];
    int d = __dp4a(v.x, a.x, 0);
    d = __dp4a(v.y, a.y, d);
    d = __dp4a(v.z, a.z, d);
    d = __dp4a(v.w, a.w, d);
    float acc = 0.f;
    acc += s * sx * (float)d;
    for (int o = 16; o > 0; o >>= 1) acc += __shfl_down_sync(0xffffffffu, acc, o);
    if (t == 0 && row < rows) y[row] = acc;
}

// RW = 2 twin of k_mv_silu_q8_512: 16 rows/block (halves redundant silu+quant, streams weights)
extern "C" __global__ void __launch_bounds__(256) k_mv_silu_q8_512_r2(const unsigned char *w, const float *g, const float *u, float *y,
                                                                      unsigned rows) {
    __shared__ __align__(16) signed char sq[512];
    __shared__ float ss[8];
    constexpr size_t RB = (512 + 512 / 32 + 15) & ~15u;
    const unsigned t = threadIdx.x & 31, rr = threadIdx.x >> 5, row0 = blockIdx.x * 16 + rr * 2;
    const unsigned char *r0 = w + (size_t)(row0 < rows ? row0 : rows - 1) * RB;
    const unsigned char *r1 = w + (size_t)(row0 + 1 < rows ? row0 + 1 : rows - 1) * RB;
#if defined(__clang__) || defined(ZINC_HIP)
    const int4 v0 = ((const int4 *)r0)[t], v1 = ((const int4 *)r1)[t];
#else
    const int4 v0 = __ldcs(((const int4 *)r0) + t), v1 = __ldcs(((const int4 *)r1) + t);
#endif
    const float s0 = __half2float(((const __half *)(r0 + 512))[t / 4]);
    const float s1 = __half2float(((const __half *)(r1 + 512))[t / 4]);
    const unsigned b0 = rr * 64;
    const float a0 = siluf(g[b0 + t]) * u[b0 + t], a1 = siluf(g[b0 + 32 + t]) * u[b0 + 32 + t];
    float m = fmaxf(fabsf(a0), fabsf(a1));
    for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
    const float iv = m > 0.f ? 127.f / m : 0.f;
    sq[b0 + t] = (signed char)__float2int_rn(a0 * iv);
    sq[b0 + 32 + t] = (signed char)__float2int_rn(a1 * iv);
    if (t == 0) ss[rr] = m / 127.f;
    __syncthreads();
    const int4 a = ((const int4 *)sq)[t];
    const float sx = ss[t / 4];
    int d0 = __dp4a(v0.x, a.x, 0);
    d0 = __dp4a(v0.y, a.y, d0);
    d0 = __dp4a(v0.z, a.z, d0);
    d0 = __dp4a(v0.w, a.w, d0);
    int d1 = __dp4a(v1.x, a.x, 0);
    d1 = __dp4a(v1.y, a.y, d1);
    d1 = __dp4a(v1.z, a.z, d1);
    d1 = __dp4a(v1.w, a.w, d1);
    // _rn muls (not a plain product): clang (sm_61) otherwise contracts the first shuffle-add below into an FMA, skipping this rounding -- 1 ulp off mvs_q8q8_512_32
    float acc0 = __fmul_rn(__fmul_rn(s0, sx), (float)d0), acc1 = __fmul_rn(__fmul_rn(s1, sx), (float)d1);
    for (int o = 16; o > 0; o >>= 1) {
        acc0 += __shfl_down_sync(0xffffffffu, acc0, o);
        acc1 += __shfl_down_sync(0xffffffffu, acc1, o);
    }
    if (t == 0) {
        if (row0 < rows) y[row0] = acc0;
        if (row0 + 1 < rows) y[row0 + 1] = acc1;
    }
}

extern "C" __global__ void __launch_bounds__(256) k_mv_silu_q4_512_r2(const unsigned char *w, const float *g, const float *u, float *y,
                                                                      unsigned rows) {
    __shared__ __align__(16) signed char sq[512];
    __shared__ float ss[8];
    constexpr size_t RB = (512 / 2 + 512 / 32 + 15) & ~15u;
    const unsigned t = threadIdx.x & 31, rr = threadIdx.x >> 5, row0 = blockIdx.x * 16 + rr * 2;
    const unsigned char *r0 = w + (size_t)(row0 < rows ? row0 : rows - 1) * RB;
    const unsigned char *r1 = w + (size_t)(row0 + 1 < rows ? row0 + 1 : rows - 1) * RB;
    const int4 v0 = q4Unpack16((const uint2 *)(r0 + 8 * t)), v1 = q4Unpack16((const uint2 *)(r1 + 8 * t));
    const float s0 = __half2float(((const __half *)(r0 + 256))[t / 4]);
    const float s1 = __half2float(((const __half *)(r1 + 256))[t / 4]);
    const unsigned b0 = rr * 64;
    const float a0 = siluf(g[b0 + t]) * u[b0 + t], a1 = siluf(g[b0 + 32 + t]) * u[b0 + 32 + t];
    float m = fmaxf(fabsf(a0), fabsf(a1));
    for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
    const float iv = m > 0.f ? 127.f / m : 0.f;
    sq[b0 + t] = (signed char)__float2int_rn(a0 * iv);
    sq[b0 + 32 + t] = (signed char)__float2int_rn(a1 * iv);
    if (t == 0) ss[rr] = m / 127.f;
    __syncthreads();
    const int4 a = ((const int4 *)sq)[t];
    const float sx = ss[t / 4];
    int d0 = __dp4a(v0.x, a.x, 0);
    d0 = __dp4a(v0.y, a.y, d0);
    d0 = __dp4a(v0.z, a.z, d0);
    d0 = __dp4a(v0.w, a.w, d0);
    int d1 = __dp4a(v1.x, a.x, 0);
    d1 = __dp4a(v1.y, a.y, d1);
    d1 = __dp4a(v1.z, a.z, d1);
    d1 = __dp4a(v1.w, a.w, d1);
    float acc0 = __fmul_rn(__fmul_rn(s0, sx), (float)d0), acc1 = __fmul_rn(__fmul_rn(s1, sx), (float)d1); // _rn: see k_mv_silu_q8_512_r2
    for (int o = 16; o > 0; o >>= 1) {
        acc0 += __shfl_down_sync(0xffffffffu, acc0, o);
        acc1 += __shfl_down_sync(0xffffffffu, acc1, o);
    }
    if (t == 0) {
        if (row0 < rows) y[row0] = acc0;
        if (row0 + 1 < rows) y[row0 + 1] = acc1;
    }
}

extern "C" __global__ void __launch_bounds__(256) k_mv_silu_q6_512_r2(const unsigned char *w, const float *g, const float *u, float *y,
                                                                      unsigned rows) {
    __shared__ __align__(16) signed char sq[512];
    __shared__ float ss[8];
    constexpr size_t RB = (512 / 4 * 3 + 512 / 32 + 15) & ~15u;
    const unsigned t = threadIdx.x & 31, rr = threadIdx.x >> 5, row0 = blockIdx.x * 16 + rr * 2;
    const unsigned char *r0 = w + (size_t)(row0 < rows ? row0 : rows - 1) * RB;
    const unsigned char *r1 = w + (size_t)(row0 + 1 < rows ? row0 + 1 : rows - 1) * RB;
    const int4 v0 = q6Unpack16((const unsigned *)(r0 + 12 * t)), v1 = q6Unpack16((const unsigned *)(r1 + 12 * t));
    const float s0 = __half2float(((const __half *)(r0 + 384))[t / 4]);
    const float s1 = __half2float(((const __half *)(r1 + 384))[t / 4]);
    const unsigned b0 = rr * 64;
    const float a0 = siluf(g[b0 + t]) * u[b0 + t], a1 = siluf(g[b0 + 32 + t]) * u[b0 + 32 + t];
    float m = fmaxf(fabsf(a0), fabsf(a1));
    for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
    const float iv = m > 0.f ? 127.f / m : 0.f;
    sq[b0 + t] = (signed char)__float2int_rn(a0 * iv);
    sq[b0 + 32 + t] = (signed char)__float2int_rn(a1 * iv);
    if (t == 0) ss[rr] = m / 127.f;
    __syncthreads();
    const int4 a = ((const int4 *)sq)[t];
    const float sx = ss[t / 4];
    int d0 = __dp4a(v0.x, a.x, 0);
    d0 = __dp4a(v0.y, a.y, d0);
    d0 = __dp4a(v0.z, a.z, d0);
    d0 = __dp4a(v0.w, a.w, d0);
    int d1 = __dp4a(v1.x, a.x, 0);
    d1 = __dp4a(v1.y, a.y, d1);
    d1 = __dp4a(v1.z, a.z, d1);
    d1 = __dp4a(v1.w, a.w, d1);
    float acc0 = __fmul_rn(__fmul_rn(s0, sx), (float)d0), acc1 = __fmul_rn(__fmul_rn(s1, sx), (float)d1); // _rn: see k_mv_silu_q8_512_r2
    for (int o = 16; o > 0; o >>= 1) {
        acc0 += __shfl_down_sync(0xffffffffu, acc0, o);
        acc1 += __shfl_down_sync(0xffffffffu, acc1, o);
    }
    if (t == 0) {
        if (row0 < rows) y[row0] = acc0;
        if (row0 + 1 < rows) y[row0 + 1] = acc1;
    }
}

extern "C" __global__ void k_silu_mul_q(float *gt, const float *u, signed char *xq, float *xs, unsigned n) {
    unsigned g = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32, lane = threadIdx.x & 31;
    if (g * 64 >= n) return;
    unsigned b0 = g * 64;
    put64q(gt, xq, xs, b0, lane, siluf(gt[b0 + lane]) * u[b0 + lane], siluf(gt[b0 + 32 + lane]) * u[b0 + 32 + lane]);
}

// k_inject_act then k_inject for one token: streams[s][j] += 2 sigmoid(raw[s] / hc) * y[j]
extern "C" __global__ void k_inject_raw(float *streams, const float *y, const float *raw, unsigned H, unsigned hc) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= H * hc) return;
    streams[i] += 2.f * sigm(raw[i / H] / hc) * y[i % H];
}
