// The card half of the low-rate trellises' quantizer (engine/tcqlo_quant.zig): the GEMM and the row dot of gptq.cu, so
// every sum runs in the CPU's order, and the encoder (tcqlo_enc.cuh). Built with --fmad=false.
#include <cuda_fp16.h>
#include "tcqlo_enc.cuh"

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

// out[r] = sum_j Y[r][j] * W[r][j] in double, one thread a row.
extern "C" __global__ void gq_rowdot(const float *__restrict__ Y, const float *__restrict__ W, double *__restrict__ out, unsigned rows, unsigned cols) {
    const unsigned r = blockIdx.x * blockDim.x + threadIdx.x;
    if (r >= rows) return;
    double s = 0;
    for (unsigned j = 0; j < cols; j++) s += (double)Y[(size_t)r * cols + j] * (double)W[(size_t)r * cols + j];
    out[r] = s;
}

// e is w - q and codes u << 1 | P (stride d), scales the u16s (stride ng); tries 1 .. 5
#define XE_KERNEL(NAME, RATE) \
    extern "C" __global__ void __launch_bounds__(XE_S) NAME(const float *__restrict__ t, const float *__restrict__ w, const float *__restrict__ c, const float *__restrict__ v, \
            float *__restrict__ e, unsigned char *__restrict__ codes, unsigned short *__restrict__ scales, unsigned d, unsigned ng, unsigned tries) { \
        xe_row<RATE>(t, w, c, v, e, codes, scales, d, ng, tries); \
    }
XE_KERNEL(gq_tcqlo2, 0)
XE_KERNEL(gq_tcqlo15, 1)
XE_KERNEL(gq_tcqlo25, 2)
