// ---- DSpine2 block drafter (src/engine/speculative_decoding/drafters/dspine2.zig) ----
// The network and its arithmetic follow Tencent's sglang_dspine (qwen4_dspine2.py, qwen4/kernels.py,
// qwen4/tail_and_commit.py; Apache License 2.0, Copyright Tencent), one request at a time.
// Seven rows (the anchor and six slots) of 2048; float rows between launches. The matrix products,
// the RMS norms (k_group_rms) and the grouped convs (k_df_conv) are the engine's own kernels.
// Both designs (dspine2_design.zig) run on these; the last section is the second one's alone.

#define DS2_B 7
#define DS2_H 2048
#define DS2_LIST 2052 // target positions a layer reads at most, and one

__device__ __forceinline__ float ds2Sig(float x) { return 1.f / (1.f + __expf(-x)); }
__device__ __forceinline__ float ds2Silu(float x) { return x * ds2Sig(x); }
__device__ __forceinline__ float ds2Bf(unsigned short v) { return __uint_as_float((unsigned)v << 16); }

// Sum and max over a block of up to 1024 threads (whole warps).
__device__ __forceinline__ float ds2Sum(float v) {
    __shared__ float r[32];
    for (int o = 16; o > 0; o >>= 1) v += __shfl_down_sync(0xffffffffu, v, o);
    if ((threadIdx.x & 31) == 0) r[threadIdx.x / 32] = v;
    __syncthreads();
    float s = 0.f;
    for (unsigned w = 0; w < blockDim.x / 32; w++) s += r[w];
    __syncthreads();
    return s;
}
__device__ __forceinline__ float ds2Max(float v) {
    __shared__ float r[32];
    for (int o = 16; o > 0; o >>= 1) v = fmaxf(v, __shfl_down_sync(0xffffffffu, v, o));
    if ((threadIdx.x & 31) == 0) r[threadIdx.x / 32] = v;
    __syncthreads();
    float s = r[0];
    for (unsigned w = 1; w < blockDim.x / 32; w++) s = fmaxf(s, r[w]);
    __syncthreads();
    return s;
}

// x = silu(x)
extern "C" __global__ void ds2_silu(float *x, unsigned n) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) x[i] = ds2Silu(x[i]);
}

// out = x + a * y
extern "C" __global__ void ds2_axpy(const float *x, const float *y, float *out, float a, unsigned n) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) out[i] = x[i] + a * y[i];
}

// The five layers' raw context: base + the six taps (five layers', the final state) mixed by probs [5][6].
extern "C" __global__ void ds2_ctx(const float *taps, const float *base, const float *probs, float *out) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= 5 * DS2_H) return;
    unsigned l = i / DS2_H, d = i % DS2_H;
    float a = base[d];
    for (unsigned j = 0; j < 6; j++) a += taps[j * DS2_H + d] * probs[l * 6 + j];
    out[i] = a;
}

// The seven rows that enter layer 0: the anchor's embedding + the MTP-like delta, then six slots
// (their learned embedding + lat[s] up[s], scaled to the anchor's RMS); ctx0 on every row.
extern "C" __global__ void ds2_slots(const float *ea, const float *md, const float *lat, const unsigned short *up,
                                     const float *slot, const float *ctx0, float *h) {
    unsigned s = blockIdx.y, d = blockIdx.x * blockDim.x + threadIdx.x;
    if (s == 0) {
        h[d] = ea[d] + md[d] + ctx0[d];
        return;
    }
    float e = 0.f;
    for (unsigned i = threadIdx.x; i < DS2_H; i += blockDim.x) e += ea[i] * ea[i];
    const float rms = sqrtf(fmaxf(ds2Sum(e) / DS2_H, 1e-6f));
    const float *l = lat + (s - 1) * 512;
    const unsigned short *u = up + (size_t)(s - 1) * 512 * DS2_H;
    float a = slot[(s - 1) * DS2_H + d];
    for (unsigned r = 0; r < 512; r++) a += l[r] * ds2Bf(u[(size_t)r * DS2_H + d]);
    h[(size_t)s * DS2_H + d] = rms * a + ctx0[d];
}

// Queries [7][16][512: 256 q, 256 gate] and the block's keys [7][2][256]: normed (weights 1 + w),
// roped on their first 64 dims at pos + row, the queries scaled per head. Grid (18, 7), 256 threads.
extern "C" __global__ void __launch_bounds__(256) ds2_qk(const float *qin, const float *kin, const float *qw, const float *qs,
                                                        const float *kw, float *q, float *k, const unsigned *at, float log_theta) {
    const unsigned pos = at[1];
    const unsigned r = blockIdx.y, h = blockIdx.x, t = threadIdx.x;
    const bool isq = h < 16;
    const float *x = isq ? qin + (size_t)r * 8192 + h * 512 : kin + (size_t)r * 512 + (h - 16) * 256;
    const float *w = isq ? qw : kw;
    const float inv = rsqrtf(ds2Sum(x[t] * x[t]) / 256.f + 1e-6f);
    float v = x[t] * inv * w[t];
    if (t < 64) {
        const unsigned i = t & 31, o = t ^ 32;
        const float ang = (float)(pos + r) * __expf(-(float)(2 * i) / 64.f * log_theta);
        float s, c;
        sincosf(ang, &s, &c);
        const float u = x[o] * inv * w[o];
        v = t < 32 ? v * c - u * s : v * c + u * s;
    }
    if (isq) q[((size_t)r * 16 + h) * 256 + t] = v * qs[h * 256 + t];
    else k[((size_t)r * 2 + h - 16) * 256 + t] = v;
}

