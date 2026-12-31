// BF16 weights on the tensor cores.
// ---- bf16 weights on f16 mma m16n8k16 (prefill GEMMs over a bf16 trunk) ----

// x [n][cols] to F16 times 2^(15-e), e the exponent of the row's largest |x| (which lands in
// [2^14, 2^15)); xs[t] = 2^(e-15). A block a row; cols a multiple of 4.
extern "C" __global__ void __launch_bounds__(256) k_f16_rows(const float *x, __half *xh, float *xs, unsigned cols) {
    __shared__ float red[8];
    const float4 *r = (const float4 *)(x + (size_t)blockIdx.x * cols);
    unsigned q = cols / 4, tid = threadIdx.x;
    float4 v[8]; // up to 8192 columns stay in registers
    float m = 0.f;
#pragma unroll
    for (int i = 0; i < 8; i++) {
        v[i] = tid + 256 * i < q ? r[tid + 256 * i] : make_float4(0.f, 0.f, 0.f, 0.f);
        m = fmaxf(m, fmaxf(fmaxf(fabsf(v[i].x), fabsf(v[i].y)), fmaxf(fabsf(v[i].z), fabsf(v[i].w))));
    }
    for (unsigned j = tid + 2048; j < q; j += 256) {
        float4 u = r[j];
        m = fmaxf(m, fmaxf(fmaxf(fabsf(u.x), fabsf(u.y)), fmaxf(fabsf(u.z), fabsf(u.w))));
    }
    for (int o = 16; o; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
    if ((tid & 31) == 0) red[tid >> 5] = m;
    __syncthreads();
    m = red[0];
    for (int i = 1; i < 8; i++) m = fmaxf(m, red[i]);
    int e = 0;
    if (m > 0.f && m <= 3.4e38f) frexpf(m, &e);
    e = max(e, -100);
    float up = ldexpf(1.f, 15 - e);
    if (tid == 0) xs[blockIdx.x] = ldexpf(1.f, e - 15);
    __half2 *o = (__half2 *)(xh + (size_t)blockIdx.x * cols);
#pragma unroll
    for (int i = 0; i < 8; i++) {
        unsigned j = tid + 256 * i;
        if (j < q) o[2 * j] = __floats2half2_rn(v[i].x * up, v[i].y * up), o[2 * j + 1] = __floats2half2_rn(v[i].z * up, v[i].w * up);
    }
    for (unsigned j = tid + 2048; j < q; j += 256) {
        float4 u = r[j];
        o[2 * j] = __floats2half2_rn(u.x * up, u.y * up), o[2 * j + 1] = __floats2half2_rn(u.z * up, u.w * up);
    }
}

__device__ __forceinline__ void mmaH(float *d, const unsigned *a, unsigned b0, unsigned b1) {
    asm("mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%0,%1,%2,%3}, {%4,%5,%6,%7}, {%8,%9}, {%0,%1,%2,%3};"
        : "+f"(d[0]), "+f"(d[1]), "+f"(d[2]), "+f"(d[3])
        : "r"(a[0]), "r"(a[1]), "r"(a[2]), "r"(a[3]), "r"(b0), "r"(b1));
}
// two BF16 to two F16, exact in F16's normal range
__device__ __forceinline__ unsigned bf2h(unsigned u) {
    __half2 h = __floats2half2_rn(__uint_as_float(u << 16), __uint_as_float(u & 0xffff0000u));
    return *(unsigned *)&h;
}

// y = W x for BF16 W [rows][cols] and k_f16_rows' x: gemm80's tiles and pipeline, 32 columns a
// stage, the weights to F16 in registers, F32 sums; y[t] times xs[t]. cols a multiple of 32.
template <int BM, int BN, int ST, int WMN>
__device__ __forceinline__ void gemmBf(const unsigned short *w, const __half *xh, const float *xs, float *y,
                                       unsigned rows, unsigned cols, unsigned n) {
    constexpr int WM = BM / WMN, WN = BN / (8 / WMN), MI = WM / 16, NJ = WN / 8;
    constexpr unsigned GR = 8;
    __shared__ __align__(16) unsigned char sW[ST][BM * T8_S];
    __shared__ __align__(16) unsigned char sX[ST][BN * T8_S];
    unsigned tid = threadIdx.x, lane = tid & 31, wp = tid >> 5;
    unsigned nr = (rows + BM - 1) / BM, nt = (n + BN - 1) / BN, pid = blockIdx.x;
    unsigned grp = pid / (GR * nt), fr = grp * GR, gs = min(GR, nr - fr), in = pid - grp * GR * nt;
    unsigned r0 = (fr + in % gs) * BM, t0 = in / gs * BN;
    unsigned wr = (wp % WMN) * WM, wt = (wp / WMN) * WN;
    unsigned ng = cols / 32;
    auto load = [&](unsigned g, int s) {
#pragma unroll
        for (int i = tid; i < BM * 4; i += 256) {
            unsigned r = i >> 2, c = (i & 3) * 8;
            bool ok = r0 + r < rows;
            cpa16(sW[s] + r * T8_S + 2 * c, w + (size_t)(ok ? r0 + r : 0) * cols + g * 32 + c, ok);
        }
#pragma unroll
        for (int i = tid; i < BN * 4; i += 256) {
            unsigned t = i >> 2, c = (i & 3) * 8;
            bool ok = t0 + t < n;
            cpa16(sX[s] + t * T8_S + 2 * c, xh + (size_t)(ok ? t0 + t : 0) * cols + g * 32 + c, ok);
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
    unsigned la = ((lane & 7) + 8 * ((lane >> 3) & 1)) * T8_S + 16 * (lane >> 4);
    unsigned lb = ((lane & 7) + 8 * (lane >> 4)) * T8_S + 16 * ((lane >> 3) & 1);
    for (unsigned g = 0; g < ng; g++) {
        int s = g % ST;
        cpaWait<ST - 2>();
        __syncthreads();
        if (g + ST - 1 < ng) load(g + ST - 1, (g + ST - 1) % ST);
        cpaCommit();
#pragma unroll
        for (int k = 0; k < 2; k++) {
            unsigned fa[MI][4], fb[NJ / 2][4];
#pragma unroll
            for (int i = 0; i < MI; i++) {
                ldsm4(fa[i], sW[s] + (wr + 16 * i) * T8_S + la + 32 * k);
#pragma unroll
                for (int e = 0; e < 4; e++) fa[i][e] = bf2h(fa[i][e]);
            }
#pragma unroll
            for (int j = 0; j < NJ / 2; j++) ldsm4(fb[j], sX[s] + (wt + 16 * j) * T8_S + lb + 32 * k);
#pragma unroll
            for (int i = 0; i < MI; i++)
#pragma unroll
                for (int j = 0; j < NJ; j++) mmaH(acc[i][j], fa[i], fb[j / 2][2 * (j & 1)], fb[j / 2][2 * (j & 1) + 1]);
        }
    }
#pragma unroll
    for (int j = 0; j < NJ; j++) {
        unsigned tb = t0 + wt + 8 * j + 2 * (lane & 3);
        float x0 = tb < n ? xs[tb] : 0.f, x1 = tb + 1 < n ? xs[tb + 1] : 0.f;
#pragma unroll
        for (int i = 0; i < MI; i++)
#pragma unroll
            for (int e = 0; e < 4; e++) {
                unsigned row = r0 + wr + 16 * i + (lane >> 2) + 8 * (e >> 1), t = tb + (e & 1);
                if (row < rows && t < n) y[(size_t)t * rows + row] = acc[i][j][e] * (e & 1 ? x1 : x0);
            }
    }
}

// 128 x 128 tiles (1024+ rows); blocks: ceil(rows/128) * ceil(n/128)
extern "C" __global__ void __launch_bounds__(256) mm_bf16_tc80(const unsigned short *w, const __half *xh, const float *xs, float *y,
                                                               unsigned rows, unsigned cols, unsigned n) {
    gemmBf<128, 128, 2, 2>(w, xh, xs, y, rows, cols, n);
}

// 64 x 128 tiles; blocks: ceil(rows/64) * ceil(n/128)
extern "C" __global__ void __launch_bounds__(256) mm_bf16_tc80s(const unsigned short *w, const __half *xh, const float *xs, float *y,
                                                                unsigned rows, unsigned cols, unsigned n) {
    gemmBf<64, 128, 3, 2>(w, xh, xs, y, rows, cols, n);
}
