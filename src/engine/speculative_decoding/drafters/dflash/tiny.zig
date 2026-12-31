//! A tiny DFlash2, for tests.
const std = @import("std");
const config = @import("config.zig");
pub const Config = config.Config;

/// config.json of a tiny DFlash2 drafter for a target of `hidden` and `vocab`.
pub fn tinyConfig(a: std.mem.Allocator, hidden: usize, vocab: usize, targets: []const usize) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    try w.writer.print(
        \\{{"hidden_size":{d},"intermediate_size":40,"num_hidden_layers":2,"num_attention_heads":4,
        \\"num_key_value_heads":2,"head_dim":32,"vocab_size":{d},"rms_norm_eps":1e-6,
        \\"rope_parameters":{{"rope_theta":10000000,"partial_rotary_factor":1.0}},
        \\"sliding_window":6,"use_sliding_window":true,"is_causal":true,
        \\"dflash_config":{{"block_size":5,"target_layer_ids":
    , .{ hidden, vocab });
    try std.json.Stringify.value(targets, .{}, &w.writer);
    try w.writer.print(
        \\,"mask_token_id":{d},"conv_kernel_size":2,"conv_group_size":16,"selector_rank":8,"selector_top_k":4}}}}
    , .{vocab - 3});
    return w.written();
}

/// The tiny drafter's tensors as a safetensors file (BF16, seeded).
pub fn tinyFile(a: std.mem.Allocator, c: Config) ![]const u8 {
    const H = c.hidden;
    var names: std.ArrayList(struct { []const u8, [3]usize, usize, f32 }) = .empty;
    const add = struct {
        fn f(l: *std.ArrayList(struct { []const u8, [3]usize, usize, f32 }), al: std.mem.Allocator, name: []const u8, shape: []const usize, scale: f32) !void {
            var s: [3]usize = .{ 0, 0, 0 };
            @memcpy(s[0..shape.len], shape);
            try l.append(al, .{ name, s, shape.len, scale });
        }
    }.f;
    try add(&names, a, "fc.weight", &.{ H, c.targets.len * H }, 0.3);
    try add(&names, a, "hidden_norm.weight", &.{H}, -1);
    try add(&names, a, "norm.weight", &.{H}, -1);
    try add(&names, a, "candidate_selector.hidden_projection.weight", &.{ c.rank, H }, 0.5);
    try add(&names, a, "candidate_selector.predecessor_codebook", &.{ c.vocab, c.rank }, 1);
    try add(&names, a, "candidate_selector.successor_codebook", &.{ c.vocab, c.rank }, 1);
    for (0..c.layers) |i| {
        const P = struct {
            fn f(al: std.mem.Allocator, li: usize, s: []const u8) ![]const u8 {
                return std.fmt.allocPrint(al, "layers.{d}.{s}", .{ li, s });
            }
        }.f;
        try add(&names, a, try P(a, i, "input_layernorm.weight"), &.{H}, -1);
        try add(&names, a, try P(a, i, "post_attention_layernorm.weight"), &.{H}, -1);
        try add(&names, a, try P(a, i, "self_attn.q_norm.weight"), &.{c.head_dim}, -1);
        try add(&names, a, try P(a, i, "self_attn.k_norm.weight"), &.{c.head_dim}, -1);
        try add(&names, a, try P(a, i, "self_attn.q_proj.weight"), &.{ c.qDim(), H }, 0.3);
        try add(&names, a, try P(a, i, "self_attn.k_proj.weight"), &.{ c.kvDim(), H }, 0.3);
        try add(&names, a, try P(a, i, "self_attn.v_proj.weight"), &.{ c.kvDim(), H }, 0.3);
        try add(&names, a, try P(a, i, "self_attn.o_proj.weight"), &.{ H, c.qDim() }, 0.2);
        try add(&names, a, try P(a, i, "mlp.gate_proj.weight"), &.{ c.inter, H }, 0.3);
        try add(&names, a, try P(a, i, "mlp.up_proj.weight"), &.{ c.inter, H }, 0.3);
        try add(&names, a, try P(a, i, "mlp.down_proj.weight"), &.{ H, c.inter }, 0.2);
        try add(&names, a, try P(a, i, "attention_conv.kernel_projection.weight"), &.{ c.dynDim(), H }, 0.1);
        try add(&names, a, try P(a, i, "mlp_conv.kernel_projection.weight"), &.{ c.dynDim(), H }, 0.1);
        try add(&names, a, try P(a, i, "attention_conv.base_kernel"), &.{ 2, c.conv_k, H }, 0.6);
        try add(&names, a, try P(a, i, "mlp_conv.base_kernel"), &.{ 2, c.conv_k, H }, 0.6);
    }
    var header: std.Io.Writer.Allocating = .init(a);
    const w = &header.writer;
    try w.writeByte('{');
    var payload: usize = 0;
    for (names.items, 0..) |e, i| {
        var size: usize = 2;
        for (e[1][0..e[2]]) |dim| size *= dim;
        if (i != 0) try w.writeByte(',');
        try w.print("\"{s}\":{{\"dtype\":\"BF16\",\"shape\":", .{e[0]});
        try std.json.Stringify.value(e[1][0..e[2]], .{}, w);
        try w.print(",\"data_offsets\":[{d},{d}]}}", .{ payload, payload + size });
        payload += size;
    }
    try w.writeByte('}');
    const hl = std.mem.alignForward(usize, header.written().len, 8);
    const file = try a.alloc(u8, 8 + hl + payload);
    std.mem.writeInt(u64, file[0..8], hl, .little);
    @memset(file[8..][0..hl], ' ');
    @memcpy(file[8..][0..header.written().len], header.written());
    var prng = std.Random.DefaultPrng.init(2602);
    const rng = prng.random();
    var off = 8 + hl;
    for (names.items) |e| {
        var count: usize = 1;
        for (e[1][0..e[2]]) |dim| count *= dim;
        for (0..count) |_| {
            // norms near 1 (scale < 0), the rest uniform in +-scale
            const v = if (e[3] < 0) 1 + (rng.float(f32) - 0.5) * 0.2 else (rng.float(f32) - 0.5) * 2 * e[3];
            std.mem.writeInt(u16, file[off..][0..2], @import("../../../../model_files/packages/safetensors.zig").f32ToBf16(v), .little);
            off += 2;
        }
    }
    return file;
}
