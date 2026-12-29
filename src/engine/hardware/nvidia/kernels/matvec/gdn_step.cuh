// Linear attention (GDN) for one word, or a round of words.
// k_gdn_head1 with the q/k l2 norms (k_l2norm) folded in.
extern "C" __global__ void __launch_bounds__(512) k_gdn_head1n(float *S_all, const float *q, const float *k, const float *v, const float *z,
                                                              const float *a, const float *b, const float *a_exp, const float *dt_bias,
                                                              const float *normw, float *o_all, unsigned dk, unsigned dv, unsigned rep,
                                                              float eps, unsigned gate_silu, float qscale) {
    __shared__ float sq[128], sk[128], red[4][128], nrm[4];
    unsigned t = threadIdx.x, lane = t & 31, w = t >> 5, cg = w & 3, rg = w >> 2;
    unsigned h = blockIdx.x, j = cg * 32 + lane;
    __shared__ float nq[4], nk[4];
    if (t < 128) { // the l2 norms of q (times qscale) and k, here instead of two launches
        float qv = q[(h / rep) * 128 + t], kv = k[(h / rep) * 128 + t];
        float a2 = warpSum(qv * qv), b2 = warpSum(kv * kv);
        if (lane == 0) {
            nq[w] = a2;
            nk[w] = b2;
        }
        sq[t] = qv;
        sk[t] = kv;
    }
    __syncthreads();
    if (t < 128) {
        sq[t] *= qscale * rsqrtf(nq[0] + nq[1] + nq[2] + nq[3] + 1e-6f);
        sk[t] *= rsqrtf(nk[0] + nk[1] + nk[2] + nk[3] + 1e-6f);
    }
    __syncthreads();
    float ax = a[h] + dt_bias[h];
    float sp = ax > 20.f ? ax : log1pf(__expf(ax));
    float decay = __expf(-a_exp[h] * sp), beta = sigm(b[h]);
    float *S = S_all + (size_t)h * 128 * 128 + (size_t)rg * 32 * 128 + j;
    float c[32], p = 0.f;
#pragma unroll
    for (int r = 0; r < 32; r++) {
        c[r] = S[r * 128] * decay;
        p += c[r] * sk[rg * 32 + r];
    }
    red[rg][j] = p;
    __syncthreads();
    float delta = (v[h * 128 + j] - (red[0][j] + red[1][j] + red[2][j] + red[3][j])) * beta;
    __syncthreads();
    float o = 0.f;
#pragma unroll
    for (int r = 0; r < 32; r++) {
        c[r] += sk[rg * 32 + r] * delta;
        S[r * 128] = c[r];
        o += c[r] * sq[rg * 32 + r];
    }
    red[rg][j] = o;
    __syncthreads();
    if (rg == 0) {
        o = red[0][j] + red[1][j] + red[2][j] + red[3][j];
        float s = warpSum(o * o);
        if (lane == 0) nrm[cg] = s;
    }
    __syncthreads();
    if (rg == 0) {
        float inv = rsqrtf((nrm[0] + nrm[1] + nrm[2] + nrm[3]) / 128.f + eps);
        float zz = z[h * 128 + j];
        float gate = gate_silu ? siluf(zz) : sigm(zz);
        o_all[h * 128 + j] = normw[j] * (o * inv) * gate;
    }
}

// One channel of k_gdn_conv (same order) for K <= 8: its output; its history (hv) and
// input (in) stay in registers for convPut, the shift.
__device__ __forceinline__ float convAt(const float *raw, const float *conv, const float *hist, unsigned cd, unsigned K, unsigned ch,
                                        float *hv, float &in) {
    in = raw[ch];
#pragma unroll
    for (unsigned k = 0; k < 7; k++)
        if (k + 1 < K) hv[k] = hist[k * cd + ch];
    float acc = conv[ch * K + K - 1] * in;
#pragma unroll
    for (unsigned k = 0; k < 7; k++)
        if (k + 1 < K) acc += conv[ch * K + k] * hv[k];
    return siluf(acc);
}
__device__ __forceinline__ void convPut(float *hist, unsigned cd, unsigned K, unsigned ch, const float *hv, float in) {
#pragma unroll
    for (unsigned k = 0; k < 6; k++)
        if (k + 2 < K) hist[k * cd + ch] = hv[k + 1];
    if (K > 1) hist[(K - 2) * cd + ch] = in;
}

