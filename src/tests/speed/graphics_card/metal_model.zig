//! A model made in memory with random weights, for `zn metal-check` on a machine that has no room
//! for the real one: Qwen4's layers at any width, a few of them, with bitplane experts. The n-gram
//! table is the test model's.
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const bpx = engine.bpx;
const f32ToBf16 = @import("../../../model_files/packages/safetensors.zig").f32ToBf16;

pub const Dims = struct {
    layers: usize = 5, // attention every fourth, from the third (Qwen4: from the fourth)
    first_attn: usize = 2,
    hidden: usize = 256,
    rank: usize = 64,
    k_heads: usize = 2,
    v_heads: usize = 4,
    head: usize = 128, // the gated delta rule's
    q_heads: usize = 2,
    kv_heads: usize = 1,
    q_dim: usize = 64,
    idx_heads: usize = 2,
    idx_dim: usize = 32,
    idx_budget: usize = 16,
    experts: usize = 12,
    top_k: usize = 4,
    inter: usize = 128,
    shared: usize = 128,
    vocab: usize = 320, // (the n-gram hash's multipliers times it stay below 2^63)

    /// Qwen4-35B-A3B's widths, four layers of its forty.
    pub fn real(experts: usize) Dims {
        return .{ .layers = 4, .first_attn = 3, .hidden = 2048, .rank = 256, .k_heads = 16, .v_heads = 32, .q_heads = 16, .kv_heads = 2, .q_dim = 256, .idx_heads = 4, .idx_dim = 128, .idx_budget = 2048, .experts = experts, .top_k = 8, .inter = 512, .shared = 512 };
    }
    fn attn(d: Dims, li: usize) bool {
        return li % 4 == d.first_attn;
    }
};

pub const Made = struct {
    arena: std.heap.ArenaAllocator,
    ckpt: engine.Checkpoint,
    model: engine.Model,

    pub fn init(m: *Made, gpa: std.mem.Allocator, pool: ?*engine.Pool, d: Dims, rotate: ?u64) !void {
        m.arena = .init(gpa);
        errdefer m.arena.deinit();
        const a = m.arena.allocator();
        m.ckpt = engine.Checkpoint.init(gpa);
        errdefer m.ckpt.deinit();
        try m.ckpt.addSafetensors(try tensors(a, d));
        m.model = try engine.Model.init(gpa, &m.ckpt, try config(a, d));
        errdefer m.model.deinit();
        const l = bpx.Layout.forModel(&m.model);
        const page = 16384; // (Metal wraps whole pages)
        const bytes = try a.alignedAlloc(u8, .fromByteUnits(page), std.mem.alignForward(usize, l.fileBytes(), page));
        @memset(bytes, 0);
        var sink: bpx.MemSink = .{ .bytes = bytes };
        _ = try bpx.fillRot(gpa, pool, &m.model, null, rotate, false, &sink, null);
        try bpx.attach(&m.model, bytes[0..l.fileBytes()]);
    }

    pub fn deinit(m: *Made) void {
        m.model.deinit();
        m.ckpt.deinit();
        m.arena.deinit();
    }
};

fn config(a: std.mem.Allocator, d: Dims) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    const o = &w.writer;
    try o.writeAll("{\"architectures\":[\"Qwen4MoeForCausalLM\"],\"model_type\":\"qwen4_moe\",\"text_config\":{\"model_type\":\"qwen4_moe_text\",\"layer_types\":[");
    for (0..d.layers) |i| try o.print("{s}\"{s}\"", .{ if (i > 0) "," else "", if (d.attn(i)) "indexed_attention" else "linear_attention" });
    try o.print("],\"vocab_size\":{d},\"hidden_size\":{d},\"num_hidden_layers\":{d},\"hc_lowrank\":{d}", .{ d.vocab, d.hidden, d.layers, d.rank });
    try o.print(",\"linear_num_key_heads\":{d},\"linear_key_head_dim\":{d},\"linear_num_value_heads\":{d},\"linear_value_head_dim\":{d}", .{ d.k_heads, d.head, d.v_heads, d.head });
    try o.print(",\"num_attention_heads\":{d},\"num_key_value_heads\":{d},\"head_dim\":{d}", .{ d.q_heads, d.kv_heads, d.q_dim });
    try o.print(",\"indexer_n_heads\":{d},\"indexer_head_dim\":{d},\"indexer_budget\":{d}", .{ d.idx_heads, d.idx_dim, d.idx_budget });
    try o.print(",\"num_experts\":{d},\"num_experts_per_tok\":{d},\"moe_intermediate_size\":{d},\"shared_expert_intermediate_size\":{d}", .{ d.experts, d.top_k, d.inter, d.shared });
    try o.writeAll(",\"rope_parameters\":{\"mrope_interleaved\":true,\"mrope_section\":[11,11,10],\"partial_rotary_factor\":0.25,\"rope_theta\":10000000,\"rope_type\":\"default\"}");
    try o.writeAll(",\"hidden_act\":\"silu\",\"rms_norm_eps\":1e-06,\"eos_token_id\":7,\"bos_token_id\":7,\"hc_count\":4,\"linear_conv_kernel_dim\":4,\"output_gate_type\":\"sigmoid\",\"indexer_kv_heads\":1,\"indexer_compress_ratio\":4,\"norm_topk_prob\":true,\"ple_layer_ids\":[2],\"ple_embed_dim\":40,\"ple_conv_kernel_size\":4,\"ngram_size\":3,\"heads_per_ngram\":2,\"ngram_vocab_size_base\":50,\"make_ngram_vocab_size_divisible_by\":16,\"split_ngram_parts\":16,\"seed\":1234,\"max_position_embeddings\":1048576,\"tie_word_embeddings\":false}}");
    return w.written();
}

