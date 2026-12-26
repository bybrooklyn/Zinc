// GPU half of `zn quant --gptq` (engine/gptq_gpu.zig). Every output element is summed in
// the order linalg.gemm sums it: from 0 over k in blocks of 256, then C += alpha * sum.
// Built with --fmad=false (mul then add, as the CPU code), so the results are bit-identical.
//   nvcc -ptx -arch=compute_75 -O3 --fmad=false gptq.cu -o gptq.ptx   (zig build ptx)

#include <cuda_fp16.h>

#define BK 16
#define KC 256u

// flags: 1 A is stored transposed (A[p * lda + i]), 2 B is (B[j * ldb + p]),
// 4 only rows >= the column's 128-tile (linalg.gemmLower), 8 C starts at zero.
__device__ __forceinline__ float at(const float *p, size_t i) { return p[i]; }
__device__ __forceinline__ float at(const unsigned short *p, size_t i) { return __uint_as_float((unsigned)p[i] << 16); } // BF16

template <typename TB>
__device__ __forceinline__ void gemm(const float *__restrict__ A, const TB *__restrict__ B, float *__restrict__ C, unsigned m, unsigned n, unsigned k, unsigned lda, unsigned ldb, unsigned ldc, float alpha, unsigned flags) {
    __shared__ float As[BK][64];
    __shared__ float Bs[BK][64];
    const unsigned i0 = blockIdx.y * 64, j0 = blockIdx.x * 64;
    const bool lower = flags & 4u;
    if (lower && i0 + 63 < j0 / 128 * 128) return;
    const unsigned lid = threadIdx.x;
    const unsigned r = i0 + (lid >> 4) * 4, c = j0 + (lid & 15u) * 4;
    float acc[4][4];
    for (unsigned k0 = 0; k0 < k; k0 += KC) {
        const unsigned kend = k0 + KC < k ? k0 + KC : k;
#pragma unroll
        for (int i = 0; i < 4; i++)
#pragma unroll
            for (int j = 0; j < 4; j++) acc[i][j] = 0.f;
        for (unsigned p0 = k0; p0 < kend; p0 += BK) {
            const unsigned pn = kend - p0 < BK ? kend - p0 : BK;
#pragma unroll
            for (int q = 0; q < 4; q++) {
                const unsigned idx = lid + q * 256, p = idx >> 6, x = idx & 63u;
                As[p][x] = (p < pn && i0 + x < m) ? A[(flags & 1u) ? (size_t)(p0 + p) * lda + i0 + x : (size_t)(i0 + x) * lda + p0 + p] : 0.f;
                Bs[p][x] = (p < pn && j0 + x < n) ? at(B, (flags & 2u) ? (size_t)(j0 + x) * ldb + p0 + p : (size_t)(p0 + p) * ldb + j0 + x) : 0.f;
            }
            __syncthreads();
            for (unsigned p = 0; p < pn; p++) {
                float a[4], b[4];
#pragma unroll
                for (int i = 0; i < 4; i++) a[i] = As[p][r - i0 + i];
#pragma unroll
                for (int j = 0; j < 4; j++) b[j] = Bs[p][c - j0 + j];
#pragma unroll
                for (int i = 0; i < 4; i++)
#pragma unroll
                    for (int j = 0; j < 4; j++) acc[i][j] += a[i] * b[j];
            }
            __syncthreads();
        }
#pragma unroll
        for (int i = 0; i < 4; i++)
#pragma unroll
            for (int j = 0; j < 4; j++) {
                const unsigned row = r + i, col = c + j;
                if (row >= m || col >= n || (lower && row < col / 128 * 128)) continue;
                float *out = C + (size_t)row * ldc + col;
                const float base = (k0 == 0 && (flags & 8u)) ? 0.f : *out;
                *out = base + alpha * acc[i][j];
            }
    }
}

extern "C" __global__ void __launch_bounds__(256) gq_gemm(const float *__restrict__ A, const float *__restrict__ B, float *__restrict__ C,
        unsigned m, unsigned n, unsigned k, unsigned lda, unsigned ldb, unsigned ldc, float alpha, unsigned flags) {
    gemm(A, B, C, m, n, k, lda, ldb, ldc, alpha, flags);
}

// B in BF16
extern "C" __global__ void __launch_bounds__(256) gq_gemm16(const float *__restrict__ A, const unsigned short *__restrict__ B, float *__restrict__ C,
        unsigned m, unsigned n, unsigned k, unsigned lda, unsigned ldb, unsigned ldc, float alpha, unsigned flags) {
    gemm(A, B, C, m, n, k, lda, ldb, ldc, alpha, flags);
}

