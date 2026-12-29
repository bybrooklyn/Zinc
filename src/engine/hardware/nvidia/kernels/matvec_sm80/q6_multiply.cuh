// 6-bit weights on the tensor cores.
// ---- direct q6g weights on int8 mma m16n8k32 (skips k_q6_unpack, cuts weight traffic 25%) ----
#define T6_S 64 // 48 packed bytes + 16 pad: 16B-aligned and bank-conflict-free

__device__ __forceinline__ size_t q6RowBytes(unsigned cols) { return ((size_t)cols / 4 * 3 + cols / 32 + 15) & ~(size_t)15; }

__device__ __forceinline__ unsigned q6Extract4_80(const unsigned *p3, unsigned ac) {
    unsigned u;
    if (ac == 0) u = p3[0];
    else if (ac == 1) u = __funnelshift_r(p3[0], p3[1], 24);
    else if (ac == 2) u = __funnelshift_r(p3[1], p3[2], 16);
    else u = p3[2] >> 8;
    unsigned c0 = ((unsigned)(((int)(u << 26)) >> 26) & 0xffu);
    unsigned c1 = ((unsigned)(((int)(u << 20)) >> 26) & 0xffu) << 8;
    unsigned c2 = ((unsigned)(((int)(u << 14)) >> 26) & 0xffu) << 16;
    unsigned c3 = ((unsigned)(((int)(u << 8)) >> 26) & 0xffu) << 24;
    return c0 | c1 | c2 | c3;
}

