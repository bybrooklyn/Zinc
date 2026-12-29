// The gated delta rule: decode's fused head (dk = dv = 128) and the kernels over n tokens. As
// matvec.cu.

// one head's decay and beta from its two gates
static inline float2 gd_gates(float a, float b, float a_exp, float dt_bias) {
    float ax = a + dt_bias;
    float sp = ax > 20.f ? ax : log(1.f + exp(ax));
    return float2(exp(-a_exp * sp), sigm(b));
}

// 512 threads a head: thread (row group rg, column j) keeps rows 32 rg.. of column j in
// registers; partial sums meet in shared memory. norms: q (times qscale) and k normalized here
static inline void gd_head1(device float *S_all, device const float *q, device const float *k, device const float *v, device const float *z,
                            float2 dc, device const float *normw, device float *o_all, uint rep, float eps, bool silu, bool norms, float qscale,
                            uint h, uint t, threadgroup float *sq, threadgroup float *sk, threadgroup float *red, threadgroup float *nrm) {
    uint lane = t & 31, w = t >> 5, cg = w & 3, rg = w >> 2, j = cg * 32 + lane;
    if (t < 128) {
        sq[t] = q[(h / rep) * 128 + t];
        sk[t] = k[(h / rep) * 128 + t];
        if (norms) {
            float a2 = simd_sum(sq[t] * sq[t]), b2 = simd_sum(sk[t] * sk[t]);
            if (lane == 0) nrm[w] = a2, nrm[4 + w] = b2;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (norms && t < 128) {
        sq[t] *= qscale * rsqrt(nrm[0] + nrm[1] + nrm[2] + nrm[3] + 1e-6f);
        sk[t] *= rsqrt(nrm[4] + nrm[5] + nrm[6] + nrm[7] + 1e-6f);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    device float *S = S_all + size_t(h) * 128 * 128 + size_t(rg) * 32 * 128 + j;
    float c[32], p = 0.f;
    for (uint r = 0; r < 32; r++) {
        c[r] = S[r * 128] * dc.x;
        p += c[r] * sk[rg * 32 + r];
    }
    red[rg * 128 + j] = p;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float delta = (v[h * 128 + j] - (red[j] + red[128 + j] + red[256 + j] + red[384 + j])) * dc.y;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float o = 0.f;
    for (uint r = 0; r < 32; r++) {
        c[r] += sk[rg * 32 + r] * delta;
        S[r * 128] = c[r];
        o += c[r] * sq[rg * 32 + r];
    }
    red[rg * 128 + j] = o;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (rg == 0) {
        o = red[j] + red[128 + j] + red[256 + j] + red[384 + j];
        float s = simd_sum(o * o);
        if (lane == 0) nrm[cg] = s;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (rg == 0) {
        float inv = rsqrt((nrm[0] + nrm[1] + nrm[2] + nrm[3]) / 128.f + eps), zz = z[h * 128 + j];
        o_all[h * 128 + j] = normw[j] * (o * inv) * (silu ? siluf(zz) : sigm(zz));
    }
}

kernel void k_gdn_head1(device float *S_all [[buffer(0)]], device const float *q [[buffer(1)]], device const float *k [[buffer(2)]],
                        device const float *v [[buffer(3)]], device const float *z [[buffer(4)]], device const float *a [[buffer(5)]],
                        device const float *b [[buffer(6)]], device const float *a_exp [[buffer(7)]], device const float *dt_bias [[buffer(8)]],
                        device const float *normw [[buffer(9)]], device float *o_all [[buffer(10)]], constant uint &dk [[buffer(11)]],
                        constant uint &dv [[buffer(12)]], constant uint &rep [[buffer(13)]], constant float &eps [[buffer(14)]],
                        constant uint &gate_silu [[buffer(15)]], IDX) {
    threadgroup float sq[128];
    threadgroup float sk[128];
    threadgroup float red[512];
    threadgroup float nrm[8];
    uint h = bid.x;
    gd_head1(S_all, q, k, v, z, gd_gates(a[h], b[h], a_exp[h], dt_bias[h]), normw, o_all, rep, eps, gate_silu != 0, false, 1.f, h, tid.x, sq, sk,
             red, nrm);
}

// k_gdn_head1 with the q/k l2 norms (k_l2norm) folded in
kernel void k_gdn_head1n(device float *S_all [[buffer(0)]], device const float *q [[buffer(1)]], device const float *k [[buffer(2)]],
                         device const float *v [[buffer(3)]], device const float *z [[buffer(4)]], device const float *a [[buffer(5)]],
                         device const float *b [[buffer(6)]], device const float *a_exp [[buffer(7)]], device const float *dt_bias [[buffer(8)]],
                         device const float *normw [[buffer(9)]], device float *o_all [[buffer(10)]], constant uint &dk [[buffer(11)]],
                         constant uint &dv [[buffer(12)]], constant uint &rep [[buffer(13)]], constant float &eps [[buffer(14)]],
                         constant uint &gate_silu [[buffer(15)]], constant float &qscale [[buffer(16)]], IDX) {
    threadgroup float sq[128];
    threadgroup float sk[128];
    threadgroup float red[512];
    threadgroup float nrm[8];
    uint h = bid.x;
    gd_head1(S_all, q, k, v, z, gd_gates(a[h], b[h], a_exp[h], dt_bias[h]), normw, o_all, rep, eps, gate_silu != 0, true, qscale, h, tid.x, sq, sk,
             red, nrm);
}

// one channel of k_gdn_conv for K <= 8: its output; its history (hv) and input (in) stay in
// registers for gd_put, the shift
static inline float gd_conv(device const float *raw, device const float *conv, device const float *hist, uint cd, uint K, uint ch,
                            thread float *hv, thread float &in) {
    in = raw[ch];
    float acc = conv[ch * K + K - 1] * in;
    for (uint k = 0; k + 1 < K; k++) {
        hv[k] = hist[k * cd + ch];
        acc += conv[ch * K + k] * hv[k];
    }
    return siluf(acc);
}
static inline void gd_put(device float *hist, uint cd, uint K, uint ch, thread const float *hv, float in) {
    for (uint k = 0; k + 2 < K; k++) hist[k * cd + ch] = hv[k + 1];
    if (K > 1) hist[(K - 2) * cd + ch] = in;
}

// the same with the history in registers
static inline float gd_conv_reg(device const float *conv, uint K, uint ch, thread const float *hv, float in) {
    float acc = conv[ch * K + K - 1] * in;
    for (uint k = 0; k + 1 < K; k++) acc += conv[ch * K + k] * hv[k];
    return siluf(acc);
}
static inline void gd_shift(thread float *hv, uint K, float in) {
    for (uint k = 0; k + 2 < K; k++) hv[k] = hv[k + 1];
    if (K > 1) hv[K - 2] = in;
}

// k_gdn_conv, k_gdn_head1n and k_quant_x of the output in one launch (one token, dk = dv = 128, a
// threadgroup of 256 a v head; z, a, b follow the cd conv inputs in raw). Each of a key head's rep
// groups convolves its q/k channels; the last to have read their history (cnt[kh], zero again
// after) shifts it. Thread t holds two row groups of the state, w/4 and w/4 + 2. xq null: no int8
kernel void k_gdn_conv_head1n(device float *S_all [[buffer(0)]], device const float *raw [[buffer(1)]], device const float *conv [[buffer(2)]],
                              device float *hist [[buffer(3)]], device atomic_uint *cnt [[buffer(4)]], device const float *a_exp [[buffer(5)]],
                              device const float *dt_bias [[buffer(6)]], device const float *normw [[buffer(7)]], device float *o_all [[buffer(8)]],
                              device char *xq [[buffer(9)]], device float *xs [[buffer(10)]], constant uint &cd [[buffer(11)]],
                              constant uint &key_dim [[buffer(12)]], constant uint &K [[buffer(13)]], constant uint &rep [[buffer(14)]],
                              constant float &eps [[buffer(15)]], constant uint &gate_silu [[buffer(16)]], constant float &qscale [[buffer(17)]],
                              NULLS, IDX) {
    threadgroup float sq[128];
    threadgroup float sk[128];
    threadgroup float sv[128];
    threadgroup float red[512];
    threadgroup float dlt[128];
    threadgroup float nrm[8];
    threadgroup uint last[1];
    const uint t = tid.x, lane = t & 31, w = t >> 5, j = t & 127, rg = w >> 2, h = bid.x, kh = h / rep;
    const uint cq = kh * 128 + j, ck = key_dim + cq, cv = 2 * key_dim + h * 128 + j;
    device const float *z = raw + cd, *a = z + gdim.x * 128, *b = a + gdim.x;
    float hq[7], hk[7], hv[7], iq = 0.f, ik = 0.f, iv = 0.f;
    if (t < 128) {
        float qv = gd_conv(raw, conv, hist, cd, K, cq, hq, iq), kv = gd_conv(raw, conv, hist, cd, K, ck, hk, ik);
        sv[j] = gd_conv(raw, conv, hist, cd, K, cv, hv, iv);
        gd_put(hist, cd, K, cv, hv, iv); // the v channels are this group's alone
        float a2 = simd_sum(qv * qv), b2 = simd_sum(kv * kv);
        if (lane == 0) nrm[w] = a2, nrm[4 + w] = b2;
        sq[j] = qv;
        sk[j] = kv;
    }
    // device memory too: this group's reads of the q/k history are done before it counts itself
    threadgroup_barrier(mem_flags::mem_threadgroup | mem_flags::mem_device);
    if (t == 0) last[0] = atomic_fetch_add_explicit(cnt + kh, 1u, memory_order_relaxed) == rep - 1;
    if (t < 128) {
        sq[j] *= qscale * rsqrt(nrm[0] + nrm[1] + nrm[2] + nrm[3] + 1e-6f);
        sk[j] *= rsqrt(nrm[4] + nrm[5] + nrm[6] + nrm[7] + 1e-6f);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup | mem_flags::mem_device);
    const float2 dc = gd_gates(a[h], b[h], a_exp[h], dt_bias[h]);
    // the decayed state stays in registers for the update below
    device float *S0 = S_all + size_t(h) * 128 * 128 + size_t(rg) * 32 * 128 + j, *S1 = S0 + 2 * 32 * 128;
    float c0[32], c1[32], p0 = 0.f, p1 = 0.f;
    for (uint r = 0; r < 32; r++) {
        c0[r] = S0[r * 128] * dc.x;
        c1[r] = S1[r * 128] * dc.x;
        p0 += c0[r] * sk[rg * 32 + r];
        p1 += c1[r] * sk[(rg + 2) * 32 + r];
    }
    red[rg * 128 + j] = p0;
    red[(rg + 2) * 128 + j] = p1;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (t < 128) dlt[j] = (sv[j] - (red[j] + red[128 + j] + red[256 + j] + red[384 + j])) * dc.y;
    if (t < 128 && last[0]) { // every group of this key head has read its q/k history
        gd_put(hist, cd, K, cq, hq, iq);
        gd_put(hist, cd, K, ck, hk, ik);
        if (t == 0) atomic_store_explicit(cnt + kh, 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float o0 = 0.f, o1 = 0.f;
    for (uint r = 0; r < 32; r++) {
        c0[r] += sk[rg * 32 + r] * dlt[j];
        c1[r] += sk[(rg + 2) * 32 + r] * dlt[j];
        S0[r * 128] = c0[r];
        S1[r * 128] = c1[r];
        o0 += c0[r] * sq[rg * 32 + r];
        o1 += c1[r] * sq[(rg + 2) * 32 + r];
    }
    red[rg * 128 + j] = o0;
    red[(rg + 2) * 128 + j] = o1;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float o = 0.f;
    if (t < 128) {
        o = red[j] + red[128 + j] + red[256 + j] + red[384 + j];
        float s = simd_sum(o * o);
        if (lane == 0) nrm[w] = s;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float y = 0.f;
    if (t < 128) {
        float inv = rsqrt((nrm[0] + nrm[1] + nrm[2] + nrm[3]) / 128.f + eps), zz = z[h * 128 + j];
        y = normw[j] * (o * inv) * (gate_silu ? siluf(zz) : sigm(zz));
        o_all[h * 128 + j] = y;
        float m = simd_max(fabs(y));
        if (lane == 0) dlt[w] = m;
    }
    if (nulls & (1u << 9)) return;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (t < 128) { // a scale a 64: two simdgroups each
        float m = fmax(dlt[w & 2], dlt[w | 1]), ivq = m > 0.f ? 127.f / m : 0.f;
        xq[h * 128 + j] = act_round(y * ivq);
        if ((j & 63) == 0) xs[h * 2 + j / 64] = m / 127.f;
    }
}

// Whether a branch of a round begins at this row (gdn_tree.zig's word: a byte a branch)
static inline bool gd_starts(uint row, ulong tree) {
    if (row == 0) return true;
    for (uint i = 0; i < 8; i++)
        if (((tree >> (8 * i)) & 0xff) == row) return true;
    return false;
}

// k_gdn_conv_head1n for n rows one after the other, the state in registers between them: each row's bits are a
// step's. tree all ones: in place. Else the state and history are only read, again at each branch's first row (a
// round's pass: a cut back has nothing to undo). snap is CUDA's and not used here
kernel void k_gdn_conv_head_rowsn(device float *S_all [[buffer(0)]], device const float *raw_all [[buffer(1)]], device const float *conv [[buffer(2)]],
                                  device float *hist [[buffer(3)]], device atomic_uint *cnt [[buffer(4)]], device const float *z_all [[buffer(5)]],
                                  device const float *a_all [[buffer(6)]], device const float *b_all [[buffer(7)]], device const float *a_exp [[buffer(8)]],
                                  device const float *dt_bias [[buffer(9)]], device const float *normw [[buffer(10)]], device float *o_all [[buffer(11)]],
                                  device float *snap [[buffer(12)]], constant uint &K [[buffer(13)]], constant uint &rep [[buffer(14)]],
                                  constant uint &n [[buffer(15)]], constant float &eps [[buffer(16)]], constant uint &gate_silu [[buffer(17)]],
                                  constant float &qscale [[buffer(18)]], constant ulong &tree [[buffer(19)]], IDX) {
    threadgroup float sq[128];
    threadgroup float sk[128];
    threadgroup float sv[128];
    threadgroup float red[512];
    threadgroup float dlt[128];
    threadgroup float nrm[8];
    threadgroup uint last[1];
    const uint t = tid.x, lane = t & 31, w = t >> 5, j = t & 127, rg = w >> 2, h = bid.x, kh = h / rep, nv = gdim.x;
    const uint key_dim = nv / rep * 128, vd = nv * 128, cd = 2 * key_dim + vd;
    const uint cq = kh * 128 + j, ck = key_dim + cq, cv = 2 * key_dim + h * 128 + j;
    const bool inplace = tree == ~0ul;
    device float *S0 = S_all + size_t(h) * 128 * 128 + size_t(rg) * 32 * 128 + j, *S1 = S0 + 2 * 32 * 128;
    float c0[32], c1[32], hq[7], hk[7], hv[7];
    for (uint row = 0; row < n; row++) {
        device const float *raw = raw_all + size_t(row) * cd;
        if (row == 0 || (!inplace && gd_starts(row, tree))) {
            for (uint r = 0; r < 32; r++) {
                c0[r] = S0[r * 128];
                c1[r] = S1[r * 128];
            }
            for (uint k = 0; k + 1 < K && t < 128; k++) {
                hq[k] = hist[k * cd + cq];
                hk[k] = hist[k * cd + ck];
                hv[k] = hist[k * cd + cv];
            }
        }
        if (t < 128) {
            float qv = gd_conv_reg(conv, K, cq, hq, raw[cq]), kv = gd_conv_reg(conv, K, ck, hk, raw[ck]);
            sv[j] = gd_conv_reg(conv, K, cv, hv, raw[cv]);
            float a2 = simd_sum(qv * qv), b2 = simd_sum(kv * kv);
            if (lane == 0) nrm[w] = a2, nrm[4 + w] = b2;
            sq[j] = qv;
            sk[j] = kv;
        }
        // device memory too: this group's reads of the q/k history are done before it counts itself
        threadgroup_barrier(mem_flags::mem_threadgroup | mem_flags::mem_device);
        if (row == 0 && inplace && t == 0) last[0] = atomic_fetch_add_explicit(cnt + kh, 1u, memory_order_relaxed) == rep - 1;
        if (t < 128) {
            sq[j] *= qscale * rsqrt(nrm[0] + nrm[1] + nrm[2] + nrm[3] + 1e-6f);
            sk[j] *= rsqrt(nrm[4] + nrm[5] + nrm[6] + nrm[7] + 1e-6f);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup | mem_flags::mem_device);
        const float2 dc = gd_gates(a_all[size_t(row) * nv + h], b_all[size_t(row) * nv + h], a_exp[h], dt_bias[h]);
        float p0 = 0.f, p1 = 0.f;
        for (uint r = 0; r < 32; r++) {
            c0[r] *= dc.x;
            c1[r] *= dc.x;
            p0 += c0[r] * sk[rg * 32 + r];
            p1 += c1[r] * sk[(rg + 2) * 32 + r];
        }
        red[rg * 128 + j] = p0;
        red[(rg + 2) * 128 + j] = p1;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (t < 128) dlt[j] = (sv[j] - (red[j] + red[128 + j] + red[256 + j] + red[384 + j])) * dc.y;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float o0 = 0.f, o1 = 0.f;
        for (uint r = 0; r < 32; r++) {
            c0[r] += sk[rg * 32 + r] * dlt[j];
            c1[r] += sk[(rg + 2) * 32 + r] * dlt[j];
            o0 += c0[r] * sq[rg * 32 + r];
            o1 += c1[r] * sq[(rg + 2) * 32 + r];
        }
        red[rg * 128 + j] = o0;
        red[(rg + 2) * 128 + j] = o1;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float o = 0.f;
        if (t < 128) {
            o = red[j] + red[128 + j] + red[256 + j] + red[384 + j];
            float s = simd_sum(o * o);
            if (lane == 0) nrm[w] = s;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (t < 128) {
            float inv = rsqrt((nrm[0] + nrm[1] + nrm[2] + nrm[3]) / 128.f + eps), zz = z_all[size_t(row) * vd + h * 128 + j];
            o_all[size_t(row) * vd + h * 128 + j] = normw[j] * (o * inv) * (gate_silu ? siluf(zz) : sigm(zz));
            gd_shift(hq, K, raw[cq]);
            gd_shift(hk, K, raw[ck]);
            gd_shift(hv, K, raw[cv]);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (!inplace) return;
    for (uint r = 0; r < 32; r++) {
        S0[r * 128] = c0[r];
        S1[r * 128] = c1[r];
    }
    if (t >= 128) return;
    for (uint k = 0; k + 1 < K; k++) hist[k * cd + cv] = hv[k]; // the v channels are this group's alone
    if (!last[0]) return;
    for (uint k = 0; k + 1 < K; k++) { // every group of this key head has read its q/k history
        hist[k * cd + cq] = hq[k];
        hist[k * cd + ck] = hk[k];
    }
    if (t == 0) atomic_store_explicit(cnt + kh, 0u, memory_order_relaxed);
}

// ---- n tokens a launch (prefill) ----

// the conv and SiLU, a thread a channel walks the tokens in order; updates hist
kernel void k_gdn_conv_n(device const float *raw [[buffer(0)]], device const float *conv [[buffer(1)]], device float *hist [[buffer(2)]],
                         device float *qkv [[buffer(3)]], constant uint &cd [[buffer(4)]], constant uint &K [[buffer(5)]],
                         constant uint &n [[buffer(6)]], IDX) {
    uint ch = bid.x * bdim.x + tid.x;
    if (ch >= cd) return;
    device const float *w = conv + size_t(ch) * K;
    // input j of the channel, the history before 0
#define GD_IN(j) ((j) >= 0 ? raw[size_t(j) * cd + ch] : hist[size_t(int(K) - 1 + (j)) * cd + ch])
    for (uint t = 0; t < n; t++) {
        float acc = w[K - 1] * raw[size_t(t) * cd + ch];
        for (uint k = 0; k + 1 < K; k++) {
            int j = int(t) - int(K - 1) + int(k);
            acc += w[k] * GD_IN(j);
        }
        qkv[size_t(t) * cd + ch] = siluf(acc);
    }
    for (uint k = 0; k + 1 < K; k++) {
        int j = int(n) - int(K - 1) + int(k);
        hist[size_t(k) * cd + ch] = GD_IN(j);
    }
#undef GD_IN
}

// L2-normalize heads of `dim` laid out as n tokens x `heads` at token stride `stride`
kernel void k_l2norm_n(device float *x [[buffer(0)]], constant uint &dim [[buffer(1)]], constant float &scale [[buffer(2)]],
                       constant uint &heads [[buffer(3)]], constant uint &stride [[buffer(4)]], IDX) {
    threadgroup float part[32];
    device float *h = x + size_t(bid.x / heads) * stride + size_t(bid.x % heads) * dim;
    float ss = 0.f;
    for (uint i = tid.x; i < dim; i += bdim.x) ss += h[i] * h[i];
    float inv = scale * rsqrt(block_sum(ss, part, tid.x, bdim.x) + 1e-6f);
    for (uint i = tid.x; i < dim; i += bdim.x) h[i] *= inv;
}

// the gated delta rule over n tokens: a threadgroup a value head walks the tokens in order
kernel void k_gdn_head_n(device float *S_all [[buffer(0)]], device const float *qkv [[buffer(1)]], constant uint &cd [[buffer(2)]],
                         constant uint &key_dim [[buffer(3)]], device const float *z [[buffer(4)]], device const float *a [[buffer(5)]],
                         device const float *b [[buffer(6)]], device const float *a_exp [[buffer(7)]], device const float *dt_bias [[buffer(8)]],
                         device const float *normw [[buffer(9)]], device float *o_all [[buffer(10)]], constant uint &dk [[buffer(11)]],
                         constant uint &dv [[buffer(12)]], constant uint &rep [[buffer(13)]], constant float &eps [[buffer(14)]],
                         constant uint &gate_silu [[buffer(15)]], constant uint &nv [[buffer(16)]], constant uint &n [[buffer(17)]],
                         threadgroup float *sh [[threadgroup(0)]], IDX) {
    threadgroup float part[32];
    uint h = bid.x, j = tid.x;
    device float *S = S_all + size_t(h) * dk * dv;
    for (uint t = 0; t < n; t++) {
        device const float *row = qkv + size_t(t) * cd;
        device const float *qq = row + (h / rep) * dk, *kk = row + key_dim + (h / rep) * dk;
        threadgroup_barrier(mem_flags::mem_threadgroup); // the last token is done with sh
        for (uint i = j; i < dk; i += bdim.x) {
            sh[i] = qq[i];
            sh[dk + i] = kk[i];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float2 dc = gd_gates(a[size_t(t) * nv + h], b[size_t(t) * nv + h], a_exp[h], dt_bias[h]);
        float o = 0.f;
        if (j < dv) {
            float delta = 0.f;
            for (uint i = 0; i < dk; i++) {
                float c = S[i * dv + j] * dc.x;
                S[i * dv + j] = c;
                delta += c * sh[dk + i];
            }
            delta = (row[2 * key_dim + h * dv + j] - delta) * dc.y;
            for (uint i = 0; i < dk; i++) {
                float c = S[i * dv + j] + sh[dk + i] * delta;
                S[i * dv + j] = c;
                o += c * sh[i];
            }
        }
        float inv = rsqrt(block_sum(j < dv ? o * o : 0.f, part, tid.x, bdim.x) / dv + eps);
        if (j < dv) {
            float zz = z[size_t(t) * nv * dv + h * dv + j];
            o_all[size_t(t) * nv * dv + h * dv + j] = normw[j] * (o * inv) * (gate_silu ? siluf(zz) : sigm(zz));
        }
    }
}

// k_gdn_head_n with dk = 128, 128 threads: a thread keeps its state column in registers for the
// whole chunk
kernel void k_gdn_head_n128(device float *S_all [[buffer(0)]], device const float *qkv [[buffer(1)]], constant uint &cd [[buffer(2)]],
                            constant uint &key_dim [[buffer(3)]], device const float *z [[buffer(4)]], device const float *a [[buffer(5)]],
                            device const float *b [[buffer(6)]], device const float *a_exp [[buffer(7)]], device const float *dt_bias [[buffer(8)]],
                            device const float *normw [[buffer(9)]], device float *o_all [[buffer(10)]], constant uint &dk [[buffer(11)]],
                            constant uint &dv [[buffer(12)]], constant uint &rep [[buffer(13)]], constant float &eps [[buffer(14)]],
                            constant uint &gate_silu [[buffer(15)]], constant uint &nv [[buffer(16)]], constant uint &n [[buffer(17)]], IDX) {
    threadgroup float part[32];
    threadgroup float sq[128];
    threadgroup float sk[128];
    uint h = bid.x, j = tid.x;
    device float *S = S_all + size_t(h) * 128 * dv;
    float c[128];
    for (uint i = 0; i < 128; i++) c[i] = j < dv ? S[i * dv + j] : 0.f;
    for (uint t = 0; t < n; t++) {
        device const float *row = qkv + size_t(t) * cd;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sq[j] = row[(h / rep) * 128 + j];
        sk[j] = row[key_dim + (h / rep) * 128 + j];
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float2 dc = gd_gates(a[size_t(t) * nv + h], b[size_t(t) * nv + h], a_exp[h], dt_bias[h]);
        float p[4]; // summed by 32 rows, then the four: k_gdn_conv_head1n's order, so a prompt has a step's bits
        for (uint g = 0; g < 4; g++) {
            p[g] = 0.f;
            for (uint i = 32 * g; i < 32 * g + 32; i++) {
                c[i] *= dc.x;
                p[g] += c[i] * sk[i];
            }
        }
        float delta = p[0] + p[1] + p[2] + p[3];
        delta = ((j < dv ? row[2 * key_dim + h * dv + j] : 0.f) - delta) * dc.y;
        for (uint g = 0; g < 4; g++) {
            p[g] = 0.f;
            for (uint i = 32 * g; i < 32 * g + 32; i++) {
                c[i] += sk[i] * delta;
                p[g] += c[i] * sq[i];
            }
        }
        float o = p[0] + p[1] + p[2] + p[3];
        float inv = rsqrt(block_sum(j < dv ? o * o : 0.f, part, tid.x, bdim.x) / dv + eps);
        if (j < dv) {
            float zz = z[size_t(t) * nv * dv + h * dv + j];
            o_all[size_t(t) * nv * dv + h * dv + j] = normw[j] * (o * inv) * (gate_silu ? siluf(zz) : sigm(zz));
        }
    }
    if (j < dv)
        for (uint i = 0; i < 128; i++) S[i * dv + j] = c[i];
}
