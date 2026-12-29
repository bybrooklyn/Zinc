// Attention for one word.
// ===== Decode attention core on the GPU (src/engine/attention/sparse/attn_dev.zig) =====
// Norms, rope and the indexer use _rn ops in the CPU's order, so the index keys, scores
// and selected groups match attn.zig bit for bit. meta: [0] n_tok (u32), [4..] cos, sin
// (this token), cos2, sin2 (the open group's first token), rot/2 floats each.

__device__ __forceinline__ unsigned short ad_bf16(float f) {
    unsigned b = __float_as_uint(f);
    return (unsigned short)((b + 0x7fffu + ((b >> 16) & 1u)) >> 16);
}

__device__ __forceinline__ float ad_f32(unsigned short b) { return __uint_as_float((unsigned)b << 16); }

// y = rmsNorm(x, w), then y[0..rot) rotated (math.rmsNorm, math.rotate); y in shared memory.
__device__ void ad_norm_rope(const float *x, const float *w, float *y, unsigned n, unsigned rot, float eps,
                             const float *cs, const float *sn) {
    __shared__ float inv;
    for (unsigned i = threadIdx.x; i < n; i += blockDim.x) y[i] = x[i];
    __syncthreads();
    if (threadIdx.x == 0) {
        float ss = 0.f;
        for (unsigned i = 0; i < n; i++) ss = __fadd_rn(ss, __fmul_rn(y[i], y[i]));
        inv = __fdiv_rn(1.f, __fsqrt_rn(__fadd_rn(__fdiv_rn(ss, (float)n), eps)));
    }
    __syncthreads();
    for (unsigned i = threadIdx.x; i < n; i += blockDim.x) y[i] = __fmul_rn(__fmul_rn(y[i], inv), w[i]);
    __syncthreads();
    unsigned half = rot / 2;
    for (unsigned i = threadIdx.x; i < half; i += blockDim.x) {
        float a = y[i], b = y[i + half];
        y[i] = __fsub_rn(__fmul_rn(a, cs[i]), __fmul_rn(b, sn[i]));
        y[i + half] = __fadd_rn(__fmul_rn(b, cs[i]), __fmul_rn(a, sn[i]));
    }
    __syncthreads();
}

// NVFP4 K/V and FP8 index keys (src/engine/kv_cache/nvfp4.zig, fp8.zig), encoded to the bit: rintf and
// the _rn ops round as the CPU does. An NVFP4 head row: hd/2 code bytes, hd/16 E4M3 block
// scales, the f32 row scale g. An FP8 key: D E4M3 bytes, the f32 scale.
__device__ unsigned ad_e4m3(float x) {
    if (isnan(x)) return 0x7F;
    unsigned s = signbit(x) ? 0x80 : 0;
    float a = fabsf(x);
    if (a >= 448.f) return s | 0x7E;
    if (a < 0x1p-6f) return s | (unsigned)rintf(a * 512.f);
    int e = (int)(__float_as_uint(a) >> 23) - 127;
    return s | (unsigned)((e + 6) * 8 + (int)rintf(a * __uint_as_float((unsigned)(130 - e) << 23)));
}

__device__ __forceinline__ float ad_e4m3f(unsigned b) {
    unsigned e = (b >> 3) & 15u, m = b & 7u;
    unsigned u = e == 0u ? __float_as_uint((float)m * 0x1p-9f)
               : (e == 15u && m == 7u) ? 0x7fc00000u
               : (((e + 120u) << 23) | (m << 20));
    return __uint_as_float(u | ((b & 0x80u) << 24));
}

__device__ __forceinline__ unsigned ad_e2m1(float x) {
    if (isnan(x)) return 0;
    float a = fabsf(x);
    unsigned m = a <= 0.25f ? 0 : a < 0.75f ? 1 : a <= 1.25f ? 2 : a < 1.75f ? 3 : a <= 2.5f ? 4 : a < 3.5f ? 5 : a <= 5.f ? 6 : 7;
    return (signbit(x) ? 8 : 0) | m;
}

// E2M1 to f32 by its bits: exponent e (bias 1), mantissa bit, sign.
__device__ __forceinline__ float ad_e2m1f(unsigned c) {
    unsigned e = (c >> 1) & 3, mb = c & 1;
    unsigned b = e ? (e + 126) << 23 | mb << 22 : mb * (126u << 23);
    return __uint_as_float(b | (c & 8) << 28);
}

__device__ __forceinline__ void ad_put32(unsigned char *p, float f) {
    unsigned u = __float_as_uint(f);
    for (int k = 0; k < 4; k++) p[k] = (unsigned char)(u >> 8 * k);
}

// nvfp4.encodeRow of x[0..n) into out, a thread a 16-value block. The whole block calls it.
__device__ __noinline__ void ad_nv4_row(const float *x, unsigned n, unsigned char *out) {
    __shared__ float sg;
    if (threadIdx.x == 0) {
        float m = 0.f;
        for (unsigned i = 0; i < n; i++)
            if (isfinite(x[i])) m = fmaxf(m, fabsf(x[i]));
        sg = __fdiv_rn(m, 2688.f);
        ad_put32(out + n / 2 + n / 16, sg);
    }
    __syncthreads();
    float g = sg;
    for (unsigned b = threadIdx.x; b < n / 16; b += blockDim.x) {
        const float *xs = x + b * 16;
        float bm = 0.f;
        for (unsigned i = 0; i < 16; i++)
            if (!isnan(xs[i])) bm = fmaxf(bm, fabsf(xs[i]));
        unsigned sb = g > 0.f ? ad_e4m3(__fdiv_rn(bm, __fmul_rn(6.f, g))) : 0;
        float ds = __fmul_rn(ad_e4m3f(sb), g);
        for (unsigned j = 0; j < 8; j++) {
            unsigned lo = ds > 0.f ? ad_e2m1(__fdiv_rn(xs[2 * j], ds)) : 0;
            unsigned hi = ds > 0.f ? ad_e2m1(__fdiv_rn(xs[2 * j + 1], ds)) : 0;
            out[b * 8 + j] = (unsigned char)(lo | hi << 4);
        }
        out[n / 2 + b] = (unsigned char)sb;
    }
    __syncthreads();
}

