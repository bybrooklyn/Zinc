// The choice of experts, and their table for the cache.
// ---- the VRAM expert cache: its kernels are xexact.cuh's (the file's tiles, the CPU's bits) ----

// act = silu(gate) * up per hit, quantized to int8 per 64 (one warp per group of 64): prefill's
// streamed experts (xpf.zig); the cache's is k_xe_act (xexact.cuh).
extern "C" __global__ void k_xc_act(const float *gu, const unsigned *count, signed char *aq, float *as, unsigned I) {
    unsigned i = blockIdx.y;
    if (i >= count[0]) return;
    unsigned g = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32, lane = threadIdx.x & 31;
    if (g * 64 >= I) return;
    const float *row = gu + (size_t)i * 2 * I;
    float v0 = siluf(row[g * 64 + lane]) * row[I + g * 64 + lane];
    float v1 = siluf(row[g * 64 + 32 + lane]) * row[I + g * 64 + 32 + lane];
    float m = fmaxf(fabsf(v0), fabsf(v1));
    for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
    float inv = m > 0.f ? 127.f / m : 0.f;
    aq[(size_t)i * I + g * 64 + lane] = (signed char)__float2int_rn(v0 * inv);
    aq[(size_t)i * I + g * 64 + 32 + lane] = (signed char)__float2int_rn(v1 * inv);
    if (lane == 0) as[(size_t)i * (I / 64) + g] = m / 127.f;
}

// moe.route on the GPU, one warp: the k largest logits (lower index on ties), ascending
// by expert, into table [k, ids..]; weights exp(l - max) over their sum (norm) or over every
// logit's, summed in the CPU's order. Lane x holds logits x + 32j (E <= 256); each pass takes
// lane 0's pick of the warp's best untaken logit, the same as the serial scan in ad_route_old.
// ZINC_ROUTE_BIAS (moe.zig biasSwap, bit for bit): sel ascending, rmap[e] != ~0u is
// resident. While the strongest resident outside sel trails the weakest non-resident
// inside by at most log(1-eps) on the logits (p_res >= (1-eps) p_weak), swap them in;
// resident ties keep the lower expert, weakness ties drop the higher. Lane 0 only.
// eps <= 0 or no map: nothing. Returns the swaps (at most k).
__device__ ZI unsigned ad_bias(const float *l, unsigned E, unsigned k, unsigned *sel, const unsigned *rmap, float eps) {
    if (eps <= 0.f || !rmap) return 0;
    float thr = log1pf(-eps);
    unsigned n = 0;
    while (n < k) {
        unsigned w = ~0u, b = ~0u;
        for (unsigned i = 0; i < k; i++)
            if (rmap[sel[i]] == ~0u && (w == ~0u || l[sel[i]] <= l[w])) w = sel[i];
        if (w == ~0u) break;
        for (unsigned e = 0; e < E; e++) {
            if (rmap[e] == ~0u) continue;
            bool in = false;
            for (unsigned i = 0; i < k; i++) in |= sel[i] == e;
            if (!in && (b == ~0u || l[e] > l[b])) b = e;
        }
        if (b == ~0u || l[b] - l[w] < thr) break;
        for (unsigned i = 0; i < k; i++)
            if (sel[i] == w) sel[i] = b;
        for (unsigned i = 1; i < k; i++)
            for (unsigned j = i; j > 0 && sel[j - 1] > sel[j]; j--) {
                unsigned t = sel[j];
                sel[j] = sel[j - 1];
                sel[j - 1] = t;
            }
        n++;
    }
    return n;
}

