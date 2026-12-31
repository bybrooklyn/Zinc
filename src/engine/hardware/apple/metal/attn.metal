// Decode attention (src/engine/attention/sparse/attn_dev.zig), as matvec.cu's k_attn_*: a token's norms, rope and
// K/V rows (prep), the indexer's scores and top groups (score, topk), the attention over them
// (attend, combine). q, K/V rows, index keys, scores and groups are attn.zig's to the bit.
// meta: [0] n_tok (uint), then from [4] cos, sin (this token), cos2, sin2 (the open group's first
// token), rot/2 floats each. The _n kernels take a draft round's n tokens in one launch.
// CUDA's k_attn_score stages the keys in 36 KiB of shared memory; a Mac has 32, so they are read
// from the buffer here. CUDA's score2, topl, topf (past 32K tokens) and _rows have no twin.

struct AdDims {
    uint nh, nkv, hd, rot, ih, D, gsz;
    float eps;
    uint rb, flags; // flags: 1 NVFP4 K/V, 4 int8 K/V (rb bytes a head row), 2 FP8 group keys
};

// One threadgroup b a head: q heads, k heads (K and V rows into the cache), index queries, then the
// open group (closed into a key when full). proj is [qg 2q_dim | k | v | iq ih*D | ik D]; norms
// [q hd | k hd | iq D | ik D]; stage gets [K row | V row | group | tail] for the host.
static void ad_prep(device float *proj, device float *q, device uchar *K, device uchar *V, device uchar *groups, device float *tail,
                    device uint *stage, device const uint *meta, device const float *norms, thread const AdDims &m, uint b,
                    threadgroup float *y, threadgroup uchar *enc, threadgroup float *one, uint t, uint bd) {
    uint n_tok = meta[0], pos = n_tok - 1, r2 = m.rot / 2, hd = m.hd, D = m.D;
    device const float *cs = (device const float *)meta + 4, *sn = cs + r2;
    uint qd = m.nh * hd, kvd = m.nkv * hd;
    device float *kp = proj + 2 * qd, *vp = kp + kvd, *iq = vp + kvd;
    if (b < m.nh) {
        for (uint i = t; i < hd; i += bd) y[i] = proj[b * 2 * hd + i];
        ad_norm_rope(y, norms, hd, m.rot, m.eps, cs, sn, one, t, bd);
        for (uint i = t; i < hd; i += bd) q[b * hd + i] = y[i];
    } else if (b < m.nh + m.nkv) {
        uint h = b - m.nh;
        for (uint i = t; i < hd; i += bd) y[i] = kp[h * hd + i];
        ad_norm_rope(y, norms + hd, hd, m.rot, m.eps, cs, sn, one, t, bd);
        if ((m.flags & 5u) == 0) {
            device ushort *ks = (device ushort *)stage, *vs = ks + kvd;
            device ushort *kd = (device ushort *)K + size_t(pos) * kvd, *vd = (device ushort *)V + size_t(pos) * kvd;
            for (uint i = t; i < hd; i += bd) {
                ushort kb = ad_bf16(y[i]), vb = ad_bf16(vp[h * hd + i]);
                kd[h * hd + i] = kb;
                vd[h * hd + i] = vb;
                ks[h * hd + i] = kb;
                vs[h * hd + i] = vb;
            }
            return;
        }
        size_t ro = (size_t(pos) * m.nkv + h) * m.rb;
        for (uint part = 0; part < 2; part++) { // K, then V
            if (part == 1) {
                for (uint i = t; i < hd; i += bd) y[i] = vp[h * hd + i];
                threadgroup_barrier(mem_flags::mem_threadgroup);
            }
            if (m.flags & 1u) ad_nv4_row(y, hd, enc, one, t, bd);
            else ad_i8_row(y, hd, enc, one, t, bd);
            device uchar *d = (part == 0 ? K : V) + ro, *s = (device uchar *)stage + (part * m.nkv + h) * m.rb;
            for (uint i = t; i < m.rb; i += bd) {
                d[i] = enc[i];
                s[i] = enc[i];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
    } else if (b < m.nh + m.nkv + m.ih) {
        device float *x = iq + (b - m.nh - m.nkv) * D;
        for (uint i = t; i < D; i += bd) y[i] = x[i];
        ad_norm_rope(y, norms + 2 * hd, D, m.rot, m.eps, cs, sn, one, t, bd);
        for (uint i = t; i < D; i += bd) x[i] = y[i];
    } else {
        device const float *ik = iq + m.ih * D;
        device float *sg = (device float *)stage + kvd, *st = sg + D;
        for (uint i = t; i < D; i += bd) tail[i] = tail[i] + ik[i];
        if (n_tok % m.gsz == 0) {
            float inv_g = 1.f / float(m.gsz);
            for (uint i = t; i < D; i += bd) y[i] = tail[i] * inv_g;
            ad_norm_rope(y, norms + 2 * hd + D, D, m.rot, m.eps, cs + 2 * r2, sn + 2 * r2, one, t, bd);
            size_t g = n_tok / m.gsz - 1;
            if (m.flags & 2u) {
                ad_fp8_row(y, D, enc, one, t, bd);
                for (uint i = t; i < D + 4; i += bd) groups[g * (D + 4) + i] = enc[i];
            } else {
                device float *gd = (device float *)groups + g * D;
                for (uint i = t; i < D; i += bd) gd[i] = y[i];
            }
            for (uint i = t; i < D; i += bd) {
                sg[i] = y[i];
                tail[i] = 0.f;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        for (uint i = t; i < D; i += bd) st[i] = tail[i];
    }
}

kernel void k_attn_prep(device float *proj [[buffer(0)]], device float *q [[buffer(1)]], device uchar *K [[buffer(2)]],
                        device uchar *V [[buffer(3)]], device uchar *groups [[buffer(4)]], device float *tail [[buffer(5)]],
                        device uint *stage [[buffer(6)]], device const uint *meta [[buffer(7)]], device const float *norms [[buffer(8)]],
                        constant uint &nh [[buffer(9)]], constant uint &nkv [[buffer(10)]], constant uint &hd [[buffer(11)]],
                        constant uint &rot [[buffer(12)]], constant uint &ih [[buffer(13)]], constant uint &D [[buffer(14)]],
                        constant uint &gsz [[buffer(15)]], constant float &eps [[buffer(16)]], IDX) {
    threadgroup float y[1024];
    threadgroup uint enc[257];
    threadgroup float one[8];
    AdDims m = { nh, nkv, hd, rot, ih, D, gsz, eps, 0, 0 };
    ad_prep(proj, q, K, V, groups, tail, stage, meta, norms, m, bid.x, y, (threadgroup uchar *)enc, one, tid.x, bdim.x);
}

kernel void k_attn_prepq(device float *proj [[buffer(0)]], device float *q [[buffer(1)]], device uchar *K [[buffer(2)]],
                         device uchar *V [[buffer(3)]], device uchar *groups [[buffer(4)]], device float *tail [[buffer(5)]],
                         device uint *stage [[buffer(6)]], device const uint *meta [[buffer(7)]], device const float *norms [[buffer(8)]],
                         constant uint &nh [[buffer(9)]], constant uint &nkv [[buffer(10)]], constant uint &hd [[buffer(11)]],
                         constant uint &rot [[buffer(12)]], constant uint &ih [[buffer(13)]], constant uint &D [[buffer(14)]],
                         constant uint &gsz [[buffer(15)]], constant float &eps [[buffer(16)]], constant uint &rb [[buffer(17)]],
                         constant uint &flags [[buffer(18)]], IDX) {
    threadgroup float y[1024];
    threadgroup uint enc[257];
    threadgroup float one[8];
    AdDims m = { nh, nkv, hd, rot, ih, D, gsz, eps, rb, flags };
    ad_prep(proj, q, K, V, groups, tail, stage, meta, norms, m, bid.x, y, (threadgroup uchar *)enc, one, tid.x, bdim.x);
}

// grid.y = token; proj, meta and stage rows pw, mw and sw words apart. The open group's sum goes
// token by token, so token 0's last threadgroup takes all of them.
kernel void k_attn_prep_n(device float *proj [[buffer(0)]], device float *q [[buffer(1)]], device uchar *K [[buffer(2)]],
                          device uchar *V [[buffer(3)]], device uchar *groups [[buffer(4)]], device float *tail [[buffer(5)]],
                          device uint *stage [[buffer(6)]], device const uint *metas [[buffer(7)]], device const float *norms [[buffer(8)]],
                          constant uint &nh [[buffer(9)]], constant uint &nkv [[buffer(10)]], constant uint &hd [[buffer(11)]],
                          constant uint &rot [[buffer(12)]], constant uint &ih [[buffer(13)]], constant uint &D [[buffer(14)]],
                          constant uint &gsz [[buffer(15)]], constant float &eps [[buffer(16)]], constant uint &rb [[buffer(17)]],
                          constant uint &flags [[buffer(18)]], constant uint &n [[buffer(19)]], constant uint &pw [[buffer(20)]],
                          constant uint &mw [[buffer(21)]], constant uint &sw [[buffer(22)]], IDX) {
    threadgroup float y[1024];
    threadgroup uint enc[257];
    threadgroup float one[8];
    AdDims m = { nh, nkv, hd, rot, ih, D, gsz, eps, rb, flags };
    bool open = bid.x == nh + nkv + ih;
    if (open && bid.y != 0) return;
    uint t0 = bid.y, t1 = open ? n : t0 + 1;
    for (uint t = t0; t < t1; t++) {
        ad_prep(proj + size_t(t) * pw, q + size_t(t) * nh * hd, K, V, groups, tail, stage + size_t(t) * sw, metas + size_t(t) * mw, norms, m,
                bid.x, y, (threadgroup uchar *)enc, one, tid.x, bdim.x);
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
}

// Indexer scores (indexer.scoreGroups' sums) of 64 closed groups a threadgroup of 64 ih threads, a
// thread one (group, head); nothing under budget. sh: ih (D + 64) floats.
static void ad_score(bool f8, device const uchar *groups, device const float *iq, uint n_tok, device float *scores, uint ih, uint D, uint gsz,
                     uint kb, float inv_sqrt_d, threadgroup float *sh, uint b, uint t, uint bd) {
    threadgroup float *sq = sh, *sd = sh + ih * D;
    uint ng = n_tok / gsz, g0 = b * 64;
    if (ng <= kb || g0 >= ng) return;
    uint rows = min(64u, ng - g0), gl = t & 63, h = t >> 6;
    for (uint j = t; j < ih * D; j += bd) sq[j] = iq[j];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (gl < rows && h < ih) {
        threadgroup const float *q = sq + h * D;
        float d = 0.f;
        if (f8) {
            device const uchar *k = groups + size_t(g0 + gl) * (D + 4);
            float sc = ad_get32(k + D);
            for (uint i = 0; i < D; i++) d = d + q[i] * (ad_e4m3f(k[i]) * sc);
        } else {
            device const float *k = (device const float *)groups + size_t(g0 + gl) * D;
            for (uint i = 0; i < D; i++) d = d + q[i] * k[i];
        }
        sd[h * 64 + gl] = fmax(d, 0.f);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (t < rows) {
        float sum = 0.f;
        for (uint k = 0; k < ih; k++) sum = sum + sd[k * 64 + t];
        scores[g0 + t] = sum * inv_sqrt_d;
    }
}

kernel void k_attn_score(device const uchar *groups [[buffer(0)]], device const float *iq [[buffer(1)]], device const uint *meta [[buffer(2)]],
                         device float *scores [[buffer(3)]], constant uint &ih [[buffer(4)]], constant uint &D [[buffer(5)]],
                         constant uint &gsz [[buffer(6)]], constant uint &kb [[buffer(7)]], constant float &inv_sqrt_d [[buffer(8)]],
                         threadgroup float *sh [[threadgroup(0)]], IDX) {
    ad_score(false, groups, iq, meta[0], scores, ih, D, gsz, kb, inv_sqrt_d, sh, bid.x, tid.x, bdim.x);
}

kernel void k_attn_score8(device const uchar *groups [[buffer(0)]], device const float *iq [[buffer(1)]], device const uint *meta [[buffer(2)]],
                          device float *scores [[buffer(3)]], constant uint &ih [[buffer(4)]], constant uint &D [[buffer(5)]],
                          constant uint &gsz [[buffer(6)]], constant uint &kb [[buffer(7)]], constant float &inv_sqrt_d [[buffer(8)]],
                          threadgroup float *sh [[threadgroup(0)]], IDX) {
    ad_score(true, groups, iq, meta[0], scores, ih, D, gsz, kb, inv_sqrt_d, sh, bid.x, tid.x, bdim.x);
}

kernel void k_attn_score_n(device const uchar *groups [[buffer(0)]], device const float *proj [[buffer(1)]], device const uint *metas [[buffer(2)]],
                           device float *scores [[buffer(3)]], constant uint &ih [[buffer(4)]], constant uint &D [[buffer(5)]],
                           constant uint &gsz [[buffer(6)]], constant uint &kb [[buffer(7)]], constant float &inv_sqrt_d [[buffer(8)]],
                           constant uint &pw [[buffer(9)]], constant uint &iq_off [[buffer(10)]], constant uint &mw [[buffer(11)]],
                           constant uint &sc_stride [[buffer(12)]], constant uint &f8 [[buffer(13)]], threadgroup float *sh [[threadgroup(0)]], IDX) {
    size_t t = bid.y;
    ad_score(f8 != 0, groups, proj + t * pw + iq_off, metas[t * mw], scores + t * sc_stride, ih, D, gsz, kb, inv_sqrt_d, sh, bid.x, tid.x, bdim.x);
}

// bits that order as the floats do (+0 and -0 as one)
static inline uint ad_ord(float f) {
    uint u = as_type<uint>(f == 0.f ? 0.f : f);
    return (u & 0x80000000u) ? ~u : (u | 0x80000000u);
}

// how many of the threadgroup's threads before this one have flag; total: how many do at all
static uint ad_scan(bool flag, threadgroup uint *ws, thread uint &total, uint t, uint bd) {
    uint lane = t & 31, w = t >> 5, v = flag ? 1 : 0;
    uint before = simd_prefix_exclusive_sum(v), all = simd_sum(v);
    if (lane == 0) ws[w] = all;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (w == 0) {
        uint c = lane < (bd >> 5) ? ws[lane] : 0;
        uint e = simd_prefix_exclusive_sum(c), s = simd_sum(c);
        ws[lane] = e;
        if (lane == 0) ws[32] = s;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint r = ws[w] + before;
    total = ws[32];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    return r;
}

// The top kb of n scores, ties to the lower position, ascending (math.selectTopK); every position
// when n <= kb. The whole threadgroup: radix select of the kb-th score, then an ordered pass.
static void ad_topk(device const float *scores, uint n, device uint *sel, uint kb, threadgroup atomic_uint *hist, threadgroup uint *ws,
                    threadgroup uint *pick, uint t, uint bd) {
    if (n <= kb) {
        for (uint i = t; i < n; i += bd) sel[i] = i;
        return;
    }
    uint pre = 0, mask = 0, need = kb;
    for (int sh = 24; sh >= 0; sh -= 8) {
        for (uint i = t; i < 256; i += bd) atomic_store_explicit(&hist[i], 0u, memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint i = t; i < n; i += bd) {
            uint k = ad_ord(scores[i]);
            if ((k & mask) == pre) atomic_fetch_add_explicit(&hist[(k >> sh) & 255u], 1u, memory_order_relaxed);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (t == 0) {
            uint cum = 0, d = 255;
            for (; d > 0; d--) {
                uint c = atomic_load_explicit(&hist[d], memory_order_relaxed);
                if (cum + c >= need) break;
                cum += c;
            }
            pick[0] = need - cum;
            pick[1] = pre | (d << sh);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        need = pick[0];
        pre = pick[1];
        mask |= 255u << sh;
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    uint out = 0, eq_seen = 0;
    for (uint base = 0; base < n; base += bd) {
        uint i = base + t, k = i < n ? ad_ord(scores[i]) : 0, eq_tot, tk_tot;
        bool gt = i < n && k > pre, eq = i < n && k == pre;
        uint er = ad_scan(eq, ws, eq_tot, t, bd);
        bool take = gt || (eq && eq_seen + er < need);
        uint tr = ad_scan(take, ws, tk_tot, t, bd);
        if (take) sel[out + tr] = i;
        out += tk_tot;
        eq_seen += eq_tot;
    }
}

kernel void k_attn_topk(device const float *scores [[buffer(0)]], device const uint *meta [[buffer(1)]], device uint *sel [[buffer(2)]],
                        constant uint &gsz [[buffer(3)]], constant uint &kb [[buffer(4)]], IDX) {
    threadgroup atomic_uint hist[256];
    threadgroup uint ws[33];
    threadgroup uint pick[2];
    ad_topk(scores, meta[0] / gsz, sel, kb, hist, ws, pick, tid.x, bdim.x);
}

kernel void k_attn_topk_n(device const float *scores [[buffer(0)]], device const uint *metas [[buffer(1)]], device uint *sel [[buffer(2)]],
                          constant uint &gsz [[buffer(3)]], constant uint &kb [[buffer(4)]], constant uint &mw [[buffer(5)]],
                          constant uint &sc_stride [[buffer(6)]], IDX) {
    threadgroup atomic_uint hist[256];
    threadgroup uint ws[33];
    threadgroup uint pick[2];
    size_t t = bid.x;
    ad_topk(scores + t * sc_stride, metas[t * mw] / gsz, sel + t * kb, kb, hist, ws, pick, tid.x, bdim.x);
}

// Online-softmax attention of QH query heads that share a KV head (grid.x = nh / QH) over visible
// tokens [y chunk, +chunk): the selected groups' tokens, then the open tail. 4 simdgroups take
// every fourth token; a lane holds hd/32 dims. Writes (max, sum, acc[hd]) a head to part.
// sm, sl: 4 QH floats; sacc: 4 x 256.
template <int F, uint QH>
static void ad_attend(device const float *q, device const uchar *K, device const uchar *V, device const uint *sel, uint n_tok, device float *part,
                      uint nh, uint nkv, uint hd, uint gsz, uint kb, uint chunk, float scale, uint rb, threadgroup float *sm,
                      threadgroup float *sl, threadgroup float *sacc, uint bx, uint s, uint splits, uint t) {
    uint h0 = bx * QH, lane = t & 31, w = t >> 5, kvh = h0 / (nh / nkv), E = hd / 32;
    uint ng = n_tok / gsz, ns = min(ng, kb), ts = ng * gsz, nsg = ns * gsz, nvis = nsg + n_tok - ts;
    uint j0 = s * chunk, j1 = min(nvis, (s + 1) * chunk);
    if (j0 >= j1) {
        if (lane == 0 && w < QH) {
            device float *o = part + (size_t(h0 + w) * splits + s) * (hd + 2);
            o[0] = -INFINITY;
            o[1] = 0.f;
        }
        return;
    }
    float qr[QH][8], acc[QH][8], m[QH], l[QH];
    for (uint i = 0; i < QH; i++) {
        m[i] = -INFINITY;
        l[i] = 0.f;
        for (uint e = 0; e < 8; e++) {
            qr[i][e] = e < E ? q[(h0 + i) * hd + lane * E + e] : 0.f;
            acc[i][e] = 0.f;
        }
    }
    for (uint j = j0 + w; j < j1; j += 4) {
        uint row = j < nsg ? sel[j / gsz] * gsz + j % gsz : ts + j - nsg;
        size_t ro = (size_t(row) * nkv + kvh) * rb;
        float kv[8], c[QH], p[QH];
        float gk = ad_lane<F>(K + ro, hd, lane, E, kv);
        for (uint i = 0; i < QH; i++) {
            float d = 0.f;
            for (uint e = 0; e < 8; e++) d += qr[i][e] * kv[e];
            d = simd_sum(d) * gk * scale;
            float mn = fmax(m[i], d);
            c[i] = m[i] == -INFINITY ? 0.f : exp(m[i] - mn);
            p[i] = exp(d - mn);
            l[i] = l[i] * c[i] + p[i];
            m[i] = mn;
        }
        float gv = ad_lane<F>(V + ro, hd, lane, E, kv);
        for (uint i = 0; i < QH; i++) {
            float pv = p[i] * gv;
            for (uint e = 0; e < 8; e++) acc[i][e] = acc[i][e] * c[i] + pv * kv[e];
        }
    }
    if (lane == 0) {
        for (uint i = 0; i < QH; i++) {
            sm[i * 4 + w] = m[i];
            sl[i * 4 + w] = l[i];
        }
    }
    for (uint i = 0; i < QH; i++) { // a head at a time through sacc
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint e = 0; e < E; e++) sacc[w * 256 + lane * E + e] = acc[i][e];
        threadgroup_barrier(mem_flags::mem_threadgroup);
        threadgroup const float *hm = sm + i * 4, *hl = sl + i * 4;
        float M = fmax(fmax(hm[0], hm[1]), fmax(hm[2], hm[3]));
        device float *o = part + (size_t(h0 + i) * splits + s) * (hd + 2);
        for (uint x = t; x < hd; x += 128) {
            float a = 0.f;
            for (uint k = 0; k < 4; k++)
                if (hl[k] > 0.f) a += sacc[k * 256 + x] * exp(hm[k] - M);
            o[2 + x] = a;
        }
        if (t == 0) {
            float L = 0.f;
            for (uint k = 0; k < 4; k++)
                if (hl[k] > 0.f) L += hl[k] * exp(hm[k] - M);
            o[0] = M;
            o[1] = L;
        }
    }
}

// one query head a threadgroup (heads that do not come in twos or fours a KV head)
kernel void k_attn_attend(device const float *q [[buffer(0)]], device const uchar *K [[buffer(1)]], device const uchar *V [[buffer(2)]],
                          device const uint *sel [[buffer(3)]], device const uint *meta [[buffer(4)]], device float *part [[buffer(5)]],
                          constant uint &nh [[buffer(6)]], constant uint &nkv [[buffer(7)]], constant uint &hd [[buffer(8)]],
                          constant uint &gsz [[buffer(9)]], constant uint &kb [[buffer(10)]], constant uint &chunk [[buffer(11)]],
                          constant float &scale [[buffer(12)]], IDX) {
    threadgroup float sm[4];
    threadgroup float sl[4];
    threadgroup float sacc[1024];
    ad_attend<AD_BF16, 1>(q, K, V, sel, meta[0], part, nh, nkv, hd, gsz, kb, chunk, scale, 2 * hd, sm, sl, sacc, bid.x, bid.y, gdim.y, tid.x);
}

kernel void k_attn_attend4(device const float *q [[buffer(0)]], device const uchar *K [[buffer(1)]], device const uchar *V [[buffer(2)]],
                           device const uint *sel [[buffer(3)]], device const uint *meta [[buffer(4)]], device float *part [[buffer(5)]],
                           constant uint &nh [[buffer(6)]], constant uint &nkv [[buffer(7)]], constant uint &hd [[buffer(8)]],
                           constant uint &gsz [[buffer(9)]], constant uint &kb [[buffer(10)]], constant uint &chunk [[buffer(11)]],
                           constant float &scale [[buffer(12)]], constant uint &rb [[buffer(13)]], IDX) {
    threadgroup float sm[4];
    threadgroup float sl[4];
    threadgroup float sacc[1024];
    ad_attend<AD_NV4, 1>(q, K, V, sel, meta[0], part, nh, nkv, hd, gsz, kb, chunk, scale, rb, sm, sl, sacc, bid.x, bid.y, gdim.y, tid.x);
}

kernel void k_attn_attend8(device const float *q [[buffer(0)]], device const uchar *K [[buffer(1)]], device const uchar *V [[buffer(2)]],
                           device const uint *sel [[buffer(3)]], device const uint *meta [[buffer(4)]], device float *part [[buffer(5)]],
                           constant uint &nh [[buffer(6)]], constant uint &nkv [[buffer(7)]], constant uint &hd [[buffer(8)]],
                           constant uint &gsz [[buffer(9)]], constant uint &kb [[buffer(10)]], constant uint &chunk [[buffer(11)]],
                           constant float &scale [[buffer(12)]], constant uint &rb [[buffer(13)]], IDX) {
    threadgroup float sm[4];
    threadgroup float sl[4];
    threadgroup float sacc[1024];
    ad_attend<AD_I8, 1>(q, K, V, sel, meta[0], part, nh, nkv, hd, gsz, kb, chunk, scale, rb, sm, sl, sacc, bid.x, bid.y, gdim.y, tid.x);
}

// 2 (BF16) or 4 (NVFP4, int8) query heads read each K and V row once
kernel void k_attn_attend_gqa(device const float *q [[buffer(0)]], device const uchar *K [[buffer(1)]], device const uchar *V [[buffer(2)]],
                              device const uint *sel [[buffer(3)]], device const uint *meta [[buffer(4)]], device float *part [[buffer(5)]],
                              constant uint &nh [[buffer(6)]], constant uint &nkv [[buffer(7)]], constant uint &hd [[buffer(8)]],
                              constant uint &gsz [[buffer(9)]], constant uint &kb [[buffer(10)]], constant uint &chunk [[buffer(11)]],
                              constant float &scale [[buffer(12)]], IDX) {
    threadgroup float sm[8];
    threadgroup float sl[8];
    threadgroup float sacc[1024];
    ad_attend<AD_BF16, 2>(q, K, V, sel, meta[0], part, nh, nkv, hd, gsz, kb, chunk, scale, 2 * hd, sm, sl, sacc, bid.x, bid.y, gdim.y, tid.x);
}

kernel void k_attn_attend4_gqa(device const float *q [[buffer(0)]], device const uchar *K [[buffer(1)]], device const uchar *V [[buffer(2)]],
                               device const uint *sel [[buffer(3)]], device const uint *meta [[buffer(4)]], device float *part [[buffer(5)]],
                               constant uint &nh [[buffer(6)]], constant uint &nkv [[buffer(7)]], constant uint &hd [[buffer(8)]],
                               constant uint &gsz [[buffer(9)]], constant uint &kb [[buffer(10)]], constant uint &chunk [[buffer(11)]],
                               constant float &scale [[buffer(12)]], constant uint &rb [[buffer(13)]], IDX) {
    threadgroup float sm[16];
    threadgroup float sl[16];
    threadgroup float sacc[1024];
    ad_attend<AD_NV4, 4>(q, K, V, sel, meta[0], part, nh, nkv, hd, gsz, kb, chunk, scale, rb, sm, sl, sacc, bid.x, bid.y, gdim.y, tid.x);
}

kernel void k_attn_attend8_gqa(device const float *q [[buffer(0)]], device const uchar *K [[buffer(1)]], device const uchar *V [[buffer(2)]],
                               device const uint *sel [[buffer(3)]], device const uint *meta [[buffer(4)]], device float *part [[buffer(5)]],
                               constant uint &nh [[buffer(6)]], constant uint &nkv [[buffer(7)]], constant uint &hd [[buffer(8)]],
                               constant uint &gsz [[buffer(9)]], constant uint &kb [[buffer(10)]], constant uint &chunk [[buffer(11)]],
                               constant float &scale [[buffer(12)]], constant uint &rb [[buffer(13)]], IDX) {
    threadgroup float sm[16];
    threadgroup float sl[16];
    threadgroup float sacc[1024];
    ad_attend<AD_I8, 4>(q, K, V, sel, meta[0], part, nh, nkv, hd, gsz, kb, chunk, scale, rb, sm, sl, sacc, bid.x, bid.y, gdim.y, tid.x);
}

// grid.z = the round's token: its own q, selection, meta and partials
kernel void k_attn_attend_gqa_n(device const float *q [[buffer(0)]], device const uchar *K [[buffer(1)]], device const uchar *V [[buffer(2)]],
                                device const uint *sel [[buffer(3)]], device const uint *metas [[buffer(4)]], device float *part [[buffer(5)]],
                                constant uint &nh [[buffer(6)]], constant uint &nkv [[buffer(7)]], constant uint &hd [[buffer(8)]],
                                constant uint &gsz [[buffer(9)]], constant uint &kb [[buffer(10)]], constant uint &chunk [[buffer(11)]],
                                constant float &scale [[buffer(12)]], constant uint &mw [[buffer(13)]], IDX) {
    threadgroup float sm[8];
    threadgroup float sl[8];
    threadgroup float sacc[1024];
    size_t t = bid.z;
    ad_attend<AD_BF16, 2>(q + t * nh * hd, K, V, sel + t * kb, metas[t * mw], part + t * nh * gdim.y * (hd + 2), nh, nkv, hd, gsz, kb, chunk,
                          scale, 2 * hd, sm, sl, sacc, bid.x, bid.y, gdim.y, tid.x);
}

kernel void k_attn_attend4_gqa_n(device const float *q [[buffer(0)]], device const uchar *K [[buffer(1)]], device const uchar *V [[buffer(2)]],
                                 device const uint *sel [[buffer(3)]], device const uint *metas [[buffer(4)]], device float *part [[buffer(5)]],
                                 constant uint &nh [[buffer(6)]], constant uint &nkv [[buffer(7)]], constant uint &hd [[buffer(8)]],
                                 constant uint &gsz [[buffer(9)]], constant uint &kb [[buffer(10)]], constant uint &chunk [[buffer(11)]],
                                 constant float &scale [[buffer(12)]], constant uint &rb [[buffer(13)]], constant uint &mw [[buffer(14)]], IDX) {
    threadgroup float sm[16];
    threadgroup float sl[16];
    threadgroup float sacc[1024];
    size_t t = bid.z;
    ad_attend<AD_NV4, 4>(q + t * nh * hd, K, V, sel + t * kb, metas[t * mw], part + t * nh * gdim.y * (hd + 2), nh, nkv, hd, gsz, kb, chunk,
                         scale, rb, sm, sl, sacc, bid.x, bid.y, gdim.y, tid.x);
}

kernel void k_attn_attend8_gqa_n(device const float *q [[buffer(0)]], device const uchar *K [[buffer(1)]], device const uchar *V [[buffer(2)]],
                                 device const uint *sel [[buffer(3)]], device const uint *metas [[buffer(4)]], device float *part [[buffer(5)]],
                                 constant uint &nh [[buffer(6)]], constant uint &nkv [[buffer(7)]], constant uint &hd [[buffer(8)]],
                                 constant uint &gsz [[buffer(9)]], constant uint &kb [[buffer(10)]], constant uint &chunk [[buffer(11)]],
                                 constant float &scale [[buffer(12)]], constant uint &rb [[buffer(13)]], constant uint &mw [[buffer(14)]], IDX) {
    threadgroup float sm[16];
    threadgroup float sl[16];
    threadgroup float sacc[1024];
    size_t t = bid.z;
    ad_attend<AD_I8, 4>(q + t * nh * hd, K, V, sel + t * kb, metas[t * mw], part + t * nh * gdim.y * (hd + 2), nh, nkv, hd, gsz, kb, chunk,
                        scale, rb, sm, sl, sacc, bid.x, bid.y, gdim.y, tid.x);
}

// Merge a head's splits p and gate: (sum of weighted V / sum of weights) sigmoid(gate)
static inline float ad_combine_max(device const float *p, uint splits, uint hd) {
    float M = -INFINITY;
    for (uint s = 0; s < splits; s++)
        if (p[s * (hd + 2) + 1] > 0.f) M = fmax(M, p[s * (hd + 2)]);
    return M;
}

static inline float ad_combine_value(device const float *p, float g, uint splits, uint hd, uint i, float M) {
    float L = 0.f, a = 0.f;
    for (uint s = 0; s < splits; s++) {
        device const float *ps = p + s * (hd + 2);
        if (ps[1] > 0.f) {
            float c = exp(ps[0] - M);
            L += ps[1] * c;
            a += ps[2 + i] * c;
        }
    }
    return a / L * sigm(g);
}

kernel void k_attn_combine(device const float *part [[buffer(0)]], device const float *proj [[buffer(1)]], device float *out [[buffer(2)]],
                           constant uint &splits [[buffer(3)]], constant uint &hd [[buffer(4)]], IDX) {
    uint h = bid.x;
    device const float *p = part + size_t(h) * splits * (hd + 2), *g = proj + h * 2 * hd + hd;
    float M = ad_combine_max(p, splits, hd);
    for (uint i = tid.x; i < hd; i += bdim.x) out[h * hd + i] = ad_combine_value(p, g[i], splits, hd, i, M);
}

kernel void k_attn_combine_n(device const float *part [[buffer(0)]], device const float *proj [[buffer(1)]], device float *out [[buffer(2)]],
                             constant uint &splits [[buffer(3)]], constant uint &nh [[buffer(4)]], constant uint &hd [[buffer(5)]],
                             constant uint &pw [[buffer(6)]], IDX) {
    size_t h = bid.x, t = bid.y;
    device const float *p = part + (t * nh + h) * splits * (hd + 2), *g = proj + t * pw + h * 2 * hd + hd;
    float M = ad_combine_max(p, splits, hd);
    for (uint i = tid.x; i < hd; i += bdim.x) out[(t * nh + h) * hd + i] = ad_combine_value(p, g[i], splits, hd, i, M);
}

// with the int8 copy the o projection reads (hd threads, hd <= 256 and a multiple of 64)
kernel void k_attn_combine_q(device const float *part [[buffer(0)]], device const float *proj [[buffer(1)]], device float *out [[buffer(2)]],
                             constant uint &splits [[buffer(3)]], constant uint &hd [[buffer(4)]], device char *xq [[buffer(5)]],
                             device float *xs [[buffer(6)]], IDX) {
    threadgroup float merged[256];
    uint h = bid.x, i = tid.x;
    device const float *p = part + size_t(h) * splits * (hd + 2), *g = proj + h * 2 * hd + hd;
    merged[i] = ad_combine_value(p, g[i], splits, hd, i, ad_combine_max(p, splits, hd));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (i < hd / 2) {
        uint lane = i & 31, base = i / 32 * 64;
        put64q(out, xq, xs, h * hd + base, lane, merged[base + lane], merged[base + 32 + lane]);
    }
}
