// Int8 weights times int8 activations.
// ---- int8 weights x int8 activations (dp4a): activation traffic equals weight traffic ----

// sampler.argmax of each row of x ([rows][V], a block a row): the first of equal maxima;
// NaN and -inf never win; a row of only those gives 0.
__device__ __forceinline__ bool amBetter(float a, unsigned ai, float b, unsigned bi) {
    bool va = !isnan(a) && a != -INFINITY, vb = !isnan(b) && b != -INFINITY;
    return va && (!vb || a > b || (a == b && ai < bi));
}

__device__ __forceinline__ void amWarp(float &v, unsigned &i) {
    for (int o = 16; o > 0; o >>= 1) {
        float ov = __shfl_down_sync(0xffffffffu, v, o);
        unsigned oi = __shfl_down_sync(0xffffffffu, i, o);
        if (amBetter(ov, oi, v, i)) v = ov, i = oi;
    }
}

// Stage one: block (s, r) takes every gridDim.x-th 1024 of row r; its best into part[r][s]
// (value, index). The rule picks the same winner in any order.
extern "C" __global__ void __launch_bounds__(1024) k_argmax(const float *x, unsigned V, float *part) {
    __shared__ float bv[32];
    __shared__ unsigned bi[32];
    const float *r = x + (size_t)blockIdx.y * V;
    float v = -INFINITY;
    unsigned i = 0;
    for (unsigned j = blockIdx.x * blockDim.x + threadIdx.x; j < V; j += gridDim.x * blockDim.x)
        if (amBetter(r[j], j, v, i)) v = r[j], i = j;
    amWarp(v, i);
    if ((threadIdx.x & 31) == 0) bv[threadIdx.x / 32] = v, bi[threadIdx.x / 32] = i;
    __syncthreads();
    if (threadIdx.x < 32) {
        v = threadIdx.x < blockDim.x / 32 ? bv[threadIdx.x] : -INFINITY;
        i = threadIdx.x < blockDim.x / 32 ? bi[threadIdx.x] : 0;
        amWarp(v, i);
        float *p = part + 2 * ((size_t)blockIdx.y * gridDim.x + blockIdx.x);
        if (threadIdx.x == 0) p[0] = v, p[1] = __uint_as_float(i);
    }
}

// Stage two: row blockIdx.x's s (at most 32) parts into out (a warp a row).
extern "C" __global__ void k_argmax_fin(const float *part, unsigned s, unsigned *out) {
    const float *p = part + 2 * (size_t)blockIdx.x * s;
    float v = threadIdx.x < s ? p[2 * threadIdx.x] : -INFINITY;
    unsigned i = threadIdx.x < s ? __float_as_uint(p[2 * threadIdx.x + 1]) : 0;
    amWarp(v, i);
    if (threadIdx.x == 0) out[blockIdx.x] = (isnan(v) || v == -INFINITY) ? 0 : i;
}

// The K best of the pairs at(j), j = first, first + the grid's width, .. < n, by amBetter's order, best first:
// out[2k], out[2k + 1] the k-th's value and index. Past the last that can win: -inf. 1024 threads; thread 0 writes.
template <class At> __device__ __forceinline__ void amTop(At at, unsigned n, unsigned K, float *out) {
    __shared__ float bv[32], tv;
    __shared__ unsigned bi[32], ti;
    const unsigned first = blockIdx.x * blockDim.x + threadIdx.x, step = gridDim.x * blockDim.x;
    float lv = 0.f;
    unsigned li = 0; // the one taken last: the next is the best of those it beats
    for (unsigned k = 0; k < K; k++) {
        float v = -INFINITY;
        unsigned i = 0;
        for (unsigned j = first; j < n; j += step) {
            float a;
            unsigned ai;
            at(j, a, ai);
            if ((k == 0 || amBetter(lv, li, a, ai)) && amBetter(a, ai, v, i)) v = a, i = ai;
        }
        amWarp(v, i);
        if ((threadIdx.x & 31) == 0) bv[threadIdx.x / 32] = v, bi[threadIdx.x / 32] = i;
        __syncthreads();
        if (threadIdx.x < 32) {
            v = bv[threadIdx.x], i = bi[threadIdx.x];
            amWarp(v, i);
            if (threadIdx.x == 0) tv = v, ti = i;
        }
        __syncthreads();
        lv = tv, li = ti;
        if (threadIdx.x == 0) out[2 * k] = lv, out[2 * k + 1] = __uint_as_float(li);
    }
}