// int8kv.encodeRow of x[0..n) into out (src/engine/kv_cache/int8kv.zig): codes, then one f32 scale
// per 32 values. The whole block calls it.
__device__ __noinline__ void ad_i8_row(const float *x, unsigned n, unsigned char *out) {
    __shared__ float ss[8]; // n/32 groups, n <= 256
    if (threadIdx.x == 0) {
        for (unsigned g = 0; g < n / 32; g++) {
            float m = 0.f;
            for (unsigned i = 0; i < 32; i++)
                if (isfinite(x[g * 32 + i])) m = fmaxf(m, fabsf(x[g * 32 + i]));
            ss[g] = __fdiv_rn(m, 127.f);
            unsigned u = __float_as_uint(ss[g]);
            for (int k = 0; k < 4; k++) out[n + g * 4 + k] = (unsigned char)(u >> 8 * k);
        }
    }
    __syncthreads();
    for (unsigned i = threadIdx.x; i < n; i += blockDim.x) {
        float s = ss[i / 32];
        int c = 0;
        if (!isnan(x[i]) && s > 0.f) {
            float q = rintf(__fdiv_rn(x[i], s));
            c = (int)fminf(fmaxf(q, -127.f), 127.f);
        }
        out[i] = (unsigned char)(c & 0xff);
    }
    __syncthreads();
}

// fp8.encodeRow of x[0..n) into out (n codes, the scale amax/448). The whole block calls it.
__device__ __noinline__ void ad_fp8_row(const float *x, unsigned n, unsigned char *out) {
    __shared__ float ss;
    if (threadIdx.x == 0) {
        float m = 0.f;
        for (unsigned i = 0; i < n; i++)
            if (isfinite(x[i])) m = fmaxf(m, fabsf(x[i]));
        ss = __fdiv_rn(m, 448.f);
        ad_put32(out + n, ss);
    }
    __syncthreads();
    float s = ss;
    for (unsigned i = threadIdx.x; i < n; i += blockDim.x) out[i] = (unsigned char)(s > 0.f ? ad_e4m3(__fdiv_rn(x[i], s)) : 0);
    __syncthreads();
}

// One block a head: q heads, k heads (K and V rows into the cache), index queries, then the
// open group (closed into a key when full). proj is [qg 2q_dim | k | v | iq ih*D | ik D];
// norms [q hd | k hd | iq D | ik D]; stage gets [K row | V row | group | tail] for the host.
// NV4: K and V rows in NVFP4 (rb bytes a head); I8: int8 rows (rb bytes a head);
// F8: the mirror's group keys in FP8.
template <bool NV4, bool F8, bool I8 = false>
__device__ void ad_prep(float *proj, float *q, void *K, void *V, void *groups, float *tail, unsigned *stage,
    const unsigned *meta, const float *norms, unsigned nh, unsigned nkv, unsigned hd, unsigned rot, unsigned ih,
    unsigned D, unsigned gsz, float eps, unsigned rb) {
    __shared__ float y[1024];
    unsigned b = blockIdx.x, n_tok = meta[0], pos = n_tok - 1, r2 = rot / 2;
    const float *cs = (const float *)meta + 4, *sn = cs + r2;
    unsigned qd = nh * hd, kvd = nkv * hd;
    float *kp = proj + 2 * qd, *vp = kp + kvd, *iq = vp + kvd;
    if (b < nh) {
        ad_norm_rope(proj + b * 2 * hd, norms, y, hd, rot, eps, cs, sn);
        for (unsigned i = threadIdx.x; i < hd; i += blockDim.x) q[b * hd + i] = y[i];
    } else if (b < nh + nkv) {
        unsigned h = b - nh;
        ad_norm_rope(kp + h * hd, norms + hd, y, hd, rot, eps, cs, sn);
        if (NV4 || I8) {
            size_t ro = ((size_t)pos * nkv + h) * rb;
            unsigned char *kd = (unsigned char *)K + ro, *vd = (unsigned char *)V + ro;
            if (NV4) {
                ad_nv4_row(y, hd, kd);
                ad_nv4_row(vp + h * hd, hd, vd);
            } else {
                ad_i8_row(y, hd, kd);
                ad_i8_row(vp + h * hd, hd, vd);
            }
            unsigned char *ks = (unsigned char *)stage + h * rb, *vs = ks + nkv * rb;
            for (unsigned i = threadIdx.x; i < rb; i += blockDim.x) {
                ks[i] = kd[i];
                vs[i] = vd[i];
            }
        } else {
            unsigned short *ks = (unsigned short *)stage, *vs = ks + kvd, *Kb = (unsigned short *)K, *Vb = (unsigned short *)V;
            for (unsigned i = threadIdx.x; i < hd; i += blockDim.x) {
                unsigned short kb = ad_bf16(y[i]), vb = ad_bf16(vp[h * hd + i]);
                Kb[(size_t)pos * kvd + h * hd + i] = kb;
                Vb[(size_t)pos * kvd + h * hd + i] = vb;
                ks[h * hd + i] = kb;
                vs[h * hd + i] = vb;
            }
        }
    } else if (b < nh + nkv + ih) {
        float *x = iq + (b - nh - nkv) * D;
        ad_norm_rope(x, norms + 2 * hd, y, D, rot, eps, cs, sn);
        for (unsigned i = threadIdx.x; i < D; i += blockDim.x) x[i] = y[i];
    } else {
        const float *ik = iq + ih * D;
        float *sg = (float *)stage + kvd, *st = sg + D;
        for (unsigned i = threadIdx.x; i < D; i += blockDim.x) tail[i] = __fadd_rn(tail[i], ik[i]);
        __syncthreads();
        if (n_tok % gsz == 0) {
            float inv_g = __fdiv_rn(1.f, (float)gsz);
            for (unsigned i = threadIdx.x; i < D; i += blockDim.x) tail[i] = __fmul_rn(tail[i], inv_g);
            __syncthreads();
            ad_norm_rope(tail, norms + 2 * hd + D, y, D, rot, eps, cs + 2 * r2, sn + 2 * r2);
            if (F8) ad_fp8_row(y, D, (unsigned char *)groups + (size_t)(n_tok / gsz - 1) * (D + 4));
            for (unsigned i = threadIdx.x; i < D; i += blockDim.x) {
                if (!F8) ((float *)groups)[(size_t)(n_tok / gsz - 1) * D + i] = y[i];
                sg[i] = y[i];
                tail[i] = 0.f;
            }
            __syncthreads();
        }
        for (unsigned i = threadIdx.x; i < D; i += blockDim.x) st[i] = tail[i];
    }
}

