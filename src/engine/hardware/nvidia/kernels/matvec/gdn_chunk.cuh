// Linear attention (GDN) over a chunk of the prompt.
// ---- GDN over a prefill chunk: one launch per stage instead of per token ----

// Causal conv + SiLU for n tokens (one thread a channel walks them in order); updates hist.
extern "C" __global__ void k_gdn_conv_n(const float *raw, const float *conv, float *hist, float *qkv, unsigned cd, unsigned K, unsigned n) {
    unsigned ch = blockIdx.x * blockDim.x + threadIdx.x;
    if (ch >= cd) return;
    const float *w = conv + (size_t)ch * K;
    for (unsigned t = 0; t < n; t++) {
        float acc = w[K - 1] * raw[(size_t)t * cd + ch];
        for (unsigned k = 0; k + 1 < K; k++) {
            int j = (int)t - (int)(K - 1) + (int)k; // input index of tap k
            float xv = j >= 0 ? raw[(size_t)j * cd + ch] : hist[(size_t)(K - 1 + j) * cd + ch];
            acc += w[k] * xv;
        }
        qkv[(size_t)t * cd + ch] = siluf(acc);
    }
    // new history: the last K-1 inputs (from raw, or the old history when n < K-1)
    for (unsigned k = 0; k + 1 < K; k++) {
        int j = (int)n - (int)(K - 1) + (int)k;
        hist[(size_t)k * cd + ch] = j >= 0 ? raw[(size_t)j * cd + ch] : hist[(size_t)(K - 1 + j) * cd + ch];
    }
}

// 2D-parallel GDN causal depthwise conv (read-only hist, writes qkv): grid ((cd+255)/256, (n+63)/64).
extern "C" __global__ void __launch_bounds__(256) k_gdn_conv_n2d(const float *raw, const float *conv, const float *hist,
                                                                 float *qkv, unsigned cd, unsigned K, unsigned n) {
    unsigned ch = blockIdx.x * blockDim.x + threadIdx.x;
    if (ch >= cd) return;
    unsigned t0 = blockIdx.y * 64;
    unsigned t1 = t0 + 64 < n ? t0 + 64 : n;
    const float *w = conv + (size_t)ch * K;
    if (K == 4) {
        float w0 = w[0], w1 = w[1], w2 = w[2], w3 = w[3];
        auto tap = [&](int j) -> float {
            return j >= 0 ? raw[(size_t)j * cd + ch] : hist[(size_t)(3 + j) * cd + ch];
        };
        float r0 = tap((int)t0 - 3), r1 = tap((int)t0 - 2), r2 = tap((int)t0 - 1);
        for (unsigned t = t0; t < t1; t++) {
            float r3 = raw[(size_t)t * cd + ch];
            float acc = __fmaf_rn(w2, r2, __fmaf_rn(w1, r1, __fmaf_rn(w0, r0, w3 * r3)));
            qkv[(size_t)t * cd + ch] = siluf(acc);
            r0 = r1;
            r1 = r2;
            r2 = r3;
        }
        return;
    }
    for (unsigned t = t0; t < t1; t++) {
        float acc = w[K - 1] * raw[(size_t)t * cd + ch];
        for (unsigned k = 0; k + 1 < K; k++) {
            int j = (int)t - (int)(K - 1) + (int)k;
            float xv = j >= 0 ? raw[(size_t)j * cd + ch] : hist[(size_t)(K - 1 + j) * cd + ch];
            acc += w[k] * xv;
        }
        qkv[(size_t)t * cd + ch] = siluf(acc);
    }
}

// Update GDN conv history from the last K-1 rows of raw (after k_gdn_conv_n2d).
extern "C" __global__ void __launch_bounds__(256) k_gdn_hist_n(const float *raw, float *hist, unsigned cd, unsigned K, unsigned n) {
    unsigned ch = blockIdx.x * blockDim.x + threadIdx.x;
    if (ch >= cd) return;
    for (unsigned k = 0; k + 1 < K; k++) {
        int j = (int)n - (int)(K - 1) + (int)k;
        hist[(size_t)k * cd + ch] = j >= 0 ? raw[(size_t)j * cd + ch] : hist[(size_t)(K - 1 + j) * cd + ch];
    }
}