// The groups of 4 tokens (sel, kb a row, ascending) that rows of the target's attention picked, kept for the
// drafter: the next layer writes over sel. A block a row, 256 threads.
extern "C" __global__ void ds2_keep(const unsigned *sel, unsigned *out, unsigned kb) {
    for (unsigned i = threadIdx.x; i < kb; i += 256) out[blockIdx.x * kb + i] = sel[blockIdx.x * kb + i];
}

// n one-row matvecs of one shape in one launch, each its own weights and input: y[i] = w[i] x[i], x and y rows cols and
// rows floats apart. mv_warp_q8's rows and sums. Grid (groups, n), 256 threads.
extern "C" __global__ void __launch_bounds__(256) ds2_mv5(const unsigned char *w0, const unsigned char *w1, const unsigned char *w2,
                                                         const unsigned char *w3, const unsigned char *w4, const float *x,
                                                         float *y, unsigned rows, unsigned cols) {
    const unsigned row = (blockIdx.x * blockDim.x + threadIdx.x) / 32, lane = threadIdx.x & 31, i = blockIdx.y;
    if (row >= rows) return;
    const unsigned char *w = i == 0 ? w0 : i == 1 ? w1 : i == 2 ? w2 : i == 3 ? w3 : w4;
    float s = warpSum(rowPartQ8(w, x + (size_t)i * cols, row, cols, lane, 32));
    if (lane == 0) y[(size_t)i * rows + row] = s;
}

// The target positions each of the 5 layers reads: lst [5][DS2_LIST], cnt [5]. Of a context of at[1] tokens past
// 2048, the first 384 groups that row at[2] of the target's attention picked before the last 512 tokens, then those
// tokens (the tail starts at a group). Without picks (at[3] = 0) or in a shorter context: at[0] to the end.
// kept [5][rows][kb], kb <= 512. A block a layer, 512 threads.
extern "C" __global__ void __launch_bounds__(512) ds2_pick(const unsigned *kept, const unsigned *at, unsigned kb, unsigned rows,
                                                          unsigned *lst, unsigned *cnt) {
    __shared__ unsigned mask[16];
    const unsigned l = blockIdx.x, t = threadIdx.x, pos = at[1];
    lst += l * DS2_LIST;
    if (at[3] == 0 || pos <= 2048) {
        for (unsigned p = at[0] + t; p < pos; p += 512) lst[p - at[0]] = p;
        if (t == 0) cnt[l] = pos - at[0];
        return;
    }
    const unsigned tail = (pos - 512) & ~3u, g = t < kb ? kept[((size_t)l * rows + at[2]) * kb + t] : ~0u;
    const bool ok = g < tail / 4;
    const unsigned m = __ballot_sync(0xffffffffu, ok);
    if ((t & 31) == 0) mask[t / 32] = m;
    __syncthreads();
    unsigned before = __popc(mask[t / 32] & ((1u << (t & 31)) - 1)), n = 0;
    for (unsigned w = 0; w < 16; w++) {
        const unsigned c = __popc(mask[w]);
        if (w < t / 32) before += c;
        n += c;
    }
    n = min(n, 384u);
    if (ok && before < n)
        for (unsigned i = 0; i < 4; i++) lst[before * 4 + i] = g * 4 + i;
    for (unsigned p = tail + t; p < pos; p += 512) lst[n * 4 + p - tail] = p;
    if (t == 0) cnt[l] = n * 4 + pos - tail;
}

// The target's K and V rows at lst's positions as bf16, [i][2][256], from its int8 rows (256 codes, a float
// scale per 32) or NVFP4 ones (E2M1 codes, an E4M3 scale per 16, the row's float). Grid (DS2_LIST, 2), 256 threads.
__device__ __forceinline__ unsigned short ds2ToBf(float v) {
    const unsigned u = __float_as_uint(v);
    return (unsigned short)((u + 0x7fffu + ((u >> 16) & 1u)) >> 16);
}
__device__ __forceinline__ float ds2KvAt(const unsigned char *r, unsigned t, bool eight) {
    if (eight) return (float)(signed char)r[t] * ((const float *)(r + 256))[t / 32];
    return ad_e2m1f(r[t / 2] >> 4 * (t & 1)) * ad_e4m3f(r[128 + t / 16]) * *(const float *)(r + 144);
}
extern "C" __global__ void __launch_bounds__(256) ds2_kv(const unsigned char *K, const unsigned char *V, unsigned short *ok,
                                                        unsigned short *ov, const unsigned *lst, const unsigned *cnt, unsigned eight) {
    const unsigned t = threadIdx.x;
    if (blockIdx.x >= *cnt) return;
    const size_t from = ((size_t)lst[blockIdx.x] * 2 + blockIdx.y) * (eight ? 288 : 148), to = ((size_t)blockIdx.x * 2 + blockIdx.y) * 256 + t;
    ok[to] = ds2ToBf(ds2KvAt(K + from, t, eight));
    ov[to] = ds2ToBf(ds2KvAt(V + from, t, eight));
}

