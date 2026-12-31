// Attention for a round of words, and over int8 and NVFP4 rows.
// ---- batched speculative-round attention (n chain tokens in 5 launches instead of 5n) ----

template <bool NV4, bool F8, bool I8>
__device__ void ad_prep_n_impl(float *proj, float *q, void *K, void *V, void *groups, float *tail, unsigned *stage,
    const unsigned *metas, const float *norms, unsigned nh, unsigned nkv, unsigned hd, unsigned rot, unsigned ih,
    unsigned D, unsigned gsz, float eps, unsigned rb, unsigned n, unsigned pw, unsigned mw, unsigned sw) {
    unsigned b = blockIdx.x, t = blockIdx.y;
    if (b < nh + nkv + ih) {
        // Non-tail blocks: ad_prep's tail branch (b >= nh+nkv+ih) is not taken, so
        // the shared tail/groups are untouched here -- safe to fan out over tokens.
        ad_prep<NV4, F8, I8>(proj + (size_t)t * pw, q + (size_t)t * nh * hd, K, V, groups, tail, stage + (size_t)t * sw,
            metas + (size_t)t * mw, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb);
        return;
    }
    // Tail block: token t == 0 runs the whole chain sequentially (the tail sum is
    // order-dependent); other tokens' tail blocks must not touch the shared tail.
    if (t != 0) return;
    for (unsigned tt = 0; tt < n; tt++) {
        ad_prep<NV4, F8, I8>(proj + (size_t)tt * pw, q + (size_t)tt * nh * hd, K, V, groups, tail,
            stage + (size_t)tt * sw, metas + (size_t)tt * mw, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb);
        __syncthreads();
    }
}

extern "C" __global__ void __launch_bounds__(256) k_attn_prep_n(float *proj, float *q, void *K, void *V, void *groups,
    float *tail, unsigned *stage, const unsigned *metas, const float *norms, unsigned nh, unsigned nkv, unsigned hd,
    unsigned rot, unsigned ih, unsigned D, unsigned gsz, float eps, unsigned rb, unsigned flags, unsigned n,
    unsigned pw, unsigned mw, unsigned sw) {
    if (flags & 4) {
        if (flags & 2) ad_prep_n_impl<false, true, true>(proj, q, K, V, groups, tail, stage, metas, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb, n, pw, mw, sw);
        else ad_prep_n_impl<false, false, true>(proj, q, K, V, groups, tail, stage, metas, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb, n, pw, mw, sw);
    } else if (flags == 1) ad_prep_n_impl<true, false, false>(proj, q, K, V, groups, tail, stage, metas, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb, n, pw, mw, sw);
    else if (flags == 2) ad_prep_n_impl<false, true, false>(proj, q, K, V, groups, tail, stage, metas, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb, n, pw, mw, sw);
    else if (flags == 3) ad_prep_n_impl<true, true, false>(proj, q, K, V, groups, tail, stage, metas, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb, n, pw, mw, sw);
    else ad_prep_n_impl<false, false, false>(proj, q, K, V, groups, tail, stage, metas, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb, n, pw, mw, sw);
}

extern "C" __global__ void k_attn_score_n(const void *groups, const float *proj, const unsigned *metas, float *scores,
    unsigned ih, unsigned D, unsigned gsz, unsigned kb, float inv_sqrt_d, unsigned pw, unsigned iq_off, unsigned mw,
    unsigned sc_stride, unsigned f8) {
    unsigned t = blockIdx.y;
    const float *iq = proj + (size_t)t * pw + iq_off;
    const unsigned *meta = metas + (size_t)t * mw;
    float *sc = scores + (size_t)t * sc_stride;
    if (f8) ad_score<true>(groups, iq, meta, sc, ih, D, gsz, kb, inv_sqrt_d);
    else ad_score<false>(groups, iq, meta, sc, ih, D, gsz, kb, inv_sqrt_d);
}

extern "C" __global__ void __launch_bounds__(1024) k_attn_topk_n(const float *scores, const unsigned *metas,
    unsigned *sel, unsigned gsz, unsigned kb, unsigned mw, unsigned sc_stride) {
    unsigned t = blockIdx.x;
    const unsigned *meta = metas + (size_t)t * mw;
    ad_topk(scores + (size_t)t * sc_stride, meta[0] / gsz, sel + (size_t)t * kb, kb);
}