extern "C" __global__ void __launch_bounds__(256) k_attn_prep(float *proj, float *q, unsigned short *K, unsigned short *V,
    float *groups, float *tail, unsigned *stage, const unsigned *meta, const float *norms, unsigned nh, unsigned nkv,
    unsigned hd, unsigned rot, unsigned ih, unsigned D, unsigned gsz, float eps) {
    ad_prep<false, false>(proj, q, K, V, groups, tail, stage, meta, norms, nh, nkv, hd, rot, ih, D, gsz, eps, 0);
}

// Indexer score of each closed group (indexer.scoreGroups' sums); nothing under budget.
// A block takes 64 groups, a thread one (group, head); the keys staged in shared memory
// (rows padded to D+1 floats against bank conflicts). Dynamic shared: 64(D+1) + ih(D+64).
// F8: FP8 keys of D+4 bytes, dequantized as fp8.decodeRow does.
template <bool F8>
__device__ void ad_score(const void *groups, const float *iq, const unsigned *meta, float *scores, unsigned ih,
    unsigned D, unsigned gsz, unsigned kb, float inv_sqrt_d) {
    extern __shared__ float ad_sh[];
    float *sk = ad_sh, *sq = sk + 64 * (D + 1), *sd = sq + ih * D;
    unsigned ng = meta[0] / gsz, g0 = blockIdx.x * 64;
    if (ng <= kb || g0 >= ng) return;
    unsigned rows = min(64u, ng - g0);
    for (unsigned j = threadIdx.x; j < ih * D; j += blockDim.x) sq[j] = iq[j];
    if (F8) {
        if ((D & 3u) == 0u) {
            unsigned d4 = D >> 2;
            for (unsigned j = threadIdx.x; j < rows * d4; j += blockDim.x) {
                unsigned g = j / d4, c = (j % d4) << 2;
                const unsigned char *r = (const unsigned char *)groups + (size_t)(g0 + g) * (D + 4);
                unsigned w = *(const unsigned *)(r + c);
                float sc = *(const float *)(r + D);
                float *dst = sk + g * (D + 1) + c;
                dst[0] = __fmul_rn(ad_e4m3f(w & 255u), sc);
                dst[1] = __fmul_rn(ad_e4m3f((w >> 8) & 255u), sc);
                dst[2] = __fmul_rn(ad_e4m3f((w >> 16) & 255u), sc);
                dst[3] = __fmul_rn(ad_e4m3f((w >> 24) & 255u), sc);
            }
        } else {
            for (unsigned j = threadIdx.x; j < rows * D; j += blockDim.x) {
                const unsigned char *r = (const unsigned char *)groups + (size_t)(g0 + j / D) * (D + 4);
                sk[j / D * (D + 1) + j % D] = __fmul_rn(ad_e4m3f(r[j % D]), *(const float *)(r + D));
            }
        }
    } else {
        for (unsigned j = threadIdx.x; j < rows * D; j += blockDim.x)
            sk[j / D * (D + 1) + j % D] = ((const float *)groups)[(size_t)g0 * D + j];
    }
    __syncthreads();
    unsigned gl = threadIdx.x & 63, h = threadIdx.x >> 6;
    if (gl < rows) {
        const float *q = sq + h * D, *k = sk + gl * (D + 1);
        float d = 0.f;
        for (unsigned i = 0; i < D; i++) d = __fadd_rn(d, __fmul_rn(q[i], k[i]));
        sd[h * 64 + gl] = fmaxf(d, 0.f);
    }
    __syncthreads();
    if (threadIdx.x < rows) {
        float sum = 0.f;
        for (unsigned k = 0; k < ih; k++) sum = __fadd_rn(sum, sd[k * 64 + threadIdx.x]);
        scores[g0 + threadIdx.x] = __fmul_rn(sum, inv_sqrt_d);
    }
}

extern "C" __global__ void k_attn_score(const float *groups, const float *iq, const unsigned *meta,
    float *scores, unsigned ih, unsigned D, unsigned gsz, unsigned kb, float inv_sqrt_d) {
    ad_score<false>(groups, iq, meta, scores, ih, D, gsz, kb, inv_sqrt_d);
}

// Bits that order as the floats do (+0 and -0 as one).
__device__ __forceinline__ unsigned ad_ord(float f) {
    unsigned u = __float_as_uint(f == 0.f ? 0.f : f);
    return (u & 0x80000000u) ? ~u : (u | 0x80000000u);
}

