// The DFlash2 drafter.
// ---- DFlash2 block drafter (src/engine/speculative_decoding/drafters/dflash.zig) ----
// The forward follows llama.cpp's src/models/dflash.cpp and dflash2.cpp
// (MIT License, Copyright (c) 2023-2026 The ggml authors).

// DFlash2's grouped conv over a block's rows (llama.cpp build_dflash2_conv), side `side` of a
// layer's pair: out[r][c] (+)= sum over taps t <= r % B of (base[side][t][c] +
// dyn[r][side][t][c / group]) * x[r - t][c]. dyn rows are [2][K][H / group] (ds floats apart).
extern "C" __global__ void k_df_conv(const float *x, const float *dyn, const float *base, float *out, unsigned H, unsigned group,
                                     unsigned K, unsigned B, unsigned n, unsigned side, unsigned ds, unsigned accum) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= H * n) return;
    unsigned r = i / H, c = i % H, G = H / group, g = c / group, pb = r % B;
    const float *dr = dyn + (size_t)r * ds + side * K * G;
    float acc = 0.f;
    for (unsigned t = 0; t < K && t <= pb; t++)
        acc += (base[(side * K + t) * H + c] + dr[t * G + g]) * x[(size_t)(r - t) * H + c];
    if (accum) out[i] += acc;
    else out[i] = acc;
}

// NeoX rope in place, a block per (row, head) and a thread per pair: row r at position pos0 + r,
// heads hd apart, rows `stride` floats apart; angle (pos0 + r) * theta^(-2i / hd).
extern "C" __global__ void k_df_rope(float *x, unsigned stride, unsigned hd, unsigned pos0, float log_theta) {
    unsigned r = blockIdx.x, h = blockIdx.y, i = threadIdx.x, half = hd / 2;
    if (i >= half) return;
    float *v = x + (size_t)r * stride + h * hd;
    float ang = (float)(pos0 + r) * expf(-(float)(2 * i) / (float)hd * log_theta), s, c;
    sincosf(ang, &s, &c);
    float a = v[i], b = v[i + half];
    v[i] = a * c - b * s;
    v[i + half] = a * s + b * c;
}

// n rows of d floats (rows `stride` apart) into a ring of `slots` rows at (pos0 + r) % slots.
extern "C" __global__ void k_df_ring(const float *src, unsigned stride, float *ring, unsigned d, unsigned slots, unsigned pos0, unsigned n) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= d * n) return;
    unsigned r = i / d, j = i % d;
    ring[(size_t)((pos0 + r) % slots) * d + j] = src[(size_t)r * stride + j];
}