__device__ void ad_route_old(const float *l, unsigned E, unsigned k, unsigned norm, unsigned *ids, float *w, const unsigned *rmap, float eps, unsigned *swaps);
__device__ ZI void ad_route(const float *l, unsigned E, unsigned k, unsigned norm, unsigned *ids, float *w, const unsigned *rmap, float eps, unsigned *swaps) {
    if (E > 256) return ad_route_old(l, E, k, norm, ids, w, rmap, eps, swaps);
    __shared__ unsigned sel[32];
    const unsigned full = 0xffffffffu, none = 0xffffffffu;
    unsigned lane = threadIdx.x;
    float mx = -INFINITY;
    for (unsigned e = lane; e < E; e += 32) mx = fmaxf(mx, l[e]);
    for (int o = 16; o > 0; o >>= 1) mx = fmaxf(mx, __shfl_xor_sync(full, mx, o));
    mx = __shfl_sync(full, mx, 0);
    unsigned taken = 0;
    float lv[8];
#pragma unroll
    for (unsigned j = 0; j < 8; j++) {
        unsigned e = lane + 32 * j;
        lv[j] = e < E ? l[e] : 0.f;
        if (e >= E) taken |= 1u << j;
    }
    for (unsigned i = 0; i < k; i++) {
        float bv = -INFINITY;
        unsigned bi = none;
#pragma unroll
        for (unsigned j = 0; j < 8; j++)
            if (!(taken >> j & 1) && (bi == none || lv[j] > bv)) bv = lv[j], bi = lane + 32 * j;
        for (int o = 16; o > 0; o >>= 1) {
            float ov = __shfl_xor_sync(full, bv, o);
            unsigned oi = __shfl_xor_sync(full, bi, o);
            if (oi != none && (bi == none || ov > bv || (ov == bv && oi < bi))) bv = ov, bi = oi;
        }
        bi = __shfl_sync(full, bi, 0);
        if (lane == 0) sel[i] = bi;
        if (bi != none && (bi & 31) == lane) taken |= 1u << (bi >> 5);
    }
    __syncwarp();
    if (lane == 0)
        for (unsigned i = 1; i < k; i++)
            for (unsigned j = i; j > 0 && sel[j - 1] > sel[j]; j--) {
                unsigned t = sel[j];
                sel[j] = sel[j - 1];
                sel[j - 1] = t;
            }
    __syncwarp();
    if (lane == 0 && swaps) *swaps = ad_bias(l, E, k, sel, rmap, eps);
    __syncwarp();
    float v = 0.f, d = 0.f;
    if (lane < k) v = (float)exp((double)(l[sel[lane]] - mx));
    if (norm) {
        for (unsigned i = 0; i < k; i++) d += __shfl_sync(full, v, i);
    } else {
        for (unsigned base = 0; base < E; base += 32) {
            unsigned e = base + lane;
            float ex = e < E ? (float)exp((double)(l[e] - mx)) : 0.f;
            unsigned cnt = E - base < 32 ? E - base : 32;
            for (unsigned s = 0; s < cnt; s++) d += __shfl_sync(full, ex, s);
        }
    }
    if (lane < k) ids[lane] = sel[lane], w[lane] = v / d;
}

__device__ ZI void ad_route_old(const float *l, unsigned E, unsigned k, unsigned norm, unsigned *ids, float *w, const unsigned *rmap, float eps, unsigned *swaps) {
    __shared__ unsigned sel[32];
    unsigned lane = threadIdx.x;
    float mx = -INFINITY;
    for (unsigned e = lane; e < E; e += 32) mx = fmaxf(mx, l[e]);
    for (int o = 16; o > 0; o >>= 1) mx = fmaxf(mx, __shfl_xor_sync(0xffffffffu, mx, o));
    for (unsigned i = 0; i < k; i++) {
        float bv = -INFINITY;
        unsigned bi = 0xffffffffu;
        for (unsigned e = lane; e < E; e += 32) {
            bool taken = false;
            for (unsigned j = 0; j < i; j++) taken |= sel[j] == e;
            if (!taken && (bi == 0xffffffffu || l[e] > bv)) bv = l[e], bi = e;
        }
        for (int o = 16; o > 0; o >>= 1) {
            float ov = __shfl_xor_sync(0xffffffffu, bv, o);
            unsigned oi = __shfl_xor_sync(0xffffffffu, bi, o);
            if (oi != 0xffffffffu && (bi == 0xffffffffu || ov > bv || (ov == bv && oi < bi))) bv = ov, bi = oi;
        }
        if (lane == 0) sel[i] = bi;
        __syncwarp();
    }
    if (lane != 0) return;
    if (swaps) *swaps = ad_bias(l, E, k, sel, rmap, eps);
    for (unsigned i = 1; i < k; i++)
        for (unsigned j = i; j > 0 && sel[j - 1] > sel[j]; j--) {
            unsigned t = sel[j];
            sel[j] = sel[j - 1];
            sel[j - 1] = t;
        }
    float d = 0.f, v[32];
    for (unsigned i = 0; i < k; i++) v[i] = (float)exp((double)(l[sel[i]] - mx));
    if (norm)
        for (unsigned i = 0; i < k; i++) d += v[i];
    else
        for (unsigned e = 0; e < E; e++) d += (float)exp((double)(l[e] - mx));
    for (unsigned i = 0; i < k; i++) ids[i] = sel[i], w[i] = v[i] / d;
}

extern "C" __global__ void k_route(const float *l, unsigned E, unsigned k, unsigned norm, unsigned *table, float *w) {
    if (threadIdx.x == 0) table[0] = k;
    ad_route(l, E, k, norm, table + 1, w, nullptr, 0.f, nullptr);
}

// k_route for n tokens (block t: logits row t into sel, w [n][k]): prefill's routing
extern "C" __global__ void k_route_n(const float *l, unsigned E, unsigned k, unsigned norm, unsigned *sel, float *w) {
    size_t t = blockIdx.x;
    ad_route(l + t * E, E, k, norm, sel + t * k, w + t * k, nullptr, 0.f, nullptr);
}