template <int BM, int BN, int ST, int WMN>
__device__ __forceinline__ void gemm80_q6(const unsigned char *w, const signed char *xq, const float *xs, float *y,
                                          unsigned rows, unsigned cols, unsigned n) {
    constexpr int WM = BM / WMN, WN = BN / (8 / WMN), MI = WM / 16, NJ = WN / 8;
    constexpr unsigned GR = 8;
    __shared__ __align__(16) unsigned char sW6[ST][BM * T6_S];
    __shared__ __align__(16) signed char sX[ST][BN * T8_S];
    __shared__ unsigned sws[ST][BM];
    __shared__ float sxs[ST][BN];
    unsigned tid = threadIdx.x, lane = tid & 31, wp = tid >> 5;
    unsigned nr = (rows + BM - 1) / BM, nt = (n + BN - 1) / BN, pid = blockIdx.x;
    unsigned grp = pid / (GR * nt), fr = grp * GR, gs = min(GR, nr - fr), in = pid - grp * GR * nt;
    unsigned r0 = (fr + in % gs) * BM, t0 = in / gs * BN;
    unsigned wr = (wp % WMN) * WM, wt = (wp / WMN) * WN;
    size_t rb6 = q6RowBytes(cols);
    unsigned ng = cols / 64;
    auto load = [&](unsigned g, int s) {
#pragma unroll
        for (int i = tid; i < BM * 3; i += 256) {
            unsigned r = i / 3u, c = (i % 3u) * 16u;
            bool ok = r0 + r < rows;
            cpa16(sW6[s] + r * T6_S + c, w + (size_t)(ok ? r0 + r : 0) * rb6 + g * 48 + c, ok);
        }
#pragma unroll
        for (int i = tid; i < BN * 4; i += 256) {
            unsigned t = i >> 2, c = (i & 3) * 16;
            bool ok = t0 + t < n;
            cpa16(sX[s] + t * T8_S + c, xq + (size_t)(ok ? t0 + t : 0) * cols + g * 64 + c, ok);
        }
        if (tid < BM) {
            bool ok = r0 + tid < rows;
            cpa4(&sws[s][tid], w + (size_t)(ok ? r0 + tid : 0) * rb6 + (size_t)cols / 4 * 3 + (g & ~1u) * 2, ok);
        } else if (tid - BM < BN) {
            unsigned t = tid - BM;
            bool ok = t0 + t < n;
            cpa4(&sxs[s][t], xs + (size_t)(ok ? t0 + t : 0) * ng + g, ok);
        }
    };
    float acc[MI][NJ][4];
#pragma unroll
    for (int i = 0; i < MI; i++)
#pragma unroll
        for (int j = 0; j < NJ; j++)
#pragma unroll
            for (int e = 0; e < 4; e++) acc[i][j][e] = 0.f;
#pragma unroll
    for (int s = 0; s < ST - 1; s++) {
        if (s < ng) load(s, s);
        cpaCommit();
    }
    unsigned lb = ((lane & 7) + 8 * (lane >> 4)) * T8_S + 16 * ((lane >> 3) & 1);
    unsigned ar = lane >> 2, ac = lane & 3;
    for (unsigned g = 0; g < ng; g++) {
        int s = g % ST;
        cpaWait<ST - 2>();
        __syncthreads();
        if (g + ST - 1 < ng) load(g + ST - 1, (g + ST - 1) % ST);
        cpaCommit();
        int ci[MI][NJ][4];
#pragma unroll
        for (int i = 0; i < MI; i++)
#pragma unroll
            for (int j = 0; j < NJ; j++)
#pragma unroll
                for (int e = 0; e < 4; e++) ci[i][j][e] = 0;
#pragma unroll
        for (int k = 0; k < 2; k++) {
            unsigned fa[MI][4], fb[NJ / 2][4];
#pragma unroll
            for (int i = 0; i < MI; i++) {
                const unsigned *p0 = (const unsigned *)(sW6[s] + (wr + 16 * i + ar) * T6_S);
                const unsigned *p1 = (const unsigned *)(sW6[s] + (wr + 16 * i + 8 + ar) * T6_S);
                fa[i][0] = q6Extract4_80(p0 + 6 * k, ac);
                fa[i][1] = q6Extract4_80(p1 + 6 * k, ac);
                fa[i][2] = q6Extract4_80(p0 + 6 * k + 3, ac);
                fa[i][3] = q6Extract4_80(p1 + 6 * k + 3, ac);
            }
#pragma unroll
            for (int j = 0; j < NJ / 2; j++) ldsm4(fb[j], sX[s] + (wt + 16 * j) * T8_S + lb + 32 * k);
#pragma unroll
            for (int i = 0; i < MI; i++)
#pragma unroll
                for (int j = 0; j < NJ; j++) mma16832(ci[i][j], fa[i], fb[j / 2][2 * (j & 1)], fb[j / 2][2 * (j & 1) + 1]);
        }
        unsigned sh = (g & 1) * 16;
#pragma unroll
        for (int i = 0; i < MI; i++) {
            float s0 = __half2float(__ushort_as_half((unsigned short)(sws[s][wr + 16 * i + ar] >> sh)));
            float s1 = __half2float(__ushort_as_half((unsigned short)(sws[s][wr + 16 * i + 8 + ar] >> sh)));
#pragma unroll
            for (int j = 0; j < NJ; j++) {
                float x0 = sxs[s][wt + 8 * j + 2 * ac], x1 = sxs[s][wt + 8 * j + 2 * ac + 1];
                acc[i][j][0] += i2f(ci[i][j][0]) * s0 * x0;
                acc[i][j][1] += i2f(ci[i][j][1]) * s0 * x1;
                acc[i][j][2] += i2f(ci[i][j][2]) * s1 * x0;
                acc[i][j][3] += i2f(ci[i][j][3]) * s1 * x1;
            }
        }
    }
#pragma unroll
    for (int i = 0; i < MI; i++)
#pragma unroll
        for (int j = 0; j < NJ; j++)
#pragma unroll
            for (int e = 0; e < 4; e++) {
                unsigned row = r0 + wr + 16 * i + ar + 8 * (e >> 1), t = t0 + wt + 8 * j + 2 * ac + (e & 1);
                if (row < rows && t < n) y[(size_t)t * rows + row] = acc[i][j][e];
            }
}

extern "C" __global__ void __launch_bounds__(256) mm_q6q8_tc80(const unsigned char *w, const signed char *xq, const float *xs, float *y,
                                                               unsigned rows, unsigned cols, unsigned n) {
    gemm80_q6<128, 128, 2, 4>(w, xq, xs, y, rows, cols, n);
}

extern "C" __global__ void __launch_bounds__(256) mm_q6q8_tc80s(const unsigned char *w, const signed char *xq, const float *xs, float *y,
                                                                unsigned rows, unsigned cols, unsigned n) {
    gemm80_q6<64, 128, 3, 2>(w, xq, xs, y, rows, cols, n);
}
