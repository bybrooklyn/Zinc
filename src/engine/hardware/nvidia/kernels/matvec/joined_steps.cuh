// Two or more small steps in one launch.
extern "C" __global__ void k_add(float *y, const float *x, unsigned n) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) y[i] += x[i];
}

// k_gdn_head for dk = dv = 128 in one pass: 512 threads a head, thread (row group rg,
// column j) keeps rows rg*32.. of column j in registers; partial sums meet in shared memory.
extern "C" __global__ void __launch_bounds__(512) k_gdn_head1(float *S_all, const float *q, const float *k, const float *v, const float *z,
                                                              const float *a, const float *b, const float *a_exp, const float *dt_bias,
                                                              const float *normw, float *o_all, unsigned dk, unsigned dv, unsigned rep,
                                                              float eps, unsigned gate_silu) {
    __shared__ float sq[128], sk[128], red[4][128], nrm[4];
    unsigned t = threadIdx.x, lane = t & 31, w = t >> 5, cg = w & 3, rg = w >> 2;
    unsigned h = blockIdx.x, j = cg * 32 + lane;
    if (t < 128) {
        sq[t] = q[(h / rep) * 128 + t];
        sk[t] = k[(h / rep) * 128 + t];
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

// out[o + i] = g[i] * inv * ww[i] over one group and its int8 copy: each warp normalizes 64
// values at a time and writes them, their int8 copy and its scale.
__device__ __forceinline__ void normQ(const float *g, const float *ww, float *out, signed char *xq, float *xs, size_t o, unsigned group, float inv) {
    unsigned lane = threadIdx.x & 31, wp = threadIdx.x >> 5, nw = blockDim.x >> 5;
    for (unsigned c = wp; c * 64 < group; c += nw) {
        unsigned i0 = c * 64 + lane, i1 = i0 + 32;
        float a = g[i0] * inv * ww[i0], b = g[i1] * inv * ww[i1];
        out[o + i0] = a;
        out[o + i1] = b;
        float m = fmaxf(fabsf(a), fabsf(b));
        for (int s = 16; s > 0; s >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, s));
        float iv = m > 0.f ? 127.f / m : 0.f;
        xq[o + i0] = (signed char)__float2int_rn(a * iv);
        xq[o + i1] = (signed char)__float2int_rn(b * iv);
        if (lane == 0) xs[o / 64 + c] = m / 127.f;
    }
}

// k_group_rms then k_quant_x in one launch: 1024 threads a group.
extern "C" __global__ void __launch_bounds__(1024) k_group_rms_q(const float *x, const float *w, float *out, signed char *xq, float *xs,
                                                                 unsigned group, float eps, unsigned wmod, unsigned fast) {
    size_t o = (size_t)blockIdx.x * group;
    const float *g = x + o;
    const float *ww = w + (size_t)(blockIdx.x % wmod) * group;
    if (fast != 0 && group == 2048) {
        unsigned wp = threadIdx.x >> 5, lane = threadIdx.x & 31;
        unsigned i0 = wp * 64 + lane, i1 = i0 + 32;
        float v0 = g[i0], v1 = g[i1];
        float inv = rsqrtf(blockSum(v0 * v0 + v1 * v1) / 2048.f + eps);
        float a = v0 * inv * ww[i0], b = v1 * inv * ww[i1];
        out[o + i0] = a;
        out[o + i1] = b;
        float m = fmaxf(fabsf(a), fabsf(b));
        for (int s = 16; s > 0; s >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, s));
        float iv = m > 0.f ? 127.f / m : 0.f;
        xq[o + i0] = (signed char)__float2int_rn(a * iv);
        xq[o + i1] = (signed char)__float2int_rn(b * iv);
        if (lane == 0) xs[o / 64 + wp] = m / 127.f;
        return;
    }
    float ss = 0.f;
    for (unsigned i = threadIdx.x; i < group; i += blockDim.x) ss += g[i] * g[i];
    normQ(g, ww, out, xq, xs, o, group, rsqrtf(blockSum(ss) / group + eps));
}