// L2-normalize heads of `dim` laid out as n tokens x `heads` at token stride `stride`.
extern "C" __global__ void k_l2norm_n(float *x, unsigned dim, float scale, unsigned heads, unsigned stride) {
    float *h = x + (size_t)(blockIdx.x / heads) * stride + (size_t)(blockIdx.x % heads) * dim;
    float ss = 0.f;
    for (unsigned i = threadIdx.x; i < dim; i += blockDim.x) ss += h[i] * h[i];
    float inv = scale * rsqrtf(blockSum(ss) + 1e-6f);
    for (unsigned i = threadIdx.x; i < dim; i += blockDim.x) h[i] *= inv;
}

// The gated delta rule over n tokens: one block per value head walks the tokens in order.
extern "C" __global__ void k_gdn_head_n(float *S_all, const float *qkv, unsigned cd, unsigned key_dim, const float *z,
                                        const float *a, const float *b, const float *a_exp, const float *dt_bias,
                                        const float *normw, float *o_all, unsigned dk, unsigned dv, unsigned rep,
                                        float eps, unsigned gate_silu, unsigned nv, unsigned n) {
    extern __shared__ float sh[];
    unsigned h = blockIdx.x, j = threadIdx.x;
    float *S = S_all + (size_t)h * dk * dv;
    for (unsigned t = 0; t < n; t++) {
        const float *row = qkv + (size_t)t * cd;
        const float *qq = row + (h / rep) * dk, *kk = row + key_dim + (h / rep) * dk;
        __syncthreads(); // previous token done with sh
        for (unsigned i = j; i < dk; i += blockDim.x) {
            sh[i] = qq[i];
            sh[dk + i] = kk[i];
        }
        __syncthreads();
        float ax = a[(size_t)t * nv + h] + dt_bias[h];
        float sp = ax > 20.f ? ax : log1pf(__expf(ax));
        float decay = __expf(-a_exp[h] * sp), beta = sigm(b[(size_t)t * nv + h]);
        float o = 0.f;
        if (j < dv) {
            float delta = 0.f;
            for (unsigned i = 0; i < dk; i++) {
                float c = S[i * dv + j] * decay;
                S[i * dv + j] = c;
                delta += c * sh[dk + i];
            }
            delta = (row[2 * key_dim + h * dv + j] - delta) * beta;
            for (unsigned i = 0; i < dk; i++) {
                float c = S[i * dv + j] + sh[dk + i] * delta;
                S[i * dv + j] = c;
                o += c * sh[i];
            }
        }
        float inv = rsqrtf(blockSum(j < dv ? o * o : 0.f) / dv + eps);
        if (j < dv) {
            float zz = z[(size_t)t * nv * dv + h * dv + j];
            float gate = gate_silu ? siluf(zz) : sigm(zz);
            o_all[(size_t)t * nv * dv + h * dv + j] = normw[j] * (o * inv) * gate;
        }
    }
}