// k_gdn_conv, k_gdn_head1n and k_quant_x of the output in one launch (one token, dk = dv =
// 128, a block per v head). z, a, b follow the cd conv inputs in raw. Each of a key head's
// rep blocks convolves its q/k channels; the last to have read their history (cnt[kh], reset
// after) shifts it, so no block reads history another has moved. xq null: no int8 copy.
// 256 threads (was 512): each thread holds two state row groups (rg = w/4 and rg+2), the
// conv/norm/output phases run on threads 0..127 once, as before. Every
// reduction keeps its order (warpSum lanes, red[0]+..+red[3], nrm sums), so bit for bit the
// same; 256 threads fit two blocks an SM on Pascal, one wave on 20 SMs (was 1.6 waves).
extern "C" __global__ void __launch_bounds__(256, 2) k_gdn_conv_head1n(float *S_all, const float *raw, const float *conv, float *hist,
                                                                       unsigned *cnt, const float *a_exp, const float *dt_bias,
                                                                       const float *normw, float *o_all, signed char *xq, float *xs,
                                                                       unsigned cd, unsigned key_dim, unsigned K, unsigned rep,
                                                                       float eps, unsigned gate_silu, float qscale) {
    __shared__ float sq[128], sk[128], sv[128], red[4][128], dlt[128], nrm[4], nq[4], nk[4], mx[4];
    __shared__ unsigned last;
    const unsigned t = threadIdx.x, lane = t & 31, w = t >> 5, cg = w & 3, j = cg * 32 + lane;
    const unsigned h = blockIdx.x, kh = h / rep, nv = gridDim.x;
    const float *z = raw + cd, *a = z + nv * 128, *b = a + nv;
    float hq[7], hk[7], hv[7], iq = 0.f, ik = 0.f, iv;
    if (t < 128) { // the conv, as before (threads 128..255 idle here)
        const unsigned cq = kh * 128 + t, ck = key_dim + cq, cv = 2 * key_dim + h * 128 + t;
        float qv = convAt(raw, conv, hist, cd, K, cq, hq, iq), kv = convAt(raw, conv, hist, cd, K, ck, hk, ik);
        sv[t] = convAt(raw, conv, hist, cd, K, cv, hv, iv);
        convPut(hist, cd, K, cv, hv, iv); // the v channels are this block's alone
        float a2 = warpSum(qv * qv), b2 = warpSum(kv * kv);
        if (lane == 0) {
            nq[w] = a2;
            nk[w] = b2;
        }
        sq[t] = qv;
        sk[t] = kv;
    }
    __syncthreads();
    // this block's history reads have all returned (their values are used above): count it
    // done; the result is needed only at the end, so the atomic's latency hides
    unsigned done = t == 0 ? atomicAdd(cnt + kh, 1u) : 0;
    if (t == 0) last = done == rep - 1;
    if (t < 128) {
        sq[t] *= qscale * rsqrtf(nq[0] + nq[1] + nq[2] + nq[3] + 1e-6f);
        sk[t] *= rsqrtf(nk[0] + nk[1] + nk[2] + nk[3] + 1e-6f);
    }
    __syncthreads();
    float ax = a[h] + dt_bias[h];
    float sp = ax > 20.f ? ax : log1pf(__expf(ax));
    float decay = __expf(-a_exp[h] * sp), beta = sigm(b[h]);
    // p over each row group (rg = pass*2 + w/4): red[rg][j]. (S*decay)*sk, the old order;
    // the decayed state stays in registers for the update below.
    float c0[32], c1[32];
    float p0 = 0.f, p1 = 0.f;
    {
        const unsigned rg = w >> 2;
        float *S = S_all + (size_t)h * 128 * 128 + (size_t)rg * 32 * 128 + j;
#pragma unroll
        for (int r = 0; r < 32; r++) { c0[r] = S[r * 128] * decay; p0 += c0[r] * sk[rg * 32 + r]; }
        red[rg][j] = p0;
        float *S2 = S_all + (size_t)h * 128 * 128 + (size_t)(rg + 2) * 32 * 128 + j;
#pragma unroll
        for (int r = 0; r < 32; r++) { c1[r] = S2[r * 128] * decay; p1 += c1[r] * sk[(rg + 2) * 32 + r]; }
        red[rg + 2][j] = p1;
    }
    __syncthreads();
    if (t < 128) dlt[j] = (sv[j] - (red[0][j] + red[1][j] + red[2][j] + red[3][j])) * beta;
    __syncthreads();
    if (last && t < 128) { // every block of this key head has read its q/k history
        const unsigned cq = kh * 128 + t, ck = key_dim + cq;
        convPut(hist, cd, K, cq, hq, iq);
        convPut(hist, cd, K, ck, hk, ik);
        if (t == 0) cnt[kh] = 0;
    }
    // the delta update: c = decayed + sk*dlt[j], written back; o over sq, per row group
    {
        const unsigned rg = w >> 2;
        float *S = S_all + (size_t)h * 128 * 128 + (size_t)rg * 32 * 128 + j;
        float o = 0.f;
#pragma unroll
        for (int r = 0; r < 32; r++) { c0[r] += sk[rg * 32 + r] * dlt[j]; S[r * 128] = c0[r]; o += c0[r] * sq[rg * 32 + r]; }
        red[rg][j] = o;
        float *S2 = S_all + (size_t)h * 128 * 128 + (size_t)(rg + 2) * 32 * 128 + j;
        float o2 = 0.f;
#pragma unroll
        for (int r = 0; r < 32; r++) { c1[r] += sk[(rg + 2) * 32 + r] * dlt[j]; S2[r * 128] = c1[r]; o2 += c1[r] * sq[(rg + 2) * 32 + r]; }
        red[rg + 2][j] = o2;
    }
    __syncthreads();
    float y = 0.f;
    if (t < 128) { // threads 0..127 are the old rg == 0 warps (cg = w)
        float o = red[0][j] + red[1][j] + red[2][j] + red[3][j];
        float s = warpSum(o * o);
        if (lane == 0) nrm[cg] = s;
    }
    __syncthreads();
    if (t < 128) {
        float o = red[0][j] + red[1][j] + red[2][j] + red[3][j];
        float inv = rsqrtf((nrm[0] + nrm[1] + nrm[2] + nrm[3]) / 128.f + eps);
        float zz = z[h * 128 + j];
        float gate = gate_silu ? siluf(zz) : sigm(zz);
        y = normw[j] * (o * inv) * gate;
        o_all[h * 128 + j] = y;
        float m = fabsf(y);
        for (int s = 16; s > 0; s >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, s));
        if (lane == 0) mx[cg] = m;
    }
    if (xq == nullptr) return;
    __syncthreads();
    if (t < 128) {
        float m = fmaxf(mx[cg & 2], mx[cg | 1]), ivq = m > 0.f ? 127.f / m : 0.f;
        xq[h * 128 + j] = (signed char)__float2int_rn(y * ivq);
        if ((j & 63) == 0) xs[h * 2 + j / 64] = m / 127.f;
    }
}