const Tensor = struct { name: []const u8, shape: [3]usize, rank: usize, ints: []const i64 = &.{} };

const List = struct {
    a: std.mem.Allocator,
    t: std.ArrayList(Tensor) = .empty,
    prefix: []const u8 = "",

    fn add(l: *List, name: []const u8, shape: []const usize) !void {
        var s: [3]usize = @splat(1);
        @memcpy(s[0..shape.len], shape);
        try l.t.append(l.a, .{ .name = try std.fmt.allocPrint(l.a, "{s}{s}", .{ l.prefix, name }), .shape = s, .rank = shape.len });
    }
    fn hyper(l: *List, name: []const u8, d: Dims, inject: bool) !void {
        const was = l.prefix;
        defer l.prefix = was;
        l.prefix = try std.fmt.allocPrint(l.a, "{s}{s}.", .{ was, name });
        const h4 = 4 * d.hidden;
        try l.add("hc_norm.weight", &.{h4});
        try l.add("input_mix_weight_down.weight", &.{ d.rank, h4 });
        try l.add("input_mix_weight_up.weight", &.{ h4, d.rank });
        if (inject) try l.add("block_inject_weight.weight", &.{ 4, h4 });
    }
};

/// A safetensors file of the model's tensors: random, about unit gain (a uniform weight's deviation
/// is one over the root of the inputs it sums).
fn tensors(a: std.mem.Allocator, d: Dims) ![]u8 {
    var l: List = .{ .a = a };
    const H = d.hidden;
    const h4 = 4 * H;
    try l.add("lm_head.weight", &.{ d.vocab, H });
    l.prefix = "model.language_model.";
    try l.add("embed_tokens.weight", &.{ d.vocab, H });
    try l.hyper("hyper_connection_mixer", d, false);
    for (0..d.layers) |li| {
        l.prefix = try std.fmt.allocPrint(a, "model.language_model.layers.{d}.", .{li});
        try l.hyper("attn_hyper_connection", d, true);
        try l.hyper("mlp_hyper_connection", d, true);
        if (d.attn(li)) {
            try l.add("self_attn.q_proj.weight", &.{ 2 * d.q_heads * d.q_dim, H }); // (queries and their gate)
            try l.add("self_attn.k_proj.weight", &.{ d.kv_heads * d.q_dim, H });
            try l.add("self_attn.v_proj.weight", &.{ d.kv_heads * d.q_dim, H });
            try l.add("self_attn.o_proj.weight", &.{ H, d.q_heads * d.q_dim });
            try l.add("self_attn.q_norm.weight", &.{d.q_dim});
            try l.add("self_attn.k_norm.weight", &.{d.q_dim});
            try l.add("self_attn.indexer.index_qk_proj.weight", &.{ (d.idx_heads + 1) * d.idx_dim, H });
            try l.add("self_attn.indexer.q_layernorm.weight", &.{d.idx_dim});
            try l.add("self_attn.indexer.k_layernorm.weight", &.{d.idx_dim});
        } else {
            const vd = d.v_heads * d.head;
            const cd = 2 * d.k_heads * d.head + vd;
            try l.add("linear_attn.in_proj_qkv.weight", &.{ cd, H });
            try l.add("linear_attn.in_proj_z.weight", &.{ vd, H });
            try l.add("linear_attn.in_proj_a.weight", &.{ d.v_heads, H });
            try l.add("linear_attn.in_proj_b.weight", &.{ d.v_heads, H });
            try l.add("linear_attn.conv1d.weight", &.{ cd, 1, 4 });
            try l.add("linear_attn.A_log", &.{d.v_heads});
            try l.add("linear_attn.dt_bias", &.{d.v_heads});
            try l.add("linear_attn.norm.weight", &.{d.head});
            try l.add("linear_attn.out_proj.weight", &.{ H, vd });
        }
        try l.add("mlp.gate.weight", &.{ d.experts, H });
        try l.add("mlp.experts.gate_up_proj", &.{ d.experts, 2 * d.inter, H });
        try l.add("mlp.experts.down_proj", &.{ d.experts, H, d.inter });
        try l.add("mlp.shared_expert.gate_proj.weight", &.{ d.shared, H });
        try l.add("mlp.shared_expert.up_proj.weight", &.{ d.shared, H });
        try l.add("mlp.shared_expert.down_proj.weight", &.{ H, d.shared });
        try l.add("mlp.shared_expert_gate.weight", &.{ 1, H });
        if (li == 1) { // ple_layer_ids counts from one
            for (0..16) |s| try l.add(try std.fmt.allocPrint(a, "ple.ple_embedding.ngram_embedding.shard_{d}.weight", .{s}), &.{ 15, 10 });
            const ints = [_]struct { n: []const u8, v: []const i64 }{
                .{ .n = "layer_multipliers", .v = &.{ 25912437101140037, 21043097849633001, 26491075874708125 } },
                .{ .n = "ngram_heads_vocab_sizes", .v = &.{ 53, 59, 61, 67 } },
                .{ .n = "ngram_heads_offsets", .v = &.{ 0, 53, 112, 173 } },
            };
            for (ints) |x| {
                try l.add(try std.fmt.allocPrint(a, "ple.ple_embedding.{s}", .{x.n}), &.{x.v.len});
                l.t.items[l.t.items.len - 1].ints = x.v;
            }
            try l.add("ple.key_proj.weight", &.{ h4, 40 });
            try l.add("ple.value_proj.weight", &.{ H, 40 });
            for ([_][]const u8{ "ple.norm_key.weight", "ple.norm_query.weight", "ple.norm_conv.weight" }) |n| try l.add(n, &.{h4});
            try l.add("ple.conv1d.weight", &.{ h4, 1, 4 });
        }
    }
    var hdr: std.Io.Writer.Allocating = .init(a);
    try hdr.writer.writeByte('{');
    var at: usize = 0;
    for (l.t.items, 0..) |t, i| {
        const n = t.shape[0] * t.shape[1] * t.shape[2] * @as(usize, if (t.ints.len > 0) 8 else 2);
        try hdr.writer.print("{s}\"{s}\":{{\"dtype\":\"{s}\",\"shape\":[", .{ if (i > 0) "," else "", t.name, if (t.ints.len > 0) "I64" else "BF16" });
        for (t.shape[0..t.rank], 0..) |s, k| try hdr.writer.print("{s}{d}", .{ if (k > 0) "," else "", s });
        try hdr.writer.print("],\"data_offsets\":[{d},{d}]}}", .{ at, at + n });
        at += n;
    }
    try hdr.writer.writeByte('}');
    while ((hdr.written().len + 8) % 64 != 0) try hdr.writer.writeByte(' ');
    const out = try a.alignedAlloc(u8, .@"64", 8 + hdr.written().len + at);
    std.mem.writeInt(u64, out[0..8], hdr.written().len, .little);
    @memcpy(out[8..][0..hdr.written().len], hdr.written());
    var o = out[8 + hdr.written().len ..];
    var prng = std.Random.DefaultPrng.init(0x21a);
    const rnd = prng.random();
    for (l.t.items) |t| {
        if (t.ints.len > 0) {
            @memcpy(o[0 .. 8 * t.ints.len], std.mem.sliceAsBytes(t.ints));
            o = o[8 * t.ints.len ..];
            continue;
        }
        const cols = t.shape[t.rank - 1];
        const n = t.shape[0] * t.shape[1] * t.shape[2];
        const s: f32 = if (t.rank == 1) 0.17 else @sqrt(3.0 / @as(f32, @floatFromInt(cols)));
        for (std.mem.bytesAsSlice(u16, @as([]align(2) u8, @alignCast(o[0 .. 2 * n])))) |*v| v.* = @bitCast(f32ToBf16((rnd.float(f32) * 2 - 1) * s));
        o = o[2 * n ..];
    }
    return out;
}

test "a model made in memory loads and steps on the CPU" {
    const t = std.testing;
    var m: Made = undefined;
    try m.init(t.allocator, null, .{}, 7);
    defer m.deinit();
    try t.expect(m.model.layers[0].moe.bp != null and m.model.layers[1].ple != null);
    try t.expect(m.model.layers[2].attn != null and m.model.layers[3].gdn != null);
    var st = try engine.State.init(t.allocator, &m.model);
    defer st.deinit();
    for ([_]u32{ 3, 100, 319 }) |id| for ((try m.model.step(&st, id, true)).?) |v| try t.expect(std.math.isFinite(v));
}
