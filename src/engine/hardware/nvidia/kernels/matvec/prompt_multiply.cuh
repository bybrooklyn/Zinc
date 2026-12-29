// A matrix times many vectors, for prompts.
// ---- prefill GEMM: Y[t][r] = W[r] . X[t], int8 weights and int8 activations (scale per 64) ----
// A block takes 64 rows x 32 tokens. Per 64-column group it stages the weight tile and the
// activation tile in shared memory (rows padded to 80 bytes: no bank conflicts on 16-byte
// reads) and each thread accumulates 2 rows x 4 tokens with dp4a; the weights are read
// once per 32 tokens instead of once per 8.
#define MM_TR 64
#define MM_TN 32
#define MM_S 80

__device__ __forceinline__ int dp4a4(int4 a, int4 b, int acc) {
    acc = __dp4a(a.x, b.x, acc);
    acc = __dp4a(a.y, b.y, acc);
    acc = __dp4a(a.z, b.z, acc);
    return __dp4a(a.w, b.w, acc);
}

extern "C" __global__ void __launch_bounds__(256) mm_q8q8(const unsigned char *w, const signed char *xq, const float *xs, float *y,
                                                          unsigned rows, unsigned cols, unsigned n) {
    __shared__ __align__(16) signed char sW[MM_TR * MM_S];
    __shared__ __align__(16) signed char sX[MM_TN * MM_S];
    __shared__ float sws[MM_TR], sxs[MM_TN];
    unsigned tid = threadIdx.x;
    unsigned r0 = blockIdx.x * MM_TR, t0 = blockIdx.y * MM_TN;
    size_t rb = q8RowBytes(cols);
    unsigned ng = cols / 64;
    unsigned tr = tid & 31, tt = tid >> 5; // rows tr, tr+32; tokens tt, tt+8, tt+16, tt+24
    float acc[2][4];
#pragma unroll
    for (int r = 0; r < 2; r++)
#pragma unroll
        for (int k = 0; k < 4; k++) acc[r][k] = 0.f;
    for (unsigned g = 0; g < ng; g++) {
        {
            unsigned r = tid >> 2, c = tid & 3;
            int4 v = make_int4(0, 0, 0, 0);
            if (r0 + r < rows) v = *(const int4 *)AL(w + (size_t)(r0 + r) * rb + g * 64 + c * 16, 16);
            *(int4 *)AL(sW + r * MM_S + c * 16, 16) = v;
        }
        if (tid < 128) {
            unsigned t = tid >> 2, c = tid & 3;
            int4 v = make_int4(0, 0, 0, 0);
            if (t0 + t < n) v = *(const int4 *)AL(xq + (size_t)(t0 + t) * cols + g * 64 + c * 16, 16);
            *(int4 *)AL(sX + t * MM_S + c * 16, 16) = v;
        } else if (tid < 192) {
            unsigned r = tid - 128;
            sws[r] = r0 + r < rows ? __half2float(((const __half *)(w + (size_t)(r0 + r) * rb + cols))[g]) : 0.f;
        } else if (tid < 224) {
            unsigned t = tid - 192;
            sxs[t] = t0 + t < n ? xs[(size_t)(t0 + t) * ng + g] : 0.f;
        }
        __syncthreads();
        int ai[2][4];
#pragma unroll
        for (int r = 0; r < 2; r++)
#pragma unroll
            for (int k = 0; k < 4; k++) ai[r][k] = 0;
#pragma unroll
        for (int c = 0; c < 4; c++) {
            int4 w0 = *(const int4 *)AL(sW + tr * MM_S + c * 16, 16);
            int4 w1 = *(const int4 *)AL(sW + (tr + 32) * MM_S + c * 16, 16);
#pragma unroll
            for (int k = 0; k < 4; k++) {
                int4 xv = *(const int4 *)AL(sX + (tt + 8 * k) * MM_S + c * 16, 16);
                ai[0][k] = dp4a4(w0, xv, ai[0][k]);
                ai[1][k] = dp4a4(w1, xv, ai[1][k]);
            }
        }
#pragma unroll
        for (int r = 0; r < 2; r++)
#pragma unroll
            for (int k = 0; k < 4; k++) acc[r][k] += (float)ai[r][k] * sws[tr + 32 * r] * sxs[tt + 8 * k];
        __syncthreads();
    }
#pragma unroll
    for (int r = 0; r < 2; r++)
#pragma unroll
        for (int k = 0; k < 4; k++) {
            unsigned row = r0 + tr + 32 * r, t = t0 + tt + 8 * k;
            if (row < rows && t < n) y[(size_t)t * rows + row] = acc[r][k];
        }
}

