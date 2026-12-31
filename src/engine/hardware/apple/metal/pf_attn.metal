// Prefill attention (src/engine/attention/sparse/pf_attn.zig, pf_sel.zig), as matvec.cu's k_pf_*: a chunk's
// queries, the indexer's groups for each of its tokens, and the attention over them. K, V are BF16
// rows [cap][nkv hd]. The tensor-core attends have no twin.

// Threadgroup (token t, head h): q's norm and rope and its gate from the projection
// qg [n][nh][q hd | gate hd]; tab [n][cos rot/2 | sin rot/2]
kernel void k_pf_qprep(device const float *qg [[buffer(0)]], device const float *tab [[buffer(1)]], device const float *norm [[buffer(2)]],
                       device float *q [[buffer(3)]], device float *gate [[buffer(4)]], constant uint &nh [[buffer(5)]],
                       constant uint &hd [[buffer(6)]], constant uint &rot [[buffer(7)]], constant float &eps [[buffer(8)]], IDX) {
    threadgroup float y[256];
    threadgroup float one[1];
    size_t t = bid.x, row = t * nh + bid.y;
    device const float *x = qg + row * 2 * hd, *cs = tab + t * rot;
    for (uint i = tid.x; i < hd; i += bdim.x) y[i] = x[i];
    ad_norm_rope(y, norm, hd, rot, eps, cs, cs + rot / 2, one, tid.x, bdim.x);
    for (uint i = tid.x; i < hd; i += bdim.x) {
        q[row * hd + i] = y[i];
        gate[row * hd + i] = x[hd + i];
    }
}

// The row of token n_tok's visible key j: its sel groups' tokens, then the open tail, toff past
// its position (gathered K/V; 0 otherwise)
static inline uint pf_row(device const uint *sel, uint j, uint nsg, uint ts, uint gsz, uint toff) {
    return j < nsg ? sel[j / gsz] * gsz + j % gsz : ts + j - nsg + toff;
}

// Threadgroup (token t, KV head g), a simdgroup a query head, a lane hd/32 <= 8 dims. Token p0 + t
// sees its sel row's first min((p0+t+1)/gsz, kb) groups, then the open tail, 32 keys at a time:
// lane k keeps key k's score, so the softmax of a tile is one exp a lane. CUDA stages the tile in
// 33 KiB of shared memory; here each simdgroup reads its rows from the buffer.
// out = softmax-weighted V times sigmoid(gate).
kernel void k_pf_attend(device const float *q [[buffer(0)]], device const float *gate [[buffer(1)]], device const ushort *K [[buffer(2)]],
                        device const ushort *V [[buffer(3)]], device const uint *sel [[buffer(4)]], device float *out [[buffer(5)]],
                        constant uint &p0 [[buffer(6)]], constant uint &nh [[buffer(7)]], constant uint &nkv [[buffer(8)]],
                        constant uint &hd [[buffer(9)]], constant uint &gsz [[buffer(10)]], constant uint &kb [[buffer(11)]],
                        constant float &scale [[buffer(12)]], constant uint &toff [[buffer(13)]], IDX) {
    uint t = bid.x, g = bid.y, w = tid.x >> 5, lane = tid.x & 31;
    uint h = g * (nh / nkv) + w, E = hd / 32, kvd = nkv * hd, col = g * hd + lane * E;
    uint n_tok = p0 + t + 1, ng = n_tok / gsz, ns = min(ng, kb), ts = ng * gsz, nsg = ns * gsz, nvis = nsg + n_tok - ts;
    device const uint *st = sel + size_t(t) * kb;
    size_t qo = (size_t(t) * nh + h) * hd + lane * E;
    float qr[8], acc[8], m = -INFINITY, l = 0.f;
    for (uint e = 0; e < 8; e++) {
        qr[e] = e < E ? q[qo + e] : 0.f;
        acc[e] = 0.f;
    }
    for (uint base = 0; base < nvis; base += 32) {
        uint cnt = min(32u, nvis - base);
        float s = -INFINITY;
        for (uint k = 0; k < cnt; k++) {
            device const ushort *kr = K + size_t(pf_row(st, base + k, nsg, ts, gsz, toff)) * kvd + col;
            float d = 0.f;
            for (uint e = 0; e < 8; e++) d += e < E ? qr[e] * bf(kr[e]) : 0.f;
            d = simd_sum(d);
            if (k == lane) s = d * scale;
        }
        float mn = fmax(m, simd_max(s)), c = m == -INFINITY ? 0.f : exp(m - mn);
        float pr = lane < cnt ? exp(s - mn) : 0.f;
        l = l * c + simd_sum(pr);
        for (uint e = 0; e < 8; e++) acc[e] *= c;
        for (uint k = 0; k < cnt; k++) {
            device const ushort *vr = V + size_t(pf_row(st, base + k, nsg, ts, gsz, toff)) * kvd + col;
            float pk = simd_shuffle(pr, ushort(k));
            for (uint e = 0; e < 8; e++) acc[e] += e < E ? pk * bf(vr[e]) : 0.f;
        }
        m = mn;
    }
    for (uint e = 0; e < E; e++) out[qo + e] = acc[e] / l * sigm(gate[qo + e]);
}