// k_gdn_conv_head1n over n rows (dk = dv = 128, K <= 8): rows step sequentially in the
// kernel, each row's arithmetic and reduction order exactly k_gdn_conv_head1n's, so n rows
// here are bit-identical to n launches of that kernel. The state column and the conv
// histories stay in registers across rows (the history shift is a register shift; the rep
// blocks of a key head hold identical q/k registers; the last to have read the base history
// writes the final one, cnt[kh] as in k_gdn_conv_head1n, zero between launches), and the state is read once and written once. raw/z/a/b are the round layout
// ([n][cd], [n][vd], [n][nv] twice); cd/key_dim/nv come from rep and the grid.
// tree == ~0: in place (final state and history written). Otherwise tree is a gdn_tree
// word: the base state/history are read only, reloaded at each branch's first row, and
// nothing is written back -- a speculative round's pass. snap, when set, is
// [n][state + hist] floats: each row's state then history after that row, the per-row
// states a cut back can resume from (production keeps the base and replays instead).
__device__ __forceinline__ float convReg(const float *conv, unsigned K, unsigned ch, const float *hv, float in) {
    float acc = conv[ch * K + K - 1] * in;
#pragma unroll
    for (unsigned k = 0; k < 7; k++)
        if (k + 1 < K) acc += conv[ch * K + k] * hv[k];
    return siluf(acc);
}
__device__ __forceinline__ void histShift(float *hv, unsigned K, float in) {
#pragma unroll
    for (unsigned k = 0; k < 6; k++)
        if (k + 2 < K) hv[k] = hv[k + 1];
    if (K > 1) hv[K - 2] = in;
}
__device__ __forceinline__ void histStore(float *dst, unsigned cd, unsigned K, unsigned ch, const float *hv) {
#pragma unroll
    for (unsigned k = 0; k < 7; k++)
        if (k + 1 < K) dst[k * cd + ch] = hv[k];
}