// The walk's routed experts (gptq_gpu.Experts). A slot is token * k + i; order lists the slots by expert.
// xs[r] = x[order[r] / k], r < n
extern "C" __global__ void gq_rows(const float *__restrict__ x, const unsigned *__restrict__ order, float *__restrict__ xs, unsigned n, unsigned k, unsigned H) {
    const unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= n * H) return;
    const unsigned r = i / H;
    xs[i] = x[(size_t)(order[r] / k) * H + (i - r * H)];
}

// act[r][i] = silu(y[r][i]) * y[r][I + i], r < n
extern "C" __global__ void gq_act(const float *__restrict__ y, float *__restrict__ act, unsigned n, unsigned I) {
    const unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= n * I) return;
    const unsigned r = i / I, c = i - r * I;
    const float g = y[(size_t)r * 2 * I + c];
    act[i] = g * (1.f / (1.f + expf(-g))) * y[(size_t)r * 2 * I + I + c];
}

// out[t] = sum over token t's rows r = at[t * k + i] (~0: none left) of w[order[r]] * ys[r], t < n
extern "C" __global__ void gq_sum(const float *__restrict__ ys, const float *__restrict__ w, const unsigned *__restrict__ order, const unsigned *__restrict__ at_, float *__restrict__ out, unsigned n, unsigned k, unsigned H) {
    const unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= n * H) return;
    const unsigned t = i / H, c = i - t * H;
    float s = 0.f;
    for (unsigned j = 0; j < k; j++) {
        const unsigned r = at_[t * k + j];
        if (r == ~0u) break;
        s += w[order[r]] * ys[(size_t)r * H + c];
    }
    out[i] = s;
}

// dst[r][c] = src[r][c] for r < rows, c < cols.
extern "C" __global__ void gq_copy(const float *__restrict__ src, float *__restrict__ dst, unsigned rows, unsigned cols, unsigned sstride, unsigned dstride) {
    const unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= rows * cols) return;
    const unsigned r = i / cols, c = i - r * cols;
    dst[(size_t)r * dstride + c] = src[(size_t)r * sstride + c];
}

// out[r] = sum_j Y[r][j] * W[r][j] in double, one thread a row.
extern "C" __global__ void gq_rowdot(const float *__restrict__ Y, const float *__restrict__ W, double *__restrict__ out, unsigned rows, unsigned cols) {
    const unsigned r = blockIdx.x * blockDim.x + threadIdx.x;
    if (r >= rows) return;
    double s = 0;
    for (unsigned j = 0; j < cols; j++) s += (double)Y[(size_t)r * cols + j] * (double)W[(size_t)r * cols + j];
    out[r] = s;
}

// GPTQ's rounding on a plain grid of any level count (engine/gptq_gpu.zig's gridErr): quantize.zig's group fit (clips, refits,
// f16 scale, weights vjj2) on the group's targets, then the columns' rounding with the feedback of columns() in order. One block
// a row, 128 threads a column. `search` 1 tries 13 scales in 0.7..1.3 of the fit, 2 those and 13 in 0.5..2.0; keeps the least error. `feedback` 0: plain rounding.
// The arithmetic is quantize.zig's; the sums run in other orders, so the results agree within rounding.
#define GQ_N 128
__constant__ const float gq_mul[13] = {0.70f, 0.75f, 0.80f, 0.85f, 0.90f, 0.95f, 1.00f, 1.05f, 1.10f, 1.15f, 1.20f, 1.25f, 1.30f};
__constant__ const float gq_mulw[13] = {0.50f, 0.60f, 0.70f, 0.80f, 0.90f, 1.00f, 1.10f, 1.25f, 1.40f, 1.55f, 1.70f, 1.85f, 2.00f};
__constant__ const float gq_clip[11] = {1.0f, 0.95f, 0.9f, 0.85f, 0.8f, 0.75f, 0.7f, 0.65f, 0.6f, 0.55f, 0.5f};

