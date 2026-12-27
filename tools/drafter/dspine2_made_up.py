#!/usr/bin/env python3
"""dspine2_made_up.py OUT: a DSpine2 of the second design and a target's embedding table and head, both of random
weights, for dspine2_ref.py where the real files are not (OUT/drafter, OUT/target; 1.3 GB). 61,440 words, so
every case there is a wide one."""
import json, os, struct, sys
import numpy as np

H, V = 2048, 61440
rng = np.random.default_rng(2)


def save(path, tensors):  # (name, dtype, shape, make)
    head, at = {}, 0
    size = {"BF16": 2, "F32": 4, "I64": 8}
    for name, dtype, shape, _ in tensors:
        n = int(np.prod(shape)) * size[dtype]
        head[name] = {"dtype": dtype, "shape": list(shape), "data_offsets": [at, at + n]}
        at += n
    j = json.dumps(head).encode()
    j += b" " * (-len(j) % 8)
    with open(path, "wb") as f:
        f.write(struct.pack("<Q", len(j)) + j)
        for name, dtype, shape, make in tensors:
            x = np.asarray(make(shape))
            if dtype == "BF16":
                u = x.astype(np.float32).reshape(-1).view(np.uint32)
                x = ((u + 0x7FFF + ((u >> 16) & 1)) >> 16).astype(np.uint16)
            else:
                x = x.astype({"F32": np.float32, "I64": np.int64}[dtype])
            f.write(x.tobytes())


def normal(std, mean=0.0):
    return lambda sh: (rng.standard_normal(sh, np.float32) * np.float32(std) + np.float32(mean))


def mat(name, rows, cols, gain=1.0):  # outputs of the order of the inputs
    return (name, "BF16", (rows, cols), normal(gain / np.sqrt(cols)))


def vec(name, shape, std=0.1, mean=1.0):
    return (name, "F32", shape if isinstance(shape, tuple) else (shape,), normal(std, mean))


