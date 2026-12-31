// Attention over a chunk of the prompt.
// ---- prefill attention (pf_attn.zig): a chunk's tokens over their selected groups ----

#define PF_T 32 // keys a tile

// Block (token t, KV head g), warp w = query head g * rep + w; lane holds hd / 32 dims.
// Token p0 + t sees its sel row's first min((p0+t+1)/gsz, kb) groups, then the open tail.
// Tiles of 32 visible K and V rows go through shared memory once for the block's heads;
// a warp's 32 partial dots are reduce-scattered so lane j ends with key j's score.
// out = softmax-weighted V times sigmoid(gate). K, V: [cap][nkv*hd] BF16; hd <= 256.
// lane i ends with the sum over lanes of p[i]; a step a template (77 registers, not 90)
template <unsigned O> __device__ __forceinline__ void rsStep(float (&p)[PF_T], unsigned lane) {
    bool hi = lane & O;
#pragma unroll
    for (unsigned i = 0; i < O; i++) {
        float send = hi ? p[i] : p[i + O], keep = hi ? p[i + O] : p[i];
        p[i] = keep + __shfl_xor_sync(0xffffffffu, send, O);
    }
}

__device__ __forceinline__ void rscatter(float (&p)[PF_T], unsigned lane) {
    rsStep<16>(p, lane);
    rsStep<8>(p, lane);
    rsStep<4>(p, lane);
    rsStep<2>(p, lane);
    rsStep<1>(p, lane);
}

// Block (token t, head h): q's norm and rope (attn.prep's, to the bit) and its gate, from
// the projection qg [n][nh][q hd | gate hd]; tab [n][cos rot/2 | sin rot/2].
extern "C" __global__ void __launch_bounds__(256) k_pf_qprep(const float *qg, const float *tab, const float *norm,
    float *q, float *gate, unsigned nh, unsigned hd, unsigned rot, float eps) {
    __shared__ float y[256];
    unsigned t = blockIdx.x, h = blockIdx.y;
    const float *x = qg + ((size_t)t * nh + h) * 2 * hd, *cs = tab + (size_t)t * rot;
    ad_norm_rope(x, norm, y, hd, rot, eps, cs, cs + rot / 2);
    size_t o = ((size_t)t * nh + h) * hd;
    for (unsigned i = threadIdx.x; i < hd; i += blockDim.x) {
        q[o + i] = y[i];
        gate[o + i] = x[hd + i];
    }
}

// An int8 head row for the host (ad_i8_row), and what its codes stand for in BF16 or F16 for the card
// (int8kv.toBf16Row), read back from the row: ad_i8_row only ever writes to the card's memory. The whole block calls it.
__device__ __forceinline__ void pf_i8_row(const float *src, unsigned hd, unsigned short *dst16, unsigned char *dsth, bool to_f16) {
    ad_i8_row(src, hd, dsth);
    for (unsigned i = threadIdx.x; i < hd; i += blockDim.x) {
        const unsigned char *g = dsth + hd + i / 32 * 4;
        float s = __uint_as_float((unsigned)g[0] | (unsigned)g[1] << 8 | (unsigned)g[2] << 16 | (unsigned)g[3] << 24);
        unsigned short b = ad_bf16(__fmul_rn((float)(signed char)dsth[i], s));
        dst16[i] = to_f16 ? __half_as_ushort(__float2half_rn(fminf(fmaxf(ad_f32(b), -65504.f), 65504.f))) : b;
    }
    __syncthreads();
}