extern "C" __global__ void __launch_bounds__(128) k_attn_attend_gqa_n(const float *q, const unsigned short *K,
    const unsigned short *V, const unsigned *sel, const unsigned *metas, float *part, unsigned nh, unsigned nkv,
    unsigned hd, unsigned gsz, unsigned kb, unsigned chunk, float scale, unsigned mw) {
    unsigned t = blockIdx.z;
    ad_attend_gqa<false, false, 2>(q + (size_t)t * nh * hd, K, V, sel + (size_t)t * kb, metas + (size_t)t * mw,
        part + (size_t)t * nh * gridDim.y * (hd + 2), nh, nkv, hd, gsz, kb, chunk, scale, 0);
}

extern "C" __global__ void __launch_bounds__(128) k_attn_attend4_gqa_n(const float *q, const unsigned char *K,
    const unsigned char *V, const unsigned *sel, const unsigned *metas, float *part, unsigned nh, unsigned nkv,
    unsigned hd, unsigned gsz, unsigned kb, unsigned chunk, float scale, unsigned rb, unsigned mw) {
    unsigned t = blockIdx.z;
    ad_attend_gqa<true, false, 4>(q + (size_t)t * nh * hd, K, V, sel + (size_t)t * kb, metas + (size_t)t * mw,
        part + (size_t)t * nh * gridDim.y * (hd + 2), nh, nkv, hd, gsz, kb, chunk, scale, rb);
}

extern "C" __global__ void __launch_bounds__(128) k_attn_attend8_gqa_n(const float *q, const unsigned char *K,
    const unsigned char *V, const unsigned *sel, const unsigned *metas, float *part, unsigned nh, unsigned nkv,
    unsigned hd, unsigned gsz, unsigned kb, unsigned chunk, float scale, unsigned rb, unsigned mw) {
    unsigned t = blockIdx.z;
    ad_attend_gqa<false, true, 4>(q + (size_t)t * nh * hd, K, V, sel + (size_t)t * kb, metas + (size_t)t * mw,
        part + (size_t)t * nh * gridDim.y * (hd + 2), nh, nkv, hd, gsz, kb, chunk, scale, rb);
}

// Merge each head's splits and gate: out = (sum of weighted V / sum of weights) * sigmoid(gate).
__device__ __forceinline__ float ad_combine_max(const float *p, unsigned splits, unsigned hd) {
    float M = -INFINITY;
    for (unsigned s = 0; s < splits; s++)
        if (p[s * (hd + 2) + 1] > 0.f) M = fmaxf(M, p[s * (hd + 2)]);
    return M;
}

__device__ __forceinline__ float ad_combine_value(const float *p, float g, unsigned splits, unsigned hd, unsigned i, float M) {
    float L = 0.f, a = 0.f;
    for (unsigned s = 0; s < splits; s++) {
        const float *ps = p + s * (hd + 2);
        if (ps[1] > 0.f) {
            float c = expf(ps[0] - M);
            L += ps[1] * c;
            a += ps[2 + i] * c;
        }
    }
    return a / L * (1.f / (1.f + expf(-g)));
}

extern "C" __global__ void k_attn_combine(const float *part, const float *proj, float *out, unsigned splits, unsigned hd) {
    unsigned h = blockIdx.x;
    const float *p = part + (size_t)h * splits * (hd + 2);
    const float *g = proj + h * 2 * hd + hd;
    float M = ad_combine_max(p, splits, hd);
    for (unsigned i = threadIdx.x; i < hd; i += blockDim.x)
        out[h * hd + i] = ad_combine_value(p, g[i], splits, hd, i, M);
}

extern "C" __global__ void k_attn_combine_n(const float *part, const float *proj, float *out, unsigned splits,
    unsigned nh, unsigned hd, unsigned pw) {
    unsigned h = blockIdx.x, t = blockIdx.y;
    const float *p = part + ((size_t)t * nh + h) * splits * (hd + 2);
    const float *g = proj + (size_t)t * pw + h * 2 * hd + hd;
    float M = ad_combine_max(p, splits, hd);
    for (unsigned i = threadIdx.x; i < hd; i += blockDim.x)
        out[((size_t)t * nh + h) * hd + i] = ad_combine_value(p, g[i], splits, hd, i, M);
}

// Keep one thread per output for the split merge, then quantize 64 values per warp.
extern "C" __global__ void k_attn_combine_q(const float *part, const float *proj, float *out, unsigned splits,
                                          unsigned hd, signed char *xq, float *xs) {
    __shared__ float merged[256];
    unsigned h = blockIdx.x, i = threadIdx.x;
    const float *p = part + (size_t)h * splits * (hd + 2);
    const float *g = proj + h * 2 * hd + hd;
    merged[i] = ad_combine_value(p, g[i], splits, hd, i, ad_combine_max(p, splits, hd));
    __syncthreads();
    if (i < hd / 2) {
        unsigned lane = i & 31, base = i / 32 * 64;
        put64q(out, xq, xs, h * hd + base, lane, merged[base + lane], merged[base + 32 + lane]);
    }
}

