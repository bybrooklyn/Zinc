#!/usr/bin/env python3
"""dspine2_ref.py DRAFTER TARGET OUT: DSpine2's forward pass in NumPy, both designs, written from Tencent's sglang_dspine
(models/qwen4_dspine2.py: commit 3408a47 for the second design, 63d70e5 for the first; Apache License 2.0, Copyright
Tencent) and apart from the engine's Zig and CUDA code. It makes inputs up (seeded), and what comes out, for the engine's
own test: ZINC_DS2_CASE=OUT zig build test-gpu -Dtest-filter=DSpine2.
Without the real files dspine2_made_up.py makes a drafter and a target of random weights.
DRAFTER and TARGET: folders of safetensors (the target's embedding table and head alone are read). CPU, under 3 GB, a minute.
Two answers a case: with float weights as Tencent has them, and with int8 ones as the engine keeps them (a scale per 64,
max / 127) and, in the first design, without the bridge's words under 1e-4; the test compares with the second."""
import json, os, struct, sys
import numpy as np

H, B = 2048, 7
f32 = np.float32


class St:
    """A safetensors file, read tensor by tensor."""
    def __init__(s, path):
        s.path = path
        with open(path, "rb") as f:
            n = struct.unpack("<Q", f.read(8))[0]
            s.h = json.loads(f.read(n))
        s.base = 8 + n
        s.m = np.memmap(path, np.uint8, "r")

    def raw(s, name):
        t = s.h[name]
        a, b = t["data_offsets"]
        return t["dtype"], t["shape"], s.m[s.base + a : s.base + b]

    def rows(s, name, a, b):  # rows a..b of a BF16 matrix
        _, sh, r = s.raw(name)
        w = sh[1] * 2
        return bf(np.asarray(r[a * w : b * w])).reshape(b - a, sh[1])

    def __getitem__(s, name):
        d, sh, r = s.raw(name)
        r = np.asarray(r)
        if d == "BF16": return bf(r).reshape(sh)
        return r.view({"F32": np.float32, "I64": np.int64, "I32": np.int32, "BOOL": np.bool_}[d]).reshape(sh)


def bf(raw):
    return (np.frombuffer(raw.tobytes(), np.uint16).astype(np.uint32) << 16).view(np.float32).astype(f32)


def to_bf(x):
    u = x.astype(f32).view(np.uint32)
    return ((u + 0x7FFF + ((u >> 16) & 1)) >> 16).astype(np.uint16)


def rint_away(x):  # Zig's @round
    return np.sign(x) * np.floor(np.abs(x) + 0.5)


def q8(w):  # weight rows: codes per 64, scale max/127 as f16
    g = w.reshape(w.shape[0], -1, 64)
    s = (np.abs(g).max(-1, keepdims=True) / f32(127)).astype(np.float16).astype(f32)
    inv = np.divide(f32(1), s, out=np.zeros_like(s), where=s > 0)
    return (np.clip(rint_away(g * inv), -127, 127) * s).reshape(w.shape).astype(f32)


sig = lambda x: 1 / (1 + np.exp(-x))
silu = lambda x: x * sig(x)


def rms(x, w, eps=1e-6):
    return x / np.sqrt((x * x).mean(-1, keepdims=True) + f32(eps)) * w


