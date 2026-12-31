// Decode's routing and fused kernels: a norm or an activation and its int8 copy in one launch.
// As matvec.cu.

// ---- moe.route: weights exp(l - max) as the CPU has them, computed in f64 and rounded once.
// No doubles here: two floats (h + l, |l| at most half an ulp of h) carry about 45 bits.
struct rt_dd {
    float h, l;
};
static inline rt_dd rt_norm(float a, float b) { // |a| >= |b|
    float s = a + b;
    return { s, b - (s - a) };
}
static inline rt_dd rt_add(rt_dd a, rt_dd b) { // |a| >= |b|
    float s = a.h + b.h;
    float e = b.h - (s - a.h);
    return rt_norm(s, e + (a.l + b.l));
}
static inline rt_dd rt_mul(rt_dd a, rt_dd b) {
    float p = a.h * b.h;
    float e = fma(a.h, b.h, -p);
    return rt_norm(p, e + (a.h * b.l + a.l * b.h));
}
#define RT_F(bits) as_type<float>(uint(bits))
// exp(x) for x <= 0 (0 below the smallest normal float)
static inline float rt_exp(float x) {
    if (!(x > -87.33f)) return x != x ? x : 0.f;
    float k = rint(x * RT_F(0x3fb8aa3b));
    // x - k ln2, ln2 in three parts: the first times k is exact, and so is the difference
    float r0 = x - k * RT_F(0x3f317200);
    float p = k * RT_F(0x35bfbe8e);
    float pe = fma(k, RT_F(0x35bfbe8e), -p);
    float s = r0 - p;
    float bb = s - r0;
    float se = (r0 - (s - bb)) + (-p - bb);
    rt_dd r = rt_norm(s, se - pe - k * RT_F(0x29779abd));
    // Taylor: the terms from r^7 on in one float, the others in two
    float t = RT_F(0x2f309231);
    t = fma(t, r.h, RT_F(0x310f76c7));
    t = fma(t, r.h, RT_F(0x32d7322b));
    t = fma(t, r.h, RT_F(0x3493f27e));
    t = fma(t, r.h, RT_F(0x3638ef1d));
    t = fma(t, r.h, RT_F(0x37d00d01));
    t = fma(t, r.h, RT_F(0x39500d01));
    rt_dd q = { t, 0.f };
    q = rt_add({ RT_F(0x3ab60b61), RT_F(0xae13e93f) }, rt_mul(r, q));
    q = rt_add({ RT_F(0x3c088889), RT_F(0xafeeeeef) }, rt_mul(r, q));
    q = rt_add({ RT_F(0x3d2aaaab), RT_F(0xb0aaaaab) }, rt_mul(r, q));
    q = rt_add({ RT_F(0x3e2aaaab), RT_F(0xb1aaaaab) }, rt_mul(r, q));
    q = rt_add({ 0.5f, 0.f }, rt_mul(r, q));
    q = rt_add({ 1.f, 0.f }, rt_mul(r, q));
    q = rt_add({ 1.f, 0.f }, rt_mul(r, q));
    return as_type<float>(as_type<int>(q.h) + int(k) * 8388608); // times 2^k
}