__device__ __forceinline__ double gq_bsum(double x, double *sh) {
    for (int o = 16; o > 0; o >>= 1) x += __shfl_down_sync(0xffffffffu, x, o);
    if ((threadIdx.x & 31) == 0) sh[threadIdx.x >> 5] = x;
    __syncthreads();
    const double s = (sh[0] + sh[1]) + (sh[2] + sh[3]);
    __syncthreads();
    return s;
}
__device__ __forceinline__ float gq_bmax(float x, float *sh) {
    for (int o = 16; o > 0; o >>= 1) x = fmaxf(x, __shfl_down_sync(0xffffffffu, x, o));
    if ((threadIdx.x & 31) == 0) sh[threadIdx.x >> 5] = x;
    __syncthreads();
    const float s = fmaxf(fmaxf(sh[0], sh[1]), fmaxf(sh[2], sh[3]));
    __syncthreads();
    return s;
}
// quantize.zig's code and qval: the level q = 2c - (L - 1) nearest to z / d
__device__ __forceinline__ float gq_lvl(float z, float d, float lm1) {
    const float c = fminf(fmaxf(roundf((z / d + lm1) / 2.0f), 0.f), lm1);
    return c + c - lm1;
}
__device__ __forceinline__ float gq_f16(float x) { return __half2float(__float2half_rn(x)); }

// The columns' rounding at scale D (f16-exact) from the targets x0 (this thread's column); returns the weighted error
// sum vjj2 (t - q)^2 over the group, and writes e = w - q to eout (stride d) when given. The feedback as columns() does it.
__device__ double gq_run(float x0, float wv, float vv, const float *c, unsigned d, float D, float lm1, unsigned feedback, float *eout, double *dred, float *ee) {
    const unsigned j = threadIdx.x;
    const float inv = D != 0.f ? 1.f / D : 0.f;
    float xt = x0, mine = 0.f;
    for (unsigned s = 0; s < GQ_N; s++) {
        if (s == j) {
            const float cf = fminf(fmaxf(roundf((xt * inv + lm1) * 0.5f), 0.f), lm1);
            const float q = D * (cf + cf - lm1);
            const float ej = wv - q, df = xt - q;
            mine = vv * df * df;
            if (eout) eout[j] = ej;
            *ee = ej;
        }
        __syncthreads();
        if (feedback && j > s) xt = xt + c[(size_t)s * d + j] * *ee;
        __syncthreads();
    }
    return gq_bsum((double)mine, dred);
}

extern "C" __global__ void __launch_bounds__(GQ_N) gq_grid(const float *__restrict__ t, const float *__restrict__ w, const float *__restrict__ c, const float *__restrict__ v,
        float *__restrict__ e, unsigned d, unsigned L, unsigned search, unsigned feedback) {
    __shared__ double dred[4];
    __shared__ float fred[4], ee;
    const unsigned r = blockIdx.x, j = threadIdx.x;
    const float lm1 = (float)(L - 1);
    const float x0 = t[(size_t)r * GQ_N + j], wv = w[(size_t)r * d + j], vv = v[j];
    const float amax = gq_bmax(fabsf(x0), fred);
    float best_d = 0.f;
    if (amax > 0.f) {
        double best_err = __longlong_as_double(0x7ff0000000000000LL);
        for (int ci = 0; ci < 11; ci++) {
            float dd = gq_clip[ci] * amax / lm1;
            for (int it = 0; it < 4; it++) {
                const float qu = gq_lvl(x0, dd, lm1);
                const double nf = gq_bsum((double)(vv * x0 * qu), dred);
                const double df_ = gq_bsum((double)(vv * qu * qu), dred);
                if (df_ == 0 || nf <= 0) break;
                dd = (float)(nf / df_);
            }
            const float d16 = gq_f16(dd);
            if (d16 == 0.f) continue;
            const float rr = x0 - d16 * gq_lvl(x0, d16, lm1);
            const double err = gq_bsum((double)(vv * rr * rr), dred);
            if (err < best_err) { best_err = err; best_d = d16; }
        }
    }
    float D = best_d;
    if (search) {
        double best = __longlong_as_double(0x7ff0000000000000LL);
        for (int m = 0; m < (search == 2 ? 26 : 13); m++) {
            const float Dm = gq_f16(best_d * (m >= 13 ? gq_mulw[m - 13] : gq_mul[m]));
            if (Dm == 0.f) continue;
            const double err = gq_run(x0, wv, vv, c, d, Dm, lm1, feedback, nullptr, dred, &ee);
            if (err < best) { best = err; D = Dm; }
        }
    }
    gq_run(x0, wv, vv, c, d, D, lm1, feedback, e + (size_t)r * d, dred, &ee);
}

#include "gptq_tcq4.cuh"
#include "gptq_tcq3r.cuh"