// k_gdn_head_n with dk = 128: each thread keeps its state column in registers for the whole
// chunk, so the recurrence never touches global memory between tokens.
extern "C" __global__ void __launch_bounds__(128) k_gdn_head_n128(float *S_all, const float *qkv, unsigned cd, unsigned key_dim, const float *z,
                                           const float *a, const float *b, const float *a_exp, const float *dt_bias,
                                           const float *normw, float *o_all, unsigned dk, unsigned dv, unsigned rep,
                                           float eps, unsigned gate_silu, unsigned nv, unsigned n) {
    __shared__ float sq[128], sk[128];
    unsigned h = blockIdx.x, j = threadIdx.x;
    float *S = S_all + (size_t)h * 128 * dv;
    float c[128];
#pragma unroll
    for (int i = 0; i < 128; i++) c[i] = j < dv ? S[i * dv + j] : 0.f;
    for (unsigned t = 0; t < n; t++) {
        const float *row = qkv + (size_t)t * cd;
        __syncthreads();
        sq[j] = row[(h / rep) * 128 + j];
        sk[j] = row[key_dim + (h / rep) * 128 + j];
        __syncthreads();
        float ax = a[(size_t)t * nv + h] + dt_bias[h];
        float sp = ax > 20.f ? ax : log1pf(__expf(ax));
        float decay = __expf(-a_exp[h] * sp), beta = sigm(b[(size_t)t * nv + h]);
        float delta = 0.f;
#pragma unroll
        for (int i = 0; i < 128; i++) {
            c[i] *= decay;
            delta += c[i] * sk[i];
        }
        delta = ((j < dv ? row[2 * key_dim + h * dv + j] : 0.f) - delta) * beta;
        float o = 0.f;
#pragma unroll
        for (int i = 0; i < 128; i++) {
            c[i] += sk[i] * delta;
            o += c[i] * sq[i];
        }
        float inv = rsqrtf(blockSum(j < dv ? o * o : 0.f) / dv + eps);
        if (j < dv) {
            float zz = z[(size_t)t * nv * dv + h * dv + j];
            float gate = gate_silu ? siluf(zz) : sigm(zz);
            o_all[(size_t)t * nv * dv + h * dv + j] = normw[j] * (o * inv) * gate;
        }
    }
    if (j < dv) {
#pragma unroll
        for (int i = 0; i < 128; i++) S[i * dv + j] = c[i];
    }
}

// State-only GDN commit for dk = 128, dv <= 128 (verify_dev.keep): 2 blocks of 64 threads per
// head over the k_l2norm_n-normalized k, skips q/o/z/normw/o_all.
extern "C" __global__ void __launch_bounds__(64) k_gdn_keep_n128(float *S_all, const float *qkv, unsigned cd, unsigned key_dim,
                                                                 const float *a, const float *b, const float *a_exp,
                                                                 const float *dt_bias, unsigned dv, unsigned rep,
                                                                 unsigned nv, unsigned n) {
    __shared__ float sk[128];
    unsigned h = blockIdx.x >> 1, half = blockIdx.x & 1u, tid = threadIdx.x;
    unsigned j = half * 64u + tid;
    float *S = S_all + (size_t)h * 128 * dv;
    float c[128];
#pragma unroll
    for (int i = 0; i < 128; i++) c[i] = j < dv ? S[i * dv + j] : 0.f;
    unsigned ko = key_dim + (h / rep) * 128u;
    for (unsigned t = 0; t < n; t++) {
        const float *row = qkv + (size_t)t * cd;
        __syncthreads();
        sk[tid] = row[ko + tid];
        sk[64u + tid] = row[ko + 64u + tid];
        __syncthreads();
        float ax = a[(size_t)t * nv + h] + dt_bias[h];
        float sp = ax > 20.f ? ax : log1pf(__expf(ax));
        float decay = __expf(-a_exp[h] * sp), beta = sigm(b[(size_t)t * nv + h]);
        float delta = 0.f;
#pragma unroll
        for (int i = 0; i < 128; i++) {
            c[i] *= decay;
            delta += c[i] * sk[i];
        }
        delta = ((j < dv ? row[2 * key_dim + h * dv + j] : 0.f) - delta) * beta;
#pragma unroll
        for (int i = 0; i < 128; i++) c[i] += sk[i] * delta;
        __syncthreads();
    }
    if (j < dv) {
#pragma unroll
        for (int i = 0; i < 128; i++) S[i * dv + j] = c[i];
    }
}

