// Attention over a chunk of the prompt.
// ---- prefill attention (pf_attn.zig) on f16 mma m16n8k16 ----

// BF16 to F16 in place (pf_attn's device K/V for k_pf_attend_tc), saturated
extern "C" __global__ void k_bf16_f16(unsigned short *p, unsigned long long n) {
    size_t i = (size_t)blockIdx.x * blockDim.x + threadIdx.x;
    size_t stride = (size_t)gridDim.x * blockDim.x;
    if ((((size_t)p & 15) == 0) && (n >= 8)) {
        uint4 *q = (uint4 *)p;
        size_t n4 = n >> 3;
        for (size_t j = i; j < n4; j += stride) {
            uint4 v = q[j];
            auto cvt2 = [](unsigned u) -> unsigned {
                float a = fminf(fmaxf(__uint_as_float(u << 16), -65504.f), 65504.f);
                float b = fminf(fmaxf(__uint_as_float(u & 0xffff0000u), -65504.f), 65504.f);
                __half2 h = __floats2half2_rn(a, b);
                return *(unsigned *)&h;
            };
            q[j] = make_uint4(cvt2(v.x), cvt2(v.y), cvt2(v.z), cvt2(v.w));
        }
        size_t tail = n4 << 3;
        if (tail + i < n) {
            size_t k = tail + i;
            p[k] = __half_as_ushort(__float2half_rn(fminf(fmaxf(__uint_as_float((unsigned)p[k] << 16), -65504.f), 65504.f)));
        }
        return;
    }
    if (i < n) p[i] = __half_as_ushort(__float2half_rn(fminf(fmaxf(__uint_as_float((unsigned)p[i] << 16), -65504.f), 65504.f)));
}

__device__ __forceinline__ void ldsm4t(unsigned *r, const void *p) {
    unsigned s = (unsigned)__cvta_generic_to_shared(p);
    asm volatile("ldmatrix.sync.aligned.m8n8.x4.trans.shared.b16 {%0,%1,%2,%3}, [%4];" : "=r"(r[0]), "=r"(r[1]), "=r"(r[2]), "=r"(r[3]) : "r"(s));
}
// rows 8-15 of A zero
__device__ __forceinline__ void mma16816(float *d, unsigned a0, unsigned a2, unsigned b0, unsigned b1) {
    asm("mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%0,%1,%2,%3}, {%4,%5,%6,%7}, {%8,%9}, {%0,%1,%2,%3};"
        : "+f"(d[0]), "+f"(d[1]), "+f"(d[2]), "+f"(d[3])
        : "r"(a0), "r"(0u), "r"(a2), "r"(0u), "r"(b0), "r"(b1));
}
__device__ __forceinline__ unsigned h2(float a, float b) {
    __half2 v = __floats2half2_rn(a, b);
    return *(unsigned *)&v;
}

#define PA_K 16 // keys a tile
// a K or V row of 256 halves: 32 chunks of 16 bytes, chunk c of row r at c ^ (r & 7)
__device__ __forceinline__ unsigned paOff(unsigned r, unsigned c) { return r * 512 + ((c ^ (r & 7)) << 4); }

// k_pf_attend (matvec.cu) for 8 query heads a KV head and hd 256 on the tensor cores: block
// (token t, KV head g), 4 warps; the heads are rows 0-7 of an m16 tile. Warp w takes dims
// 64w..64w+63: its part of S = Q K^T over a 16-key tile, summed across warps in shared
// memory, the online softmax (each warp the same), its dims of O += P V. Q and P in F16, K
// and V F16 rows (k_bf16_f16), F32 sums. Tiles through cp.async, two stages. toff: as
// k_pf_attend's (gathered K/V).
extern "C" __global__ void __launch_bounds__(128) k_pf_attend_tc(const float *q, const float *gate,
    const unsigned short *K, const unsigned short *V, const unsigned *sel, float *out, unsigned p0,
    unsigned nh, unsigned nkv, unsigned hd, unsigned gsz, unsigned kb, float scale, unsigned toff) {
    __shared__ __align__(16) unsigned char sk[2][PA_K * 512], sv[2][PA_K * 512];
    __shared__ float ss[4][32][9];
    unsigned t = blockIdx.x, g = blockIdx.y, tid = threadIdx.x, w = tid >> 5, lane = tid & 31;
    unsigned r = lane >> 2, c = lane & 3, kvd = nkv * 256;
    unsigned n_tok = p0 + t + 1, ng = n_tok / gsz, ns = min(ng, kb), ts = ng * gsz, nsg = ns * gsz;
    unsigned nvis = nsg + n_tok - ts, tiles = (nvis + PA_K - 1) / PA_K;
    const unsigned *st = sel + (size_t)t * kb;
    // Q row r (head 8g + r), this warp's dims, scale and log2(e) folded in (exp2 below)
    const float *qr = q + ((size_t)t * nh + g * 8 + r) * 256 + 64 * w;
    float qs = scale * 1.4426950408889634f;
    unsigned fq[4][2];
#pragma unroll
    for (int k = 0; k < 4; k++) {
        fq[k][0] = h2(qr[16 * k + 2 * c] * qs, qr[16 * k + 2 * c + 1] * qs);
        fq[k][1] = h2(qr[16 * k + 8 + 2 * c] * qs, qr[16 * k + 9 + 2 * c] * qs);
    }
    auto load = [&](unsigned tile, int s) { // a warp a key row of 512 bytes
#pragma unroll
        for (int i = 0; i < PA_K * 32 / 128; i++) {
            unsigned e = tid + 128 * i, kr = e >> 5, ch = e & 31, j = tile * PA_K + kr;
            bool ok = j < nvis;
            unsigned row = ok ? (j < nsg ? st[j / gsz] * gsz + j % gsz : ts + j - nsg + toff) : 0;
            size_t o = (size_t)row * kvd + g * 256 + ch * 8;
            cpa16(sk[s] + paOff(kr, ch), K + o, ok);
            cpa16(sv[s] + paOff(kr, ch), V + o, ok);
        }
    };
    float o[8][4], m = -INFINITY, l = 0.f;
#pragma unroll
    for (int j = 0; j < 8; j++) o[j][0] = o[j][1] = o[j][2] = o[j][3] = 0.f;
    load(0, 0);
    cpaCommit();
    // ldmatrix lanes: K key l%8 + 8(l/16), chunk + (l/8)&1; V (trans) key l%8 + 8((l/8)&1), chunk + l/16
    unsigned kk = (lane & 7) + 8 * (lane >> 4), kc = (lane >> 3) & 1;
    unsigned vk = (lane & 7) + 8 * ((lane >> 3) & 1), vc = lane >> 4;
    for (unsigned i = 0; i < tiles; i++) {
        int s = i & 1;
        if (i + 1 < tiles) load(i + 1, s ^ 1);
        cpaCommit();
        cpaWait<1>();
        __syncthreads();
        float sp[2][4] = {};
#pragma unroll
        for (int k = 0; k < 4; k++) { // keys 0-7 and 8-15 over dims 64w + 16k
            unsigned b[4];
            ldsm4(b, sk[s] + paOff(kk, 8 * w + 2 * k + kc));
            mma16816(sp[0], fq[k][0], fq[k][1], b[0], b[1]);
            mma16816(sp[1], fq[k][0], fq[k][1], b[2], b[3]);
        }
#pragma unroll
        for (int e = 0; e < 4; e++) ss[w][lane][e] = sp[0][e], ss[w][lane][4 + e] = sp[1][e];
        __syncthreads();
        // row r's keys 2c, 2c+1, 8+2c, 9+2c: the P fragment's
        float sc[4], p[4], ps = 0.f;
#pragma unroll
        for (int e = 0; e < 4; e++) {
            int x = (e >> 1) * 4 + (e & 1);
            float v = ss[0][lane][x] + ss[1][lane][x] + ss[2][lane][x] + ss[3][lane][x];
            sc[e] = i * PA_K + 8 * (e >> 1) + 2 * c + (e & 1) < nvis ? v : -INFINITY;
        }
        float mt = fmaxf(fmaxf(sc[0], sc[1]), fmaxf(sc[2], sc[3]));
        mt = fmaxf(mt, __shfl_xor_sync(0xffffffffu, mt, 1));
        mt = fmaxf(mt, __shfl_xor_sync(0xffffffffu, mt, 2));
        float mn = fmaxf(m, mt), cr = exp2f(m - mn);
#pragma unroll
        for (int e = 0; e < 4; e++) ps += p[e] = exp2f(sc[e] - mn);
        ps += __shfl_xor_sync(0xffffffffu, ps, 1);
        ps += __shfl_xor_sync(0xffffffffu, ps, 2);
        l = l * cr + ps;
        m = mn;
        unsigned pa0 = h2(p[0], p[1]), pa2 = h2(p[2], p[3]);
#pragma unroll
        for (int j = 0; j < 8; j += 2) { // dims 64w + 8j: two n-tiles a ldmatrix
            unsigned b[4];
            ldsm4t(b, sv[s] + paOff(vk, 8 * w + j + vc));
#pragma unroll
            for (int e = 0; e < 4; e++) o[j][e] *= cr, o[j + 1][e] *= cr;
            mma16816(o[j], pa0, pa2, b[0], b[1]);
            mma16816(o[j + 1], pa0, pa2, b[2], b[3]);
        }
        __syncthreads();
    }
    size_t ob = ((size_t)t * nh + g * 8 + r) * 256 + 64 * w + 2 * c; // O row r: dims 8j + 2c, +1
#pragma unroll
    for (int j = 0; j < 8; j++)
#pragma unroll
        for (int e = 0; e < 2; e++) {
            size_t i = ob + 8 * j + e;
            out[i] = o[j][e] / l * (1.f / (1.f + expf(-gate[i])));
        }
}