// Indexer scores of a chunk's tokens over their closed groups, indexer.scoreBlock's sums (d in
// order): s[t][g] = sum_h relu(q_th . key_g) * inv for g under the tile's last token's count.
// Tiles over budget only. A threadgroup 64 tokens x 64 groups, a thread 4 x 4 of them; iq rows of
// `stride` floats (ih heads of D first), keys [ng][D].
kernel void k_pf_score(device const float *iq [[buffer(0)]], constant uint &stride [[buffer(1)]], device const float *keys [[buffer(2)]],
                       device float *s [[buffer(3)]], constant uint &ld [[buffer(4)]], constant uint &p0 [[buffer(5)]],
                       constant uint &n [[buffer(6)]], constant uint &gsz [[buffer(7)]], constant uint &kb [[buffer(8)]],
                       constant uint &ih [[buffer(9)]], constant uint &D [[buffer(10)]], constant float &inv [[buffer(11)]], IDX) {
    threadgroup float sq[2048];
    threadgroup float sk[2048];
    uint t0 = bid.y * 64, g0 = bid.x * 64, tt = tid.x;
    uint ng = (p0 + min(n, t0 + 64)) / gsz;
    if (ng <= kb || g0 >= ng) return;
    uint tx = tt & 15, ty = tt >> 4; // groups g0 + tx + 16j, tokens t0 + ty + 16i
    float sum[4][4];
    for (uint i = 0; i < 4; i++)
        for (uint j = 0; j < 4; j++) sum[i][j] = 0.f;
    for (uint h = 0; h < ih; h++) {
        float acc[4][4];
        for (uint i = 0; i < 4; i++)
            for (uint j = 0; j < 4; j++) acc[i][j] = 0.f;
        for (uint d0 = 0; d0 < D; d0 += 32) {
            for (uint i = tt; i < 2048; i += bdim.x) { // [d][token], [d][group]
                uint r = i >> 5, d = i & 31;
                sq[d * 64 + r] = t0 + r < n && d0 + d < D ? iq[size_t(t0 + r) * stride + h * D + d0 + d] : 0.f;
                sk[d * 64 + r] = g0 + r < ng && d0 + d < D ? keys[size_t(g0 + r) * D + d0 + d] : 0.f;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            uint dn = min(32u, D - d0);
            for (uint d = 0; d < dn; d++) {
                float a[4], b[4];
                for (uint i = 0; i < 4; i++) {
                    a[i] = sq[d * 64 + ty + 16 * i];
                    b[i] = sk[d * 64 + tx + 16 * i];
                }
                for (uint i = 0; i < 4; i++)
                    for (uint j = 0; j < 4; j++) acc[i][j] = acc[i][j] + a[i] * b[j];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        for (uint i = 0; i < 4; i++)
            for (uint j = 0; j < 4; j++) sum[i][j] = sum[i][j] + fmax(acc[i][j], 0.f);
    }
    for (uint i = 0; i < 4; i++)
        for (uint j = 0; j < 4; j++) {
            uint t = t0 + ty + 16 * i, g = g0 + tx + 16 * j;
            if (t < n && g < ng) s[size_t(t) * ld + g] = sum[i][j] * inv;
        }
}

// Each chunk token's groups from k_pf_score's row (threadgroup t), into sel [n][kb]
kernel void k_pf_topk(device const float *s [[buffer(0)]], constant uint &ld [[buffer(1)]], device uint *sel [[buffer(2)]],
                      constant uint &p0 [[buffer(3)]], constant uint &gsz [[buffer(4)]], constant uint &kb [[buffer(5)]], IDX) {
    threadgroup atomic_uint hist[256];
    threadgroup uint ws[33];
    threadgroup uint pick[2];
    ad_topk(s + size_t(bid.x) * ld, (p0 + bid.x + 1) / gsz, sel + size_t(bid.x) * kb, kb, hist, ws, pick, tid.x, bdim.x);
}