extern "C" __global__ void __launch_bounds__(512) k_gdn_conv_head_rowsn(float *S_all, const float *raw, const float *conv, float *hist,
                                                                       unsigned *cnt, const float *z, const float *a, const float *b, const float *a_exp,
                                                                       const float *dt_bias, const float *normw, float *o_all, float *snap,
                                                                       unsigned K, unsigned rep, unsigned n, float eps, unsigned gate_silu,
                                                                       float qscale, unsigned long long tree) {
    __shared__ float sq[128], sk[128], sv[128], red[4][128], nrm[4], nq[4], nk[4];
    __shared__ unsigned last;
    if (n == 0) return;
    unsigned t = threadIdx.x, lane = t & 31, w = t >> 5, cg = w & 3, rg = w >> 2;
    unsigned h = blockIdx.x, j = cg * 32 + lane, kh = h / rep, nv = gridDim.x;
    unsigned key_dim = (nv / rep) * 128, vd = nv * 128, cd = 2 * key_dim + vd;
    bool inplace = tree == ~0ULL;
    unsigned cq = kh * 128 + t, ck = key_dim + cq, cv = 2 * key_dim + h * 128 + t;
    float *S = S_all + (size_t)h * 128 * 128 + (size_t)rg * 32 * 128 + j;
    size_t state_len = (size_t)nv * 128 * 128, hist_len = K > 1 ? (size_t)(K - 1) * cd : 0;
    float c[32], hq[7], hk[7], hv[7];
    for (unsigned row = 0; row < n; row++) {
        const float *rawr = raw + (size_t)row * cd;
        if (row == 0 || (!inplace && treeStart(row, tree) == row)) {
#pragma unroll
            for (int r = 0; r < 32; r++) c[r] = S[r * 128];
            if (t < 128) {
#pragma unroll
                for (unsigned k = 0; k < 7; k++)
                    if (k + 1 < K) {
                        hq[k] = hist[k * cd + cq];
                        hk[k] = hist[k * cd + ck];
                        hv[k] = hist[k * cd + cv];
                    }
            }
        }
        float iq = 0.f, ik = 0.f, iv = 0.f;
        if (t < 128) {
            iq = rawr[cq];
            float qv = convReg(conv, K, cq, hq, iq);
            ik = rawr[ck];
            float kv = convReg(conv, K, ck, hk, ik);
            iv = rawr[cv];
            sv[t] = convReg(conv, K, cv, hv, iv);
            float a2 = warpSum(qv * qv), b2 = warpSum(kv * kv);
            if (lane == 0) {
                nq[w] = a2;
                nk[w] = b2;
            }
            sq[t] = qv;
            sk[t] = kv;
        }
        __syncthreads();
        // in place: this block's row-0 history reads are done; the last reader of the key
        // head stores its q/k history at the end (cnt[kh], reset there), as k_gdn_conv_head1n
        if (row == 0 && inplace && t == 0) last = atomicAdd(cnt + kh, 1u) == rep - 1;
        if (t < 128) {
            sq[t] *= qscale * rsqrtf(nq[0] + nq[1] + nq[2] + nq[3] + 1e-6f);
            sk[t] *= rsqrtf(nk[0] + nk[1] + nk[2] + nk[3] + 1e-6f);
        }
        __syncthreads();
        float ax = a[(size_t)row * nv + h] + dt_bias[h];
        float sp = ax > 20.f ? ax : log1pf(__expf(ax));
        float decay = __expf(-a_exp[h] * sp), beta = sigm(b[(size_t)row * nv + h]);
        float p = 0.f;
#pragma unroll
        for (int r = 0; r < 32; r++) {
            c[r] *= decay;
            p += c[r] * sk[rg * 32 + r];
        }
        red[rg][j] = p;
        __syncthreads();
        float delta = (sv[j] - (red[0][j] + red[1][j] + red[2][j] + red[3][j])) * beta;
        __syncthreads();
        float o = 0.f;
#pragma unroll
        for (int r = 0; r < 32; r++) {
            c[r] += sk[rg * 32 + r] * delta;
            o += c[r] * sq[rg * 32 + r];
        }
        red[rg][j] = o;
        __syncthreads();
        if (rg == 0) {
            o = red[0][j] + red[1][j] + red[2][j] + red[3][j];
            float s = warpSum(o * o);
            if (lane == 0) nrm[cg] = s;
        }
        __syncthreads();
        if (rg == 0) {
            float inv = rsqrtf((nrm[0] + nrm[1] + nrm[2] + nrm[3]) / 128.f + eps);
            float zz = z[(size_t)row * vd + h * 128 + j];
            float gate = gate_silu ? siluf(zz) : sigm(zz);
            o_all[(size_t)row * vd + h * 128 + j] = normw[j] * (o * inv) * gate;
        }
        if (t < 128) {
            histShift(hq, K, iq);
            histShift(hk, K, ik);
            histShift(hv, K, iv);
        }
        if (snap != nullptr) {
            float *sn = snap + (size_t)row * (state_len + hist_len);
            float *sss = sn + (size_t)h * 128 * 128 + (size_t)rg * 32 * 128 + j;
#pragma unroll
            for (int r = 0; r < 32; r++) sss[r * 128] = c[r];
            if (t < 128) {
                float *sh = sn + state_len;
                if (h % rep == 0) {
                    histStore(sh, cd, K, cq, hq);
                    histStore(sh, cd, K, ck, hk);
                }
                histStore(sh, cd, K, cv, hv);
            }
        }
        __syncthreads();
    }
    if (!inplace) return;
#pragma unroll
    for (int r = 0; r < 32; r++) S[r * 128] = c[r];
    if (t < 128) {
        if (last) {
            histStore(hist, cd, K, cq, hq);
            histStore(hist, cd, K, ck, hk);
            if (t == 0) cnt[kh] = 0;
        }
        histStore(hist, cd, K, cv, hv);
    }
}