// Full m16n8k16 MMA: rows 0-7 = token t0, rows 8-15 = token t1
__device__ __forceinline__ void mma16816_full(float *d, unsigned a0, unsigned a1, unsigned a2, unsigned a3, unsigned b0, unsigned b1) {
    asm("mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%0,%1,%2,%3}, {%4,%5,%6,%7}, {%8,%9}, {%0,%1,%2,%3};"
        : "+f"(d[0]), "+f"(d[1]), "+f"(d[2]), "+f"(d[3])
        : "r"(a0), "r"(a1), "r"(a2), "r"(a3), "r"(b0), "r"(b1));
}

// Two-token packed prefill attention for dense prefix (p0 + n <= kb * gsz):
// block (token pair p, KV head g) computes tokens t0 = 2p (rows 0-7) and t1 = 2p+1 (rows 8-15)
// sharing the exact same K/V tiles, SMEM, MMA instructions, and accumulator registers.
extern "C" __global__ void __launch_bounds__(128) k_pf_attend_tc2(const float *q, const float *gate,
    const unsigned short *K, const unsigned short *V, float *out, unsigned p0, unsigned n,
    unsigned nh, unsigned nkv, unsigned hd, float scale, unsigned toff) {
    __shared__ __align__(16) unsigned char sk[2][PA_K * 512], sv[2][PA_K * 512];
    __shared__ float ss[4][32][9];
    unsigned t0 = blockIdx.x * 2, t1 = t0 + 1;
    bool has1 = t1 < n;
    unsigned g = blockIdx.y, tid = threadIdx.x, w = tid >> 5, lane = tid & 31;
    unsigned r = lane >> 2, c = lane & 3, kvd = nkv * 256;
    unsigned nvis0 = p0 + t0 + 1, nvis1 = has1 ? (p0 + t1 + 1) : nvis0;
    unsigned tiles = (nvis1 + PA_K - 1) / PA_K;
    const float *qr0 = q + ((size_t)t0 * nh + g * 8 + r) * 256 + 64 * w;
    const float *qr1 = q + ((size_t)(has1 ? t1 : t0) * nh + g * 8 + r) * 256 + 64 * w;
    float qs = scale * 1.4426950408889634f;
    unsigned fq0[4][2], fq1[4][2];
#pragma unroll
    for (int k = 0; k < 4; k++) {
        fq0[k][0] = h2(qr0[16 * k + 2 * c] * qs, qr0[16 * k + 2 * c + 1] * qs);
        fq0[k][1] = h2(qr0[16 * k + 8 + 2 * c] * qs, qr0[16 * k + 9 + 2 * c] * qs);
        fq1[k][0] = has1 ? h2(qr1[16 * k + 2 * c] * qs, qr1[16 * k + 2 * c + 1] * qs) : 0u;
        fq1[k][1] = has1 ? h2(qr1[16 * k + 8 + 2 * c] * qs, qr1[16 * k + 9 + 2 * c] * qs) : 0u;
    }
    auto load = [&](unsigned tile, int s) {
#pragma unroll
        for (int i = 0; i < PA_K * 32 / 128; i++) {
            unsigned e = tid + 128 * i, kr = e >> 5, ch = e & 31, j = tile * PA_K + kr;
            bool ok = j < nvis1;
            unsigned row = ok ? (j + toff) : 0;
            size_t o = (size_t)row * kvd + g * 256 + ch * 8;
            cpa16(sk[s] + paOff(kr, ch), K + o, ok);
            cpa16(sv[s] + paOff(kr, ch), V + o, ok);
        }
    };
    float o[8][4], m0 = -INFINITY, l0 = 0.f, m1 = -INFINITY, l1 = 0.f;
#pragma unroll
    for (int j = 0; j < 8; j++) o[j][0] = o[j][1] = o[j][2] = o[j][3] = 0.f;
    load(0, 0);
    cpaCommit();
    unsigned kk = (lane & 7) + 8 * (lane >> 4), kc = (lane >> 3) & 1;
    unsigned vk = (lane & 7) + 8 * ((lane >> 3) & 1), vc = lane >> 4;
    for (unsigned i = 0; i < tiles; i++) {
        int s = i & 1;
        if (i + 1 < tiles) load(i + 1, s ^ 1);
        cpaCommit();
        cpaWait<1>();
        __syncthreads();
        float sp[2][4] = {};
#pragma unroll
        for (int k = 0; k < 4; k++) {
            unsigned b[4];
            ldsm4(b, sk[s] + paOff(kk, 8 * w + 2 * k + kc));
            mma16816_full(sp[0], fq0[k][0], fq1[k][0], fq0[k][1], fq1[k][1], b[0], b[1]);
            mma16816_full(sp[1], fq0[k][0], fq1[k][0], fq0[k][1], fq1[k][1], b[2], b[3]);
        }
#pragma unroll
        for (int e = 0; e < 4; e++) ss[w][lane][e] = sp[0][e], ss[w][lane][4 + e] = sp[1][e];
        __syncthreads();
        float sc0[4], sc1[4], p0v[4], p1v[4], ps0 = 0.f, ps1 = 0.f;
#pragma unroll
        for (int e = 0; e < 4; e++) {
            int x0 = (e >> 1) * 4 + (e & 1);
            int x1 = x0 + 2;
            unsigned kidx = i * PA_K + 8 * (e >> 1) + 2 * c + (e & 1);
            float v0 = ss[0][lane][x0] + ss[1][lane][x0] + ss[2][lane][x0] + ss[3][lane][x0];
            float v1 = ss[0][lane][x1] + ss[1][lane][x1] + ss[2][lane][x1] + ss[3][lane][x1];
            sc0[e] = kidx < nvis0 ? v0 : -INFINITY;
            sc1[e] = kidx < nvis1 ? v1 : -INFINITY;
        }
        float mt0 = fmaxf(fmaxf(sc0[0], sc0[1]), fmaxf(sc0[2], sc0[3]));
        mt0 = fmaxf(mt0, __shfl_xor_sync(0xffffffffu, mt0, 1));
        mt0 = fmaxf(mt0, __shfl_xor_sync(0xffffffffu, mt0, 2));
        float mn0 = fmaxf(m0, mt0), cr0 = exp2f(m0 - mn0);
#pragma unroll
        for (int e = 0; e < 4; e++) ps0 += p0v[e] = exp2f(sc0[e] - mn0);
        ps0 += __shfl_xor_sync(0xffffffffu, ps0, 1);
        ps0 += __shfl_xor_sync(0xffffffffu, ps0, 2);
        l0 = l0 * cr0 + ps0;
        m0 = mn0;

        float mt1 = fmaxf(fmaxf(sc1[0], sc1[1]), fmaxf(sc1[2], sc1[3]));
        mt1 = fmaxf(mt1, __shfl_xor_sync(0xffffffffu, mt1, 1));
        mt1 = fmaxf(mt1, __shfl_xor_sync(0xffffffffu, mt1, 2));
        float mn1 = fmaxf(m1, mt1), cr1 = exp2f(m1 - mn1);
#pragma unroll
        for (int e = 0; e < 4; e++) ps1 += p1v[e] = exp2f(sc1[e] - mn1);
        ps1 += __shfl_xor_sync(0xffffffffu, ps1, 1);
        ps1 += __shfl_xor_sync(0xffffffffu, ps1, 2);
        l1 = l1 * cr1 + ps1;
        m1 = mn1;

        unsigned pa0 = h2(p0v[0], p0v[1]), pa2 = h2(p0v[2], p0v[3]);
        unsigned pa1 = h2(p1v[0], p1v[1]), pa3 = h2(p1v[2], p1v[3]);
#pragma unroll
        for (int j = 0; j < 8; j += 2) {
            unsigned b[4];
            ldsm4t(b, sv[s] + paOff(vk, 8 * w + j + vc));
            o[j][0] *= cr0; o[j][1] *= cr0; o[j][2] *= cr1; o[j][3] *= cr1;
            o[j + 1][0] *= cr0; o[j + 1][1] *= cr0; o[j + 1][2] *= cr1; o[j + 1][3] *= cr1;
            mma16816_full(o[j], pa0, pa1, pa2, pa3, b[0], b[1]);
            mma16816_full(o[j + 1], pa0, pa1, pa2, pa3, b[2], b[3]);
        }
        __syncthreads();
    }
    size_t ob0 = ((size_t)t0 * nh + g * 8 + r) * 256 + 64 * w + 2 * c;
    size_t ob1 = ((size_t)t1 * nh + g * 8 + r) * 256 + 64 * w + 2 * c;
#pragma unroll
    for (int j = 0; j < 8; j++)
#pragma unroll
        for (int e = 0; e < 2; e++) {
            size_t i0 = ob0 + 8 * j + e;
            out[i0] = o[j][e] / l0 * (1.f / (1.f + expf(-gate[i0])));
            if (has1) {
                size_t i1 = ob1 + 8 * j + e;
                out[i1] = o[j][2 + e] / l1 * (1.f / (1.f + expf(-gate[i1])));
            }
        }
}