// ---- batched speculative-round rows (attn_dev.zig layerRows; CUDA only) ----
// One launch a layer for a whole round: the grid gains a row dimension and each block
// does exactly its row's per-row work above (same summation order inside a row), so the
// out rows are bit-identical to the per-row loop. prep's open-group block is the
// exception: one block takes every row in turn (the tail sum is sequential), all other
// head blocks run per row in parallel. All rows' K/V and closed groups land (prep)
// before any select/attend reads them, and each row's meta caps its visible tokens.

template <bool NV4, bool F8>
__device__ void ad_prep_rows(float *proj, float *q, void *K, void *V, void *groups, float *tail,
    unsigned *stage, const unsigned *meta, const float *norms, unsigned nh, unsigned nkv, unsigned hd,
    unsigned rot, unsigned ih, unsigned D, unsigned gsz, float eps, unsigned rb, unsigned proj_stride,
    unsigned q_stride, unsigned meta_stride, unsigned stage_stride, unsigned nrows) {
    unsigned b = blockIdx.x, t = blockIdx.y;
    if (b == nh + nkv + ih) {
        if (t > 0) return; // the one tail block takes the rows in turn
        for (unsigned r = 0; r < nrows; r++)
            ad_prep<NV4, F8>(proj + (size_t)r * proj_stride, q, K, V, groups, tail,
                stage + (size_t)r * stage_stride, meta + (size_t)r * meta_stride, norms, nh, nkv, hd, rot,
                ih, D, gsz, eps, rb);
        return;
    }
    ad_prep<NV4, F8>(proj + (size_t)t * proj_stride, q + (size_t)t * q_stride, K, V, groups, tail,
        stage + (size_t)t * stage_stride, meta + (size_t)t * meta_stride, norms, nh, nkv, hd, rot, ih, D,
        gsz, eps, rb);
}

extern "C" __global__ void __launch_bounds__(256) k_attn_prep_rows(float *proj, float *q, void *K, void *V, void *groups,
    float *tail, unsigned *stage, const unsigned *meta, const float *norms, unsigned nh, unsigned nkv, unsigned hd,
    unsigned rot, unsigned ih, unsigned D, unsigned gsz, float eps, unsigned rb, unsigned flags,
    unsigned proj_stride, unsigned q_stride, unsigned meta_stride, unsigned stage_stride, unsigned nrows) {
    if (flags == 0)
        ad_prep_rows<false, false>(proj, q, K, V, groups, tail, stage, meta, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb, proj_stride, q_stride, meta_stride, stage_stride, nrows);
    else if (flags == 1)
        ad_prep_rows<true, false>(proj, q, K, V, groups, tail, stage, meta, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb, proj_stride, q_stride, meta_stride, stage_stride, nrows);
    else if (flags == 2)
        ad_prep_rows<false, true>(proj, q, K, V, groups, tail, stage, meta, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb, proj_stride, q_stride, meta_stride, stage_stride, nrows);
    else
        ad_prep_rows<true, true>(proj, q, K, V, groups, tail, stage, meta, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb, proj_stride, q_stride, meta_stride, stage_stride, nrows);
}

template <bool F8>
__device__ void ad_score_rows(const void *groups, const float *iq, const unsigned *meta, float *scores, unsigned ih,
    unsigned D, unsigned gsz, unsigned kb, float inv_sqrt_d, unsigned iq_stride, unsigned meta_stride,
    unsigned scores_stride) {
    unsigned t = blockIdx.y;
    ad_score<F8>(groups, iq + (size_t)t * iq_stride, meta + (size_t)t * meta_stride,
        scores + (size_t)t * scores_stride, ih, D, gsz, kb, inv_sqrt_d);
}

extern "C" __global__ void k_attn_score_rows(const float *groups, const float *iq, const unsigned *meta,
    float *scores, unsigned ih, unsigned D, unsigned gsz, unsigned kb, float inv_sqrt_d, unsigned iq_stride,
    unsigned meta_stride, unsigned scores_stride) {
    ad_score_rows<false>(groups, iq, meta, scores, ih, D, gsz, kb, inv_sqrt_d, iq_stride, meta_stride, scores_stride);
}