// Block (token t, kv head h): K's norm+rope, write K/V directly to device cache (F16/BF16)
// and compact host staging (BF16, NVFP4 or int8), matching attn.chunkPrep + kvUp bit-for-bit.
extern "C" __global__ void __launch_bounds__(256) k_pf_kvprep(const float *kk, const float *vv, const float *tab,
    const float *knorm, unsigned short *Kdev, unsigned short *Vdev, unsigned char *Khost, unsigned char *Vhost,
    unsigned nkv, unsigned hd, unsigned rot, float eps, unsigned flags) {
    __shared__ float y[256];
    __shared__ unsigned char sr[160];
    unsigned t = blockIdx.x, h = blockIdx.y;
    size_t row = (size_t)t * nkv + h;
    const float *kp = kk + row * hd, *vp = vv + row * hd, *cs = tab + (size_t)t * rot;
    ad_norm_rope(kp, knorm, y, hd, rot, eps, cs, cs + rot / 2);
    bool to_f16 = (flags & 1u) != 0;
    bool nv4 = (flags & 2u) != 0;
    unsigned short *kd = Kdev + row * hd, *vd = Vdev + row * hd;
    if (flags & 4u) {
        unsigned rb8 = hd + hd / 8;
        pf_i8_row(y, hd, kd, Khost + row * rb8, to_f16);
        pf_i8_row(vp, hd, vd, Vhost + row * rb8, to_f16);
        return;
    }
    if (!nv4) {
        unsigned short *kh = (unsigned short *)Khost + row * hd, *vh = (unsigned short *)Vhost + row * hd;
        for (unsigned i = threadIdx.x; i < hd; i += blockDim.x) {
            unsigned short kb = ad_bf16(y[i]), vb = ad_bf16(vp[i]);
            kh[i] = kb;
            vh[i] = vb;
            if (to_f16) {
                kd[i] = __half_as_ushort(__float2half_rn(fminf(fmaxf(ad_f32(kb), -65504.f), 65504.f)));
                vd[i] = __half_as_ushort(__float2half_rn(fminf(fmaxf(ad_f32(vb), -65504.f), 65504.f)));
            } else {
                kd[i] = kb;
                vd[i] = vb;
            }
        }
        return;
    }
    unsigned half_hd = hd >> 1, nblk = hd >> 4, rb = half_hd + nblk + 4;
    unsigned char *kh = Khost + row * rb, *vh = Vhost + row * rb;
    auto do_nv4 = [&](const float *src, unsigned short *dst16, unsigned char *dsth) {
        ad_nv4_row(src, hd, sr);
        for (unsigned i = threadIdx.x; i < rb; i += blockDim.x) dsth[i] = sr[i];
        unsigned gu = (unsigned)sr[half_hd + nblk] | ((unsigned)sr[half_hd + nblk + 1] << 8) |
                      ((unsigned)sr[half_hd + nblk + 2] << 16) | ((unsigned)sr[half_hd + nblk + 3] << 24);
        float g = __uint_as_float(gu);
        for (unsigned j = threadIdx.x; j < half_hd; j += blockDim.x) {
            float sc = ad_e4m3f(sr[half_hd + (j >> 3)]) * g;
            unsigned b = sr[j];
            float v0 = ad_e2m1f(b & 0xFu) * sc;
            float v1 = ad_e2m1f(b >> 4) * sc;
            if (to_f16) {
                unsigned short h0 = __half_as_ushort(__float2half_rn(fminf(fmaxf(v0, -65504.f), 65504.f)));
                unsigned short h1 = __half_as_ushort(__float2half_rn(fminf(fmaxf(v1, -65504.f), 65504.f)));
                *(unsigned *)(dst16 + 2 * j) = (unsigned)h0 | ((unsigned)h1 << 16);
            } else {
                *(unsigned *)(dst16 + 2 * j) = (unsigned)ad_bf16(v0) | ((unsigned)ad_bf16(v1) << 16);
            }
        }
        __syncthreads();
    };
    do_nv4(y, kd, kh);
    do_nv4(vp, vd, vh);
}

// Block (token t, idx head h): indexer query norm+rope from b.pi straight into pfs.iq.
extern "C" __global__ void __launch_bounds__(256) k_pf_idxprep(const float *pi, const float *tab, const float *iqnorm,
    float *iq_out, unsigned ih, unsigned D, unsigned rot, float eps) {
    __shared__ float y[256];
    unsigned t = blockIdx.x, h = blockIdx.y;
    size_t o = (size_t)t * (ih + 1) * D + (size_t)h * D;
    const float *cs = tab + (size_t)t * rot;
    ad_norm_rope(pi + o, iqnorm, y, D, rot, eps, cs, cs + rot / 2);
    for (unsigned i = threadIdx.x; i < D; i += blockDim.x) iq_out[o + i] = y[i];
}

// Block g: average gsz tokens of indexer keys starting at t_cur + g*gsz, norm+rope, write into keys_out[g].
extern "C" __global__ void __launch_bounds__(256) k_pf_grp(const float *pi, const float *tab, const float *iknorm,
    float *keys_out, unsigned t_cur, unsigned ih, unsigned D, unsigned rot, unsigned gsz, float eps) {
    __shared__ float sacc[256], y[256];
    unsigned tok0 = t_cur + blockIdx.x * gsz;
    unsigned stride = (ih + 1) * D;
    float inv_g = __fdiv_rn(1.f, (float)gsz);
    for (unsigned i = threadIdx.x; i < D; i += blockDim.x) {
        float acc = 0.f;
        for (unsigned dt = 0; dt < gsz; dt++) acc = __fadd_rn(acc, pi[(size_t)(tok0 + dt) * stride + (size_t)ih * D + i]);
        sacc[i] = __fmul_rn(acc, inv_g);
    }
    __syncthreads();
    const float *cs = tab + (size_t)tok0 * rot;
    ad_norm_rope(sacc, iknorm, y, D, rot, eps, cs, cs + rot / 2);
    float *dst = keys_out + (size_t)blockIdx.x * D;
    for (unsigned i = threadIdx.x; i < D; i += blockDim.x) dst[i] = y[i];
}

