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

#include "gptq_tcq4.cuh"