extern "C" __global__ void k_attn_score8_rows(const unsigned char *groups, const float *iq, const unsigned *meta,
    float *scores, unsigned ih, unsigned D, unsigned gsz, unsigned kb, float inv_sqrt_d, unsigned iq_stride,
    unsigned meta_stride, unsigned scores_stride) {
    ad_score_rows<true>(groups, iq, meta, scores, ih, D, gsz, kb, inv_sqrt_d, iq_stride, meta_stride, scores_stride);
}

extern "C" __global__ void __launch_bounds__(1024) k_attn_topk_rows(const float *scores, const unsigned *meta, unsigned *sel,
    unsigned gsz, unsigned kb, unsigned scores_stride, unsigned meta_stride, unsigned sel_stride) {
    unsigned t = blockIdx.x;
    ad_topk(scores + (size_t)t * scores_stride, meta[(size_t)t * meta_stride] / gsz, sel + (size_t)t * sel_stride, kb);
}

template <bool NV4>
__device__ void ad_attend_rows(const float *q, const void *K, const void *V, const unsigned *sel, const unsigned *meta,
    float *part, unsigned nh, unsigned nkv, unsigned hd, unsigned gsz, unsigned kb, unsigned chunk, float scale,
    unsigned rb, unsigned q_stride, unsigned meta_stride, unsigned sel_stride, unsigned part_stride) {
    unsigned t = blockIdx.z;
    ad_attend<NV4>(q + (size_t)t * q_stride, K, V, sel + (size_t)t * sel_stride, meta + (size_t)t * meta_stride,
        part + (size_t)t * part_stride, nh, nkv, hd, gsz, kb, chunk, scale, rb);
}

extern "C" __global__ void __launch_bounds__(128) k_attn_attend_rows(const float *q, const unsigned short *K, const unsigned short *V,
    const unsigned *sel, const unsigned *meta, float *part, unsigned nh, unsigned nkv, unsigned hd, unsigned gsz,
    unsigned kb, unsigned chunk, float scale, unsigned q_stride, unsigned meta_stride, unsigned sel_stride,
    unsigned part_stride) {
    ad_attend_rows<false>(q, K, V, sel, meta, part, nh, nkv, hd, gsz, kb, chunk, scale, 0, q_stride, meta_stride, sel_stride, part_stride);
}

extern "C" __global__ void __launch_bounds__(128) k_attn_attend4_rows(const float *q, const unsigned char *K, const unsigned char *V,
    const unsigned *sel, const unsigned *meta, float *part, unsigned nh, unsigned nkv, unsigned hd, unsigned gsz,
    unsigned kb, unsigned chunk, float scale, unsigned rb, unsigned q_stride, unsigned meta_stride, unsigned sel_stride,
    unsigned part_stride) {
    ad_attend_rows<true>(q, K, V, sel, meta, part, nh, nkv, hd, gsz, kb, chunk, scale, rb, q_stride, meta_stride, sel_stride, part_stride);
}

extern "C" __global__ void k_attn_combine_rows(const float *part, const float *proj, float *out, unsigned splits,
    unsigned hd, unsigned part_stride, unsigned proj_stride, unsigned out_stride) {
    unsigned h = blockIdx.x, t = blockIdx.z;
    const float *p = part + (size_t)t * part_stride + (size_t)h * splits * (hd + 2);
    const float *g = proj + (size_t)t * proj_stride + h * 2 * hd + hd;
    float M = ad_combine_max(p, splits, hd);
    for (unsigned i = threadIdx.x; i < hd; i += blockDim.x)
        out[(size_t)t * out_stride + h * hd + i] = ad_combine_value(p, g[i], splits, hd, i, M);
}

// ---- decode attention over NVFP4 K/V and FP8 index keys (attn_dev.zig: nv4, f8) ----
// ---- decode attention over NVFP4/int8 K/V and FP8 index keys (attn_dev.zig) ----

// flags: 1 NVFP4 K/V (rb bytes a head row), 2 FP8 group keys, 4 int8 K/V (4|2 with FP8 keys).
extern "C" __global__ void __launch_bounds__(256) k_attn_prepq(float *proj, float *q, void *K, void *V, void *groups,
    float *tail, unsigned *stage, const unsigned *meta, const float *norms, unsigned nh, unsigned nkv, unsigned hd,
    unsigned rot, unsigned ih, unsigned D, unsigned gsz, float eps, unsigned rb, unsigned flags) {
    if (flags & 4) {
        if (flags & 2) ad_prep<false, true, true>(proj, q, K, V, groups, tail, stage, meta, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb);
        else ad_prep<false, false, true>(proj, q, K, V, groups, tail, stage, meta, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb);
    } else if (flags == 1) ad_prep<true, false>(proj, q, K, V, groups, tail, stage, meta, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb);
    else if (flags == 2) ad_prep<false, true>(proj, q, K, V, groups, tail, stage, meta, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb);
    else ad_prep<true, true>(proj, q, K, V, groups, tail, stage, meta, norms, nh, nkv, hd, rot, ih, D, gsz, eps, rb);
}