// 4-token packed prefill attention for dense prefix (p0 + n <= kb * gsz):
// 8 warps = 2 token-pairs sharing sk/sv in smem, halving L2 K/V bandwidth and doubling occupancy.
extern "C" __global__ void __launch_bounds__(256, 2) k_pf_attend_tc4(const float *q, const float *gate,
    const unsigned short *K, const unsigned short *V, float *out, unsigned p0, unsigned n,
    unsigned nh, unsigned nkv, unsigned hd, float scale, unsigned toff) {
    __shared__ __align__(16) unsigned char sk[2][PA_K * 512], sv[2][PA_K * 512];
    __shared__ float ss[2][4][32][9];
    unsigned tb = blockIdx.x * 4;
    unsigned g = blockIdx.y, tid = threadIdx.x, pair = tid >> 7, w = (tid >> 5) & 3u, lane = tid & 31u;
    unsigned r = lane >> 2, c = lane & 3u, kvd = nkv * 256;
    unsigned t_last = min(tb + 3u, n - 1u);
    unsigned nvis_max = p0 + t_last + 1u;
    unsigned tiles = (nvis_max + PA_K - 1u) / PA_K;
    unsigned t0 = tb + pair * 2u, t1 = t0 + 1u;
    bool has0 = t0 < n, has1 = t1 < n;
    unsigned nvis0 = has0 ? (p0 + t0 + 1u) : 0u, nvis1 = has1 ? (p0 + t1 + 1u) : 0u;
    const float *qr0 = q + ((size_t)(has0 ? t0 : tb) * nh + g * 8u + r) * 256u + 64u * w;
    const float *qr1 = q + ((size_t)(has1 ? t1 : tb) * nh + g * 8u + r) * 256u + 64u * w;
    float qs = scale * 1.4426950408889634f;
    unsigned fq0[4][2], fq1[4][2];
#pragma unroll
    for (int k = 0; k < 4; k++) {
        fq0[k][0] = has0 ? h2(qr0[16 * k + 2 * c] * qs, qr0[16 * k + 2 * c + 1] * qs) : 0u;
        fq0[k][1] = has0 ? h2(qr0[16 * k + 8 + 2 * c] * qs, qr0[16 * k + 9 + 2 * c] * qs) : 0u;
        fq1[k][0] = has1 ? h2(qr1[16 * k + 2 * c] * qs, qr1[16 * k + 2 * c + 1] * qs) : 0u;
        fq1[k][1] = has1 ? h2(qr1[16 * k + 8 + 2 * c] * qs, qr1[16 * k + 9 + 2 * c] * qs) : 0u;
    }
    auto load = [&](unsigned tile, int s) {
#pragma unroll
        for (int i = 0; i < PA_K * 32 / 256; i++) {
            unsigned e = tid + 256u * i, kr = e >> 5, ch = e & 31u, j = tile * PA_K + kr;
            bool ok = j < nvis_max;
            unsigned row = ok ? (j + toff) : 0u;
            size_t o = (size_t)row * kvd + g * 256u + ch * 8u;
            cpa16(sk[s] + paOff(kr, ch), K + o, ok);
            cpa16(sv[s] + paOff(kr, ch), V + o, ok);
        }
    };
    float o[8][4], m0 = -INFINITY, l0 = 0.f, m1 = -INFINITY, l1 = 0.f;
#pragma unroll
    for (int j = 0; j < 8; j++) o[j][0] = o[j][1] = o[j][2] = o[j][3] = 0.f;
    load(0, 0);
    cpaCommit();
    unsigned kk = (lane & 7u) + 8u * (lane >> 4), kc = (lane >> 3) & 1u;
    unsigned vk = (lane & 7u) + 8u * ((lane >> 3) & 1u), vc = lane >> 4;
    for (unsigned i = 0; i < tiles; i++) {
        int s = i & 1;
        if (i + 1 < tiles) load(i + 1, s ^ 1);
        cpaCommit();
        cpaWait<1>();
        __syncthreads();
        float sp[2][4] = {};
#pragma unroll
        for (int k = 0; k < 4; k++) {
            unsigned b[4];
            ldsm4(b, sk[s] + paOff(kk, 8u * w + 2u * k + kc));
            mma16816_full(sp[0], fq0[k][0], fq1[k][0], fq0[k][1], fq1[k][1], b[0], b[1]);
            mma16816_full(sp[1], fq0[k][0], fq1[k][0], fq0[k][1], fq1[k][1], b[2], b[3]);
        }
#pragma unroll
        for (int e = 0; e < 4; e++) ss[pair][w][lane][e] = sp[0][e], ss[pair][w][lane][4 + e] = sp[1][e];
        __syncthreads();
        float sc0[4], sc1[4], p0v[4], p1v[4], ps0 = 0.f, ps1 = 0.f;
#pragma unroll
        for (int e = 0; e < 4; e++) {
            int x0 = (e >> 1) * 4 + (e & 1);
            int x1 = x0 + 2;
            unsigned kidx = i * PA_K + 8u * (e >> 1) + 2u * c + (e & 1);
            float v0 = ss[pair][0][lane][x0] + ss[pair][1][lane][x0] + ss[pair][2][lane][x0] + ss[pair][3][lane][x0];
            float v1 = ss[pair][0][lane][x1] + ss[pair][1][lane][x1] + ss[pair][2][lane][x1] + ss[pair][3][lane][x1];
            sc0[e] = kidx < nvis0 ? v0 : -INFINITY;
            sc1[e] = kidx < nvis1 ? v1 : -INFINITY;
        }
        float mt0 = fmaxf(fmaxf(sc0[0], sc0[1]), fmaxf(sc0[2], sc0[3]));
        mt0 = fmaxf(mt0, __shfl_xor_sync(0xffffffffu, mt0, 1));
        mt0 = fmaxf(mt0, __shfl_xor_sync(0xffffffffu, mt0, 2));
        float mn0 = fmaxf(m0, mt0);
        float cr0 = (m0 > -INFINITY) ? exp2f(m0 - mn0) : 1.f;
#pragma unroll
        for (int e = 0; e < 4; e++) {
            p0v[e] = sc0[e] > -INFINITY ? exp2f(sc0[e] - mn0) : 0.f;
            ps0 += p0v[e];
        }
        ps0 += __shfl_xor_sync(0xffffffffu, ps0, 1);
        ps0 += __shfl_xor_sync(0xffffffffu, ps0, 2);
        l0 = l0 * cr0 + ps0;
        m0 = mn0;

        float mt1 = fmaxf(fmaxf(sc1[0], sc1[1]), fmaxf(sc1[2], sc1[3]));
        mt1 = fmaxf(mt1, __shfl_xor_sync(0xffffffffu, mt1, 1));
        mt1 = fmaxf(mt1, __shfl_xor_sync(0xffffffffu, mt1, 2));
        float mn1 = fmaxf(m1, mt1);
        float cr1 = (m1 > -INFINITY) ? exp2f(m1 - mn1) : 1.f;
#pragma unroll
        for (int e = 0; e < 4; e++) {
            p1v[e] = sc1[e] > -INFINITY ? exp2f(sc1[e] - mn1) : 0.f;
            ps1 += p1v[e];
        }
        ps1 += __shfl_xor_sync(0xffffffffu, ps1, 1);
        ps1 += __shfl_xor_sync(0xffffffffu, ps1, 2);
        l1 = l1 * cr1 + ps1;
        m1 = mn1;

        unsigned pa0 = h2(p0v[0], p0v[1]), pa2 = h2(p0v[2], p0v[3]);
        unsigned pa1 = h2(p1v[0], p1v[1]), pa3 = h2(p1v[2], p1v[3]);
#pragma unroll
        for (int j = 0; j < 8; j += 2) {
            unsigned b[4];
            ldsm4t(b, sv[s] + paOff(vk, 8u * w + j + vc));
            o[j][0] *= cr0; o[j][1] *= cr0; o[j][2] *= cr1; o[j][3] *= cr1;
            o[j + 1][0] *= cr0; o[j + 1][1] *= cr0; o[j + 1][2] *= cr1; o[j + 1][3] *= cr1;
            mma16816_full(o[j], pa0, pa1, pa2, pa3, b[0], b[1]);
            mma16816_full(o[j + 1], pa0, pa1, pa2, pa3, b[2], b[3]);
        }
        __syncthreads();
    }
    size_t ob0 = ((size_t)t0 * nh + g * 8u + r) * 256u + 64u * w + 2u * c;
    size_t ob1 = ((size_t)t1 * nh + g * 8u + r) * 256u + 64u * w + 2u * c;
#pragma unroll
    for (int j = 0; j < 8; j++)
#pragma unroll
        for (int e = 0; e < 2; e++) {
            if (has0) {
                size_t i0 = ob0 + 8 * j + e;
                out[i0] = o[j][e] / l0 * (1.f / (1.f + expf(-gate[i0])));
            }
            if (has1) {
                size_t i1 = ob1 + 8 * j + e;
                out[i1] = o[j][2 + e] / l1 * (1.f / (1.f + expf(-gate[i1])));
            }
        }
}