// Attention over the keys in slices: block (slice, KV group, row) reads its DS2_KS keys once for the group's 8 query
// heads, and writes the slice's unnormalised sum exp(s - m) v per head (part [SL][7][16][256]) and (m, sum exp(s - m))
// (pst [SL][7][16][2]). Grid (DS2_SL, 2, 7), 256 threads. Slices past the row's keys write m = -inf, sum 0.
#define DS2_KS 64
#define DS2_SL 33 // ceil((DS2_LIST + DS2_B) / DS2_KS)
extern "C" __global__ void __launch_bounds__(256) ds2_attn_part(const float *q, const float *kb, const float *vb,
                                                               const unsigned short *K, const unsigned short *V, float *part,
                                                               float *pst, const unsigned *lst, const unsigned *cnt) {
    __shared__ float qs[8][256], sc[DS2_KS][8], mm[8], ll[8];
    const unsigned sl = blockIdx.x, g = blockIdx.y, r = blockIdx.z, t = threadIdx.x, w = t >> 5, l = t & 31;
    const unsigned n = *cnt, nk = n + r + 1, j0 = sl * DS2_KS, j1 = min(j0 + DS2_KS, nk), cs = j1 > j0 ? j1 - j0 : 0;
    for (unsigned hh = 0; hh < 8; hh++) qs[hh][t] = q[((size_t)r * 16 + g * 8 + hh) * 256 + t] * 0.0625f;
    __syncthreads();
    for (unsigned j = j0 + w; j < j1; j += 8) {
        float k8[8];
        if (j < n) {
            const uint4 u = *(const uint4 *)(K + ((size_t)(lst ? lst[j] : j) * 2 + g) * 256 + l * 8);
            k8[0] = __uint_as_float(u.x << 16), k8[1] = __uint_as_float(u.x & 0xffff0000u);
            k8[2] = __uint_as_float(u.y << 16), k8[3] = __uint_as_float(u.y & 0xffff0000u);
            k8[4] = __uint_as_float(u.z << 16), k8[5] = __uint_as_float(u.z & 0xffff0000u);
            k8[6] = __uint_as_float(u.w << 16), k8[7] = __uint_as_float(u.w & 0xffff0000u);
        } else {
            const float4 a = *(const float4 *)(kb + ((size_t)(j - n) * 2 + g) * 256 + l * 8), b = *(const float4 *)(kb + ((size_t)(j - n) * 2 + g) * 256 + l * 8 + 4);
            k8[0] = a.x, k8[1] = a.y, k8[2] = a.z, k8[3] = a.w, k8[4] = b.x, k8[5] = b.y, k8[6] = b.z, k8[7] = b.w;
        }
        for (unsigned hh = 0; hh < 8; hh++) {
            const float4 a = *(const float4 *)&qs[hh][l * 8], b = *(const float4 *)&qs[hh][l * 8 + 4];
            float s = a.x * k8[0] + a.y * k8[1] + a.z * k8[2] + a.w * k8[3] + b.x * k8[4] + b.y * k8[5] + b.z * k8[6] + b.w * k8[7];
            for (unsigned o = 16; o > 0; o >>= 1) s += __shfl_xor_sync(0xffffffffu, s, o);
            if (l == 0) sc[j - j0][hh] = s;
        }
    }
    __syncthreads();
    if (t < 8) {
        float m = -INFINITY, s = 0.f;
        for (unsigned j = 0; j < cs; j++) m = fmaxf(m, sc[j][t]);
        for (unsigned j = 0; j < cs; j++) {
            const float e = __expf(sc[j][t] - m);
            sc[j][t] = e;
            s += e;
        }
        mm[t] = cs ? m : -INFINITY, ll[t] = s;
    }
    __syncthreads();
    float acc[8] = {0.f, 0.f, 0.f, 0.f, 0.f, 0.f, 0.f, 0.f};
    for (unsigned j = j0; j < j1; j++) {
        const float v = j < n ? ds2Bf(V[((size_t)(lst ? lst[j] : j) * 2 + g) * 256 + t]) : vb[((size_t)(j - n) * 2 + g) * 256 + t];
        const float *p = sc[j - j0];
        for (unsigned hh = 0; hh < 8; hh++) acc[hh] += p[hh] * v;
    }
    const size_t base = ((size_t)sl * 7 + r) * 16 + g * 8;
    for (unsigned hh = 0; hh < 8; hh++) part[(base + hh) * 256 + t] = acc[hh];
    if (t < 8) pst[(base + t) * 2] = mm[t], pst[(base + t) * 2 + 1] = ll[t];
}

// Joins the DS2_SL slices of ds2_attn_part: one block a (row, head), 256 threads (one per dim). Writes
// out [7][16][256] gated, stats [7][32] = the sink's share, then tanh(lse / 10).
extern "C" __global__ void __launch_bounds__(256) ds2_attn_fin(const float *part, const float *pst, const float *sink, const float *qin,
                                                              float *out, float *stats) {
    const unsigned h = blockIdx.x, r = blockIdx.y, t = threadIdx.x, idx = r * 16 + h;
    float M = -INFINITY;
    for (unsigned sl = 0; sl < DS2_SL; sl++) M = fmaxf(M, pst[((size_t)sl * 112 + idx) * 2]);
    float L = 0.f, O = 0.f;
    for (unsigned sl = 0; sl < DS2_SL; sl++) {
        const float m = pst[((size_t)sl * 112 + idx) * 2];
        if (m == -INFINITY) continue;
        const float e = __expf(m - M);
        L += e * pst[((size_t)sl * 112 + idx) * 2 + 1];
        O += e * part[((size_t)sl * 112 + idx) * 256 + t];
    }
    const float lse = M + logf(L), ps = ds2Sig(sink[h] - lse);
    out[(size_t)idx * 256 + t] = O / L * (1.f - ps) * ds2Sig(qin[(size_t)r * 8192 + h * 512 + 256 + t]);
    if (t == 0) stats[r * 32 + h] = ps, stats[r * 32 + 16 + h] = tanhf(0.1f * lse);
}