// Exclusive count of flag over the block's threads before this one; *total the whole count.
__device__ unsigned ad_scan(bool flag, unsigned *ws, unsigned *total) {
    unsigned lane = threadIdx.x & 31, w = threadIdx.x >> 5;
    unsigned m = __ballot_sync(0xffffffffu, flag);
    if (lane == 0) ws[w] = __popc(m);
    __syncthreads();
    if (w == 0) {
        unsigned v = lane < (blockDim.x >> 5) ? ws[lane] : 0, x = v;
        for (unsigned o = 1; o < 32; o <<= 1) {
            unsigned t = __shfl_up_sync(0xffffffffu, x, o);
            if (lane >= o) x += t;
        }
        ws[lane] = x - v;
        if (lane == 31) ws[32] = x;
    }
    __syncthreads();
    unsigned r = ws[w] + __popc(m & ((1u << lane) - 1));
    *total = ws[32];
    __syncthreads();
    return r;
}

// The top kb of n scores, ties to the lower position, ascending (math.selectTopK); every
// position when n <= kb. The whole block: radix select of the kb-th score, an ordered pass.
__device__ void ad_topk(const float *scores, unsigned n, unsigned *sel, unsigned kb) {
    __shared__ unsigned hist[256], ws[33], s_need, s_pre;
    unsigned tid = threadIdx.x;
    if (n <= kb) {
        for (unsigned i = tid; i < n; i += blockDim.x) sel[i] = i;
        return;
    }
    unsigned pre = 0, mask = 0, need = kb;
    for (int sh = 24; sh >= 0; sh -= 8) {
        for (unsigned i = tid; i < 256; i += blockDim.x) hist[i] = 0;
        __syncthreads();
        for (unsigned i = tid; i < n; i += blockDim.x) {
            unsigned k = ad_ord(scores[i]);
            if ((k & mask) == pre) atomicAdd(&hist[(k >> sh) & 255], 1);
        }
        __syncthreads();
        if (tid == 0) {
            unsigned cum = 0, d = 255;
            for (; d > 0; d--) {
                if (cum + hist[d] >= need) break;
                cum += hist[d];
            }
            s_need = need - cum;
            s_pre = pre | (d << sh);
        }
        __syncthreads();
        need = s_need;
        pre = s_pre;
        mask |= 255u << sh;
        __syncthreads();
    }
    unsigned out = 0, eq_seen = 0;
    for (unsigned base = 0; base < n; base += blockDim.x) {
        unsigned i = base + tid, k = i < n ? ad_ord(scores[i]) : 0, eq_tot, tk_tot;
        bool gt = i < n && k > pre, eq = i < n && k == pre;
        unsigned er = ad_scan(eq, ws, &eq_tot);
        bool take = gt || (eq && eq_seen + er < need);
        unsigned tr = ad_scan(take, ws, &tk_tot);
        if (take) sel[out + tr] = i;
        out += tk_tot;
        eq_seen += eq_tot;
    }
}

extern "C" __global__ void __launch_bounds__(1024) k_attn_topk(const float *scores, const unsigned *meta, unsigned *sel,
    unsigned gsz, unsigned kb) {
    ad_topk(scores, meta[0] / gsz, sel, kb);
}

// Two levels for long contexts: block b keeps the top kb of scores [b TK_CH, +TK_CH) as
// (score, index) in index order (the last block padded with -inf), then one block picks
// the top kb of those. The order (score down, index up) is total, so the same set.
#define TK_CH 8192u
__device__ void ad_topl(const float *scores, unsigned n, float *cs, unsigned *ci, unsigned kb) {
    unsigned b = blockIdx.x, lo = b * TK_CH;
    if (n <= kb || lo >= n) return;
    unsigned m = min(TK_CH, n - lo);
    float *os = cs + (size_t)b * kb;
    unsigned *oi = ci + (size_t)b * kb;
    if (m > kb) ad_topk(scores + lo, m, oi, kb);
    __syncthreads();
    for (unsigned i = threadIdx.x; i < kb; i += blockDim.x) {
        unsigned p = m > kb ? oi[i] : i;
        bool ok = p < m;
        os[i] = ok ? scores[lo + p] : -INFINITY;
        oi[i] = ok ? lo + p : 0xffffffffu;
    }
}

__device__ void ad_topf(const float *cs, const unsigned *ci, unsigned n, unsigned *sel, unsigned kb) {
    if (n <= kb) {
        for (unsigned i = threadIdx.x; i < n; i += blockDim.x) sel[i] = i;
        return;
    }
    ad_topk(cs, (n + TK_CH - 1) / TK_CH * kb, sel, kb);
    __syncthreads();
    for (unsigned i = threadIdx.x; i < kb; i += blockDim.x) sel[i] = ci[sel[i]];
}

extern "C" __global__ void __launch_bounds__(1024) k_attn_topl(const float *scores, const unsigned *meta, float *cs,
    unsigned *ci, unsigned gsz, unsigned kb) {
    ad_topl(scores, meta[0] / gsz, cs, ci, kb);
}

extern "C" __global__ void __launch_bounds__(1024) k_attn_topf(const float *cs, const unsigned *ci, const unsigned *meta,
    unsigned *sel, unsigned gsz, unsigned kb) {
    ad_topf(cs, ci, meta[0] / gsz, sel, kb);
}

