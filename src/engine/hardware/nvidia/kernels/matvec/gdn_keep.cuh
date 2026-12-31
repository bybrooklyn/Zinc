// A round's commit for every GDN layer in one launch (block x: the value head, block y: the layer): n kept rows
// into each layer's state and histories, k_gdn_conv_head_rowsn's in-place arithmetic to the bit without its
// outputs. The layers do not depend on each other, and one alone fills half of a large card. cnt: [layers][key
// heads], zero between launches.
struct GdnKeep {
    float *S;
    const float *raw, *conv;
    float *hist;
    const float *a, *b, *a_exp, *dt_bias;
};
extern "C" __global__ void __launch_bounds__(512) k_gdn_keep_layers(const GdnKeep *layers, unsigned *cnt, unsigned K, unsigned rep, unsigned n) {
    __shared__ float sk[128], sv[128], red[4][128], nk[4];
    __shared__ unsigned last;
    if (n == 0) return;
    const GdnKeep g = layers[blockIdx.y];
    unsigned t = threadIdx.x, lane = t & 31, w = t >> 5, cg = w & 3, rg = w >> 2;
    unsigned h = blockIdx.x, j = cg * 32 + lane, nv = gridDim.x, nkh = nv / rep, kh = h / rep;
    unsigned key_dim = nkh * 128, vd = nv * 128, cd = 2 * key_dim + vd;
    unsigned cq = kh * 128 + t, ck = key_dim + cq, cv = 2 * key_dim + h * 128 + t;
    unsigned *readers = cnt + blockIdx.y * nkh + kh;
    float *S = g.S + (size_t)h * 128 * 128 + (size_t)rg * 32 * 128 + j;
    float c[32], hq[7], hk[7], hv[7];
#pragma unroll
    for (int r = 0; r < 32; r++) c[r] = S[r * 128];
    if (t < 128) {
#pragma unroll
        for (unsigned k = 0; k < 7; k++)
            if (k + 1 < K) {
                hq[k] = g.hist[k * cd + cq];
                hk[k] = g.hist[k * cd + ck];
                hv[k] = g.hist[k * cd + cv];
            }
    }
    __syncthreads();
    if (t == 0) last = atomicAdd(readers, 1u) == rep - 1; // the last to have read the key head's history writes it
    for (unsigned row = 0; row < n; row++) {
        if (t < 128) {
            const float *rawr = g.raw + (size_t)row * cd;
            float ik = rawr[ck], iv = rawr[cv];
            float kv = convReg(g.conv, K, ck, hk, ik);
            sv[t] = convReg(g.conv, K, cv, hv, iv);
            float b2 = warpSum(kv * kv);
            if (lane == 0) nk[w] = b2;
            sk[t] = kv;
            histShift(hq, K, rawr[cq]);
            histShift(hk, K, ik);
            histShift(hv, K, iv);
        }
        __syncthreads();
        if (t < 128) sk[t] *= rsqrtf(nk[0] + nk[1] + nk[2] + nk[3] + 1e-6f);
        __syncthreads();
        float ax = g.a[(size_t)row * nv + h] + g.dt_bias[h];
        float sp = ax > 20.f ? ax : log1pf(__expf(ax));
        float decay = __expf(-g.a_exp[h] * sp), beta = sigm(g.b[(size_t)row * nv + h]);
        float p = 0.f;
#pragma unroll
        for (int r = 0; r < 32; r++) {
            c[r] *= decay;
            p += c[r] * sk[rg * 32 + r];
        }
        red[rg][j] = p;
        __syncthreads();
        float delta = (sv[j] - (red[0][j] + red[1][j] + red[2][j] + red[3][j])) * beta;
#pragma unroll
        for (int r = 0; r < 32; r++) c[r] += sk[rg * 32 + r] * delta;
        __syncthreads();
    }
#pragma unroll
    for (int r = 0; r < 32; r++) S[r * 128] = c[r];
    if (t < 128) {
        if (last) {
            histStore(g.hist, cd, K, cq, hq);
            histStore(g.hist, cd, K, ck, hk);
            if (t == 0) *readers = 0;
        }
        histStore(g.hist, cd, K, cv, hv);
    }
}