// The target's GDN state read by the block, one value head h a block (grid 32, 128 threads).
// q [7][qs] (2048 of each); kv and z rows ks and zs apart; bnd [3][bs] the projections (q, then k and v if wy) of the target's last three
// inputs, of which the last nb exist. cw [cols][4] conv taps. wy: the block's own k, v, a, b ([7][10304]:
// k 2048, v 4096, z 4096, a 32, b 32) update the state row by row, written as the rows' deltas.
extern "C" __global__ void __launch_bounds__(128) ds2_gdn(const float *S, const float *q, const float *kv, const float *z, unsigned zs,
                                                         const float *bnd, unsigned bs, unsigned nb, const unsigned short *cw,
                                                         const float *dt, const float *alog, const float *nw, float *out, unsigned wy,
                                                         unsigned qs_, unsigned ks_) {
    __shared__ float qs[DS2_B][128], ks[DS2_B][128];
    const unsigned h = blockIdx.x, hk = h / 2, d = threadIdx.x;
    const float scale = 0.08838834764831845f;
    const float *Sh = S + (size_t)h * 128 * 128;
    float v[DS2_B];
    for (unsigned p = 0; p < (wy ? 3u : 1u); p++) { // q, k, v: a 4-tap conv over time, silu; q and k to unit length
        const unsigned col = (p == 2 ? 4096 + h * 128 : p * 2048 + hk * 128) + d;
        const float *src = p == 0 ? q + hk * 128 + d : kv + (p == 1 ? hk * 128 : 2048 + h * 128) + d;
        const unsigned st = p == 0 ? qs_ : ks_;
        const unsigned short *w = cw + (size_t)col * 4;
        float x[3 + DS2_B];
        for (unsigned i = 0; i < 3; i++) x[i] = i + nb >= 3 ? bnd[(size_t)i * bs + col] : 0.f;
        for (unsigned i = 0; i < DS2_B; i++) x[3 + i] = src[(size_t)i * st];
        for (unsigned i = 0; i < DS2_B; i++) {
            const float c = ds2Silu(ds2Bf(w[0]) * x[i] + ds2Bf(w[1]) * x[i + 1] + ds2Bf(w[2]) * x[i + 2] + ds2Bf(w[3]) * x[i + 3]);
            if (p == 2) {
                v[i] = c;
                continue;
            }
            const float u = c * rsqrtf(ds2Sum(c * c) + 1e-6f);
            if (p == 0) qs[i][d] = u;
            else ks[i][d] = u;
        }
    }
    __syncthreads();
    float rq[DS2_B], rk[DS2_B];
    for (unsigned i = 0; i < DS2_B; i++) rq[i] = rk[i] = 0.f;
    for (unsigned k = 0; k < 128; k++) {
        const float s = Sh[k * 128 + d];
        for (unsigned i = 0; i < DS2_B; i++) rq[i] += qs[i][k] * s;
        if (wy)
            for (unsigned i = 0; i < DS2_B; i++) rk[i] += ks[i][k] * s;
    }
    float cg[DS2_B], dl[DS2_B], cum = 0.f;
    for (unsigned i = 0; i < DS2_B; i++) {
        float o = rq[i] * scale;
        if (wy) {
            const float xa = kv[(size_t)i * ks_ + 10240 + h] + dt[h];
            cum -= __expf(alog[h]) * (xa > 20.f ? xa : log1pf(__expf(xa)));
            cg[i] = cum;
            const float beta = ds2Sig(kv[(size_t)i * ks_ + 10272 + h]);
            o *= __expf(cum);
            float r = v[i] - __expf(cum) * rk[i];
            for (unsigned j = 0; j < i; j++) {
                const float e = __expf(cum - cg[j]);
                r -= ds2Sum(ks[i][d] * ks[j][d]) * e * dl[j];
                o += scale * ds2Sum(qs[i][d] * ks[j][d]) * e * dl[j];
            }
            dl[i] = beta * r;
            o += scale * ds2Sum(qs[i][d] * ks[i][d]) * dl[i];
        }
        const float inv = rsqrtf(ds2Sum(o * o) / 128.f + 1e-6f);
        out[(size_t)i * 4096 + h * 128 + d] = o * inv * nw[d] * ds2Sig(z[(size_t)i * zs + h * 128 + d]);
    }
}

// The memory gate's latent: silu(hd + stats sw' + sb), [7][128].
extern "C" __global__ void ds2_lat(float *hd, const float *stats, const float *sw, const float *sb) {
    const unsigned r = blockIdx.x, i = threadIdx.x;
    if (i >= 128) return;
    float a = hd[r * 128 + i] + sb[i];
    for (unsigned j = 0; j < 32; j++) a += sw[i * 32 + j] * stats[r * 32 + j];
    hd[r * 128 + i] = ds2Silu(a);
}

// ao += go * (base + tanh(dyn) / 2)
extern "C" __global__ void ds2_gate(float *ao, const float *go, const float *dyn, const float *base) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < DS2_B * DS2_H) ao[i] += go[i] * (base[i % DS2_H] + 0.5f * tanhf(dyn[i]));
}