// Fused prefill hyper-connection up GEMM + sigmoid mix + optional int8 quant (dp4a, HIP and non-sm80):
// 64 rows x 32 tokens across all 4 streams (hc = 4, cols = 256).
extern "C" __global__ void __launch_bounds__(256) mm_hc_up_mix(const unsigned char *w, const float *rank, const float *normed,
                                                               float *out, signed char *xq, float *xs, unsigned H, unsigned n, float inv_hc) {
    __shared__ __align__(16) union {
        struct {
            signed char sX[4][MM_TN * MM_S];
            signed char sW[MM_TR * MM_S];
            float sws[MM_TR];
            float sxs[4][MM_TN];
        } p1;
        float sOut[MM_TN][65];
    } sm;
    unsigned tid = threadIdx.x, lane = tid & 31, wp = tid >> 5;
    unsigned nj = H / 64, pid = blockIdx.x;
    unsigned j0 = (pid % nj) * 64, t0 = (pid / nj) * MM_TN;
    for (unsigned idx = wp; idx < 4 * MM_TN; idx += 8) {
        unsigned lt = idx >> 2, g = idx & 3, t = t0 + lt;
        if (t < n) {
            const float *rp = rank + (size_t)t * 256 + g * 64;
            float a = siluf(rp[lane] * inv_hc), b = siluf(rp[32 + lane] * inv_hc);
            float m = fmaxf(fabsf(a), fabsf(b));
            for (int sh = 16; sh > 0; sh >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, sh));
            float iv = m > 0.f ? 127.f / m : 0.f;
            sm.p1.sX[g][lt * MM_S + lane] = (signed char)__float2int_rn(a * iv);
            sm.p1.sX[g][lt * MM_S + 32 + lane] = (signed char)__float2int_rn(b * iv);
            if (lane == 0) sm.p1.sxs[g][lt] = m / 127.f;
        } else {
            sm.p1.sX[g][lt * MM_S + lane] = 0;
            sm.p1.sX[g][lt * MM_S + 32 + lane] = 0;
            if (lane == 0) sm.p1.sxs[g][lt] = 0.f;
        }
    }
    __syncthreads();
    size_t rb = q8RowBytes(256);
    unsigned tr = tid & 31, tt = tid >> 5;
    float mix[2][4];
#pragma unroll
    for (int r = 0; r < 2; r++)
#pragma unroll
        for (int k = 0; k < 4; k++) mix[r][k] = 0.f;
    for (unsigned st = 0; st < 4; st++) {
        unsigned rbase = st * H + j0;
        float gacc[2][4];
#pragma unroll
        for (int r = 0; r < 2; r++)
#pragma unroll
            for (int k = 0; k < 4; k++) gacc[r][k] = 0.f;
        for (unsigned g = 0; g < 4; g++) {
            unsigned r = tid >> 2, c = tid & 3;
            *(int4 *)AL(sm.p1.sW + r * MM_S + c * 16, 16) = *(const int4 *)AL(w + (size_t)(rbase + r) * rb + g * 64 + c * 16, 16);
            if (tid < 64) sm.p1.sws[tid] = __half2float(((const __half *)(w + (size_t)(rbase + tid) * rb + 256))[g]);
            __syncthreads();
            int ai[2][4] = {};
#pragma unroll
            for (int c4 = 0; c4 < 4; c4++) {
                int4 w0 = *(const int4 *)AL(sm.p1.sW + tr * MM_S + c4 * 16, 16);
                int4 w1 = *(const int4 *)AL(sm.p1.sW + (tr + 32) * MM_S + c4 * 16, 16);
#pragma unroll
                for (int k = 0; k < 4; k++) {
                    int4 xv = *(const int4 *)AL(sm.p1.sX[g] + (tt + 8 * k) * MM_S + c4 * 16, 16);
                    ai[0][k] = dp4a4(w0, xv, ai[0][k]);
                    ai[1][k] = dp4a4(w1, xv, ai[1][k]);
                }
            }
#pragma unroll
            for (int r2 = 0; r2 < 2; r2++)
#pragma unroll
                for (int k = 0; k < 4; k++) gacc[r2][k] += (float)ai[r2][k] * sm.p1.sws[tr + 32 * r2] * sm.p1.sxs[g][tt + 8 * k];
            __syncthreads();
        }
#pragma unroll
        for (int k = 0; k < 4; k++) {
            unsigned t = t0 + tt + 8 * k;
            if (t < n) {
                const float *np = normed + ((size_t)t * 4 + st) * H + j0;
                mix[0][k] += sigm(gacc[0][k]) * np[tr];
                mix[1][k] += sigm(gacc[1][k]) * np[tr + 32];
            }
        }
    }
    __syncthreads();