// ---- the same recurrence chunkwise (dk = dv = 128), WY form as in Gated DeltaNet ----
// In a chunk of GC tokens with in-chunk log decay sums L_t and S0 the state at its start,
// delta_t = beta_t (v_t - e^L_t S0^T k_t) - sum_{j<t} A_tj delta_j, A_tj = beta_t e^(L_t-L_j) k_t.k_j.
// So Delta = U - W S0 with (I+A) [U | W] = [diag(beta) V | diag(beta e^L) K] (prep, every
// chunk at once); then o_t = e^L_t q_t S0 + sum_{j<=t} e^(L_t-L_j) q_t.k_j delta_j and
// S = e^L_end S0 + sum_j e^(L_end-L_j) k_j delta_j^T (state: the serial part, chunk by chunk).
// Scratch: W [nv][np][128], U [nv][np][128] (W', then Delta), L [nv][np]; np = chunks * GC.
#define GC 64

// grid (nv, chunks): A by a Gram matrix, then forward substitution, a thread a column.
extern "C" __global__ void __launch_bounds__(256, 2) k_gdn_prep(const float *qkv, unsigned cd, unsigned key_dim, const float *a,
                                                             const float *b, const float *a_exp, const float *dt_bias,
                                                             float *scr, unsigned rep, unsigned nv, unsigned n) {
    __shared__ float sk[GC][65], sL[GC], sB[GC];
    __shared__ __align__(16) float sA[GC][GC];
    unsigned h = blockIdx.x, t0 = blockIdx.y * GC, tid = threadIdx.x, np = gridDim.y * GC;
    const float *kg = qkv + key_dim + (h / rep) * 128;
    float *W = scr + (size_t)h * np * 128, *U = scr + ((size_t)nv + h) * np * 128;
    if (tid < GC) {
        unsigned t = t0 + tid;
        float lg = 0.f, bt = 0.f; // padding: no decay, no write
        if (t < n) {
            float ax = a[(size_t)t * nv + h] + dt_bias[h];
            lg = -a_exp[h] * (ax > 20.f ? ax : log1pf(__expf(ax)));
            bt = sigm(b[(size_t)t * nv + h]);
        }
        sL[tid] = lg;
        sB[tid] = bt;
    }
    __syncthreads();
    if (tid == 0)
        for (int i = 1; i < GC; i++) sL[i] += sL[i - 1];
    // Gram K K^T: a 4x4 tile a thread (rows ti+16r, cols tj+16c), dk in two halves
    unsigned ti = tid / 16, tj = tid % 16;
    float g[4][4] = {};
    for (unsigned hf = 0; hf < 2; hf++) {
        __syncthreads();
        for (unsigned e = tid; e < GC * 16; e += 256) {
            unsigned t = e / 16, d = (e % 16) * 4;
            float4 v = t0 + t < n ? *(const float4 *)(kg + (size_t)(t0 + t) * cd + hf * 64 + d) : make_float4(0.f, 0.f, 0.f, 0.f);
            sk[t][d] = v.x, sk[t][d + 1] = v.y, sk[t][d + 2] = v.z, sk[t][d + 3] = v.w;
        }
        __syncthreads();
        for (int d = 0; d < 64; d++) {
            float x[4], y[4];
#pragma unroll
            for (int r = 0; r < 4; r++) x[r] = sk[ti + 16 * r][d], y[r] = sk[tj + 16 * r][d];
#pragma unroll
            for (int r = 0; r < 4; r++)
#pragma unroll
                for (int c = 0; c < 4; c++) g[r][c] += x[r] * y[c];
        }
    }
#pragma unroll
    for (int r = 0; r < 4; r++)
#pragma unroll
        for (int c = 0; c < 4; c++) {
            unsigned i = ti + 16 * r, j = tj + 16 * c;
            sA[i][j] = j < i ? sB[i] * expf(sL[i] - sL[j]) * g[r][c] : 0.f;
        }
    __syncthreads();
    // (I+A) X = R, column tid of R = [diag(beta e^L) K | diag(beta) V]; A is 0 on and above
    // the diagonal, so whole float4s of a row go in (times unsolved x: 0)
    float x[GC];
    const float *src = tid < 128 ? kg + tid : qkv + 2 * key_dim + h * 128 + (tid - 128);
#pragma unroll
    for (int i = 0; i < GC; i++) x[i] = t0 + i < n ? src[(size_t)(t0 + i) * cd] * sB[i] : 0.f;
    if (tid < 128)
#pragma unroll
        for (int i = 0; i < GC; i++) x[i] *= expf(sL[i]);
#pragma unroll
    for (int i = 1; i < GC; i++) {
        float r0 = x[i], r1 = 0.f;
#pragma unroll
        for (int j = 0; j < i; j += 4) {
            float4 a4 = *(const float4 *)&sA[i][j];
            r0 -= a4.x * x[j];
            r1 -= a4.y * x[j + 1];
            r0 -= a4.z * x[j + 2];
            r1 -= a4.w * x[j + 3];
        }
        x[i] = r0 + r1;
    }
    float *dst = tid < 128 ? W + tid : U + (tid - 128);
#pragma unroll
    for (int i = 0; i < GC; i++) dst[(size_t)(t0 + i) * 128] = x[i];
    if (tid < GC) scr[(size_t)2 * nv * np * 128 + (size_t)h * np + t0 + tid] = sL[tid];
}