// Each row's two best of 1024 clusters, as its 512 token ids (-1: a token of the core list).
extern "C" __global__ void __launch_bounds__(256) ds2_top2(const float *x, const int *toks, const unsigned char *novel, int *ids) {
    __shared__ float bv[256];
    __shared__ int bi[256];
    const unsigned r = blockIdx.x, t = threadIdx.x;
    int first = -1;
    for (unsigned k = 0; k < 2; k++) {
        float v = -INFINITY;
        int b = 0;
        for (int j = t; j < 1024; j += 256)
            if (j != first && x[r * 1024 + j] > v) v = x[r * 1024 + j], b = j;
        bv[t] = v, bi[t] = b;
        __syncthreads();
        for (unsigned s = 128; s > 0; s >>= 1) {
            if (t < s && bv[t + s] > bv[t]) bv[t] = bv[t + s], bi[t] = bi[t + s];
            __syncthreads();
        }
        const int c = bi[0];
        __syncthreads();
        ids[r * 512 + k * 256 + t] = novel[c * 256 + t] ? toks[c * 256 + t] : -1;
        first = c;
    }
}

// out[r][i] = lm_head[ids[r][i]] . (x[r] + x2[r]), the head's int8 rows (rb bytes: 2048 codes, then an
// f16 scale per 64). Eight ids a block, 256 threads; id -1 gives -1e9.
extern "C" __global__ void __launch_bounds__(256) ds2_gather(const float *x, const float *x2, const int *ids, const unsigned char *lm,
                                                            unsigned rb, float *out, unsigned n) {
    const unsigned r = blockIdx.y, t = threadIdx.x;
    float a[8];
    for (unsigned i = 0; i < 8; i++) {
        a[i] = x[(size_t)r * DS2_H + t * 8 + i];
        if (x2) a[i] += x2[(size_t)r * DS2_H + t * 8 + i];
    }
    for (unsigned j = blockIdx.x * 8; j < min(n, blockIdx.x * 8 + 8); j++) {
        const int id = ids[(size_t)r * n + j];
        float s = 0.f;
        if (id >= 0) {
            const unsigned char *row = lm + (size_t)id * rb;
            const uint2 w = ((const uint2 *)row)[t];
            for (unsigned i = 0; i < 4; i++)
                s += a[i] * (float)((int)(w.x << (24 - 8 * i)) >> 24) + a[4 + i] * (float)((int)(w.y << (24 - 8 * i)) >> 24);
            s *= __half2float(((const __half *)(row + DS2_H))[t / 8]);
        }
        s = ds2Sum(s);
        if (t == 0) out[(size_t)r * n + j] = id >= 0 ? s : -1e9f;
    }
}

// Softmax at inverse temperature beta over a row's 8192 core and 512 cluster logits; the entries over
// thr as (index, probability) pairs, cluster tokens as 8192 + their id. cnt [6].
extern "C" __global__ void __launch_bounds__(512) ds2_softmax(const float *core, const float *dyn, const int *ids, float beta, float thr,
                                                             unsigned *idx, float *prob, unsigned *cnt) {
    const unsigned r = blockIdx.x, t = threadIdx.x;
    core += (size_t)r * 8192, dyn += (size_t)r * 512, ids += (size_t)r * 512, idx += (size_t)r * 8704, prob += (size_t)r * 8704;
    if (t == 0) cnt[r] = 0;
    float m = dyn[t];
    for (unsigned j = t; j < 8192; j += 512) m = fmaxf(m, core[j]);
    m = ds2Max(m);
    float s = __expf((dyn[t] - m) * beta);
    for (unsigned j = t; j < 8192; j += 512) s += __expf((core[j] - m) * beta);
    const float inv = 1.f / ds2Sum(s);
    for (unsigned j = t; j < 8704; j += 512) {
        const bool c = j < 8192;
        const float p = __expf(((c ? core[j] : dyn[t]) - m) * beta) * inv;
        if (p <= thr || (!c && ids[t] < 0)) continue;
        const unsigned at = atomicAdd(cnt + r, 1u);
        idx[at] = c ? j : 8192u + (unsigned)ids[t];
        prob[at] = p;
    }
}

// The rows' predicted embeddings: the sum of ds2_softmax's entries' rows, core tokens from ec
// ([8192][2048] bf16) and the others from the whole table e. Grid 6, 1024 threads.
extern "C" __global__ void __launch_bounds__(1024) ds2_embmix(const unsigned *idx, const float *prob, const unsigned *cnt,
                                                             const unsigned short *ec, const unsigned short *e, float *out) {
    __shared__ float part[4][DS2_H]; // a quarter of the entries each
    const unsigned r = blockIdx.x, t = threadIdx.x & 255, q = threadIdx.x >> 8, n = cnt[r];
    float a[8] = {0.f, 0.f, 0.f, 0.f, 0.f, 0.f, 0.f, 0.f};
    for (unsigned j = q; j < n; j += 4) {
        const unsigned i = idx[(size_t)r * 8704 + j];
        const float p = prob[(size_t)r * 8704 + j];
        const uint4 w = ((const uint4 *)((i < 8192 ? ec + (size_t)i * DS2_H : e + (size_t)(i - 8192) * DS2_H)))[t];
        a[0] += p * __uint_as_float(w.x << 16), a[1] += p * __uint_as_float(w.x & 0xffff0000u);
        a[2] += p * __uint_as_float(w.y << 16), a[3] += p * __uint_as_float(w.y & 0xffff0000u);
        a[4] += p * __uint_as_float(w.z << 16), a[5] += p * __uint_as_float(w.z & 0xffff0000u);
        a[6] += p * __uint_as_float(w.w << 16), a[7] += p * __uint_as_float(w.w & 0xffff0000u);
    }
    for (unsigned i = 0; i < 8; i++) part[q][t * 8 + i] = a[i];
    __syncthreads();
    for (unsigned d = threadIdx.x; d < DS2_H; d += 1024) out[(size_t)r * DS2_H + d] = part[0][d] + part[1][d] + part[2][d] + part[3][d];
}