// The sampler's top_k on the card: the K best of each row of x ([rows][V]), ties the lower index. Stage one:
// block (s, r) takes every gridDim.x-th 1024 of row r, its K into part[r][s][K][2]. Grid (s, rows), 1024 threads.
extern "C" __global__ void __launch_bounds__(1024) k_top(const float *x, unsigned V, unsigned K, float *part) {
    const float *r = x + (size_t)blockIdx.y * V;
    amTop([=](unsigned j, float &v, unsigned &i) { v = r[j], i = j; }, V, K,
          part + 2 * (size_t)K * (blockIdx.y * gridDim.x + blockIdx.x));
}

// Stage two: row blockIdx.y's s parts into out[r][K][2]. Grid (1, rows), 1024 threads.
extern "C" __global__ void __launch_bounds__(1024) k_top_fin(const float *part, unsigned s, unsigned K, float *out) {
    const float *p = part + 2 * (size_t)blockIdx.y * s * K;
    amTop([=](unsigned j, float &v, unsigned &i) { v = p[2 * j], i = __float_as_uint(p[2 * j + 1]); }, s * K, K,
          out + 2 * (size_t)blockIdx.y * K);
}

// Busy for ns nanoseconds (the profiler queues launches behind it).
#if defined(ZINC_HIP) && !defined(__CUDACC_RTC__)
extern "C" __global__ void k_spin(unsigned long long ns) { // wall_clock64 ticks 100 MHz
    unsigned long long t0 = wall_clock64();
    while ((wall_clock64() - t0) * 10 < ns) {}
}
#else
extern "C" __global__ void k_spin(unsigned long long ns) {
    unsigned long long t0, t;
    asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t0));
    do asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t)); while (t - t0 < ns);
}
#endif

// x as int8 with one f32 scale per 64 (one warp per group of 64; 2 values a lane).
extern "C" __global__ void k_quant_x(const float *x, signed char *xq, float *xs, unsigned cols) {
    unsigned g = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32, lane = threadIdx.x & 31;
    if (g * 64 >= cols) return;
    float a = x[g * 64 + lane], b = x[g * 64 + 32 + lane];
    float m = fmaxf(fabsf(a), fabsf(b));
    for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
    float s = m / 127.f, inv = m > 0.f ? 127.f / m : 0.f;
    xq[g * 64 + lane] = (signed char)__float2int_rn(a * inv);
    xq[g * 64 + 32 + lane] = (signed char)__float2int_rn(b * inv);
    if (lane == 0) xs[g] = s;
}

__device__ __forceinline__ float rowPartQ8Q8(const unsigned char *w, const signed char *xq, const float *xs, size_t row, unsigned cols, unsigned t, unsigned n) {
    const unsigned char *r = w + row * q8RowBytes(cols);
    const __half *sc = (const __half *)(r + cols);
    float acc = 0.f;
    for (unsigned j = t; j < cols / 16; j += n) {
        int4 v = ((const int4 *)r)[j];
        int4 a = ((const int4 *)xq)[j];
        int d = __dp4a(v.x, a.x, 0);
        d = __dp4a(v.y, a.y, d);
        d = __dp4a(v.z, a.z, d);
        d = __dp4a(v.w, a.w, d);
        acc += __half2float(sc[j / 4]) * xs[j / 4] * (float)d;
    }
    return acc;
}

extern "C" __global__ void mv_warp_q8q8(const unsigned char *w, const signed char *xq, const float *xs, float *y, unsigned rows, unsigned cols) {
    unsigned row = (blockIdx.x * blockDim.x + threadIdx.x) / 32, lane = threadIdx.x & 31;
    if (row >= rows) return;
    float s = warpSum(rowPartQ8Q8(w, xq, xs, row, cols, lane, 32));
    if (lane == 0) y[row] = s;
}

extern "C" __global__ void mv_block_q8q8(const unsigned char *w, const signed char *xq, const float *xs, float *y, unsigned rows, unsigned cols) {
    (void)rows;
    __shared__ float part[8];
    float s = warpSum(rowPartQ8Q8(w, xq, xs, blockIdx.x, cols, threadIdx.x, blockDim.x));
    if ((threadIdx.x & 31) == 0) part[threadIdx.x / 32] = s;
    __syncthreads();
    if (threadIdx.x < 32) {
        s = threadIdx.x < blockDim.x / 32 ? part[threadIdx.x] : 0.f;
        s = warpSum(s);
        if (threadIdx.x == 0) y[blockIdx.x] = s;
    }
}