// 32 rows of 128 floats (row stride `stride`; rows from `valid` on are 0): this thread's
// four float4s, loaded ahead into registers, then put in smem
__device__ __forceinline__ void gdnLoad(float4 *r, const float *src, size_t stride, int valid) {
#pragma unroll
    for (int k = 0; k < 4; k++) {
        unsigned e = threadIdx.x + 256 * k, t = e / 32, d = (e % 32) * 4;
        r[k] = (int)t < valid ? *(const float4 *)(src + t * stride + d) : make_float4(0.f, 0.f, 0.f, 0.f);
    }
}

__device__ __forceinline__ void gdnPut(float (*dst)[128], const float4 *r) {
#pragma unroll
    for (int k = 0; k < 4; k++) {
        unsigned e = threadIdx.x + 256 * k;
        *(float4 *)&dst[e / 32][(e % 32) * 4] = r[k];
    }
}

// grid (nv, 4): columns 32*blockIdx.y.. of one head's state, through the chunks in order.
// Per chunk six stages of 32 tokens (Q, Q, W, K, W, K): keeps Delta * sE in sD across W->K
// so U is never reloaded from global memory.
extern "C" __global__ void __launch_bounds__(256) k_gdn_state(float *S_all, const float *qkv, unsigned cd, unsigned key_dim,
                                                              float *scr, float *o_all, unsigned rep, unsigned nv, unsigned n) {
    __shared__ __align__(16) float sS[128][32], sX[32][128], sD[32][33];
    __shared__ float sL[GC], sE[GC];
    unsigned h = blockIdx.x, col = blockIdx.y * 32, tid = threadIdx.x, ln = tid & 31, w = tid >> 5;
    unsigned nch = (n + GC - 1) / GC, np = nch * GC;
    const float *W = scr + (size_t)h * np * 128, *Lg = scr + (size_t)2 * nv * np * 128 + (size_t)h * np;
    float *U = scr + ((size_t)nv + h) * np * 128, *S = S_all + (size_t)h * 128 * 128 + col;
    const float *qg = qkv + (h / rep) * 128, *kg = qg + key_dim;
    auto load = [&](float4 *r, unsigned st, unsigned t0) {
        unsigned tb = t0 + (st == 1 || st == 4 || st == 5 ? 32 : 0);
        if (st == 2 || st == 4) gdnLoad(r, W + (size_t)tb * 128, 128, 32);
        else gdnLoad(r, (st < 2 ? qg : kg) + (size_t)tb * cd, cd, (int)n - (int)tb);
    };
    for (unsigned e = tid; e < 128 * 32; e += 256) sS[e / 32][e % 32] = S[(e / 32) * 128 + e % 32];
    float4 pf[4];
    load(pf, 0, 0);
    float s[16];
    for (unsigned ch = 0; ch < nch; ch++) {
        unsigned t0 = ch * GC;
        __syncthreads();
        if (tid < GC) sL[tid] = Lg[t0 + tid];
        __syncthreads();
        if (tid < GC) sE[tid] = expf(sL[GC - 1] - sL[tid]);
        for (unsigned st = 0; st < 6; st++) {
            __syncthreads();
            gdnPut(sX, pf);
            __syncthreads();
            if (st < 5) load(pf, st + 1, t0);
            else if (ch + 1 < nch) load(pf, 0, t0 + GC);
            if (st != 3 && st != 5) { // Q or W times S: a thread 4 tokens of column ln
                unsigned tb_s = (st == 1 || st == 4) ? 32u : 0u;
                unsigned tc0 = tb_s + w * 4;
                float u[4];
                if (st >= 2)
#pragma unroll
                    for (int r = 0; r < 4; r++) u[r] = U[(size_t)(t0 + tc0 + r) * 128 + col + ln];
                float acc[4] = {};
                for (int d = 0; d < 128; d += 4) {
                    float s0 = sS[d][ln], s1 = sS[d + 1][ln], s2 = sS[d + 2][ln], s3 = sS[d + 3][ln];
#pragma unroll
                    for (int r = 0; r < 4; r++) {
                        float4 x = *(const float4 *)&sX[w * 4 + r][d];
                        acc[r] += x.x * s0;
                        acc[r] += x.y * s1;
                        acc[r] += x.z * s2;
                        acc[r] += x.w * s3;
                    }
                }
#pragma unroll
                for (int r = 0; r < 4; r++) {
                    unsigned tc = tc0 + r, t = t0 + tc;
                    if (st < 2) {
                        if (t < n) o_all[(size_t)t * nv * 128 + h * 128 + col + ln] = expf(sL[tc]) * acc[r];
                    } else {
                        float delta = u[r] - acc[r];
                        U[(size_t)t * 128 + col + ln] = delta;
                        sD[w * 4 + r][ln] = delta * sE[tc];
                    }
                }
            } else { // the state update: reads Delta * sE directly from sD
                if (st == 3) {
                    float ge = expf(sL[GC - 1]);
#pragma unroll
                    for (int r = 0; r < 16; r++) s[r] = ge * sS[w * 16 + r][ln];
                }
#pragma unroll 8
                for (int t = 0; t < 32; t++) {
                    float dl = sD[t][ln];
                    const float4 *kx = (const float4 *)&sX[t][w * 16];
#pragma unroll
                    for (int q = 0; q < 4; q++) {
                        float4 k4 = kx[q];
                        s[4 * q] += k4.x * dl;
                        s[4 * q + 1] += k4.y * dl;
                        s[4 * q + 2] += k4.z * dl;
                        s[4 * q + 3] += k4.w * dl;
                    }
                }
            }
        }
        __syncthreads();
#pragma unroll
        for (int r = 0; r < 16; r++) sS[w * 16 + r][ln] = s[r];
    }
    __syncthreads();
    for (unsigned e = tid; e < 128 * 32; e += 256) S[(e / 32) * 128 + e % 32] = sS[e / 32][e % 32];
}