// The bridge's causal attention (8 heads of 64, distance penalty per head): what row i's query q hears from rows
// 0 .. i of k and v (rows `stride` floats apart), thread t's of 512.
__device__ __forceinline__ float ds2Hear(const float *q, const float *k, const float *v, unsigned stride) {
    __shared__ float w[16];
    const unsigned i = blockIdx.x, t = threadIdx.x, h = t / 64;
    const float slope = 0.25f * exp2f((float)h / 7.f);
    float sc[DS2_B], m = -INFINITY;
    for (unsigned j = 0; j <= i; j++) {
        float s = q[t] * k[(size_t)j * stride + t];
        for (int o = 16; o > 0; o >>= 1) s += __shfl_down_sync(0xffffffffu, s, o);
        if ((t & 31) == 0) w[t / 32] = s;
        __syncthreads();
        sc[j] = (w[2 * h] + w[2 * h + 1]) * 0.125f - slope * (float)(i - j);
        m = fmaxf(m, sc[j]);
        __syncthreads();
    }
    float sum = 0.f, a = 0.f;
    for (unsigned j = 0; j <= i; j++) {
        const float p = __expf(sc[j] - m);
        sum += p;
        a += p * v[(size_t)j * stride + t];
    }
    return a / sum;
}

// That attention over the predicted embeddings and the bridge's recurrent gate. hn [7][1536: q, gate, ctx];
// en [7][2560: k, v, adj, gate, steer]. u [7][512] in place (prev: it holds the last hop's).
// um = u (1 + tanh ctx); st = [steer, u]. Grid 7.
extern "C" __global__ void __launch_bounds__(512) ds2_spine(const float *hn, const float *en, float *u, const float *gb, const float *rb,
                                                           float *um, float *st, unsigned prev) {
    const unsigned i = blockIdx.x, t = threadIdx.x;
    const float *x = hn + (size_t)i * 1536, *y = en + (size_t)i * 2560;
    const float a = ds2Hear(x, en, en + 512, 2560);
    float v = ds2Sig(x[512 + t] + y[1536 + t] + gb[t]) * (a + y[1024 + t]);
    if (prev) v += ds2Sig(rb[t]) * u[i * 512 + t];
    u[i * 512 + t] = v;
    um[i * 512 + t] = v * (1.f + tanhf(x[1024 + t]));
    st[i * 1024 + t] = y[2048 + t];
    st[i * 1024 + 512 + t] = v;
}

// h += rms(h) * scale * p + the next layer's context. Grid 7, 512 threads.
extern "C" __global__ void ds2_writeback(float *h, const float *p, const float *ctx, float scale) {
    float *x = h + (size_t)blockIdx.x * DS2_H;
    const float *y = p + (size_t)blockIdx.x * DS2_H;
    float s = 0.f;
    for (unsigned i = threadIdx.x; i < DS2_H; i += blockDim.x) s += x[i] * x[i];
    const float k = sqrtf(ds2Sum(s) / DS2_H) * scale;
    for (unsigned i = threadIdx.x; i < DS2_H; i += blockDim.x) x[i] += k * y[i] + ctx[i];
}

// The ids of (about) each row's K best of x [n][V], in no order: a 2048-bin histogram under the row's
// maximum finds the cut. ids [n][K], -1 past the last; extra: the last 128 are extra .. extra + 127. Grid n, 1024 threads.
extern "C" __global__ void __launch_bounds__(1024) ds2_topk(const float *x, unsigned V, unsigned K, float width, int *ids, int extra) {
    __shared__ unsigned bin[2048], at, cut;
    const unsigned t = threadIdx.x;
    x += (size_t)blockIdx.x * V, ids += (size_t)blockIdx.x * K;
    if (extra) {
        K -= 128;
        if (t < 128) ids[K + t] = extra + t;
    }
    bin[t] = bin[1024 + t] = 0;
    for (unsigned j = t; j < K; j += 1024) ids[j] = -1;
    float m = -INFINITY;
    for (unsigned j = t; j < V; j += 1024) m = fmaxf(m, x[j]);
    m = ds2Max(m);
    const float q = 2048.f / width;
    for (unsigned j = t; j < V; j += 1024) {
        const float b = (m - x[j]) * q;
        if (b < 2048.f) atomicAdd(bin + (unsigned)b, 1u);
    }
    __syncthreads();
    if (t == 0) {
        unsigned n = 0, b = 0;
        while (b < 2048 && n + bin[b] <= K) n += bin[b++];
        cut = b, at = 0;
    }
    __syncthreads();
    const float lim = (float)cut;
    for (unsigned j = t; j < V; j += 1024)
        if ((m - x[j]) * q < lim) ids[atomicAdd(&at, 1u)] = j;
}