extern "C" __global__ void k_attn_score8(const unsigned char *groups, const float *iq, const unsigned *meta,
    float *scores, unsigned ih, unsigned D, unsigned gsz, unsigned kb, float inv_sqrt_d) {
    ad_score<true>(groups, iq, meta, scores, ih, D, gsz, kb, inv_sqrt_d);
}

extern "C" __global__ void __launch_bounds__(128) k_attn_attend4(const float *q, const unsigned char *K, const unsigned char *V,
    const unsigned *sel, const unsigned *meta, float *part, unsigned nh, unsigned nkv, unsigned hd, unsigned gsz,
    unsigned kb, unsigned chunk, float scale, unsigned rb) {
    ad_attend<true>(q, K, V, sel, meta, part, nh, nkv, hd, gsz, kb, chunk, scale, rb);
}

extern "C" __global__ void __launch_bounds__(128) k_attn_attend8(const float *q, const unsigned char *K, const unsigned char *V,
    const unsigned *sel, const unsigned *meta, float *part, unsigned nh, unsigned nkv, unsigned hd, unsigned gsz,
    unsigned kb, unsigned chunk, float scale, unsigned rb) {
    ad_attend<false, true>(q, K, V, sel, meta, part, nh, nkv, hd, gsz, kb, chunk, scale, rb);
}

// f32 keys of D (a block each) into FP8 rows of D+4 bytes, as the prep writes them.
extern "C" __global__ void __launch_bounds__(128) k_attn_key8(const float *src, unsigned char *dst, unsigned D) {
    ad_fp8_row(src + (size_t)blockIdx.x * D, D, dst + (size_t)blockIdx.x * (D + 4));
}

// The NVFP4 encoder alone (tests): n_rows rows of n values.
extern "C" __global__ void __launch_bounds__(128) k_nv4_rows(const float *src, unsigned char *dst, unsigned n) {
    ad_nv4_row(src + (size_t)blockIdx.x * n, n, dst + (size_t)blockIdx.x * (n / 2 + n / 16 + 4));
}

// Decode n_rows NVFP4 head rows (hd values each, rowBytes = hd/2 + hd/16 + 4) directly to FP16 or BF16.
extern "C" __global__ void __launch_bounds__(256) k_nv4_to_16(const unsigned char *src, unsigned short *dst,
                                                              unsigned long long n_rows, unsigned hd, unsigned to_f16) {
    unsigned long long idx = (unsigned long long)blockIdx.x * blockDim.x + threadIdx.x;
    unsigned half_hd = hd >> 1;
    if (idx >= n_rows * half_hd) return;
    unsigned long long r = idx / half_hd;
    unsigned j = (unsigned)(idx - r * half_hd);
    unsigned rb = half_hd + (hd >> 4) + 4;
    const unsigned char *row = src + r * rb;
    const unsigned char *gp = row + half_hd + (hd >> 4);
    unsigned gu = (unsigned)gp[0] | ((unsigned)gp[1] << 8) | ((unsigned)gp[2] << 16) | ((unsigned)gp[3] << 24);
    float sc = ad_e4m3f(row[half_hd + (j >> 3)]) * __uint_as_float(gu);
    unsigned b = row[j];
    float v0 = ad_e2m1f(b & 0xFu) * sc;
    float v1 = ad_e2m1f(b >> 4) * sc;
    unsigned short *o = dst + r * hd + j * 2;
    if (to_f16) {
        unsigned short h0 = __half_as_ushort(__float2half_rn(fminf(fmaxf(v0, -65504.f), 65504.f)));
        unsigned short h1 = __half_as_ushort(__float2half_rn(fminf(fmaxf(v1, -65504.f), 65504.f)));
        *(unsigned *)o = (unsigned)h0 | ((unsigned)h1 << 16);
    } else {
        *(unsigned *)o = (unsigned)ad_bf16(v0) | ((unsigned)ad_bf16(v1) << 16);
    }
}

// The int8 encoder alone (tests): n_rows rows of n values.
extern "C" __global__ void __launch_bounds__(128) k_i8_rows(const float *src, unsigned char *dst, unsigned n) {
    ad_i8_row(src + (size_t)blockIdx.x * n, n, dst + (size_t)blockIdx.x * (n + n / 32 * 4));
}