// grid (nv, chunks): o = (e^L Q S0, from o) + masked decayed (Q K^T) Delta, then the gated norm.
extern "C" __global__ void __launch_bounds__(256) k_gdn_out(const float *qkv, unsigned cd, unsigned key_dim, const float *z,
                                                            const float *normw, float *scr, float *o_all, unsigned rep,
                                                            unsigned nv, float eps, unsigned gate_silu, unsigned n) {
    __shared__ __align__(16) float sb[GC * 66], sPT[GC][GC];
    __shared__ float sL[GC];
    float(*sq)[33] = (float(*)[33])sb, (*sk)[33] = (float(*)[33])(sb + GC * 33), (*sd)[64] = (float(*)[64])sb;
    unsigned h = blockIdx.x, t0 = blockIdx.y * GC, tid = threadIdx.x, np = gridDim.y * GC;
    const float *U = scr + ((size_t)nv + h) * np * 128, *qg = qkv + (h / rep) * 128, *kg = qg + key_dim;
    if (tid < GC) sL[tid] = scr[(size_t)2 * nv * np * 128 + (size_t)h * np + t0 + tid];
    unsigned ti = tid / 16, tj = tid % 16;
    float g[4][4] = {};
    for (unsigned qd = 0; qd < 4; qd++) { // Q K^T, dk in quarters
        __syncthreads();
        for (unsigned e = tid; e < GC * 8; e += 256) {
            unsigned t = e / 8, d = (e % 8) * 4;
            bool in = t0 + t < n;
            float4 u = in ? *(const float4 *)(qg + (size_t)(t0 + t) * cd + qd * 32 + d) : make_float4(0.f, 0.f, 0.f, 0.f);
            float4 v = in ? *(const float4 *)(kg + (size_t)(t0 + t) * cd + qd * 32 + d) : make_float4(0.f, 0.f, 0.f, 0.f);
            sq[t][d] = u.x, sq[t][d + 1] = u.y, sq[t][d + 2] = u.z, sq[t][d + 3] = u.w;
            sk[t][d] = v.x, sk[t][d + 1] = v.y, sk[t][d + 2] = v.z, sk[t][d + 3] = v.w;
        }
        __syncthreads();
        for (int d = 0; d < 32; d++) {
            float x[4], y[4];
#pragma unroll
            for (int r = 0; r < 4; r++) x[r] = sq[ti + 16 * r][d], y[r] = sk[tj + 16 * r][d];
#pragma unroll
            for (int r = 0; r < 4; r++)
#pragma unroll
                for (int c = 0; c < 4; c++) g[r][c] += x[r] * y[c];
        }
    }
#pragma unroll
    for (int r = 0; r < 4; r++)
#pragma unroll
        for (int c = 0; c < 4; c++) {
            unsigned i = ti + 16 * r, j = tj + 16 * c;
            sPT[j][i] = j <= i ? expf(sL[i] - sL[j]) * g[r][c] : 0.f;
        }
    // P Delta: a warp 8 tokens, a lane columns ln + 32m
    unsigned ln = tid & 31, w = tid >> 5;
    float o[8][4] = {};
    for (unsigned hf = 0; hf < 2; hf++) {
        __syncthreads();
        for (unsigned e = tid; e < GC * 16; e += 256) {
            unsigned j = e / 16, c = (e % 16) * 4;
            *(float4 *)&sd[j][c] = *(const float4 *)(U + (size_t)(t0 + j) * 128 + hf * 64 + c);
        }
        __syncthreads();
        for (unsigned j = 0; j < w * 8 + 8; j++) {
            float d0 = sd[j][ln], d1 = sd[j][ln + 32];
            float4 pa = *(const float4 *)&sPT[j][w * 8], pb = *(const float4 *)&sPT[j][w * 8 + 4];
            float p[8] = {pa.x, pa.y, pa.z, pa.w, pb.x, pb.y, pb.z, pb.w};
#pragma unroll
            for (int r = 0; r < 8; r++) {
                o[r][hf * 2] += p[r] * d0;
                o[r][hf * 2 + 1] += p[r] * d1;
            }
        }
    }
#pragma unroll
    for (int r = 0; r < 8; r++) {
        unsigned t = t0 + w * 8 + r;
        if (t >= n) break;
        float *orow = o_all + (size_t)t * nv * 128 + h * 128;
        const float *zr = z + (size_t)t * nv * 128 + h * 128;
        float ss = 0.f;
#pragma unroll
        for (int m = 0; m < 4; m++) {
            o[r][m] += orow[ln + 32 * m];
            ss += o[r][m] * o[r][m];
        }
        for (int k = 16; k > 0; k >>= 1) ss += __shfl_xor_sync(0xffffffffu, ss, k); // in every lane
        float inv = rsqrtf(ss / 128.f + eps);
#pragma unroll
        for (int m = 0; m < 4; m++) {
            unsigned c = ln + 32 * m;
            float gate = gate_silu ? siluf(zr[c]) : sigm(zr[c]);
            orow[c] = normw[c] * (o[r][m] * inv) * gate;
        }
    }
}