class Net:
    def __init__(s, drafter, target, quant):
        s.c = St(drafter + "/model.safetensors")
        s.old = not json.load(open(drafter + "/config.json"))["dspine2_config"].get("qsp_minimal_spine", False)
        idx = json.load(open(target + "/model.safetensors.index.json"))["weight_map"]
        s.en = next(k for k in idx if k.endswith("embed_tokens.weight"))
        s.hn = "lm_head.weight"
        s.ef, s.hf = St(f"{target}/{idx[s.en]}"), St(f"{target}/{idx[s.hn]}")
        s.quant, s.w = quant, {}
        s.V = s.hf.raw(s.hn)[1][0]

    def W(s, name, scale=None):  # a weight matrix, int8 like the engine's when quant
        k = (name, scale is not None)
        if k not in s.w:
            if sum(x.nbytes for x in s.w.values()) > 5e8: s.w.clear()  # (all of them at once would be 2.2 GB)
            w = s.c[name]
            if scale is not None: w = w * scale[:, None]
            s.w[k] = q8(w) if s.quant else w
        return s.w[k]

    def mm(s, x, w):  # x [n][cols] by the rows of w
        return x @ w.T

    def embed(s, ids):
        return np.concatenate([s.ef.rows(s.en, i, i + 1) for i in ids])

    def head(s, ids):
        w = np.concatenate([s.hf.rows(s.hn, i, i + 1) for i in ids])
        return q8(w) if s.quant else w

    def conv(s, x, dyn, base, side):  # grouped two-tap conv over the rows
        d = dyn.reshape(B, 2, 2, 128)[:, side].repeat(16, -1)  # [7][tap][2048]
        o = (base[side, 0] + d[:, 0]) * x
        o[1:] += (base[side, 1] + d[1:, 1]) * x[:-1]
        return o

    def hear(s, q, k, v, heads, hd):  # causal attention over the rows, a distance penalty a head
        out = np.zeros_like(q)
        for h in range(heads):
            c = slice(h * hd, h * hd + hd)
            sl = 0.25 * 2 ** (h / (heads - 1))
            for i in range(B):
                sc = k[: i + 1, c] @ q[i, c] / np.sqrt(f32(hd)) - sl * np.arange(i, -1, -1)
                p = np.exp(sc - sc.max())
                out[i, c] = (p / p.sum()) @ v[: i + 1, c]
        return out

    def rope(s, x, pos):  # [7][heads][256], the first 64 dims
        a = (pos + np.arange(B))[:, None] * 1e7 ** (-2 * np.arange(32) / 64)
        cs, sn = np.cos(a)[:, None].astype(f32), np.sin(a)[:, None].astype(f32)
        o = x.copy()
        o[..., :32] = x[..., :32] * cs - x[..., 32:64] * sn
        o[..., 32:64] = x[..., 32:64] * cs + x[..., :32] * sn
        return o

    def qsa(s, li, hc, steer, K, V_, pos):
        p = f"layers.{li}.qsa_reader."
        q = s.mm(hc + steer, s.W(p + "q_proj.weight")).reshape(B, 16, 2, 256)
        hc = hc + 0.5 * steer
        gate = sig(q[:, :, 1])
        kb = s.mm(hc, s.W(p + "k_proj.weight")).reshape(B, 2, 256)
        vb = s.mm(hc, s.W(p + "v_proj.weight")).reshape(B, 2, 256)
        qn = s.rope(rms(q[:, :, 0], 1 + s.c[p + "q_norm.weight"]), pos) * (1 + s.c[p + "q_scale"])
        kn = s.rope(rms(kb, 1 + s.c[p + "k_norm.weight"]), pos)
        sink = s.c[p + "sink_logits"]
        out = np.zeros((B, 16, 256), f32)
        stats = np.zeros((B, 32), f32)  # the sink's share, tanh(lse / 10)
        for h in range(16):
            g = h // 8
            for r in range(B):
                ks = np.concatenate([K[:, g], kn[: r + 1, g]])
                vs = np.concatenate([V_[:, g], vb[: r + 1, g]])
                sc = np.append(ks @ qn[r, h] / 16, sink[h]).astype(np.float64)
                w = np.exp(sc - sc.max())
                lse = np.log(np.exp(sc[:-1] - sc[:-1].max()).sum()) + sc[:-1].max()
                stats[r, h], stats[r, 16 + h] = sig(sink[h] - lse), np.tanh(lse / 10)
                w /= w.sum()
                out[r, h] = w[:-1].astype(f32) @ vs * gate[r, h]
        o = s.mm(out.reshape(B, 4096), s.W(p + "o_proj.weight"))
        return o + s.mm(silu(s.mm(o, s.W(p + "o_adapt_down.weight"))), s.W(p + "o_adapt_up.weight")), stats

    def gdn(s, li, hc, steer, stats, S, bnd, nb):
        p, wy = f"layers.{li}.gdn_reader.", li > 2
        def cv(w, x, name, col):  # the target's last three projected inputs, then the block's: 4 taps, silu
            old = s.mm(bnd, w)
            old[: 3 - nb] = 0
            y = np.concatenate([old, x])
            t = s.c[p + name][col]
            return silu(sum(t[:, j] * y[j : j + B] for j in range(4)))
        wq = s.W(p + "q_proj.weight")
        unit = lambda x: x / np.sqrt((x * x).sum(-1, keepdims=True) + f32(1e-6))
        q = unit(cv(wq, s.mm(hc + steer, wq), "conv_q_weight", slice(0, 2048)).reshape(B, 16, 128))
        z = s.mm(hc, s.W(p + "in_proj_z.weight")).reshape(B, 32, 128)
        sc = f32(128 ** -0.5)
        o = np.zeros((B, 32, 128), f32)
        if wy:
            wkv = s.W(p + "kv_proj.weight")
            kv = cv(wkv, s.mm(hc, wkv), "conv_kv_weight", slice(0, 6144))
            k, v = unit(kv[:, :2048].reshape(B, 16, 128)), kv[:, 2048:].reshape(B, 32, 128)
            al = -np.exp(s.c[p + "A_log"]) * np.logaddexp(0, s.mm(hc, s.W(p + "in_proj_a.weight")) + s.c[p + "dt_bias"])
            be = sig(s.mm(hc, s.W(p + "in_proj_b.weight")))
        for h in range(32):
            St_ = S[h].copy()  # [k][v]: the state itself, updated row by row (the reference folds this into one solve)
            for i in range(B):
                if wy:  # St = e^g St + beta k (v - k' e^g St)
                    St_ *= np.exp(al[i, h])
                    St_ += be[i, h] * np.outer(k[i, h // 2], v[i, h] - k[i, h // 2] @ St_)
                o[i, h] = q[i, h // 2] @ St_ * sc
        o = rms(o, s.c[p + "norm.weight"]) * sig(z)
        o, g = o.reshape(B, 4096), f"layers.{li}.clsm_gate."
        if not s.old: return s.mm(o, s.W(p + "out_proj.weight", s.c[g + "base_scale"]))
        lat = silu(s.mm(hc, s.W(g + "h_down.weight")) + stats @ s.c[g + "s_down.weight"].T + s.c[g + "s_down.bias"])
        return s.mm(o, s.W(p + "out_proj.weight")) * (s.c[g + "base_scale"] + 0.5 * np.tanh(s.mm(lat, s.W(g + "gate_up.weight"))))

    def bridge(s, i, h, ea):  # the rows with the bridge's message; the old one also steers the next layer
        c, p = s.c, "bridge."
        x = rms(h[:6], c[p + f"read_norms.{i}.weight"])
        g = silu(s.mm(x, s.W(p + f"read_gate.{i}.weight"))) * s.mm(x, s.W(p + f"read_down.{i}.weight"))
        x = x + s.mm(g, s.W(p + f"read_up.{i}.weight", np.repeat(c[p + "read_res_scales"][i], H)))
        lg = s.mm(x, s.core_head)
        if s.old: cs = s.mm(x, s.W(p + f"cluster_routers.{i}.weight"))
        beta = 0.5 + 11.5 * sig(c[p + "raw_inv_temp"][i])
        e = [ea]
        for r in range(6):
            if s.old:  # the core words and the new ones of the two best clusters
                cl = np.argsort(-cs[r], kind="stable")[:2]
                ids = c[p + "cluster_token_ids"][cl][c[p + "cluster_is_novel"][cl]]
                l2 = np.concatenate([lg[r], s.head(ids) @ x[r]])
                w = np.exp((l2 - l2.max()) * beta)
                w = (w / w.sum()).astype(f32)
                if s.quant: w[w <= 1e-4] = 0
                e.append(w[:8192] @ s.core_emb + w[8192:] @ s.embed(ids))
                continue
            ids = np.argsort(-lg[r], kind="stable")[:16]
            w = np.exp((lg[r, ids] - lg[r, ids[0]]) * beta)
            e.append((w / w.sum()).astype(f32) @ s.core_emb[ids])
        en = rms(np.stack(e), c[p + f"emb_norms.{i}.weight"])
        hs = rms(h, c[p + f"state_norms.{i}.weight"])
        u = s.hear(s.mm(hs, s.W(p + "pfx_q.weight")), s.mm(en, s.W(p + "pfx_k.weight")), s.mm(en, s.W(p + "pfx_v.weight")), 8, 64)
        if s.old:
            g = sig(s.mm(hs, s.W(p + "gate_q.weight")) + s.mm(en, s.W(p + "gate_e.weight")) + c[p + "gate_biases"][i])
            u = g * (u + s.mm(en, s.W(p + "adj_v.weight")))
            if i > 0: u = u + sig(c[p + "rec_gate_biases"][i - 1]) * s.u
            s.u, s.e = u, np.stack(e)
            st = np.concatenate([s.mm(en, s.W(p + f"steer_e_projs.{i}.weight")), u], -1)
            s.steer = s.mm(st, s.W(p + f"steer_out_projs.{i}.weight", np.repeat(c[p + "steer_scales"][i], H)))
            u = u * (1 + np.tanh(s.mm(hs, s.W(p + f"ctx_mods.{i}.weight"))))
        return h + np.sqrt((h * h).mean(-1, keepdims=True)) * c[p + "write_scales"][i] * s.mm(u, s.W(p + f"write_projs.{i}.weight"))

    def mlp(s, li, h):
        p = f"layers.{li}."
        x = rms(h, s.c[p + "post_attention_layernorm.weight"])
        dyn, base = s.mm(x, s.W(p + "mlp_conv.kernel_projection.weight")), s.c[p + "mlp_conv.base_kernel"]
        x = s.conv(x, dyn, base, 0)
        g = silu(s.mm(x, s.W(p + "mlp.gate_proj.weight"))) * s.mm(x, s.W(p + "mlp.up_proj.weight"))
        return h + s.conv(s.mm(g, s.W(p + "mlp.down_proj.weight")), dyn, base, 1)

    def forward(s, case, wide):
        c = s.c
        taps, ea = case["taps"], s.embed([case["anchor"]])[0]
        ids = c["bridge.core_ids"]
        order = np.argsort(ids)
        lo = np.zeros((8192, H), f32); le = np.zeros((8192, H), f32)
        for j in order: lo[j] = s.hf.rows(s.hn, ids[j], ids[j] + 1)[0]; le[j] = s.ef.rows(s.en, ids[j], ids[j] + 1)[0]
        s.core_head, s.core_emb = (q8(lo) if s.quant else lo), le
        # entry
        aux = np.concatenate([rms(taps[i], c[f"aux_fusion.norms.{i}.weight"]) for i in range(5)])[None]
        hf = taps[5] + s.mm(silu(s.mm(aux, s.W("aux_fusion.down.weight"))), s.W("aux_fusion.up.weight"))[0]
        cat = lambda p: np.concatenate([rms(ea, c[p + ".enorm.weight"]), rms(hf, c[p + ".hnorm.weight"])])[None]
        delta = s.mm(cat("mtp_slot0"), s.W("mtp_slot0.eh_proj.weight", c["mtp_slot0.gate"]))[0]
        lat = silu(s.mm(cat("slot_init"), s.W("slot_init.down.weight"))).reshape(6, 512)
        up = c["slot_init.up"]
        slots = np.sqrt(max((ea * ea).mean(), 1e-6)) * (c["slot_init.slot_embed"] + np.stack([lat[i] @ up[i] for i in range(6)]))
        h = np.concatenate([(ea + delta)[None], slots]).astype(f32)
        w = c["layer_fusion_weights"]
        w = np.exp(w - w.max(-1, keepdims=True)); w /= w.sum(-1, keepdims=True)
        ctx = rms(s.mm(taps.reshape(1, -1), s.W("context_proj.weight")) + w @ taps, c["context_norm.weight"])
        ctx = [s.mm(ctx[i : i + 1], s.W(f"layers.{i}.ctx_inject_proj.weight", c[f"layers.{i}.ctx_inject_gate"]))[0] for i in range(5)]
        s.steer = np.zeros((B, H), f32)
        for li in range(5):
            h = h + ctx[li]
            p = f"layers.{li}."
            x = rms(h, c[p + "input_layernorm.weight"])
            dyn, base = s.mm(x, s.W(p + "attn_conv.kernel_projection.weight")), c[p + "attn_conv.base_kernel"]
            hc = s.conv(x, dyn, base, 0)
            o, stats = s.qsa(li, hc, s.steer, case["k"][li], case["v"][li], case["pos"])
            if li >= 2:
                g = 1 if li == 4 else 0
                o = o + s.gdn(li, hc, s.steer, stats, case["state"][g], case["bnd"][g], case["nb"])
            h = h + s.conv(o, dyn, base, 1)
            if li >= 3 and not s.old: h = s.bridge(li - 3, h, ea)
            h = s.mlp(li, h)
            if li < 4 and s.old: h = s.bridge(li, h, ea)
        hn = rms(h, c["norm.weight"]).astype(f32)
        # the shortlist: the ids over a cut found in 2,048 bins under each row's best, as ds2_topk
        n = s.V if wide else 96000
        lg = np.empty((B, n), f32)
        for a in range(0, n, 8192):
            w = s.hf.rows(s.hn, a, min(n, a + 8192))
            lg[:, a : a + 8192] = hn @ (q8(w) if s.quant else w).T
        K = 1024 if wide else 1024 - 128
        toks, conf, gap, tok = [], [], [], case["anchor"]
        ks, vs, T = np.zeros((B, H), f32), np.zeros((B, H), f32), "tail_corrector."
        for r in range(B):
            b = ((lg[r].max() - lg[r]) * f32(64)).astype(np.int64)
            cnt = np.cumsum(np.bincount(b[b < 2048], minlength=2048))
            cut = int(np.searchsorted(cnt, K, "right"))
            cid = np.nonzero(b < cut)[0]
            if not wide: cid = np.concatenate([cid, np.arange(247960, 247960 + 128)])
            y, et = hn[r], s.embed([tok])[0]
            t = [rms(et, c[T + "embed_norm.weight"])]
            if s.old:
                x = np.concatenate([rms(et - s.e[r], c["bridge.innov_norm.weight"]), rms(s.u[r], c["bridge.spine_norm.weight"])])[None]
                y = y + s.mm(silu(s.mm(x, s.W("bridge.innov_down.weight"))), s.W("bridge.innov_up.weight"))[0]
                t.append(rms(s.head([tok])[0], c[T + "lm_norm.weight"]))
            t = np.concatenate([rms(y, c[T + "h_norm.weight"])] + t)[None]
            y = y + s.mm(silu(s.mm(t, s.W(T + "gate_proj.weight"))) * s.mm(t, s.W(T + "up_proj.weight")), s.W(T + "down_proj.weight"))[0]
            if s.old:  # attention over the tail's own tokens, 16 heads of 128
                x = rms(y, c[T + "pfx_norm.weight"])[None]
                q, ks[r], vs[r] = (s.mm(x, s.W(T + f"pfx_{n_}.weight"))[0] for n_ in "qkv")
                o = np.zeros(H, f32)
                for a in range(16):
                    m = slice(a * 128, a * 128 + 128)
                    z = ks[: r + 1, m] @ q[m] / np.sqrt(f32(128)) - 0.25 * 2 ** (a / 15) * np.arange(r, -1, -1)
                    w = np.exp(z - z.max())
                    o[m] = (w / w.sum()) @ vs[: r + 1, m]
                y = y + s.mm(o[None], s.W(T + "pfx_o.weight"))[0]
            sc = s.head(cid) @ y
            best = np.argsort(-sc, kind="stable")
            tok = int(cid[best[0]])
            toks.append(tok); gap.append(float(sc[best[0]] - sc[best[1]]))
            conf.append(float(1 / np.exp(sc - sc[best[0]]).sum()))
        return toks, conf, gap, hn


def made_up(n, seed, pos, anchor, nb):
    """Inputs of the sizes the target's have. Half of a tap is the embedding of a word, so that something is to be read."""
    r = np.random.default_rng(seed)
    words = n.embed(r.integers(0, 60000, 6 + 6))
    t = words / words.std(-1, keepdims=True)
    taps = (t[:6] + r.standard_normal((6, H))).astype(f32) * f32(1.5)
    bnd = np.stack([np.repeat(t[6 + g : 7 + g], 3, 0) + r.standard_normal((3, H)) for g in (0, 1)]).astype(f32) * f32(0.7)
    k = r.standard_normal((5, pos, 2, 256)).astype(f32)
    v = (r.standard_normal((5, pos, 2, 256)) * 0.5 + 0.3 * np.sin(np.arange(256))).astype(f32)
    for x in (k, v): x[:] = bf(to_bf(x)).reshape(x.shape)
    state = (r.standard_normal((2, 32, 128, 1)) * r.standard_normal((2, 32, 1, 128)) * 0.4 + r.standard_normal((2, 32, 128, 128)) * 0.05).astype(f32)
    return dict(taps=taps, bnd=bnd, k=k, v=v, state=state, pos=pos, anchor=anchor, nb=nb)


CASES = [(1, 300, 785, 3, 0), (2, 37, 1639, 2, 0), (3, 1500, 11, 3, 1), (4, 900, 40, 1, 0)]

if __name__ == "__main__":
    drafter, target, out = sys.argv[1:]
    n = Net(drafter, target, True)
    os.makedirs(out, exist_ok=True)
    json.dump(dict(drafter=drafter, embed_file=n.ef.path, embed=n.en, head_file=n.hf.path, head=n.hn), open(f"{out}/target.json", "w"))
    for i, (seed, pos, anchor, nb, wide) in enumerate(CASES):
        c, d, ex = made_up(n, seed, pos, anchor, nb), f"{out}/{i}", {}
        os.makedirs(d, exist_ok=True)
        for name, quant in (("int8", True), ("float", False)):
            wide = wide or n.V < 248320  # (no special tokens past the common words)
            toks, conf, gap, hn = (n if quant else Net(drafter, target, False)).forward(c, wide)
            print(i, name, toks, [round(x, 4) for x in conf], "gap", [round(x, 3) for x in gap], flush=True)
            ex[name] = dict(tokens=toks, conf=conf, gap=gap); hn.astype(f32).tofile(f"{d}/hn-{name}.f32")
        for a in ("taps", "bnd", "state"): c[a].tofile(f"{d}/{a}.f32")
        for a in ("k", "v"): to_bf(c[a]).tofile(f"{d}/{a}.bf16")
        json.dump(dict(pos=pos, anchor=anchor, nb=nb, wide=bool(wide), tokens=ex["int8"]["tokens"], conf=ex["int8"]["conf"], gap=ex["int8"]["gap"], float_tokens=ex["float"]["tokens"]), open(f"{d}/case.json", "w"))