def drafter():
    t = [("bridge.core_ids", "I64", (8192,), lambda sh: rng.permutation(V)[:8192])]
    t += [vec(f"aux_fusion.norms.{i}.weight", H) for i in range(5)]
    t += [mat("aux_fusion.down.weight", 512, 5 * H), mat("aux_fusion.up.weight", H, 512)]
    t += [vec("mtp_slot0.enorm.weight", H), vec("mtp_slot0.hnorm.weight", H), mat("mtp_slot0.eh_proj.weight", H, 2 * H), vec("mtp_slot0.gate", H, 0.05, 0.3)]
    t += [vec("slot_init.enorm.weight", H), vec("slot_init.hnorm.weight", H), mat("slot_init.down.weight", 6 * 512, 2 * H)]
    t += [("slot_init.up", "BF16", (6, 512, H), normal(1 / np.sqrt(512))), vec("slot_init.slot_embed", (6, H), 1.0, 0.0)]
    t += [mat("context_proj.weight", H, 6 * H, 0.5), vec("context_norm.weight", H, 0.05, 0.3), vec("layer_fusion_weights", (5, 6), 1.0, 0.0), vec("norm.weight", H)]
    for i in range(5):
        p = f"layers.{i}."
        t += [vec(p + "input_layernorm.weight", H), vec(p + "post_attention_layernorm.weight", H)]
        t += [mat(p + "attn_conv.kernel_projection.weight", 512, H, 0.3), mat(p + "mlp_conv.kernel_projection.weight", 512, H, 0.3)]
        t += [vec(p + "attn_conv.base_kernel", (2, 2, H), 0.1, 0.5), vec(p + "mlp_conv.base_kernel", (2, 2, H), 0.1, 0.5)]
        q = p + "qsa_reader."
        t += [mat(q + "q_proj.weight", 8192, H), mat(q + "k_proj.weight", 512, H), mat(q + "v_proj.weight", 512, H), mat(q + "o_proj.weight", H, 4096)]
        t += [vec(q + "q_norm.weight", 256, 0.1, 0.0), vec(q + "q_scale", (16, 256), 0.1, 0.0), vec(q + "k_norm.weight", 256, 0.1, 0.0), vec(q + "sink_logits", 16, 1.0, 0.0)]
        t += [mat(q + "o_adapt_down.weight", 256, H), mat(q + "o_adapt_up.weight", H, 256, 0.3)]
        t += [mat(p + "mlp.gate_proj.weight", 6144, H), mat(p + "mlp.up_proj.weight", 6144, H), mat(p + "mlp.down_proj.weight", H, 6144, 0.3)]
        t += [mat(p + "ctx_inject_proj.weight", H, H), vec(p + "ctx_inject_gate", H, 0.05, 0.3)]
        if i < 2:
            continue
        g = p + "gdn_reader."
        t += [mat(g + "q_proj.weight", H, H), mat(g + "in_proj_z.weight", 4096, H), ("" + g + "conv_q_weight", "BF16", (H, 4), normal(0.5))]
        t += [vec(g + "norm.weight", 128), mat(g + "out_proj.weight", H, 4096, 0.3), vec(p + "clsm_gate.base_scale", H, 0.1, 0.5)]
        if i > 2:
            t += [mat(g + "kv_proj.weight", 6144, H), ("" + g + "conv_kv_weight", "BF16", (6144, 4), normal(0.5))]
            t += [mat(g + "in_proj_a.weight", 32, H), mat(g + "in_proj_b.weight", 32, H), vec(g + "dt_bias", 32, 0.5, 0.0), vec(g + "A_log", 32, 0.3, -3.0)]
    b = "bridge."
    t += [vec(b + "raw_inv_temp", 2, 0.5, 0.0), vec(b + "write_scales", 2, 0.02, 0.2), vec(b + "read_res_scales", 2, 0.02, 0.2)]
    t += [mat(b + "pfx_q.weight", 512, H), mat(b + "pfx_k.weight", 512, H), mat(b + "pfx_v.weight", 512, H)]
    for i in range(2):
        t += [vec(b + f"read_norms.{i}.weight", H), vec(b + f"emb_norms.{i}.weight", H), vec(b + f"state_norms.{i}.weight", H)]
        t += [mat(b + f"read_gate.{i}.weight", 384, H), mat(b + f"read_down.{i}.weight", 384, H), mat(b + f"read_up.{i}.weight", H, 384), mat(b + f"write_projs.{i}.weight", H, 512)]
    c = "tail_corrector."
    t += [vec(c + "h_norm.weight", H), vec(c + "embed_norm.weight", H)]
    t += [mat(c + "gate_proj.weight", 4096, 2 * H), mat(c + "up_proj.weight", 4096, 2 * H), mat(c + "down_proj.weight", H, 4096, 0.3)]
    return t


out = sys.argv[1]
os.makedirs(out + "/drafter", exist_ok=True)
os.makedirs(out + "/target", exist_ok=True)
json.dump({"dspine2_config": {"version": 2, "use_per_layer_ctx_inject": True, "clsm_gate_mode": "static", "qsp_top_m": 16, "qsp_inject_pos": "pre_mlp",
           "qsp_hop_layers": [3, 4], "qsp_minimal_spine": True, "tail_intermediate_size": 4096, "tail_use_self_attn": False, "tail_use_lm_head_emb": False}},
          open(out + "/drafter/config.json", "w"))
save(out + "/drafter/model.safetensors", drafter())
save(out + "/target/model.safetensors", [("model.embed_tokens.weight", "BF16", (V, H), normal(0.02)), ("lm_head.weight", "BF16", (V, H), normal(0.02))])
json.dump({"weight_map": {"model.embed_tokens.weight": "model.safetensors", "lm_head.weight": "model.safetensors"}}, open(out + "/target/model.safetensors.index.json", "w"))