// toff: the open tail's rows sit toff past their positions (pf_attn's gathered K/V: the
// chunk's recent rows after the union of its groups; 0 otherwise, wrapping).
extern "C" __global__ void __launch_bounds__(256) k_pf_attend(const float *q, const float *gate,
    const unsigned short *K, const unsigned short *V, const unsigned *sel, float *out, unsigned p0,
    unsigned nh, unsigned nkv, unsigned hd, unsigned gsz, unsigned kb, float scale, unsigned toff) {
    __shared__ uint4 sk[PF_T][33], sv[PF_T][33];
    __shared__ unsigned rows[PF_T];
    unsigned t = blockIdx.x, g = blockIdx.y, w = threadIdx.x >> 5, lane = threadIdx.x & 31;
    unsigned h = g * (nh / nkv) + w, E = hd / 32, kvd = nkv * hd, u = hd / 8;
    unsigned n_tok = p0 + t + 1, ng = n_tok / gsz, ns = min(ng, kb), ts = ng * gsz, nsg = ns * gsz;
    unsigned nvis = nsg + n_tok - ts;
    const unsigned *st = sel + (size_t)t * kb;
    size_t qo = (size_t)t * nh * hd + h * hd + lane * E;
    float qr[8], acc[8], m = -INFINITY, l = 0.f;
#pragma unroll
    for (unsigned e = 0; e < 8; e++) {
        qr[e] = e < E ? q[qo + e] : 0.f;
        acc[e] = 0.f;
    }
    for (unsigned base = 0; base < nvis; base += PF_T) {
        unsigned cnt = min((unsigned)PF_T, nvis - base);
        for (unsigned i = threadIdx.x; i < cnt; i += blockDim.x) {
            unsigned j = base + i;
            rows[i] = j < nsg ? st[j / gsz] * gsz + j % gsz : ts + j - nsg + toff;
        }
        __syncthreads();
        for (unsigned i = threadIdx.x; i < cnt * u; i += blockDim.x) {
            unsigned r = i / u, c = i % u;
            size_t o = (size_t)rows[r] * kvd + g * hd;
            sk[r][c] = ((const uint4 *)(K + o))[c];
            sv[r][c] = ((const uint4 *)(V + o))[c];
        }
        __syncthreads();
        float p[PF_T];
#pragma unroll
        for (unsigned k = 0; k < PF_T; k++) {
            float d = 0.f;
            if (k < cnt) {
                if (E == 8) {
                    uint4 a = sk[k][lane];
                    unsigned ka[4] = {a.x, a.y, a.z, a.w};
#pragma unroll
                    for (int e = 0; e < 4; e++) {
                        d += qr[2 * e] * __uint_as_float(ka[e] << 16);
                        d += qr[2 * e + 1] * __uint_as_float(ka[e] & 0xffff0000u);
                    }
                } else {
                    const unsigned short *kr = (const unsigned short *)sk[k] + lane * E;
#pragma unroll
                    for (unsigned e = 0; e < 8; e++)
                        if (e < E) d += qr[e] * __uint_as_float((unsigned)kr[e] << 16);
                }
            }
            p[k] = d;
        }
        rscatter(p, lane);
        float s = lane < cnt ? p[0] * scale : -INFINITY, mt = s;
        for (unsigned o = 16; o > 0; o >>= 1) mt = fmaxf(mt, __shfl_xor_sync(0xffffffffu, mt, o));
        float mn = fmaxf(m, mt), c = m == -INFINITY ? 0.f : expf(m - mn);
        float pr = lane < cnt ? expf(s - mn) : 0.f, ls = pr;
        for (unsigned o = 16; o > 0; o >>= 1) ls += __shfl_xor_sync(0xffffffffu, ls, o);
        l = l * c + ls;
#pragma unroll
        for (unsigned e = 0; e < 8; e++) acc[e] *= c;
        for (unsigned k = 0; k < cnt; k++) {
            float pk = __shfl_sync(0xffffffffu, pr, k);
            if (E == 8) {
                uint4 b = sv[k][lane];
                unsigned va[4] = {b.x, b.y, b.z, b.w};
#pragma unroll
                for (int e = 0; e < 4; e++) {
                    acc[2 * e] += pk * __uint_as_float(va[e] << 16);
                    acc[2 * e + 1] += pk * __uint_as_float(va[e] & 0xffff0000u);
                }
            } else {
                const unsigned short *vr = (const unsigned short *)sv[k] + lane * E;
#pragma unroll
                for (unsigned e = 0; e < 8; e++)
                    if (e < E) acc[e] += pk * __uint_as_float((unsigned)vr[e] << 16);
            }
        }
        m = mn;
        __syncthreads();
    }
#pragma unroll
    for (unsigned e = 0; e < 8; e++)
        if (e < E) out[qo + e] = acc[e] / l * (1.f / (1.f + expf(-gate[qo + e])));
}