// ad_score's sums, 256 groups a block of 128 threads: a thread takes 2 groups x up to 4
// heads (8 independent chains), the keys through shared memory 16 dims at a time (small
// enough for 4 blocks an SM). D % 4 == 0, D <= 512.
#define S2_C 16
template <bool F8>
__device__ void ad_score2(const void *groups, const float *iq, unsigned ng, float *scores, unsigned ih, unsigned D, float inv) {
    __shared__ float sk[256][S2_C + 1], sq[4 * 512];
    unsigned g0 = blockIdx.x * 256, tid = threadIdx.x;
    if (g0 >= ng) return;
    for (unsigned j = tid; j < ih * D; j += blockDim.x) sq[j] = iq[j];
    float acc[2][4];
#pragma unroll
    for (int i = 0; i < 2; i++)
#pragma unroll
        for (int h = 0; h < 4; h++) acc[i][h] = 0.f;
    for (unsigned d0 = 0; d0 < D; d0 += S2_C) {
        __syncthreads();
        for (unsigned j = tid; j < 256 * (S2_C / 4); j += blockDim.x) { // 4 dims a load
            unsigned r = j / (S2_C / 4), c = j % (S2_C / 4) * 4, g = g0 + r, d = d0 + c;
            float v[4] = {0.f, 0.f, 0.f, 0.f};
            if (g < ng && d < D) {
                if (F8) {
                    const unsigned char *row = (const unsigned char *)groups + (size_t)g * (D + 4);
                    unsigned w = *(const unsigned *)(row + d);
                    float sc = *(const float *)(row + D);
#pragma unroll
                    for (int e = 0; e < 4; e++) v[e] = __fmul_rn(ad_e4m3f((w >> 8 * e) & 255u), sc);
                } else {
                    float4 x = *(const float4 *)((const float *)groups + (size_t)g * D + d);
                    v[0] = x.x, v[1] = x.y, v[2] = x.z, v[3] = x.w;
                }
            }
#pragma unroll
            for (int e = 0; e < 4; e++) sk[r][c + e] = v[e];
        }
        __syncthreads();
        unsigned dn = min((unsigned)S2_C, D - d0);
        for (unsigned c = 0; c < dn; c++) {
            float k0 = sk[tid][c], k1 = sk[tid + 128][c];
#pragma unroll
            for (unsigned h = 0; h < 4; h++)
                if (h < ih) {
                    float q = sq[h * D + d0 + c];
                    acc[0][h] = __fadd_rn(acc[0][h], __fmul_rn(q, k0));
                    acc[1][h] = __fadd_rn(acc[1][h], __fmul_rn(q, k1));
                }
        }
    }
#pragma unroll
    for (unsigned i = 0; i < 2; i++) {
        unsigned g = g0 + tid + 128 * i;
        float sum = 0.f;
#pragma unroll
        for (unsigned h = 0; h < 4; h++)
            if (h < ih) sum = __fadd_rn(sum, fmaxf(acc[i][h], 0.f));
        if (g < ng) scores[g] = __fmul_rn(sum, inv);
    }
}

extern "C" __global__ void __launch_bounds__(128) k_attn_score2(const float *groups, const float *iq, const unsigned *meta,
    float *scores, unsigned ih, unsigned D, unsigned gsz, unsigned kb, float inv) {
    unsigned ng = meta[0] / gsz;
    if (ng > kb) ad_score2<false>(groups, iq, ng, scores, ih, D, inv);
}

extern "C" __global__ void __launch_bounds__(128) k_attn_score2_8(const unsigned char *groups, const float *iq,
    const unsigned *meta, float *scores, unsigned ih, unsigned D, unsigned gsz, unsigned kb, float inv) {
    unsigned ng = meta[0] / gsz;
    if (ng > kb) ad_score2<true>(groups, iq, ng, scores, ih, D, inv);
}

// Online-softmax attention of query head blockIdx.x over visible tokens [y*chunk, +chunk):
// the selected groups' tokens, then the open tail. Writes (max, sum, acc[hd]) to part.
// NV4: rows of NVFP4 (rb bytes a head), dequantized in registers.
// A lane's E values of NVFP4 head row r (code x block scale); returns the row scale g.
__device__ __forceinline__ float ad_nv4_lane(const unsigned char *r, unsigned hd, unsigned lane, unsigned E, bool al, float *f) {
    const unsigned char *sc = r + hd / 2, *gp = sc + hd / 16;
    if (E == 8 && al) { // a lane's 8 values: one u32 of codes, half a block
        unsigned c = *(const unsigned *)(r + lane * 4);
        float s = ad_e4m3f(sc[lane / 2]);
#pragma unroll
        for (unsigned e = 0; e < 8; e++) f[e] = ad_e2m1f(c >> 4 * e) * s;
        return *(const float *)gp;
    }
#pragma unroll
    for (unsigned e = 0; e < 8; e++) {
        unsigned i = lane * E + e;
        f[e] = e < E ? ad_e2m1f(r[i / 2] >> 4 * (i & 1)) * ad_e4m3f(sc[i / 16]) : 0.f;
    }
    return __uint_as_float(gp[0] | gp[1] << 8 | gp[2] << 16 | (unsigned)gp[3] << 24);
}

// A lane's E values of an int8 head row r (hd from the row layout; a group is 32 values,
// so a lane with E = 8 sits in one group): codes, the group's f32 scale folded into g.
__device__ __forceinline__ float ad_i8_lane(const unsigned char *r, unsigned hd, unsigned lane, unsigned E, float *f) {
    unsigned g = (lane * E) / 32;
    const unsigned char *sp = r + hd + g * 4;
    float s = __uint_as_float(sp[0] | sp[1] << 8 | sp[2] << 16 | (unsigned)sp[3] << 24);
#pragma unroll
    for (unsigned e = 0; e < 8; e++) {
        unsigned i = lane * E + e;
        f[e] = e < E ? (float)(signed char)r[i] * s : 0.f;
    }
    return 1.f;
}