// One token of the tail, before its first product: cat[2048..6144] = the normed embedding and head
// rows of *tok; in [2560] = the normed surprise (embedding - predicted) and the normed spine row.
extern "C" __global__ void __launch_bounds__(512) ds2_tail_in(const unsigned *tok, const float *eh, const float *u, const unsigned short *e,
                                                             const unsigned char *lm, unsigned rb, const float *enw, const float *lnw,
                                                             const float *inw, const float *spw, float *cat, float *in) {
    const unsigned t = threadIdx.x, id = *tok;
    const unsigned short *er = e + (size_t)id * DS2_H;
    const unsigned char *lr = lm + (size_t)id * rb;
    float x[4], y[4], z[4], sx = 0.f, sy = 0.f, sz = 0.f;
    for (unsigned i = 0; i < 4; i++) {
        const unsigned d = t + i * 512;
        x[i] = ds2Bf(er[d]);
        y[i] = (float)((const signed char *)lr)[d] * __half2float(((const __half *)(lr + DS2_H))[d / 64]);
        z[i] = x[i] - eh[d];
        sx += x[i] * x[i], sy += y[i] * y[i], sz += z[i] * z[i];
    }
    sx = rsqrtf(ds2Sum(sx) / DS2_H + 1e-6f), sy = rsqrtf(ds2Sum(sy) / DS2_H + 1e-6f), sz = rsqrtf(ds2Sum(sz) / DS2_H + 1e-6f);
    const float su = rsqrtf(ds2Sum(u[t] * u[t]) / 512.f + 1e-6f);
    for (unsigned i = 0; i < 4; i++) {
        const unsigned d = t + i * 512;
        cat[DS2_H + d] = x[i] * sx * enw[d];
        cat[2 * DS2_H + d] = y[i] * sy * lnw[d];
        in[d] = z[i] * sz * inw[d];
    }
    in[DS2_H + t] = u[t] * su * spw[t];
}

// The tail's causal attention over its own tokens 0..s (16 heads of 128, distance penalty per head):
// qkv [6144] joins ks and vs [7][2048]. Grid 16, 128 threads.
extern "C" __global__ void __launch_bounds__(128) ds2_tail_attn(const float *qkv, float *ks, float *vs, float *out, unsigned s) {
    const unsigned h = blockIdx.x, t = threadIdx.x, c = h * 128 + t;
    const float slope = 0.25f * exp2f((float)h / 15.f), q = qkv[c];
    ks[(size_t)s * DS2_H + c] = qkv[DS2_H + c];
    vs[(size_t)s * DS2_H + c] = qkv[2 * DS2_H + c];
    float sc[DS2_B], m = -INFINITY, sum = 0.f, a = 0.f;
    for (unsigned j = 0; j <= s; j++) {
        sc[j] = ds2Sum(q * ks[(size_t)j * DS2_H + c]) * 0.08838834764831845f - slope * (float)(s - j);
        m = fmaxf(m, sc[j]);
    }
    for (unsigned j = 0; j <= s; j++) {
        const float p = __expf(sc[j] - m);
        sum += p;
        a += p * vs[(size_t)j * DS2_H + c];
    }
    out[c] = a / sum;
}

// tok[0] = the id of the best of n scores; its probability among them in *conf. 256 threads.
extern "C" __global__ void __launch_bounds__(256) ds2_argmax(const float *x, const int *ids, unsigned n, unsigned *tok, float *conf) {
    __shared__ float bv[256];
    __shared__ int bi[256];
    const unsigned t = threadIdx.x;
    float v = -INFINITY;
    int b = 0;
    for (unsigned j = t; j < n; j += 256)
        if (ids[j] >= 0 && x[j] > v) v = x[j], b = ids[j];
    bv[t] = v, bi[t] = b;
    __syncthreads();
    for (unsigned s = 128; s > 0; s >>= 1) {
        if (t < s && (bv[t + s] > bv[t] || (bv[t + s] == bv[t] && bi[t + s] < bi[t]))) bv[t] = bv[t + s], bi[t] = bi[t + s];
        __syncthreads();
    }
    const float m = bv[0];
    float s = 0.f;
    for (unsigned j = t; j < n; j += 256)
        if (ids[j] >= 0) s += __expf(x[j] - m);
    s = ds2Sum(s);
    if (t == 0) *tok = (unsigned)bi[0], *conf = 1.f / s;
}