// 2-token packed m16n8k16 sparse attention (rep = 8, hd = 256, gsz dividing 16, kb <= 512,
// ng1 <= 65536): merges consecutive tokens' selected groups via a bitset in sk (before the
// main loop) so shared K/V groups load once and fill all 16 M-rows of each tensor-core MMA.
extern "C" __global__ void __launch_bounds__(128) k_pf_attend_tc2_sparse(const float *q, const float *gate,
    const unsigned short *K, const unsigned short *V, const unsigned *sel, float *out, unsigned p0, unsigned n,
    unsigned nh, unsigned nkv, unsigned hd, unsigned gsz, unsigned kb, float scale, unsigned toff) {
    __shared__ __align__(16) unsigned char sk[2][PA_K * 512], sv[2][PA_K * 512];
    __shared__ float ss[4][32][9];
    __shared__ unsigned su_grp[1024];
    __shared__ unsigned char su_msk[1024];
    __shared__ unsigned s_nu;
    unsigned t0 = blockIdx.x * 2, t1 = t0 + 1;
    bool has1 = t1 < n;
    unsigned g = blockIdx.y, tid = threadIdx.x, w = tid >> 5, lane = tid & 31;
    unsigned r = lane >> 2, c = lane & 3, kvd = nkv * 256;
    unsigned n_tok0 = p0 + t0 + 1, n_tok1 = has1 ? (p0 + t1 + 1) : n_tok0;
    unsigned ng0 = n_tok0 / gsz, ns0 = min(ng0, kb), ts0 = ng0 * gsz;
    unsigned ng1 = n_tok1 / gsz, ns1 = min(ng1, kb), ts1 = ng1 * gsz;
    const unsigned *st0 = sel + (size_t)t0 * kb;
    const unsigned *st1 = sel + (size_t)(has1 ? t1 : t0) * kb;
    unsigned max_words = (ng1 + 31u) >> 5;
    unsigned *bits0 = (unsigned *)sk[0];
    unsigned *bits1 = (unsigned *)sk[1];
    for (unsigned i = tid; i < max_words; i += 128) bits0[i] = 0u, bits1[i] = 0u;
    if (tid == 0) s_nu = ns0;
    __syncthreads();
    for (unsigned i = tid; i < ns0; i += 128) {
        unsigned gr = st0[i];
        if (gr < ng0) atomicOr(bits0 + (gr >> 5), 1u << (gr & 31));
    }
    if (has1) {
        for (unsigned i = tid; i < ns1; i += 128) {
            unsigned gr = st1[i];
            if (gr < ng1) atomicOr(bits1 + (gr >> 5), 1u << (gr & 31));
        }
    }
    __syncthreads();
    for (unsigned i = tid; i < ns0; i += 128) {
        unsigned gr = st0[i];
        bool valid = gr < ng0;
        su_grp[i] = valid ? gr : 0u;
        unsigned m = valid ? 1u : 0u;
        if (valid && has1 && gr < ng1 && ((bits1[gr >> 5] >> (gr & 31)) & 1u)) m |= 2u;
        su_msk[i] = (unsigned char)m;
    }
    if (has1 && w == 0) {
        unsigned nu = ns0;
        for (unsigned base = 0; base < ns1; base += 32) {
            unsigned idx = base + lane;
            unsigned gr = idx < ns1 ? st1[idx] : 0u;
            bool only1 = idx < ns1 && gr < ng1 && (gr >= ng0 || (((bits0[gr >> 5] >> (gr & 31)) & 1u) == 0u));
            unsigned mask = __ballot_sync(0xffffffffu, only1);
            if (only1) {
                unsigned pos = nu + __popc(mask & ((1u << lane) - 1u));
                su_grp[pos] = gr;
                su_msk[pos] = 2u;
            }
            nu += __popc(mask);
        }
        if (lane == 0) s_nu = nu;
    }
    __syncthreads();
    unsigned nu = s_nu;
    unsigned gpt = PA_K / gsz; // groups packed into one PA_K=16 tile
    unsigned sel_tiles = (nu + gpt - 1) / gpt;
    unsigned tail_n = n_tok1 - ts0; // 0..gsz (always <= PA_K)
    unsigned tail_tiles = tail_n > 0 ? 1u : 0u;
    unsigned tiles = sel_tiles + tail_tiles;

    const float *qr0 = q + ((size_t)t0 * nh + g * 8 + r) * 256 + 64 * w;
    const float *qr1 = q + ((size_t)(has1 ? t1 : t0) * nh + g * 8 + r) * 256 + 64 * w;
    float qs = scale * 1.4426950408889634f;
    unsigned fq0[4][2], fq1[4][2];
#pragma unroll
    for (int k = 0; k < 4; k++) {
        fq0[k][0] = h2(qr0[16 * k + 2 * c] * qs, qr0[16 * k + 2 * c + 1] * qs);
        fq0[k][1] = h2(qr0[16 * k + 8 + 2 * c] * qs, qr0[16 * k + 9 + 2 * c] * qs);
        fq1[k][0] = has1 ? h2(qr1[16 * k + 2 * c] * qs, qr1[16 * k + 2 * c + 1] * qs) : 0u;
        fq1[k][1] = has1 ? h2(qr1[16 * k + 8 + 2 * c] * qs, qr1[16 * k + 9 + 2 * c] * qs) : 0u;
    }
    auto load = [&](unsigned tile, int s) {
        bool is_tail = tile >= sel_tiles;
#pragma unroll
        for (int i = 0; i < PA_K * 32 / 128; i++) {
            unsigned e = tid + 128 * i, kr = e >> 5, ch = e & 31;
            bool ok;
            unsigned row = 0;
            if (!is_tail) {
                unsigned u = tile * gpt + (kr / gsz);
                ok = u < nu;
                if (ok) row = su_grp[u] * gsz + (kr % gsz);
            } else {
                ok = kr < tail_n;
                if (ok) row = ts0 + kr + toff;
            }
            size_t o = (size_t)row * kvd + g * 256 + ch * 8;
            cpa16(sk[s] + paOff(kr, ch), K + o, ok);
            cpa16(sv[s] + paOff(kr, ch), V + o, ok);
        }
    };
    float o[8][4], m0 = -INFINITY, l0 = 0.f, m1 = -INFINITY, l1 = 0.f;
#pragma unroll
    for (int j = 0; j < 8; j++) o[j][0] = o[j][1] = o[j][2] = o[j][3] = 0.f;
    load(0, 0);
    cpaCommit();
    unsigned kk = (lane & 7) + 8 * (lane >> 4), kc = (lane >> 3) & 1;
    unsigned vk = (lane & 7) + 8 * ((lane >> 3) & 1), vc = lane >> 4;
    for (unsigned i = 0; i < tiles; i++) {
        int s = i & 1;
        if (i + 1 < tiles) load(i + 1, s ^ 1);
        cpaCommit();
        cpaWait<1>();
        __syncthreads();
        float sp[2][4] = {};
#pragma unroll
        for (int k = 0; k < 4; k++) {
            unsigned b[4];
            ldsm4(b, sk[s] + paOff(kk, 8 * w + 2 * k + kc));
            mma16816_full(sp[0], fq0[k][0], fq1[k][0], fq0[k][1], fq1[k][1], b[0], b[1]);
            mma16816_full(sp[1], fq0[k][0], fq1[k][0], fq0[k][1], fq1[k][1], b[2], b[3]);
        }
#pragma unroll
        for (int e = 0; e < 4; e++) ss[w][lane][e] = sp[0][e], ss[w][lane][4 + e] = sp[1][e];
        __syncthreads();
        bool is_tail = i >= sel_tiles;
        bool ok0[4], ok1[4];
        float sc0[4], sc1[4], p0v[4], p1v[4], ps0 = 0.f, ps1 = 0.f;
#pragma unroll
        for (int e = 0; e < 4; e++) {
            int x0 = (e >> 1) * 4 + (e & 1);
            int x1 = x0 + 2;
            unsigned kr = 8 * (e >> 1) + 2 * c + (e & 1);
            float v0 = ss[0][lane][x0] + ss[1][lane][x0] + ss[2][lane][x0] + ss[3][lane][x0];
            float v1 = ss[0][lane][x1] + ss[1][lane][x1] + ss[2][lane][x1] + ss[3][lane][x1];
            if (!is_tail) {
                unsigned u = i * gpt + (kr / gsz);
                unsigned char msk = u < nu ? su_msk[u] : 0u;
                ok0[e] = (msk & 1u) != 0;
                ok1[e] = (msk & 2u) != 0;
            } else {
                unsigned pos = ts0 + kr;
                ok0[e] = pos >= ts0 && pos < n_tok0;
                ok1[e] = has1 && pos >= ts1 && pos < n_tok1;
            }
            sc0[e] = ok0[e] ? v0 : -INFINITY;
            sc1[e] = ok1[e] ? v1 : -INFINITY;
        }
        float mt0 = fmaxf(fmaxf(sc0[0], sc0[1]), fmaxf(sc0[2], sc0[3]));
        mt0 = fmaxf(mt0, __shfl_xor_sync(0xffffffffu, mt0, 1));
        mt0 = fmaxf(mt0, __shfl_xor_sync(0xffffffffu, mt0, 2));
        float mn0 = fmaxf(m0, mt0);
        float cr0 = (m0 > -INFINITY) ? exp2f(m0 - mn0) : 1.f;
#pragma unroll
        for (int e = 0; e < 4; e++) {
            p0v[e] = ok0[e] ? exp2f(sc0[e] - mn0) : 0.f;
            ps0 += p0v[e];
        }
        ps0 += __shfl_xor_sync(0xffffffffu, ps0, 1);
        ps0 += __shfl_xor_sync(0xffffffffu, ps0, 2);
        l0 = l0 * cr0 + ps0;
        m0 = mn0;

        float mt1 = fmaxf(fmaxf(sc1[0], sc1[1]), fmaxf(sc1[2], sc1[3]));
        mt1 = fmaxf(mt1, __shfl_xor_sync(0xffffffffu, mt1, 1));
        mt1 = fmaxf(mt1, __shfl_xor_sync(0xffffffffu, mt1, 2));
        float mn1 = fmaxf(m1, mt1);
        float cr1 = (m1 > -INFINITY) ? exp2f(m1 - mn1) : 1.f;
#pragma unroll
        for (int e = 0; e < 4; e++) {
            p1v[e] = ok1[e] ? exp2f(sc1[e] - mn1) : 0.f;
            ps1 += p1v[e];
        }
        ps1 += __shfl_xor_sync(0xffffffffu, ps1, 1);
        ps1 += __shfl_xor_sync(0xffffffffu, ps1, 2);
        l1 = l1 * cr1 + ps1;
        m1 = mn1;

        unsigned pa0 = h2(p0v[0], p0v[1]), pa2 = h2(p0v[2], p0v[3]);
        unsigned pa1 = h2(p1v[0], p1v[1]), pa3 = h2(p1v[2], p1v[3]);
#pragma unroll
        for (int j = 0; j < 8; j += 2) {
            unsigned b[4];
            ldsm4t(b, sv[s] + paOff(vk, 8 * w + j + vc));
            o[j][0] *= cr0; o[j][1] *= cr0; o[j][2] *= cr1; o[j][3] *= cr1;
            o[j + 1][0] *= cr0; o[j + 1][1] *= cr0; o[j + 1][2] *= cr1; o[j + 1][3] *= cr1;
            mma16816_full(o[j], pa0, pa1, pa2, pa3, b[0], b[1]);
            mma16816_full(o[j + 1], pa0, pa1, pa2, pa3, b[2], b[3]);
        }
        __syncthreads();
    }
    size_t ob0 = ((size_t)t0 * nh + g * 8 + r) * 256 + 64 * w + 2 * c;
    size_t ob1 = ((size_t)t1 * nh + g * 8 + r) * 256 + 64 * w + 2 * c;
#pragma unroll
    for (int j = 0; j < 8; j++)
#pragma unroll
        for (int e = 0; e < 2; e++) {
            size_t i0 = ob0 + 8 * j + e;
            out[i0] = o[j][e] / l0 * (1.f / (1.f + expf(-gate[i0])));
            if (has1) {
                size_t i1 = ob1 + 8 * j + e;
                out[i1] = o[j][2 + e] / l1 * (1.f / (1.f + expf(-gate[i1])));
            }
        }
}