template <bool NV4, bool I8 = false>
__device__ ZI void ad_attend(const float *q, const void *K, const void *V, const unsigned *sel, const unsigned *meta,
    float *part, unsigned nh, unsigned nkv, unsigned hd, unsigned gsz, unsigned kb, unsigned chunk, float scale,
    unsigned rb) {
    __shared__ float sm[4], sl[4], sacc[4][256];
    unsigned h = blockIdx.x, s = blockIdx.y, lane = threadIdx.x & 31, w = threadIdx.x >> 5;
    unsigned n_tok = meta[0], ng = n_tok / gsz, ns = min(ng, kb), ts = ng * gsz, nsg = ns * gsz;
    unsigned nvis = nsg + n_tok - ts, kvd = nkv * hd, E = hd / 32, kvh = h / (nh / nkv);
    size_t col = (size_t)kvh * hd + lane * E;
    float qr[8], acc[8], m = -INFINITY, l = 0.f;
#pragma unroll
    for (unsigned e = 0; e < 8; e++) {
        qr[e] = e < E ? q[h * hd + lane * E + e] : 0.f;
        acc[e] = 0.f;
    }
    unsigned j1 = min(nvis, (s + 1) * chunk);
    for (unsigned j = s * chunk + w; j < j1; j += 4) {
        unsigned t = j < nsg ? sel[j / gsz] * gsz + j % gsz : ts + j - nsg;
        float kf[8], vf[8], gk = 1.f, gv = 1.f;
        if (NV4) {
            size_t ro = ((size_t)t * nkv + kvh) * rb;
            gk = ad_nv4_lane((const unsigned char *)K + ro, hd, lane, E, rb % 4 == 0, kf);
            gv = ad_nv4_lane((const unsigned char *)V + ro, hd, lane, E, rb % 4 == 0, vf);
        } else if (I8) {
            size_t ro = ((size_t)t * nkv + kvh) * rb;
            gk = ad_i8_lane((const unsigned char *)K + ro, hd, lane, E, kf);
            gv = ad_i8_lane((const unsigned char *)V + ro, hd, lane, E, vf);
        } else if (E == 8) {
            const unsigned short *kr = (const unsigned short *)K + (size_t)t * kvd + col;
            const unsigned short *vr = (const unsigned short *)V + (size_t)t * kvd + col;
            uint4 a = *(const uint4 *)kr, b = *(const uint4 *)vr;
            unsigned ka[4] = {a.x, a.y, a.z, a.w}, va[4] = {b.x, b.y, b.z, b.w};
#pragma unroll
            for (int e = 0; e < 4; e++) {
                kf[2 * e] = __uint_as_float(ka[e] << 16);
                kf[2 * e + 1] = __uint_as_float(ka[e] & 0xffff0000u);
                vf[2 * e] = __uint_as_float(va[e] << 16);
                vf[2 * e + 1] = __uint_as_float(va[e] & 0xffff0000u);
            }
        } else {
            const unsigned short *kr = (const unsigned short *)K + (size_t)t * kvd + col;
            const unsigned short *vr = (const unsigned short *)V + (size_t)t * kvd + col;
#pragma unroll
            for (unsigned e = 0; e < 8; e++) {
                kf[e] = e < E ? ad_f32(kr[e]) : 0.f;
                vf[e] = e < E ? ad_f32(vr[e]) : 0.f;
            }
        }
        float d = 0.f;
#pragma unroll
        for (unsigned e = 0; e < 8; e++) d += qr[e] * kf[e];
        for (unsigned o = 16; o > 0; o >>= 1) d += __shfl_xor_sync(0xffffffffu, d, o);
        if (NV4 || I8) d *= gk;
        d *= scale;
        float mn = fmaxf(m, d), c = m == -INFINITY ? 0.f : expf(m - mn), p = expf(d - mn);
        l = l * c + p;
        float pv = (NV4 || I8) ? p * gv : p;
#pragma unroll
        for (unsigned e = 0; e < 8; e++) acc[e] = acc[e] * c + pv * vf[e];
        m = mn;
    }
    if (lane == 0) {
        sm[w] = m;
        sl[w] = l;
    }
#pragma unroll
    for (unsigned e = 0; e < 8; e++)
        if (e < E) sacc[w][lane * E + e] = acc[e];
    __syncthreads();
    float M = fmaxf(fmaxf(sm[0], sm[1]), fmaxf(sm[2], sm[3]));
    float *o = part + ((size_t)h * gridDim.y + s) * (hd + 2);
    for (unsigned i = threadIdx.x; i < hd; i += blockDim.x) {
        float a = 0.f;
        for (unsigned k = 0; k < 4; k++)
            if (sl[k] > 0.f) a += sacc[k][i] * expf(sm[k] - M);
        o[2 + i] = a;
    }
    if (threadIdx.x == 0) {
        float L = 0.f;
        for (unsigned k = 0; k < 4; k++)
            if (sl[k] > 0.f) L += sl[k] * expf(sm[k] - M);
        o[0] = M;
        o[1] = L;
    }
}

extern "C" __global__ void __launch_bounds__(128) k_attn_attend(const float *q, const unsigned short *K, const unsigned short *V,
    const unsigned *sel, const unsigned *meta, float *part, unsigned nh, unsigned nkv, unsigned hd, unsigned gsz,
    unsigned kb, unsigned chunk, float scale) {
    ad_attend<false>(q, K, V, sel, meta, part, nh, nkv, hd, gsz, kb, chunk, scale, 0);
}