#pragma unroll
    for (int k = 0; k < 4; k++) {
        unsigned lt = tt + 8 * k;
        sm.sOut[lt][tr] = mix[0][k] * 0.25f;
        sm.sOut[lt][tr + 32] = mix[1][k] * 0.25f;
    }
    __syncthreads();
    unsigned sub = lane & 15, hlt = lane >> 4, c4 = sub * 4;
#pragma unroll
    for (unsigned dt = 0; dt < MM_TN; dt += 16) {
        unsigned lt = dt + wp * 2 + hlt, t = t0 + lt;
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

// mm_q8q8 on the tensor cores (int8 mma m8n8k16, sm_75+): a block takes 64 rows x 64
// tokens, 4 warps of 32 x 32. Per 64-column group the tiles go to shared memory (the next
// group's are loaded into registers meanwhile), ldmatrix hands each warp its fragments and
// the int32 sums take the scales as mm_q8q8 does (same products, same order: same floats).
// Not in the sm_61 build (matvec_sm61.ptx).
#if !defined(ZINC_HIP) && (!defined(__CUDA_ARCH__) || __CUDA_ARCH__ >= 750)
__device__ __forceinline__ void ldsm4(unsigned &a, unsigned &b, unsigned &c, unsigned &d, const void *p) {
    unsigned s = (unsigned)__cvta_generic_to_shared(p);
    asm volatile("ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%0,%1,%2,%3}, [%4];" : "=r"(a), "=r"(b), "=r"(c), "=r"(d) : "r"(s));
}

__device__ __forceinline__ void mma8816(int *d, unsigned a, unsigned b) {
    asm volatile("mma.sync.aligned.m8n8k16.row.col.s32.s8.s8.s32 {%0,%1}, {%2}, {%3}, {%0,%1};" : "+r"(d[0]), "+r"(d[1]) : "r"(a), "r"(b));
}

extern "C" __global__ void __launch_bounds__(128) mm_q8q8_tc(const unsigned char *w, const signed char *xq, const float *xs, float *y,
                                                             unsigned rows, unsigned cols, unsigned n) {
    __shared__ __align__(16) signed char sW[2][64 * MM_S];
    __shared__ __align__(16) signed char sX[2][64 * MM_S];
    __shared__ float sws[2][64], sxs[2][64];
    unsigned tid = threadIdx.x, lane = tid & 31, wp = tid >> 5;
    unsigned r0 = blockIdx.x * 64, t0 = blockIdx.y * 64;
    unsigned wr = (wp & 1) * 32, wt = (wp >> 1) * 32; // this warp's rows and tokens in the tile
    size_t rb = q8RowBytes(cols);
    unsigned ng = cols / 64;
    // loads: rows/tokens tid/4 and 32 + tid/4, 16 bytes at (tid & 3) * 16; scale tid & 63
    unsigned lr = tid >> 2, lc = (tid & 3) * 16;
    int4 vw[2], vx[2];
    float vs;
    auto fetch = [&](unsigned g) {
#pragma unroll
        for (int i = 0; i < 2; i++) {
            unsigned r = r0 + lr + 32 * i, t = t0 + lr + 32 * i;
            vw[i] = r < rows ? *(const int4 *)(w + (size_t)r * rb + g * 64 + lc) : make_int4(0, 0, 0, 0);
            vx[i] = t < n ? *(const int4 *)(xq + (size_t)t * cols + g * 64 + lc) : make_int4(0, 0, 0, 0);
        }
        unsigned k = tid & 63;
        if (tid < 64) vs = r0 + k < rows ? __half2float(((const __half *)(w + (size_t)(r0 + k) * rb + cols))[g]) : 0.f;
        else vs = t0 + k < n ? xs[(size_t)(t0 + k) * ng + g] : 0.f;
    };
    auto stash = [&](int b) {
#pragma unroll
        for (int i = 0; i < 2; i++) {
            *(int4 *)(sW[b] + (lr + 32 * i) * MM_S + lc) = vw[i];
            *(int4 *)(sX[b] + (lr + 32 * i) * MM_S + lc) = vx[i];
        }
        if (tid < 64) sws[b][tid] = vs;
        else sxs[b][tid - 64] = vs;
    };
    float acc[4][4][2];
#pragma unroll
    for (int i = 0; i < 4; i++)
#pragma unroll
        for (int j = 0; j < 4; j++) acc[i][j][0] = acc[i][j][1] = 0.f;
    fetch(0);
    stash(0);
    __syncthreads();
    // ldmatrix: lane l gives row l % 8 of matrix l / 8 (16 bytes at k = 16 * (l / 8))
    unsigned lo = (lane & 7) * MM_S + (lane >> 3) * 16;
    for (unsigned g = 0; g < ng; g++) {
        int b = g & 1;
        if (g + 1 < ng) fetch(g + 1);
        unsigned fa[4][4], fb[4][4];
#pragma unroll
        for (int i = 0; i < 4; i++) {
            ldsm4(fa[i][0], fa[i][1], fa[i][2], fa[i][3], sW[b] + (wr + 8 * i) * MM_S + lo);
            ldsm4(fb[i][0], fb[i][1], fb[i][2], fb[i][3], sX[b] + (wt + 8 * i) * MM_S + lo);
        }
        int ci[4][4][2];
#pragma unroll
        for (int i = 0; i < 4; i++)
#pragma unroll
            for (int j = 0; j < 4; j++) {
                ci[i][j][0] = ci[i][j][1] = 0;
#pragma unroll
                for (int k = 0; k < 4; k++) mma8816(ci[i][j], fa[i][k], fb[j][k]);
            }
        // C fragment: row lane / 4, tokens 2 (lane % 4) and +1
#pragma unroll
        for (int i = 0; i < 4; i++) {
            float s = sws[b][wr + 8 * i + (lane >> 2)];
#pragma unroll
            for (int j = 0; j < 4; j++)
#pragma unroll
                for (int e = 0; e < 2; e++) acc[i][j][e] += (float)ci[i][j][e] * s * sxs[b][wt + 8 * j + 2 * (lane & 3) + e];
        }
        if (g + 1 < ng) stash(b ^ 1);
        __syncthreads();
    }
#pragma unroll
    for (int i = 0; i < 4; i++)
#pragma unroll
        for (int j = 0; j < 4; j++)
#pragma unroll
            for (int e = 0; e < 2; e++) {
                unsigned row = r0 + wr + 8 * i + (lane >> 2), t = t0 + wt + 8 * j + 2 * (lane & 3) + e;
                if (row < rows && t < n) y[(size_t)t * rows + row] = acc[i][j][e];
            }
}

#elif defined(ZHIP_WMMA)
// mm_q8q8 on AMD RDNA3/4 matrix cores (v_wmma_i32_16x16x16_iu8, wave32): 64 rows x 64
// tokens, 4 waves of 32 x 32. A = X (tokens), B^T = W (weight rows) so col = lane & 15
// is weight row (coalesced stores, one sws per lane) and row is token.
extern "C" __global__ void __launch_bounds__(128) mm_q8q8_tc(const unsigned char *w, const signed char *xq, const float *xs, float *y,
                                                             unsigned rows, unsigned cols, unsigned n) {
    __shared__ __align__(16) signed char sW[2][64 * MM_S];
    __shared__ __align__(16) signed char sX[2][64 * MM_S];
    __shared__ float sws[2][64], sxs[2][64];
    unsigned tid = threadIdx.x, lane = tid & 31, wp = tid >> 5;
    unsigned r0 = blockIdx.x * 64, t0 = blockIdx.y * 64;
    unsigned wr = (wp & 1) * 32, wt = (wp >> 1) * 32;
    size_t rb = q8RowBytes(cols);
    unsigned ng = cols / 64;
    unsigned lr = tid >> 2, lc = (tid & 3) * 16;
    int4 vw[2], vx[2];
    float vs;
    auto fetch = [&](unsigned g) {
#pragma unroll
        for (int i = 0; i < 2; i++) {
            unsigned r = r0 + lr + 32 * i, t = t0 + lr + 32 * i;
            vw[i] = r < rows ? *(const int4 *)(w + (size_t)r * rb + g * 64 + lc) : make_int4(0, 0, 0, 0);
            vx[i] = t < n ? *(const int4 *)(xq + (size_t)t * cols + g * 64 + lc) : make_int4(0, 0, 0, 0);
        }
        unsigned k = tid & 63;
        if (tid < 64) vs = r0 + k < rows ? __half2float(((const __half *)(w + (size_t)(r0 + k) * rb + cols))[g]) : 0.f;
        else vs = t0 + k < n ? xs[(size_t)(t0 + k) * ng + g] : 0.f;
    };
    auto stash = [&](int b) {
#pragma unroll
        for (int i = 0; i < 2; i++) {
            *(int4 *)(sW[b] + (lr + 32 * i) * MM_S + lc) = vw[i];
            *(int4 *)(sX[b] + (lr + 32 * i) * MM_S + lc) = vx[i];
        }
        if (tid < 64) sws[b][tid] = vs;
        else sxs[b][tid - 64] = vs;
    };
    float acc[2][2][8];
#pragma unroll
    for (int it = 0; it < 2; it++)
#pragma unroll
        for (int ir = 0; ir < 2; ir++)
#pragma unroll
            for (int e = 0; e < 8; e++) acc[it][ir][e] = 0.f;
    fetch(0);
    stash(0);
    __syncthreads();
    for (unsigned g = 0; g < ng; g++) {
        int b = g & 1;
        if (g + 1 < ng) fetch(g + 1);
        zhip_i32x8 ci[2][2];
#pragma unroll
        for (int it = 0; it < 2; it++)
#pragma unroll
            for (int ir = 0; ir < 2; ir++) ci[it][ir] = (zhip_i32x8){0, 0, 0, 0, 0, 0, 0, 0};
#pragma unroll
        for (unsigned k = 0; k < 4; k++) {
            zhip_wmma_frag fa[2], fb[2];
#pragma unroll
            for (int i = 0; i < 2; i++) {
                fa[i] = zhip_wmma_load(sX[b] + (wt + 16 * i) * MM_S, MM_S, lane, k * 16);
                fb[i] = zhip_wmma_load(sW[b] + (wr + 16 * i) * MM_S, MM_S, lane, k * 16);
            }
#pragma unroll
            for (int it = 0; it < 2; it++)
#pragma unroll
                for (int ir = 0; ir < 2; ir++) ci[it][ir] = zhip_wmma_s8(fa[it], fb[ir], ci[it][ir]);
        }
#pragma unroll
        for (int ir = 0; ir < 2; ir++) {
            float sw = sws[b][wr + 16 * ir + (lane & 15)];
#pragma unroll
            for (int it = 0; it < 2; it++)
#pragma unroll
                for (int e = 0; e < 8; e++) {
                    acc[it][ir][e] += (float)ci[it][ir][e] * sw * sxs[b][wt + 16 * it + ZHIP_WMMA_ROW(e, lane)];
                }
        }
        if (g + 1 < ng) stash(b ^ 1);
        __syncthreads();
    }
#pragma unroll
    for (int it = 0; it < 2; it++)
#pragma unroll
        for (int ir = 0; ir < 2; ir++) {
            unsigned row = r0 + wr + 16 * ir + (lane & 15);
            if (row >= rows) continue;
#pragma unroll
            for (int e = 0; e < 8; e++) {
                unsigned t = t0 + wt + 16 * it + ZHIP_WMMA_ROW(e, lane);
                if (t < n) y[(size_t)t * rows + row] = acc[it][ir][e];
            }
        }
}
#endif

// End of a decode MoE block in one launch (k_add_scaled_sig then k_inject_raw):
// streams[s][j] += 2 sigmoid(raw[s] / hc) * (y[j] + sigmoid(scale) * shy[j])
extern "C" __global__ void k_moe_out(float *streams, const float *y, const float *shy, const float *scale, const float *raw, unsigned H, unsigned hc) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= H * hc) return;
    unsigned j = i % H;
    streams[i] += 2.f * sigm(raw[i / H] / hc) * (y[j] + sigm(scale[0]) * shy[j]);
}