// 4-token packed m16n8k16 sparse attention (rep = 8, hd = 256, gsz dividing 16, kb <= 512,
// ng3 <= 32768): 8 warps = 2 token-pairs sharing sk/sv in smem, cutting L2 K/V bandwidth ~2x.
extern "C" __global__ void __launch_bounds__(256, 2) k_pf_attend_tc4_sparse(const float *q, const float *gate,
    const unsigned short *K, const unsigned short *V, const unsigned *sel, float *out, unsigned p0, unsigned n,
    unsigned nh, unsigned nkv, unsigned hd, unsigned gsz, unsigned kb, float scale, unsigned toff) {
    __shared__ __align__(16) unsigned char sk[2][PA_K * 512], sv[2][PA_K * 512];
    __shared__ float ss[2][4][32][9];
    __shared__ unsigned short su_grp[2048];
    __shared__ unsigned char su_msk[2048];
    __shared__ unsigned s_nu;
    unsigned tb = blockIdx.x * 4;
    unsigned g = blockIdx.y, tid = threadIdx.x, pair = tid >> 7, w = (tid >> 5) & 3u, lane = tid & 31u;
    unsigned r = lane >> 2, c = lane & 3u, kvd = nkv * 256;
    unsigned t_last = min(tb + 3u, n - 1u);
    unsigned n_tok_first = p0 + tb + 1u;
    unsigned n_tok_last = p0 + t_last + 1u;
    unsigned ng_first = n_tok_first / gsz, ns_first = min(ng_first, kb), ts_base = ng_first * gsz;
    unsigned ng_last = n_tok_last / gsz;
    unsigned max_words = (ng_last + 7u) >> 3;
    unsigned *gmask = (unsigned *)sk[0]; // 16 KB = 4096 u32s = 32768 groups (4 bits/group)
    for (unsigned i = tid; i < max_words; i += 256u) gmask[i] = 0u;
    if (tid == 0u) s_nu = ns_first;
    __syncthreads();
#pragma unroll
    for (unsigned ti = 0u; ti < 4u; ti++) {
        unsigned tk = tb + ti;
        if (tk < n) {
            unsigned ngk = (p0 + tk + 1u) / gsz, nsk = min(ngk, kb);
            const unsigned *stk = sel + (size_t)tk * kb;
            for (unsigned i = tid; i < nsk; i += 256u) {
                unsigned gr = stk[i];
                if (gr < ngk) atomicOr(gmask + (gr >> 3), (1u << ti) << ((gr & 7u) * 4u));
            }
        }
    }
    __syncthreads();
    const unsigned *st_first = sel + (size_t)tb * kb;
    for (unsigned i = tid; i < ns_first; i += 256u) {
        unsigned gr = st_first[i];
        bool valid = gr < ng_first;
        su_grp[i] = valid ? (unsigned short)gr : (unsigned short)0;
        unsigned m = valid ? ((gmask[gr >> 3] >> ((gr & 7u) * 4u)) & 0xFu) : 0u;
        su_msk[i] = (unsigned char)m;
    }
    if (tid < 32u) {
        unsigned nu = ns_first;
#pragma unroll
        for (unsigned ti = 1u; ti < 4u; ti++) {
            unsigned tk = tb + ti;
            if (tk < n) {
                unsigned ngk = (p0 + tk + 1u) / gsz, nsk = min(ngk, kb);
                const unsigned *stk = sel + (size_t)tk * kb;
                unsigned prev_bits = (1u << ti) - 1u;
                for (unsigned base = 0u; base < nsk; base += 32u) {
                    unsigned idx = base + lane;
                    unsigned gr = idx < nsk ? stk[idx] : 0u;
                    unsigned m = (idx < nsk && gr < ngk) ? ((gmask[gr >> 3] >> ((gr & 7u) * 4u)) & 0xFu) : 0u;
                    bool uniq = idx < nsk && gr < ngk && ((m & prev_bits) == 0u);
                    unsigned mask = __ballot_sync(0xffffffffu, uniq);
                    if (uniq) {
                        unsigned pos = nu + __popc(mask & ((1u << lane) - 1u));
                        su_grp[pos] = (unsigned short)gr;
                        su_msk[pos] = (unsigned char)m;
                    }
                    nu += __popc(mask);
                }
            }
        }
        if (lane == 0u) s_nu = nu;
    }
    __syncthreads();
    unsigned nu = s_nu;
    unsigned gpt = PA_K / gsz;
    unsigned sel_tiles = (nu + gpt - 1u) / gpt;
    unsigned tail_n = n_tok_last - ts_base;
    unsigned tail_tiles = (tail_n + PA_K - 1u) / PA_K;
    unsigned tiles = sel_tiles + tail_tiles;

    unsigned t0 = tb + pair * 2u, t1 = t0 + 1u;
    bool has0 = t0 < n, has1 = t1 < n;
    unsigned n_tok0 = has0 ? (p0 + t0 + 1u) : 0u, n_tok1 = has1 ? (p0 + t1 + 1u) : 0u;
    unsigned ts0 = (n_tok0 / gsz) * gsz, ts1 = (n_tok1 / gsz) * gsz;
    const float *qr0 = q + ((size_t)(has0 ? t0 : tb) * nh + g * 8u + r) * 256u + 64u * w;
    const float *qr1 = q + ((size_t)(has1 ? t1 : tb) * nh + g * 8u + r) * 256u + 64u * w;
    float qs = scale * 1.4426950408889634f;
    unsigned fq0[4][2], fq1[4][2];
#pragma unroll
    for (int k = 0; k < 4; k++) {
        fq0[k][0] = has0 ? h2(qr0[16 * k + 2 * c] * qs, qr0[16 * k + 2 * c + 1] * qs) : 0u;
        fq0[k][1] = has0 ? h2(qr0[16 * k + 8 + 2 * c] * qs, qr0[16 * k + 9 + 2 * c] * qs) : 0u;
        fq1[k][0] = has1 ? h2(qr1[16 * k + 2 * c] * qs, qr1[16 * k + 2 * c + 1] * qs) : 0u;
        fq1[k][1] = has1 ? h2(qr1[16 * k + 8 + 2 * c] * qs, qr1[16 * k + 9 + 2 * c] * qs) : 0u;
    }
    auto load = [&](unsigned tile, int s) {
        bool is_tail = tile >= sel_tiles;
#pragma unroll
        for (int i = 0; i < PA_K * 32 / 256; i++) {
            unsigned e = tid + 256u * i, kr = e >> 5, ch = e & 31u;
            bool ok;
            unsigned row = 0u;
            if (!is_tail) {
                unsigned u = tile * gpt + (kr / gsz);
                ok = u < nu;
                if (ok) row = (unsigned)su_grp[u] * gsz + (kr % gsz);
            } else {
                unsigned pos_off = (tile - sel_tiles) * PA_K + kr;
                ok = pos_off < tail_n;
                if (ok) row = ts_base + pos_off + toff;
            }
            size_t o = (size_t)row * kvd + g * 256u + ch * 8u;
            cpa16(sk[s] + paOff(kr, ch), K + o, ok);
            cpa16(sv[s] + paOff(kr, ch), V + o, ok);
        }
    };
    float o[8][4], m0 = -INFINITY, l0 = 0.f, m1 = -INFINITY, l1 = 0.f;
#pragma unroll
    for (int j = 0; j < 8; j++) o[j][0] = o[j][1] = o[j][2] = o[j][3] = 0.f;
    load(0, 0);
    cpaCommit();
    unsigned kk = (lane & 7u) + 8u * (lane >> 4), kc = (lane >> 3) & 1u;
    unsigned vk = (lane & 7u) + 8u * ((lane >> 3) & 1u), vc = lane >> 4;
    unsigned pshift = pair * 2u;
    for (unsigned i = 0; i < tiles; i++) {
        int s = i & 1;
        if (i + 1 < tiles) load(i + 1, s ^ 1);
        cpaCommit();
        cpaWait<1>();
        __syncthreads();
        float sp[2][4] = {};
#pragma unroll
        for (int k = 0; k < 4; k++) {
            unsigned b[4];
            ldsm4(b, sk[s] + paOff(kk, 8u * w + 2u * k + kc));
            mma16816_full(sp[0], fq0[k][0], fq1[k][0], fq0[k][1], fq1[k][1], b[0], b[1]);
            mma16816_full(sp[1], fq0[k][0], fq1[k][0], fq0[k][1], fq1[k][1], b[2], b[3]);
        }
#pragma unroll
        for (int e = 0; e < 4; e++) ss[pair][w][lane][e] = sp[0][e], ss[pair][w][lane][4 + e] = sp[1][e];
        __syncthreads();
        bool is_tail = i >= sel_tiles;
        bool ok0[4], ok1[4];
        float sc0[4], sc1[4], p0v[4], p1v[4], ps0 = 0.f, ps1 = 0.f;
#pragma unroll
        for (int e = 0; e < 4; e++) {
            int x0 = (e >> 1) * 4 + (e & 1);
            int x1 = x0 + 2;
            unsigned kr = 8u * (e >> 1) + 2u * c + (e & 1);
            float v0 = ss[pair][0][lane][x0] + ss[pair][1][lane][x0] + ss[pair][2][lane][x0] + ss[pair][3][lane][x0];
            float v1 = ss[pair][0][lane][x1] + ss[pair][1][lane][x1] + ss[pair][2][lane][x1] + ss[pair][3][lane][x1];
            if (!is_tail) {
                unsigned u = i * gpt + (kr / gsz);
                unsigned msk = u < nu ? ((unsigned)su_msk[u] >> pshift) : 0u;
                ok0[e] = has0 && ((msk & 1u) != 0u);
                ok1[e] = has1 && ((msk & 2u) != 0u);
            } else {
                unsigned pos = ts_base + (i - sel_tiles) * PA_K + kr;
                ok0[e] = has0 && pos >= ts0 && pos < n_tok0;
                ok1[e] = has1 && pos >= ts1 && pos < n_tok1;
            }
            sc0[e] = ok0[e] ? v0 : -INFINITY;
            sc1[e] = ok1[e] ? v1 : -INFINITY;
        }
        float mt0 = fmaxf(fmaxf(sc0[0], sc0[1]), fmaxf(sc0[2], sc0[3]));
        mt0 = fmaxf(mt0, __shfl_xor_sync(0xffffffffu, mt0, 1));
        mt0 = fmaxf(mt0, __shfl_xor_sync(0xffffffffu, mt0, 2));
        float mn0 = fmaxf(m0, mt0);
        float cr0 = (m0 > -INFINITY) ? exp2f(m0 - mn0) : 1.f;
#pragma unroll
        for (int e = 0; e < 4; e++) {
            p0v[e] = ok0[e] ? exp2f(sc0[e] - mn0) : 0.f;
            ps0 += p0v[e];
        }
        ps0 += __shfl_xor_sync(0xffffffffu, ps0, 1);
        ps0 += __shfl_xor_sync(0xffffffffu, ps0, 2);
        l0 = l0 * cr0 + ps0;
        m0 = mn0;

        float mt1 = fmaxf(fmaxf(sc1[0], sc1[1]), fmaxf(sc1[2], sc1[3]));
        mt1 = fmaxf(mt1, __shfl_xor_sync(0xffffffffu, mt1, 1));
        mt1 = fmaxf(mt1, __shfl_xor_sync(0xffffffffu, mt1, 2));
        float mn1 = fmaxf(m1, mt1);
        float cr1 = (m1 > -INFINITY) ? exp2f(m1 - mn1) : 1.f;
#pragma unroll
        for (int e = 0; e < 4; e++) {
            p1v[e] = ok1[e] ? exp2f(sc1[e] - mn1) : 0.f;
            ps1 += p1v[e];
        }
        ps1 += __shfl_xor_sync(0xffffffffu, ps1, 1);
        ps1 += __shfl_xor_sync(0xffffffffu, ps1, 2);
        l1 = l1 * cr1 + ps1;
        m1 = mn1;

        unsigned pa0 = h2(p0v[0], p0v[1]), pa2 = h2(p0v[2], p0v[3]);
        unsigned pa1 = h2(p1v[0], p1v[1]), pa3 = h2(p1v[2], p1v[3]);
#pragma unroll
        for (int j = 0; j < 8; j += 2) {
            unsigned b[4];
            ldsm4t(b, sv[s] + paOff(vk, 8u * w + j + vc));
            o[j][0] *= cr0; o[j][1] *= cr0; o[j][2] *= cr1; o[j][3] *= cr1;
            o[j + 1][0] *= cr0; o[j + 1][1] *= cr0; o[j + 1][2] *= cr1; o[j + 1][3] *= cr1;
            mma16816_full(o[j], pa0, pa1, pa2, pa3, b[0], b[1]);
            mma16816_full(o[j + 1], pa0, pa1, pa2, pa3, b[2], b[3]);
        }
        __syncthreads();
    }
    size_t ob0 = ((size_t)t0 * nh + g * 8u + r) * 256u + 64u * w + 2u * c;
    size_t ob1 = ((size_t)t1 * nh + g * 8u + r) * 256u + 64u * w + 2u * c;
#pragma unroll
    for (int j = 0; j < 8; j++)
#pragma unroll
        for (int e = 0; e < 2; e++) {
            if (has0) {
                size_t i0 = ob0 + 8 * j + e;
                out[i0] = o[j][e] / l0 * (1.f / (1.f + expf(-gate[i0])));
            }
            if (has1) {
                size_t i1 = ob1 + 8 * j + e;
                out[i1] = o[j][2 + e] / l1 * (1.f / (1.f + expf(-gate[i1])));
            }
        }
}