// Block attention, a block of hd threads (<= 128) per (block row r, query head h): the context
// at positions lo..p-1 from the ring (slot pos % slots; with the window, past p + r - win),
// then the block's keys 0..r (all B rows if not causal). Scores in dynamic shared memory.
extern "C" __global__ void __launch_bounds__(128) k_df_attn(const float *q, const float *kb, const float *vb, const float *kr, const float *vr,
                                                           float *out, unsigned heads, unsigned kvh, unsigned hd, unsigned p, unsigned lo,
                                                           unsigned slots, unsigned win, unsigned B, unsigned causal, float scale) {
    extern __shared__ float sc[];
    __shared__ float qs[128];
    unsigned r = blockIdx.x, h = blockIdx.y, t = threadIdx.x, g = h / (heads / kvh), kvd = kvh * hd;
    qs[t] = q[(size_t)r * heads * hd + h * hd + t];
    unsigned c0 = lo;
    if (win > 0 && p + r + 1 > win && p + r + 1 - win > c0) c0 = p + r + 1 - win;
    unsigned nc = p > c0 ? p - c0 : 0, nb = causal ? r + 1 : B, nk = nc + nb;
    __syncthreads();
    float mx = -INFINITY;
    for (unsigned j = t; j < nk; j += blockDim.x) {
        const float *k = j < nc ? kr + (size_t)((c0 + j) % slots) * kvd + g * hd : kb + (size_t)(j - nc) * kvd + g * hd;
        float s = 0.f;
        for (unsigned d = 0; d < hd; d++) s += qs[d] * k[d];
        s *= scale;
        sc[j] = s;
        mx = fmaxf(mx, s);
    }
    // block max, then block sum (blockSum syncs)
    __shared__ float red[32];
    for (int o = 16; o > 0; o >>= 1) mx = fmaxf(mx, __shfl_down_sync(0xffffffffu, mx, o));
    if ((t & 31) == 0) red[t / 32] = mx;
    __syncthreads();
    if (t == 0) {
        float m = red[0];
        for (unsigned w = 1; w < (blockDim.x + 31) / 32; w++) m = fmaxf(m, red[w]);
        red[0] = m;
    }
    __syncthreads();
    mx = red[0];
    float sum = 0.f;
    for (unsigned j = t; j < nk; j += blockDim.x) {
        float e = expf(sc[j] - mx);
        sc[j] = e;
        sum += e;
    }
    sum = blockSum(sum);
    float acc = 0.f;
    for (unsigned j = 0; j < nk; j++) {
        const float *v = j < nc ? vr + (size_t)((c0 + j) % slots) * kvd + g * hd : vb + (size_t)(j - nc) * kvd + g * hd;
        acc += sc[j] * v[t];
    }
    out[(size_t)r * heads * hd + h * hd + t] = acc / sum;
}

// Top-K of each row of x [n][V] in nb chunks (grid nb x n, 256 threads): each thread keeps the
// best K (K <= 32) of its strided share, then the block picks the chunk's K in K rounds. Ties go
// to the lower id. vals/ids [n][nb][K].
extern "C" __global__ void __launch_bounds__(256) k_df_topk(const float *x, unsigned V, unsigned K, float *vals, unsigned *ids) {
    __shared__ float bv[256];
    __shared__ unsigned bi[256], bt[256];
    float tv[32];
    unsigned ti[32];
    for (unsigned k = 0; k < K; k++) tv[k] = -INFINITY, ti[k] = 0xffffffffu;
    unsigned nb = gridDim.x, chunk = (V + nb - 1) / nb, a = blockIdx.x * chunk, b = min(V, a + chunk);
    const float *row = x + (size_t)blockIdx.y * V;
    for (unsigned j = a + threadIdx.x; j < b; j += blockDim.x) {
        float v = row[j];
        if (!(v > tv[K - 1] || (v == tv[K - 1] && j < ti[K - 1]))) continue;
        unsigned k = K - 1;
        while (k > 0 && (v > tv[k - 1] || (v == tv[k - 1] && j < ti[k - 1]))) {
            tv[k] = tv[k - 1], ti[k] = ti[k - 1];
            k--;
        }
        tv[k] = v, ti[k] = j;
    }
    unsigned head = 0; // the next of this thread's list not taken yet
    for (unsigned k = 0; k < K; k++) {
        bv[threadIdx.x] = head < K ? tv[head] : -INFINITY;
        bi[threadIdx.x] = head < K ? ti[head] : 0xffffffffu;
        bt[threadIdx.x] = threadIdx.x;
        __syncthreads();
        for (unsigned s = 128; s > 0; s >>= 1) {
            if (threadIdx.x < s) {
                unsigned o = threadIdx.x + s;
                if (bv[o] > bv[threadIdx.x] || (bv[o] == bv[threadIdx.x] && bi[o] < bi[threadIdx.x]))
                    bv[threadIdx.x] = bv[o], bi[threadIdx.x] = bi[o], bt[threadIdx.x] = bt[o];
            }
            __syncthreads();
        }
        size_t at = ((size_t)blockIdx.y * nb + blockIdx.x) * K + k;
        if (threadIdx.x == 0) vals[at] = bv[0], ids[at] = bi[0];
        if (bt[0] == threadIdx.x) head++;
        __syncthreads();
    }
}