// ds2_argmax for a request that samples (own dice): token s is drawn, not the likeliest. q is the softmax of the
// candidates' scores at 1 / par[0], cut to the par[1] best (0: all) and to the top par[2] of their mass, in whole
// numbers: w = (unsigned)(exp * 2^24), so the draw and the check (sampler.verifySampled) hold one distribution
// exactly. Equal scores keep the candidates' order. par[3 + 2s], par[4 + 2s]: the low and high half of s's random
// number. out (floats; ids and counts as bits): [1 + s] the token, [1 + B + s] the likeliest's confidence, as
// ds2_argmax gives it, [2B + 2 + s] how many candidates q has, and each, best first, at [3B + 2 + 2Bj + 2s]: its
// id, then w. sampler.drawOwn is the same on the processor. Grid 1, 1024 threads (one a candidate, n = 1024).
extern "C" __global__ void __launch_bounds__(1024) ds2_dice(const float *x, const int *ids, const float *par, float *out, unsigned s) {
    __shared__ unsigned long long key[1024];
    __shared__ unsigned wt[1024];
    const unsigned t = threadIdx.x;
    const float v = x[t];
    const bool ok = ids[t] >= 0 && fabsf(v) < INFINITY;
    const float m = ds2Max(ok ? v : -INFINITY);
    const float sum = ds2Sum(ok ? __expf(v - m) : 0.f);
    // score (its bits in an order that sorts) over the place counted down, 0 for no candidate: a bitonic sort
    const unsigned b = __float_as_uint(v + 0.f); // (-0 sorts as 0)
    key[t] = ok ? (unsigned long long)((b >> 31) ? ~b : b | 0x80000000u) << 32 | (1023u - t) : 0ull;
    __syncthreads();
    for (unsigned k = 2; k <= 1024; k <<= 1)
        for (unsigned j = k >> 1; j > 0; j >>= 1) {
            const unsigned o = t ^ j;
            if (t < o) {
                const unsigned long long a = key[t], c = key[o];
                if ((t & k) == 0 ? a < c : a > c) key[t] = c, key[o] = a;
            }
            __syncthreads();
        }
    const unsigned top = __float_as_uint(par[1]);
    const unsigned at = 1023u - (unsigned)key[t];
    wt[t] = key[t] != 0 && (top == 0 || t < top) ? (unsigned)(expf((x[at] - m) * par[0]) * 16777216.f) : 0u;
    __syncthreads();
    if (t != 0) return;
    unsigned long long total = 0, cum = 0;
    for (unsigned j = 0; j < 1024; j++) total += wt[j];
    const unsigned long long lim = (unsigned long long)ceil((double)fminf(fmaxf(par[2], 0.f), 1.f) * (double)total);
    unsigned n = 0;
    for (; n < 1024 && wt[n] > 0 && (n == 0 || cum < lim); n++) cum += wt[n];
    const unsigned long long r = (unsigned long long)__float_as_uint(par[4 + 2 * s]) << 32 | __float_as_uint(par[3 + 2 * s]);
    unsigned long long left = __umul64hi(r, cum);
    unsigned pick = key[0] != 0 ? (unsigned)ids[1023u - (unsigned)key[0]] : 0u; // (no q: the likeliest)
    bool drawn = false;
    for (unsigned j = 0; j < n; j++) {
        const unsigned id = (unsigned)ids[1023u - (unsigned)key[j]];
        float *e = out + 3 * DS2_B + 2 + 2 * DS2_B * (size_t)j + 2 * s;
        e[0] = __uint_as_float(id);
        e[1] = (float)wt[j];
        if (!drawn && left < wt[j]) pick = id, drawn = true;
        if (!drawn) left -= wt[j];
    }
    out[1 + s] = __uint_as_float(pick);
    out[1 + DS2_B + s] = 1.f / sum;
    out[2 * DS2_B + 2 + s] = __uint_as_float(n);
}

// ---- the second design ----

// Each of 6 rows' 16 best of its 8192 core logits, their softmax at inverse temperature beta, as ds2_softmax
// leaves its entries (idx, prob [6][8704], cnt [6]). Of equal logits the lower index. Grid 6, 256 threads.
extern "C" __global__ void __launch_bounds__(256) ds2_top16(const float *x, float beta, unsigned *idx, float *prob, unsigned *cnt) {
    __shared__ float bv[8];
    __shared__ unsigned bi[8];
    const unsigned r = blockIdx.x, t = threadIdx.x;
    x += (size_t)r * 8192, idx += (size_t)r * 8704, prob += (size_t)r * 8704;
    float v[32], top = 0.f, sum = 0.f, mine = 0.f;
    for (unsigned j = 0; j < 32; j++) v[j] = x[j * 256 + t];
    for (unsigned k = 0; k < 16; k++) {
        float m = -INFINITY;
        unsigned b = ~0u;
        for (unsigned j = 0; j < 32; j++)
            if (v[j] > m) m = v[j], b = j * 256 + t;
        for (int o = 16; o > 0; o >>= 1) {
            const float w = __shfl_down_sync(0xffffffffu, m, o);
            const unsigned c = __shfl_down_sync(0xffffffffu, b, o);
            if (w > m || (w == m && c < b)) m = w, b = c;
        }
        if ((t & 31) == 0) bv[t / 32] = m, bi[t / 32] = b;
        __syncthreads();
        m = bv[0], b = bi[0];
        for (unsigned w = 1; w < 8; w++)
            if (bv[w] > m || (bv[w] == m && bi[w] < b)) m = bv[w], b = bi[w];
        __syncthreads();
        b &= 8191; // (in range whatever the logits: NaN ones have no best)
        if (k == 0) top = m;
        const float e = __expf((m - top) * beta);
        sum += e;
        if (t == k) mine = e, idx[k] = b;
        if (b % 256 == t) v[b / 256] = -INFINITY;
    }
    if (t < 16) prob[t] = mine / sum;
    if (t == 0) cnt[r] = 16;
}

// The bridge without gates: u [7][512] = what each row's query hn [7][512] hears of the keys and values
// en [7][1024: k, v]. Grid 7, 512 threads.
extern "C" __global__ void __launch_bounds__(512) ds2_hear(const float *hn, const float *en, float *u) {
    u[blockIdx.x * 512 + threadIdx.x] = ds2Hear(hn + (size_t)blockIdx.x * 512, en, en + 512, 1024);
}

// One token of the tail, before its first product: cat [4096] = the row's normed state h, then the normed
// embedding of *tok. 512 threads.
extern "C" __global__ void __launch_bounds__(512) ds2_tail_e(const unsigned *tok, const float *h, const unsigned short *e, const float *enw, float *cat) {
    const unsigned t = threadIdx.x;
    const unsigned short *er = e + (size_t)*tok * DS2_H;
    float x[4], s = 0.f;
    for (unsigned i = 0; i < 4; i++) x[i] = ds2Bf(er[t + i * 512]), s += x[i] * x[i];
    s = rsqrtf(ds2Sum(s) / DS2_H + 1e-6f);
    for (unsigned i = 0; i < 4; i++) {
        const unsigned d = t + i * 512;
        cat[d] = h[d];
        cat[DS2_H + d] = x[i] * s * enw[d];
    }
}