// K and V in pinned RAM (attn_dev.zig: far): a layer keeps C of its groups in VRAM (group g in slot g % C). One block turns
// the picks into places there: at[i] = its slot, or C + i for one that finds its slot taken by another pick or is young
// enough to be rewritten (a refused guess); from[i] = the group to fetch, ~0 for one that is there. book: tags[C],
// stamps[C], the launch count. The open group goes to place C + kb, and meta2 says so to the attend kernels.
extern "C" __global__ void __launch_bounds__(512) k_attn_near(const unsigned *sel, const unsigned *meta, unsigned *book,
    unsigned *at, unsigned *from, unsigned *meta2, unsigned C, unsigned gsz, unsigned kb, unsigned young) {
    unsigned i = threadIdx.x, n_tok = meta[0], ng = n_tok / gsz, id = book[2 * C] + 1;
    unsigned g = i < kb ? sel[i] : 0, s = g % C;
    bool may = i < kb && g + young < ng, hit = may && book[s] == g;
    if (hit) book[C + s] = id;
    __syncthreads();
    if (i < kb) {
        bool mine = may && !hit && atomicExch(&book[C + s], id) != id;
        if (mine) book[s] = g;
        at[i] = hit || mine ? s : C + i;
        from[i] = hit ? ~0u : g;
    }
    __syncthreads();
    if (i == 0) {
        book[2 * C] = id;
        from[kb] = n_tok % gsz ? ng : ~0u;
        meta2[0] = (C + kb) * gsz + n_tok % gsz;
    }
}

// The groups `from` names, K and V (a block each), from RAM to their places. words: 16-byte words a group (at most 256).
extern "C" __global__ void __launch_bounds__(256) k_attn_fetch(const uint4 *K, const uint4 *V, uint4 *nK, uint4 *nV,
    const unsigned *at, const unsigned *from, unsigned C, unsigned kb, unsigned words) {
    unsigned p = blockIdx.x >> 1, g = from[p], w = threadIdx.x;
    if (g == ~0u || w >= words) return;
    size_t to = (size_t)(p == kb ? C + kb : at[p]) * words + w;
    if (blockIdx.x & 1) nV[to] = V[(size_t)g * words + w];
    else nK[to] = K[(size_t)g * words + w];
}

