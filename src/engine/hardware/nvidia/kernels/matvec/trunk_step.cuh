// The steps between the layers, for one word.
// ---- the trunk on the GPU (decode): hyper-connections, GDN, shared-expert glue ----

__device__ __forceinline__ float sigm(float x) { return 1.f / (1.f + __expf(-x)); }
__device__ __forceinline__ float siluf(float x) { return x * sigm(x); }

// Sum over the block (blockDim a multiple of 32, at most 1024).
__device__ float blockSum(float v) {
    __shared__ float part[32];
    v = warpSum(v);
    if ((threadIdx.x & 31) == 0) part[threadIdx.x / 32] = v;
    __syncthreads();
    float s = threadIdx.x < (blockDim.x + 31) / 32 ? part[threadIdx.x] : 0.f;
    if (threadIdx.x < 32) s = warpSum(s);
    if (threadIdx.x == 0) part[0] = s;
    __syncthreads();
    float r = part[0];
    __syncthreads();
    return r;
}

// out = x * w / rms(x) per group of `group` (one block per group); w repeats every wmod groups.
extern "C" __global__ void k_group_rms(const float *x, const float *w, float *out, unsigned group, float eps, unsigned wmod) {
    const float *g = x + (size_t)blockIdx.x * group;
    const float *ww = w + (size_t)(blockIdx.x % wmod) * group;
    float ss = 0.f;
    for (unsigned i = threadIdx.x; i < group; i += blockDim.x) ss += g[i] * g[i];
    float inv = rsqrtf(blockSum(ss) / group + eps);
    for (unsigned i = threadIdx.x; i < group; i += blockDim.x) out[(size_t)blockIdx.x * group + i] = g[i] * inv * ww[i];
}

// out = x * w / rms(x) for the whole of x: the MTP head's chained draft norm. The sum of
// squares is one thread's in index order, and every operation is rounded, as Zig's
// math.rmsNorm (Zig does not fuse; the intrinsics keep nvcc from contracting).
extern "C" __global__ void k_rms_w(const float *x, const float *w, float *out, unsigned n, float eps) {
    __shared__ float inv;
    if (threadIdx.x == 0) {
        float ss = 0.f;
        for (unsigned i = 0; i < n; i++) ss = __fadd_rn(ss, __fmul_rn(x[i], x[i]));
        inv = __fdiv_rn(1.f, __fsqrt_rn(__fadd_rn(__fdiv_rn(ss, (float)n), eps))); // _rn: clang (sm_61) may approximate sqrtf
    }
    __syncthreads();
    const float iv = inv;
    for (unsigned i = threadIdx.x; i < n; i += blockDim.x) out[i] = __fmul_rn(__fmul_rn(x[i], iv), w[i]);
}

extern "C" __global__ void k_rank_act(float *r, unsigned n, float inv_hc) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) r[i] = siluf(r[i] * inv_hc);
}

// out[t][j] = mean over streams of sigmoid(gate) * normed, for n tokens
extern "C" __global__ void k_mix(const float *normed, const float *gate, float *out, unsigned H, unsigned hc, unsigned n) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= H * n) return;
    unsigned t = i / H, j = i % H;
    const float *nr = normed + (size_t)t * hc * H, *gt = gate + (size_t)t * hc * H;
    float s = 0.f;
    for (unsigned k = 0; k < hc; k++) s += sigm(gt[k * H + j]) * nr[k * H + j];
    out[i] = s / hc;
}

// n tokens' inject weights (hc each)
extern "C" __global__ void k_inject_act(float *w, unsigned hc, unsigned n) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < hc * n) w[i] = 2.f * sigm(w[i] / hc);
}

// streams[t][s][j] += inj[t][s] * y[t][j]
extern "C" __global__ void k_inject(float *streams, const float *y, const float *inj, unsigned H, unsigned hc, unsigned n) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= H * hc * n) return;
    unsigned t = i / (H * hc);
    streams[i] += inj[i / H] * y[(size_t)t * H + i % H];
}

// Causal conv over the last K inputs, then SiLU; shifts the history (one thread a channel).
extern "C" __global__ void k_gdn_conv(const float *raw, const float *conv, float *hist, float *qkv, unsigned cd, unsigned K) {
    unsigned ch = blockIdx.x * blockDim.x + threadIdx.x;
    if (ch >= cd) return;
    float acc = conv[ch * K + K - 1] * raw[ch];
    for (unsigned k = 0; k + 1 < K; k++) acc += conv[ch * K + k] * hist[k * cd + ch];
    qkv[ch] = siluf(acc);
    for (unsigned k = 0; k + 2 < K; k++) hist[k * cd + ch] = hist[(k + 1) * cd + ch];
    if (K > 1) hist[(K - 2) * cd + ch] = raw[ch];
}

// x[h] *= scale / |x[h]| per head of `dim` (one block per head).
extern "C" __global__ void k_l2norm(float *x, unsigned dim, float scale) {
    float *h = x + (size_t)blockIdx.x * dim;
    float ss = 0.f;
    for (unsigned i = threadIdx.x; i < dim; i += blockDim.x) ss += h[i] * h[i];
    float inv = scale * rsqrtf(blockSum(ss) + 1e-6f);
    for (unsigned i = threadIdx.x; i < dim; i += blockDim.x) h[i] *= inv;
}

// One value head (block) of the gated delta rule; thread j owns column j of the dk x dv state.
extern "C" __global__ void k_gdn_head(float *S_all, const float *q, const float *k, const float *v, const float *z,
                                      const float *a, const float *b, const float *a_exp, const float *dt_bias,
                                      const float *normw, float *o_all, unsigned dk, unsigned dv, unsigned rep,
                                      float eps, unsigned gate_silu) {
    extern __shared__ float sh[]; // q then k of this head's key head
    unsigned h = blockIdx.x, j = threadIdx.x;
    const float *qq = q + (h / rep) * dk, *kk = k + (h / rep) * dk;
    for (unsigned i = j; i < dk; i += blockDim.x) {
        sh[i] = qq[i];
        sh[dk + i] = kk[i];
    }
    __syncthreads();
    float ax = a[h] + dt_bias[h];
    float sp = ax > 20.f ? ax : log1pf(__expf(ax));
    float decay = __expf(-a_exp[h] * sp), beta = sigm(b[h]);
    float o = 0.f;
    if (j < dv) {
        float *S = S_all + (size_t)h * dk * dv;
        float delta = 0.f;
        for (unsigned i = 0; i < dk; i++) {
            float c = S[i * dv + j] * decay;
            S[i * dv + j] = c;
            delta += c * sh[dk + i];
        }
        delta = (v[h * dv + j] - delta) * beta;
        for (unsigned i = 0; i < dk; i++) {
            float c = S[i * dv + j] + sh[dk + i] * delta;
            S[i * dv + j] = c;
            o += c * sh[i];
        }
    }
    float inv = rsqrtf(blockSum(j < dv ? o * o : 0.f) / dv + eps);
    if (j < dv) {
        float zz = z[h * dv + j];
        float gate = gate_silu ? siluf(zz) : sigm(zz);
        o_all[h * dv + j] = normw[j] * (o * inv) * gate;
    }
}

extern "C" __global__ void k_silu_mul(float *g, const float *u, unsigned n) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) g[i] = siluf(g[i]) * u[i];
}

// y[t] += sigmoid(scale[t]) * sh[t] for n tokens of H
extern "C" __global__ void k_add_scaled_sig(float *y, const float *sh, const float *scale, unsigned H, unsigned n) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < H * n) y[i] += sigm(scale[i / H]) * sh[i];
}