// test-only (route_test.zig): the serial ad_route_old behind k_route and k_route_n
extern "C" __global__ void k_route_ref(const float *l, unsigned E, unsigned k, unsigned norm, unsigned *table, float *w) {
    if (threadIdx.x == 0) table[0] = k;
    ad_route_old(l, E, k, norm, table + 1, w, nullptr, 0.f, nullptr);
}

extern "C" __global__ void k_route_ref_n(const float *l, unsigned E, unsigned k, unsigned norm, unsigned *sel, float *w) {
    size_t t = blockIdx.x;
    ad_route_old(l + t * E, E, k, norm, sel + t * k, w + t * k, nullptr, 0.f, nullptr);
}

// k_route for n tokens into runOn's tables (block t: table + t ts, w + t ws): a round's rows
extern "C" __global__ void k_route_t(const float *l, unsigned E, unsigned k, unsigned norm, unsigned *table, float *w, unsigned ts, unsigned ws) {
    size_t t = blockIdx.x;
    if (threadIdx.x == 0) table[t * ts] = k;
    ad_route(l + t * E, E, k, norm, table + t * ts + 1, w + t * ws, nullptr, 0.f, nullptr);
}

// k_route for a verify round's n rows in one launch (block r: logits row r into table
// [r (1 + k)], its weights at w + r k): the bytes n k_route launches write, each at its row.
extern "C" __global__ void k_route_rows(const float *l, unsigned E, unsigned k, unsigned norm, unsigned *table, float *w) {
    size_t r = blockIdx.x;
    unsigned *t = table + r * (1 + k);
    if (threadIdx.x == 0) t[0] = k;
    ad_route(l + r * E, E, k, norm, t + 1, w + r * k, nullptr, 0.f, nullptr);
}

// Decode routing for a cached layer (k <= 8), one block: ad_route on warp 0, then the
// choice against the layer's cache map (expert -> slot, ~0u: none). The hits go to table/w
// in route order (runOn's input, zero-padded to 8); st[0] = misses. To mapped host memory:
// log [ids 8 | wts 8 | hit mask | k], x into hx if anything missed, then *flag = 1 (all
// hit) or 2.
extern "C" __global__ void k_xroute(const float *l, unsigned E, unsigned k, unsigned norm, const unsigned *map,
                                    unsigned *table, float *w, unsigned *st, unsigned *log, const float *x, float *hx,
                                    unsigned n, volatile unsigned *flag, float bias_eps, unsigned *swaps) {
    __shared__ unsigned sel[8], miss, sw;
    __shared__ float wv[8];
    unsigned t = threadIdx.x;
    if (t < 32) ad_route(l, E, k, norm, sel, wv, map, bias_eps, &sw);
    __syncthreads();
    if (t < 32) {
        unsigned e = t < k ? sel[t] : 0, s = t < k ? map[e] : ~0u;
        float wt = t < k ? wv[t] : 0.f;
        unsigned mask = __ballot_sync(0xffffffffu, s != ~0u), nh = __popc(mask);
        if (s != ~0u) {
            unsigned p = __popc(mask & ((1u << t) - 1));
            table[1 + p] = s, w[p] = wt;
        }
        if (t >= nh && t < 8) table[1 + t] = 0, w[t] = 0.f;
        if (t < k) log[t] = e, log[8 + t] = __float_as_uint(wt);
        if (t == 0) table[0] = nh, log[16] = mask, log[17] = k, log[18] = sw, st[0] = miss = k - nh, swaps[0] = sw;
    }
    __syncthreads();
    if (miss)
        for (unsigned i = t; i < n; i += blockDim.x) hx[i] = x[i];
    __threadfence_system();
    __syncthreads();
    if (t == 0) *flag = miss ? 2 : 1;
}

// y = the layer's k experts in routing order (log: ids 8 | wts 8 | hit mask | k), as the
// CPU sums them: a hit is the cache's output (yk, hit order), a miss the CPU's row (mapped
// rows, miss order). With misses it first waits for the host's *go.
extern "C" __global__ void k_xland(const unsigned *st, const volatile unsigned *go, const volatile unsigned *log,
                                   const volatile float *rows, const float *yk, float *y, unsigned n) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    unsigned miss = st[0];
    if (miss) {
        if (threadIdx.x == 0)
            while (*go == 0) {
#if __CUDA_ARCH__ >= 700
                __nanosleep(256);
#endif
            }
        __syncthreads();
        __threadfence_system();
    }
    if (i >= n) return;
    unsigned k = log[17], mask = log[16], h = 0, c = 0;
    float s = 0.f;
    for (unsigned o = 0; o < k; o++) {
        float v = (mask >> o) & 1 ? yk[(size_t)(h++) * n + i] : rows[(size_t)(c++) * n + i];
        s = __fadd_rn(s, __fmul_rn(__uint_as_float(log[8 + o]), v));
    }
    y[i] = s;
}