// k_moe_out (shy not null) or k_inject_raw, then k_group_rms_q of the new streams (a group
// each, w per stream): the end of one block and the next one's norm in one launch.
extern "C" __global__ void __launch_bounds__(1024) k_add_rms_q(float *streams, const float *y, const float *shy, const float *scale,
                                                               const float *raw, const float *w, float *out, signed char *xq,
                                                               float *xs, unsigned group, float eps, unsigned hc, unsigned fast) {
    size_t o = (size_t)blockIdx.x * group;
    float *g = streams + o;
    float f = 2.f * sigm(raw[blockIdx.x] / hc), sg = shy ? sigm(scale[0]) : 0.f;
    if (fast != 0 && group == 2048) {
        unsigned wp = threadIdx.x >> 5, lane = threadIdx.x & 31;
        unsigned i0 = wp * 64 + lane, i1 = i0 + 32;
        float v0 = g[i0] + f * (shy ? y[i0] + sg * shy[i0] : y[i0]);
        float v1 = g[i1] + f * (shy ? y[i1] + sg * shy[i1] : y[i1]);
        g[i0] = v0;
        g[i1] = v1;
        float inv = rsqrtf(blockSum(v0 * v0 + v1 * v1) / 2048.f + eps);
        const float *ww = w + o;
        float a = v0 * inv * ww[i0], b = v1 * inv * ww[i1];
        out[o + i0] = a;
        out[o + i1] = b;
        float m = fmaxf(fabsf(a), fabsf(b));
        for (int s = 16; s > 0; s >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, s));
        float iv = m > 0.f ? 127.f / m : 0.f;
        xq[o + i0] = (signed char)__float2int_rn(a * iv);
        xq[o + i1] = (signed char)__float2int_rn(b * iv);
        if (lane == 0) xs[o / 64 + wp] = m / 127.f;
        return;
    }
    float ss = 0.f;
    for (unsigned i = threadIdx.x; i < group; i += blockDim.x) {
        float v = g[i] + f * (shy ? y[i] + sg * shy[i] : y[i]);
        g[i] = v;
        ss += v * v;
    }
    float inv = rsqrtf(blockSum(ss) / group + eps); // its barrier: g's new values block-wide
    normQ(g, w + o, out, xq, xs, o, group, inv);
}

// Multi-token prefill fused inject (+ optional MoE scaled shared add) + group RMSNorm + int8 quant.
// grid = (hc * n, 1, 1), block = (1024, 1, 1); inj holds activated 2*sigmoid(raw/hc).
extern "C" __global__ void __launch_bounds__(1024) k_inject_rms_q(float *streams, const float *y, const float *shy, const float *scale,
                                                                  const float *inj, const float *w, float *out, signed char *xq,
                                                                  float *xs, unsigned group, float eps, unsigned hc, unsigned fast) {
    unsigned b = blockIdx.x, t = b / hc, s = b % hc;
    size_t o = (size_t)b * group;
    float *g = streams + o;
    const float *yt = y + (size_t)t * group;
    const float *shyt = shy ? shy + (size_t)t * group : nullptr;
    float f = inj[b], sg = shyt ? sigm(scale[t]) : 0.f;
    if (fast != 0 && group == 2048) {
        unsigned wp = threadIdx.x >> 5, lane = threadIdx.x & 31;
        unsigned i0 = wp * 64 + lane, i1 = i0 + 32;
        float v0 = g[i0] + f * (shyt ? yt[i0] + sg * shyt[i0] : yt[i0]);
        float v1 = g[i1] + f * (shyt ? yt[i1] + sg * shyt[i1] : yt[i1]);
        g[i0] = v0;
        g[i1] = v1;
        float inv = rsqrtf(blockSum(v0 * v0 + v1 * v1) / 2048.f + eps);
        const float *ww = w + (size_t)s * 2048;
        float a = v0 * inv * ww[i0], b2 = v1 * inv * ww[i1];
        out[o + i0] = a;
        out[o + i1] = b2;
        float m = fmaxf(fabsf(a), fabsf(b2));
        for (int sh = 16; sh > 0; sh >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, sh));
        float iv = m > 0.f ? 127.f / m : 0.f;
        xq[o + i0] = (signed char)__float2int_rn(a * iv);
        xq[o + i1] = (signed char)__float2int_rn(b2 * iv);
        if (lane == 0) xs[o / 64 + wp] = m / 127.f;
        return;
    }
    float ss = 0.f;
    for (unsigned i = threadIdx.x; i < group; i += blockDim.x) {
        float v = g[i] + f * (shyt ? yt[i] + sg * shyt[i] : yt[i]);
        g[i] = v;
        ss += v * v;
    }
    float inv = rsqrtf(blockSum(ss) / group + eps);
    normQ(g, w + (size_t)s * group, out, xq, xs, o, group, inv);
}