// Register-only GQA FlashDecoding: block of 4 warps (128 threads) computes QH query heads
// sharing one KV head (grid.x = nh / QH, grid.y = splits). Zero SMEM/barriers in the token
// loop; K and V are loaded and dequantized once per QH heads (QH=2 for BF16, QH=4 for NVFP4/I8).
template <bool NV4, bool I8, unsigned QH>
__device__ ZI void ad_attend_gqa(const float *q, const void *K, const void *V, const unsigned *sel, const unsigned *meta,
    float *part, unsigned nh, unsigned nkv, unsigned hd, unsigned gsz, unsigned kb, unsigned chunk, float scale,
    unsigned rb) {
    __shared__ float sm[QH][4], sl[QH][4], sacc[4][256];
    unsigned h0 = blockIdx.x * QH, s = blockIdx.y, lane = threadIdx.x & 31, w = threadIdx.x >> 5;
    unsigned kvh = h0 / (nh / nkv);
    unsigned n_tok = meta[0], ng = n_tok / gsz, ns = min(ng, kb), ts = ng * gsz, nsg = ns * gsz;
    unsigned nvis = nsg + n_tok - ts, kvd = nkv * hd, E = hd / 32;
    unsigned j0 = s * chunk, j1 = min(nvis, (s + 1) * chunk);
    if (j0 >= j1) {
        if (lane == 0 && w < QH) {
            float *o = part + ((size_t)(h0 + w) * gridDim.y + s) * (hd + 2);
            o[0] = -INFINITY;
            o[1] = 0.f;
        }
        return;
    }
    size_t col = (size_t)kvh * hd + lane * E;
    float qr[QH][8], acc[QH][8], m[QH], l[QH];
#pragma unroll
    for (unsigned qh = 0; qh < QH; qh++) {
        m[qh] = -INFINITY;
        l[qh] = 0.f;
        if (E == 8u) {
            const float *qp = q + (h0 + qh) * 256u + lane * 8u;
            float4 a0 = *(const float4 *)qp, a1 = *(const float4 *)(qp + 4);
            qr[qh][0] = a0.x, qr[qh][1] = a0.y, qr[qh][2] = a0.z, qr[qh][3] = a0.w;
            qr[qh][4] = a1.x, qr[qh][5] = a1.y, qr[qh][6] = a1.z, qr[qh][7] = a1.w;
        } else {
#pragma unroll
            for (unsigned e = 0; e < 8; e++) qr[qh][e] = e < E ? q[(h0 + qh) * hd + lane * E + e] : 0.f;
        }
#pragma unroll
        for (unsigned e = 0; e < 8; e++) acc[qh][e] = 0.f;
    }
    for (unsigned j = j0 + w; j < j1; j += 4u) {
        unsigned t = j < nsg ? sel[j / gsz] * gsz + j % gsz : ts + j - nsg;
        float kv[8], gk = 1.f, gv = 1.f;
        if (NV4) {
            size_t ro = ((size_t)t * nkv + kvh) * rb;
            gk = ad_nv4_lane((const unsigned char *)K + ro, hd, lane, E, rb % 4 == 0, kv);
        } else if (I8) {
            size_t ro = ((size_t)t * nkv + kvh) * rb;
            gk = ad_i8_lane((const unsigned char *)K + ro, hd, lane, E, kv);
        } else if (E == 8u) {
            uint4 a = *(const uint4 *)((const unsigned short *)K + (size_t)t * kvd + col);
            unsigned ka[4] = {a.x, a.y, a.z, a.w};
#pragma unroll
            for (int e = 0; e < 4; e++) {
                kv[2 * e] = __uint_as_float(ka[e] << 16);
                kv[2 * e + 1] = __uint_as_float(ka[e] & 0xffff0000u);
            }
        } else {
            const unsigned short *kr = (const unsigned short *)K + (size_t)t * kvd + col;
#pragma unroll
            for (unsigned e = 0; e < 8; e++) kv[e] = e < E ? ad_f32(kr[e]) : 0.f;
        }
        float c[QH], p[QH];
#pragma unroll
        for (unsigned qh = 0; qh < QH; qh++) {
            float d = 0.f;
#pragma unroll
            for (unsigned e = 0; e < 8; e++) d += qr[qh][e] * kv[e];
            for (unsigned off = 16; off > 0; off >>= 1) d += __shfl_xor_sync(0xffffffffu, d, off);
            if (NV4 || I8) d *= gk;
            d *= scale;
            float mn = fmaxf(m[qh], d);
            c[qh] = m[qh] == -INFINITY ? 0.f : expf(m[qh] - mn);
            p[qh] = expf(d - mn);
            l[qh] = l[qh] * c[qh] + p[qh];
            m[qh] = mn;
        }
        if (NV4) {
            size_t ro = ((size_t)t * nkv + kvh) * rb;
            gv = ad_nv4_lane((const unsigned char *)V + ro, hd, lane, E, rb % 4 == 0, kv);
        } else if (I8) {
            size_t ro = ((size_t)t * nkv + kvh) * rb;
            gv = ad_i8_lane((const unsigned char *)V + ro, hd, lane, E, kv);
        } else if (E == 8u) {
            uint4 b = *(const uint4 *)((const unsigned short *)V + (size_t)t * kvd + col);
            unsigned va[4] = {b.x, b.y, b.z, b.w};
#pragma unroll
            for (int e = 0; e < 4; e++) {
                kv[2 * e] = __uint_as_float(va[e] << 16);
                kv[2 * e + 1] = __uint_as_float(va[e] & 0xffff0000u);
            }
        } else {
            const unsigned short *vr = (const unsigned short *)V + (size_t)t * kvd + col;
#pragma unroll
            for (unsigned e = 0; e < 8; e++) kv[e] = e < E ? ad_f32(vr[e]) : 0.f;
        }
#pragma unroll
        for (unsigned qh = 0; qh < QH; qh++) {
            float pv = (NV4 || I8) ? p[qh] * gv : p[qh];
            float cq = c[qh];
#pragma unroll
            for (unsigned e = 0; e < 8; e++) acc[qh][e] = acc[qh][e] * cq + pv * kv[e];
        }
    }
    if (lane == 0) {
#pragma unroll
        for (unsigned qh = 0; qh < QH; qh++) {
            sm[qh][w] = m[qh];
            sl[qh][w] = l[qh];
        }
    }
#pragma unroll
    for (unsigned qh = 0; qh < QH; qh++) {
        __syncthreads();
        if (E == 8u) {
            *(float4 *)(sacc[w] + lane * 8u) = make_float4(acc[qh][0], acc[qh][1], acc[qh][2], acc[qh][3]);
            *(float4 *)(sacc[w] + lane * 8u + 4) = make_float4(acc[qh][4], acc[qh][5], acc[qh][6], acc[qh][7]);
        } else {
#pragma unroll
            for (unsigned e = 0; e < 8; e++)
                if (e < E) sacc[w][lane * E + e] = acc[qh][e];
        }
        __syncthreads();
        float M = fmaxf(fmaxf(sm[qh][0], sm[qh][1]), fmaxf(sm[qh][2], sm[qh][3]));
        float *o = part + ((size_t)(h0 + qh) * gridDim.y + s) * (hd + 2);
        for (unsigned i = threadIdx.x; i < hd; i += 128u) {
            float a = 0.f;
#pragma unroll
            for (unsigned k = 0; k < 4; k++)
                if (sl[qh][k] > 0.f) a += sacc[k][i] * expf(sm[qh][k] - M);
            o[2 + i] = a;
        }
        if (threadIdx.x == 0) {
            float L = 0.f;
#pragma unroll
            for (unsigned k = 0; k < 4; k++)
                if (sl[qh][k] > 0.f) L += sl[qh][k] * expf(sm[qh][k] - M);
            o[0] = M;
            o[1] = L;
        }
    }
}

extern "C" __global__ void __launch_bounds__(128) k_attn_attend_gqa(const float *q, const unsigned short *K,
    const unsigned short *V, const unsigned *sel, const unsigned *meta, float *part, unsigned nh, unsigned nkv,
    unsigned hd, unsigned gsz, unsigned kb, unsigned chunk, float scale) {
    ad_attend_gqa<false, false, 2>(q, K, V, sel, meta, part, nh, nkv, hd, gsz, kb, chunk, scale, 0);
}

extern "C" __global__ void __launch_bounds__(128) k_attn_attend4_gqa(const float *q, const unsigned char *K,
    const unsigned char *V, const unsigned *sel, const unsigned *meta, float *part, unsigned nh, unsigned nkv,
    unsigned hd, unsigned gsz, unsigned kb, unsigned chunk, float scale, unsigned rb) {
    ad_attend_gqa<true, false, 4>(q, K, V, sel, meta, part, nh, nkv, hd, gsz, kb, chunk, scale, rb);
}

extern "C" __global__ void __launch_bounds__(128) k_attn_attend8_gqa(const float *q, const unsigned char *K,
    const unsigned char *V, const unsigned *sel, const unsigned *meta, float *part, unsigned nh, unsigned nkv,
    unsigned hd, unsigned gsz, unsigned kb, unsigned chunk, float scale, unsigned rb) {
    ad_attend_gqa<false, true, 4>(q, K, V, sel, meta, part, nh, nkv, hd, gsz, kb, chunk, scale, rb);
}