// Indexer scores of a chunk's tokens over their closed groups, indexer.scoreBlock's sums
// (d in order, no fused multiply-add): s[t][g] = sum_h relu(q_th . key_g) * inv for g under
// the tile's last token's count. Tiles over budget only. A block 64 tokens x 64 groups, a
// thread 4 x 4; iq rows of `stride` floats (ih heads of D first), keys [ng][D].
extern "C" __global__ void __launch_bounds__(256) k_pf_score(const float *iq, unsigned stride, const float *keys, float *s, unsigned ld,
    unsigned p0, unsigned n, unsigned gsz, unsigned kb, unsigned ih, unsigned D, float inv) {
    __shared__ float sq[32][65], sk[32][65]; // [d][token], [d][group]
    unsigned t0 = blockIdx.y * 64, g0 = blockIdx.x * 64, tid = threadIdx.x;
    unsigned ng = (p0 + min(n, t0 + 64)) / gsz;
    if (ng <= kb || g0 >= ng) return;
    unsigned tx = tid & 15, ty = tid >> 4; // groups g0 + tx + 16j, tokens t0 + ty + 16i
    float sum[4][4];
#pragma unroll
    for (int i = 0; i < 4; i++)
#pragma unroll
        for (int j = 0; j < 4; j++) sum[i][j] = 0.f;
    for (unsigned h = 0; h < ih; h++) {
        float acc[4][4];
#pragma unroll
        for (int i = 0; i < 4; i++)
#pragma unroll
            for (int j = 0; j < 4; j++) acc[i][j] = 0.f;
        for (unsigned d0 = 0; d0 < D; d0 += 32) {
            for (unsigned i = tid; i < 64 * 32; i += 256) {
                unsigned r = i >> 5, d = i & 31;
                sq[d][r] = t0 + r < n && d0 + d < D ? iq[(size_t)(t0 + r) * stride + h * D + d0 + d] : 0.f;
                sk[d][r] = g0 + r < ng && d0 + d < D ? keys[(size_t)(g0 + r) * D + d0 + d] : 0.f;
            }
            __syncthreads();
            unsigned dn = min(32u, D - d0);
            for (unsigned d = 0; d < dn; d++) {
                float a[4], b[4];
#pragma unroll
                for (int i = 0; i < 4; i++) a[i] = sq[d][ty + 16 * i], b[i] = sk[d][tx + 16 * i];
#pragma unroll
                for (int i = 0; i < 4; i++)
#pragma unroll
                    for (int j = 0; j < 4; j++) acc[i][j] = __fadd_rn(acc[i][j], __fmul_rn(a[i], b[j]));
            }
            __syncthreads();
        }
#pragma unroll
        for (int i = 0; i < 4; i++)
#pragma unroll
            for (int j = 0; j < 4; j++) sum[i][j] = __fadd_rn(sum[i][j], fmaxf(acc[i][j], 0.f));
    }
#pragma unroll
    for (int i = 0; i < 4; i++)
#pragma unroll
        for (int j = 0; j < 4; j++) {
            unsigned t = t0 + ty + 16 * i, g = g0 + tx + 16 * j;
            if (t < n && g < ng) s[(size_t)t * ld + g] = __fmul_rn(sum[i][j], inv);
        }
}

// Each chunk token's groups from k_pf_score's row (block t): k_attn_topk's selection over
// its (p0 + t + 1) / gsz groups, into sel [n][kb].
extern "C" __global__ void __launch_bounds__(1024) k_pf_topk(const float *s, unsigned ld, unsigned *sel, unsigned p0, unsigned gsz, unsigned kb) {
    ad_topk(s + (size_t)blockIdx.x * ld, (p0 + blockIdx.x + 1) / gsz, sel + (size_t)blockIdx.x * kb, kb);
}

// n floats from VRAM to mapped host memory, then *flag = 1 (the host spins on it). One block.
extern "C" __global__ void k_handoff(const float *src, float *dst, unsigned n, volatile unsigned *flag) {
    for (unsigned i = threadIdx.x; i < n; i += blockDim.x) dst[i] = src[i];
    // Each writer fences its payload before lane 0 releases the flag to the host.
    __threadfence_system();
    __syncthreads();
    if (threadIdx.x == 0) *flag = 1;
}

// n floats from mapped host memory to VRAM (an upload with no copy call).
extern "C" __global__ void k_fetch(const float *src, float *dst, unsigned n) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) dst[i] = src[i];
}