// One-CTA-per-token fused inject + RMSNorm + int8 quant for hc = 4, group = 2048: reads y/shy once across all 4 streams.
// grid = (n, 1, 1), block = (256, 1, 1).
extern "C" __global__ void __launch_bounds__(256) k_inject_rms_q4(float *streams, const float *y, const float *shy, const float *scale,
                                                                  const float *inj, const float *w, float *out, signed char *xq,
                                                                  float *xs, float eps) {
    __shared__ float part[4][8];
    unsigned t = blockIdx.x;
    unsigned wp = threadIdx.x >> 5, lane = threadIdx.x & 31;
    unsigned b0 = (wp * 2) * 128 + lane * 4;
    unsigned b1 = b0 + 128;
    const float *yt = y + (size_t)t * 2048;
    float4 d0 = *(const float4 *)(yt + b0);
    float4 d1 = *(const float4 *)(yt + b1);
    if (shy) {
        const float *shyt = shy + (size_t)t * 2048;
        float sg = sigm(scale[t]);
        float4 s0 = *(const float4 *)(shyt + b0);
        float4 s1 = *(const float4 *)(shyt + b1);
        d0.x += sg * s0.x; d0.y += sg * s0.y; d0.z += sg * s0.z; d0.w += sg * s0.w;
        d1.x += sg * s1.x; d1.y += sg * s1.y; d1.z += sg * s1.z; d1.w += sg * s1.w;
    }
    const float *in = inj + (size_t)t * 4;
    float4 sv0[4], sv1[4];
#pragma unroll
    for (unsigned s = 0; s < 4; s++) {
        size_t o = ((size_t)t * 4 + s) * 2048;
        float *g = streams + o;
        float f = in[s];
        float4 v0 = *(const float4 *)(g + b0);
        float4 v1 = *(const float4 *)(g + b1);
        v0.x += f * d0.x; v0.y += f * d0.y; v0.z += f * d0.z; v0.w += f * d0.w;
        v1.x += f * d1.x; v1.y += f * d1.y; v1.z += f * d1.z; v1.w += f * d1.w;
        *(float4 *)(g + b0) = v0;
        *(float4 *)(g + b1) = v1;
        sv0[s] = v0;
        sv1[s] = v1;
        float ss = v0.x * v0.x + v0.y * v0.y + v0.z * v0.z + v0.w * v0.w +
                   v1.x * v1.x + v1.y * v1.y + v1.z * v1.z + v1.w * v1.w;
        ss = warpSum(ss);
        if (lane == 0) part[s][wp] = ss;
    }
    __syncthreads();
#pragma unroll
    for (unsigned s = 0; s < 4; s++) {
        size_t o = ((size_t)t * 4 + s) * 2048;
        float tot = part[s][0] + part[s][1] + part[s][2] + part[s][3] +
                    part[s][4] + part[s][5] + part[s][6] + part[s][7];
        float inv = rsqrtf(tot / 2048.f + eps);
        const float *ww = w + (size_t)s * 2048;
        float4 w0 = *(const float4 *)(ww + b0);
        float4 w1 = *(const float4 *)(ww + b1);
        float4 v0 = sv0[s], v1 = sv1[s];
        float4 a0 = make_float4(v0.x * inv * w0.x, v0.y * inv * w0.y, v0.z * inv * w0.z, v0.w * inv * w0.w);
        float4 a1 = make_float4(v1.x * inv * w1.x, v1.y * inv * w1.y, v1.z * inv * w1.z, v1.w * inv * w1.w);
        *(float4 *)(out + o + b0) = a0;
        *(float4 *)(out + o + b1) = a1;
        float m0 = fmaxf(fmaxf(fabsf(a0.x), fabsf(a0.y)), fmaxf(fabsf(a0.z), fabsf(a0.w)));
        float m1 = fmaxf(fmaxf(fabsf(a1.x), fabsf(a1.y)), fmaxf(fabsf(a1.z), fabsf(a1.w)));
#pragma unroll
        for (int sh = 8; sh > 0; sh >>= 1) {
            m0 = fmaxf(m0, __shfl_xor_sync(0xffffffffu, m0, sh));
            m1 = fmaxf(m1, __shfl_xor_sync(0xffffffffu, m1, sh));
        }
        float iv0 = m0 > 0.f ? 127.f / m0 : 0.f;
        float iv1 = m1 > 0.f ? 127.f / m1 : 0.f;
        unsigned q0 = ((unsigned)(signed char)__float2int_rn(a0.x * iv0) & 0xffu) |
                      (((unsigned)(signed char)__float2int_rn(a0.y * iv0) & 0xffu) << 8) |
                      (((unsigned)(signed char)__float2int_rn(a0.z * iv0) & 0xffu) << 16) |
                      (((unsigned)(signed char)__float2int_rn(a0.w * iv0) & 0xffu) << 24);
        unsigned q1 = ((unsigned)(signed char)__float2int_rn(a1.x * iv1) & 0xffu) |
                      (((unsigned)(signed char)__float2int_rn(a1.y * iv1) & 0xffu) << 8) |
                      (((unsigned)(signed char)__float2int_rn(a1.z * iv1) & 0xffu) << 16) |
                      (((unsigned)(signed char)__float2int_rn(a1.w * iv1) & 0xffu) << 24);
        *(unsigned *)(xq + o + b0) = q0;
        *(unsigned *)(xq + o + b1) = q1;
        if ((lane & 15) == 0) {
            xs[(o + b0) / 64] = m0 / 127.f;
            xs[(o + b1) / 64] = m1 / 127.f;
        }
    }
}