// Decode routing for a cached layer run wholly on the GPU (ZINC_GPU_LOOP), one warp:
// ad_route, then each of the k experts' matrices in route order: a hit's in its slot (pool +
// slot * stride + the slot's offsets o0..o3), a miss's in scratch slot t (sbytes apart),
// where k_xloop_copy brings it from the mapped experts file (src [8][4] its regions there,
// from htab [E][4]: gate_up tiles, scales, down tiles, scales; 0 for a hit). ent [8][4],
// cnt[0] = k, w [8] the weights; to mapped host memory the log [ids 8 | wts 8 | hit mask |
// k] for the host's counts, then *flag = 1 (all hit) or 2. Nothing waits for the host.
extern "C" __global__ void k_xloop_route(const float *l, unsigned E, unsigned k, unsigned norm, const unsigned *map,
                                         const unsigned long long *htab, unsigned long long pool, unsigned long long stride,
                                         unsigned long long o0, unsigned long long o1, unsigned long long o2,
                                         unsigned long long o3, unsigned long long *ent, unsigned *cnt, float *w,
                                         unsigned *log, volatile unsigned *flag, unsigned long long scratch,
                                         unsigned long long sbytes, unsigned long long *src, float bias_eps, unsigned *swaps) {
    __shared__ unsigned sel[8], sw;
    __shared__ float wv[8];
    unsigned t = threadIdx.x;
    ad_route(l, E, k, norm, sel, wv, map, bias_eps, &sw);
    __syncwarp();
    unsigned e = t < k ? sel[t] : 0, s = t < k ? map[e] : ~0u;
    unsigned mask = __ballot_sync(0xffffffffu, s != ~0u);
    if (t < k) {
        unsigned long long *q = ent + 4 * t;
        if (s != ~0u) {
            unsigned long long b = pool + (unsigned long long)s * stride;
            q[0] = b + o0, q[1] = b + o1, q[2] = b + o2, q[3] = b + o3;
            src[4 * t] = 0;
        } else {
            const unsigned long long *h = htab + 4 * (size_t)e;
            unsigned long long b = scratch + t * sbytes;
            q[0] = b + o0, q[1] = b + o1, q[2] = b + o2, q[3] = b + o3;
            src[4 * t] = h[0], src[4 * t + 1] = h[1], src[4 * t + 2] = h[2], src[4 * t + 3] = h[3];
        }
        w[t] = wv[t];
        log[t] = e, log[8 + t] = __float_as_uint(wv[t]);
    }
    if (t == 0) cnt[0] = k, log[16] = mask, log[17] = k, log[18] = sw, swaps[0] = sw;
    if (t >= k && t < 8) src[4 * t] = 0;
    __threadfence_system();
    __syncwarp();
    if (t == 0) *flag = mask == (1u << k) - 1 ? 1 : 2;
}

// k_xloop_route's misses into their scratch slots (src [8][4]: an entry's four regions in
// mapped host memory, 0 for a hit): n0..n3 bytes each to slot t + o0..o3, read once over
// the bus in whole lines (grid.y: the entry).
extern "C" __global__ void k_xloop_copy(const unsigned long long *src, unsigned char *scratch, unsigned long long sbytes,
                                        unsigned long long o0, unsigned long long o1, unsigned long long o2,
                                        unsigned long long o3, unsigned n0, unsigned n1, unsigned n2, unsigned n3) {
    unsigned t = blockIdx.y;
    if (src[4 * t] == 0) return;
    unsigned long long off[4] = {o0, o1, o2, o3};
    unsigned n[4] = {n0, n1, n2, n3};
    size_t i0 = (size_t)blockIdx.x * blockDim.x + threadIdx.x, step = (size_t)gridDim.x * blockDim.x;
    for (int j = 0; j < 4; j++) {
        const unsigned char *a = (const unsigned char *)src[4 * t + j];
        unsigned char *b = scratch + t * sbytes + off[j];
        if ((((size_t)a | n[j]) & 15) == 0) { // (b: slot and offsets are multiples of 16, xcache.offsets)
            const zu4 *a4 = (const zu4 *)a;
            zu4 *b4 = (zu4 *)b;
            for (size_t i = i0; i < n[j] / 16; i += step) b4[i] = a4[i];
        } else {
            const unsigned short *a2 = (const unsigned short *)a; // (scales: 2-byte aligned)
            unsigned short *b2 = (unsigned short *)b;
            for (size_t i = i0; i < n[j] / 2; i += step) b2[i] = a2[i];
        }
    }
}