// the k largest logits (the lower index on ties), ascending by expert, into table [k, ids..];
// weights over their sum (norm) or over every logit's, summed in the CPU's order. One simdgroup; grid.x = rows, each
// with its own logits, table and weights.
kernel void k_route(device const float *l [[buffer(0)]], constant uint &E [[buffer(1)]], constant uint &k [[buffer(2)]],
                    constant uint &norm [[buffer(3)]], device uint *table [[buffer(4)]], device float *w [[buffer(5)]], IDX) {
    threadgroup uint sel[32];
    threadgroup float ex[32];
    uint lane = tid.x;
    l += size_t(bid.x) * E;
    table += size_t(bid.x) * (1 + k);
    w += size_t(bid.x) * k;
    float mx = -INFINITY;
    for (uint e = lane; e < E; e += 32) mx = fmax(mx, l[e]);
    mx = simd_max(mx);
    for (uint i = 0; i < k; i++) {
        float bv = -INFINITY;
        uint bi = ~0u;
        for (uint e = lane; e < E; e += 32) {
            bool taken = false;
            for (uint j = 0; j < i; j++) taken = taken || sel[j] == e;
            if (!taken && (bi == ~0u || l[e] > bv)) bv = l[e], bi = e;
        }
        for (ushort o = 16; o > 0; o >>= 1) {
            float ov = simd_shuffle_xor(bv, o);
            uint oi = simd_shuffle_xor(bi, o);
            if (oi != ~0u && (bi == ~0u || ov > bv || (ov == bv && oi < bi))) bv = ov, bi = oi;
        }
        if (lane == 0) sel[i] = bi;
        simdgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (lane == 0)
        for (uint i = 1; i < k; i++)
            for (uint j = i; j > 0 && sel[j - 1] > sel[j]; j--) {
                uint t = sel[j];
                sel[j] = sel[j - 1];
                sel[j - 1] = t;
            }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    float d = 0.f; // lane 0's
    if (!norm)
        for (uint base = 0; base < E; base += 32) {
            ex[lane] = base + lane < E ? rt_exp(l[base + lane] - mx) : 0.f;
            simdgroup_barrier(mem_flags::mem_threadgroup);
            if (lane == 0)
                for (uint i = 0; i < 32 && base + i < E; i++) d += ex[i];
            simdgroup_barrier(mem_flags::mem_threadgroup);
        }
    ex[lane] = lane < k ? rt_exp(l[sel[lane]] - mx) : 0.f;
    simdgroup_barrier(mem_flags::mem_threadgroup);
    if (lane != 0) return;
    if (norm)
        for (uint i = 0; i < k; i++) d += ex[i];
    table[0] = k;
    for (uint i = 0; i < k; i++) table[1 + i] = sel[i], w[i] = ex[i] / d;
}

// ---- a group's RMS norm with its int8 copy (group a multiple of 64) ----

// g * inv * ww over the group: each simdgroup takes 64 values at a time
static inline void fq_norm(device const float *g, device const float *ww, device float *out, device char *xq, device float *xs,
                           size_t o, uint group, float inv, uint t, uint n) {
    uint lane = t & 31;
    for (uint c = t >> 5; c * 64 < group; c += n >> 5) {
        uint i0 = c * 64 + lane, i1 = i0 + 32;
        put64q(out, xq, xs, o + c * 64, lane, g[i0] * inv * ww[i0], g[i1] * inv * ww[i1]);
    }
}

// k_group_rms then k_quant_x in one launch, a threadgroup a group (`fast`, CUDA's other order of
// the same sum, changes nothing here)
kernel void k_group_rms_q(device const float *x [[buffer(0)]], device const float *w [[buffer(1)]], device float *out [[buffer(2)]],
                          device char *xq [[buffer(3)]], device float *xs [[buffer(4)]], constant uint &group [[buffer(5)]],
                          constant float &eps [[buffer(6)]], constant uint &wmod [[buffer(7)]], constant uint &fast [[buffer(8)]], IDX) {
    threadgroup float part[32];
    size_t o = size_t(bid.x) * group;
    device const float *g = x + o;
    float ss = 0.f;
    for (uint i = tid.x; i < group; i += bdim.x) ss += g[i] * g[i];
    float inv = rsqrt(block_sum(ss, part, tid.x, bdim.x) / group + eps);
    fq_norm(g, w + size_t(bid.x % wmod) * group, out, xq, xs, o, group, inv, tid.x, bdim.x);
}

// k_moe_out (shy given) or k_inject_raw, then k_group_rms_q of the new streams, a threadgroup a
// stream: the end of one block and the next one's norm in one launch
kernel void k_add_rms_q(device float *streams [[buffer(0)]], device const float *y [[buffer(1)]], device const float *shy [[buffer(2)]],
                        device const float *scale [[buffer(3)]], device const float *raw [[buffer(4)]], device const float *w [[buffer(5)]],
                        device float *out [[buffer(6)]], device char *xq [[buffer(7)]], device float *xs [[buffer(8)]],
                        constant uint &group [[buffer(9)]], constant float &eps [[buffer(10)]], constant uint &hc [[buffer(11)]],
                        constant uint &fast [[buffer(12)]], NULLS, IDX) {
    threadgroup float part[32];
    size_t o = size_t(bid.x) * group;
    device float *g = streams + o;
    bool moe = (nulls & (1u << 2)) == 0;
    float f = 2.f * sigm(raw[bid.x] / hc), sg = moe ? sigm(scale[0]) : 0.f, ss = 0.f;
    for (uint i = tid.x; i < group; i += bdim.x) {
        float v = g[i] + f * (moe ? y[i] + sg * shy[i] : y[i]);
        g[i] = v;
        ss += v * v;
    }
    threadgroup_barrier(mem_flags::mem_device); // other threads read g's new values below
    float inv = rsqrt(block_sum(ss, part, tid.x, bdim.x) / group + eps);
    fq_norm(g, w + o, out, xq, xs, o, group, inv, tid.x, bdim.x);
}

// k_rank_act, k_mix (one token) and k_silu_mul, each followed by k_quant_x: a simdgroup 64 values,
// n a multiple of 64
kernel void k_rank_act_q(device float *r [[buffer(0)]], device char *xq [[buffer(1)]], device float *xs [[buffer(2)]],
                         constant uint &n [[buffer(3)]], constant float &inv_hc [[buffer(4)]], IDX) {
    uint b = (bid.x * (bdim.x / 32) + tid.x / 32) * 64, lane = tid.x & 31;
    if (b >= n) return;
    put64q(r, xq, xs, b, lane, siluf(r[b + lane] * inv_hc), siluf(r[b + 32 + lane] * inv_hc));
}

kernel void k_mix_q(device const float *normed [[buffer(0)]], device const float *gate [[buffer(1)]], device float *out [[buffer(2)]],
                    device char *xq [[buffer(3)]], device float *xs [[buffer(4)]], constant uint &H [[buffer(5)]],
                    constant uint &hc [[buffer(6)]], IDX) {
    uint b = (bid.x * (bdim.x / 32) + tid.x / 32) * 64, lane = tid.x & 31;
    if (b >= H) return;
    uint j0 = b + lane, j1 = j0 + 32;
    float s0 = 0.f, s1 = 0.f;
    for (uint k = 0; k < hc; k++) {
        s0 += sigm(gate[k * H + j0]) * normed[k * H + j0];
        s1 += sigm(gate[k * H + j1]) * normed[k * H + j1];
    }
    put64q(out, xq, xs, b, lane, s0 / hc, s1 / hc);
}

kernel void k_silu_mul_q(device float *gt [[buffer(0)]], device const float *u [[buffer(1)]], device char *xq [[buffer(2)]],
                         device float *xs [[buffer(3)]], constant uint &n [[buffer(4)]], IDX) {
    uint b = (bid.x * (bdim.x / 32) + tid.x / 32) * 64, lane = tid.x & 31;
    if (b >= n) return;
    put64q(gt, xq, xs, b, lane, siluf(gt[b + lane]) * u[b + lane], siluf(gt[b + 32 + lane]) * u[b + 32 + lane]);
}

// k_inject_act then k_inject for one token: streams[s][j] += 2 sigmoid(raw[s] / hc) * y[j]
kernel void k_inject_raw(device float *streams [[buffer(0)]], device const float *y [[buffer(1)]], device const float *raw [[buffer(2)]],
                         constant uint &H [[buffer(3)]], constant uint &hc [[buffer(4)]], IDX) {
    uint i = bid.x * bdim.x + tid.x;
    if (i < H * hc) streams[i] += 2.f * sigm(raw[i / H] / hc) * y[i % H];
}

// the end of a MoE block (k_add_scaled_sig then k_inject_raw):
// streams[s][j] += 2 sigmoid(raw[s] / hc) * (y[j] + sigmoid(scale) * shy[j])
kernel void k_moe_out(device float *streams [[buffer(0)]], device const float *y [[buffer(1)]], device const float *shy [[buffer(2)]],
                      device const float *scale [[buffer(3)]], device const float *raw [[buffer(4)]], constant uint &H [[buffer(5)]],
                      constant uint &hc [[buffer(6)]], IDX) {
    uint i = bid.x * bdim.x + tid.x;
    if (i < H * hc) streams[i] += 2.f * sigm(raw[i / H] / hc) * (y[i % H] + sigm(scale[0]) * shy[i % H]);
}

// n floats of src to dst
kernel void k_fetch(device const float *src [[buffer(0)]], device float *dst [[buffer(1)]], constant uint &n [[buffer(2)]], IDX) {
    uint i = bid.x * bdim.x + tid.x;
    if (i < n) dst[i] = src[i];
}