// Multi-token fused MoE scaled shared add + stream inject (reads y and shy once across all hc streams).
// grid = ((H * n + 255) / 256, 1, 1), block = (256, 1, 1).
extern "C" __global__ void k_moe_inject_n(float *streams, const float *y, const float *shy, const float *scale,
                                          const float *inj, unsigned H, unsigned hc, unsigned n) {
    unsigned idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= H * n) return;
    unsigned t = idx / H, j = idx - t * H;
    float val = y[idx] + sigm(scale[t]) * shy[idx];
    float *st = streams + (size_t)t * hc * H + j;
    const float *in = inj + (size_t)t * hc;
    for (unsigned s = 0; s < hc; s++) st[(size_t)s * H] += in[s] * val;
}

// Write a, b (values base+lane, base+32+lane of x) and their int8 copy with a scale per 64.
__device__ __forceinline__ void put64q(float *out, signed char *xq, float *xs, unsigned base, unsigned lane, float a, float b) {
    out[base + lane] = a;
    out[base + 32 + lane] = b;
    float m = fmaxf(fabsf(a), fabsf(b));
    for (int s = 16; s > 0; s >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, s));
    float iv = m > 0.f ? 127.f / m : 0.f;
    xq[base + lane] = (signed char)__float2int_rn(a * iv);
    xq[base + 32 + lane] = (signed char)__float2int_rn(b * iv);
    if (lane == 0) xs[base / 64] = m / 127.f;
}

// fused versions of k_rank_act, k_mix (one token) and k_silu_mul, each followed by k_quant_x;
// one warp per 64 values, n a multiple of 64
extern "C" __global__ void k_rank_act_q(float *r, signed char *xq, float *xs, unsigned n, float inv_hc) {
    unsigned g = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32, lane = threadIdx.x & 31;
    if (g * 64 >= n) return;
    unsigned b0 = g * 64;
    put64q(r, xq, xs, b0, lane, siluf(r[b0 + lane] * inv_hc), siluf(r[b0 + 32 + lane] * inv_hc));
}

extern "C" __global__ void k_mix_q(const float *normed, const float *gate, float *out, signed char *xq, float *xs, unsigned H, unsigned hc) {
    unsigned g = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32, lane = threadIdx.x & 31;
    if (g * 64 >= H) return;
    unsigned j0 = g * 64 + lane, j1 = j0 + 32;
    float s0 = 0.f, s1 = 0.f;
    for (unsigned k = 0; k < hc; k++) {
        s0 += sigm(gate[k * H + j0]) * normed[k * H + j0];
        s1 += sigm(gate[k * H + j1]) * normed[k * H + j1];
    }
    put64q(out, xq, xs, g * 64, lane, s0 / hc, s1 / hc);
}

// k_mix then k_quant_x for n tokens (k_mix_q's sums), H a multiple of 64
extern "C" __global__ void k_mix_qn(const float *normed, const float *gate, float *out, signed char *xq, float *xs, unsigned H, unsigned hc, unsigned n) {
    unsigned g = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32, lane = threadIdx.x & 31;
    if (g * 64 >= H * n) return;
    unsigned t = g * 64 / H, j0 = g * 64 % H + lane, j1 = j0 + 32;
    const float *nr = normed + (size_t)t * hc * H, *gt = gate + (size_t)t * hc * H;
    float s0 = 0.f, s1 = 0.f;
    for (unsigned k = 0; k < hc; k++) {
        s0 += sigm(gt[k * H + j0]) * nr[k * H + j0];
        s1 += sigm(gt[k * H + j1]) * nr[k * H + j1];
    }
    put64q(out, xq, xs, g * 64, lane, s0 / hc, s1 / hc);
}
